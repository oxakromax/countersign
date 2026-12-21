import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:countersign/protocol/protocol.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// Sincronización de bóvedas contra los vectores que genera la referencia en Go
/// (cli/internal/protocol), y los rechazos de cada comprobación.
void main() {
  final v = jsonDecode(
    File('../protocolo/sincronizacion.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final mailbox = v['mailbox'] as String;
  Uint8List bytes(String name) => b64Decode(v[name] as String);
  SyncMessage message(String name) => SyncMessage.fromJson(v[name]);

  late Keys keys;
  setUpAll(() async {
    keys = await deriveKeys(bytes('root'), mailbox);
  });

  Future<SyncBatch> fromPc(SyncMessage m, {Uint8List? pub, String? box}) =>
      openSyncFromPc(
        keys: keys,
        pcSigPub: pub ?? bytes('pcSigPub'),
        mailbox: box ?? mailbox,
        message: m,
      );
  Future<SyncBatch> fromPhone(SyncMessage m, {Uint8List? spki}) =>
      openSyncFromPhone(
        keys: keys,
        phoneSpki: spki ?? bytes('spki'),
        mailbox: mailbox,
        message: m,
      );
  final rejected = throwsA(isA<ProtocolException>());

  group('vectores de Go', () {
    test('kSync', () {
      expect(b64Encode(keys.kSync), v['kSync']);
    });

    test('saludo del PC', () async {
      final batch = await fromPc(message('pcGreeting'));
      expect(batch.ops, isEmpty);
      expect(batch.to, isEmpty);
      expect(b64Encode(batch.key), v['pcKey']);
      expect(await batch.openValues(bytes('phoneKeyPriv')), isEmpty);
    });

    for (final (name, priv, own) in [
      ('fromPc', 'phoneKeyPriv', 'phoneKey'),
      ('fromPhone', 'pcKeyPriv', 'pcKey'),
    ]) {
      test(name, () async {
        final m = message(name);
        final batch = name == 'fromPc' ? await fromPc(m) : await fromPhone(m);
        expect(batch.seq, m.seq);
        expect(batch.seen, m.seq - 1);
        expect(batch.signed, isTrue);
        expect(b64Encode(batch.to), v[own]);
        expect(batch.ops.map((op) => op.toJson()).toList(), v['ops']);
        final values = await batch.openValues(bytes(priv));
        expect(values.keys, ['npm', 'usuario']);
        expect(values.values, v['values']);
        await expectLater(batch.openValues(randomBytes(32)), rejected);
      });
    }

    test('borrado sin firma del celular', () async {
      final batch = await fromPhone(message('fromPhoneDeleteUnsigned'));
      expect(batch.signed, isFalse);
      expect(batch.ops.single.isSet, isFalse);
    });

    test('catálogo del celular, sin cambios ni firma', () async {
      final m = message('fromPhoneCatalog');
      final batch = await fromPhone(m);
      expect(batch.signed, isFalse);
      expect(batch.ops, isEmpty);
      expect(batch.seq, m.seq);
      final expected = [
        for (final e in v['catalog'] as List<dynamic>)
          CatalogEntry(
            e['name'] as String,
            e['type'] as String,
            e['auto'] as int,
          ),
      ];
      expect(expected, hasLength(3));
      expect(batch.catalog, expected);
      // Los mensajes de antes no traen catálogo: es lo mismo que «sin dato».
      expect((await fromPhone(message('fromPhone'))).catalog, isNull);
      // El catálogo solo existe del celular al PC.
      await expectLater(fromPc(m), rejected);
    });

    test('rechaza un set sin firma', () async {
      await expectLater(
        fromPhone(message('rejectFromPhoneSetUnsigned')),
        rejected,
      );
    });
  });

  group('rechazos', () {
    test('otro emisor, buzón, orden, dirección o bytes', () async {
      final m = message('fromPc');
      await expectLater(fromPc(m, pub: bytes('pcKey')), rejected);
      await expectLater(fromPc(m, box: testMailbox.toLowerCase()), rejected);
      await expectLater(
        fromPc(SyncMessage(seq: m.seq + 1, nonce: m.nonce, box: m.box)),
        rejected,
      );
      await expectLater(fromPhone(m), rejected);
      await expectLater(fromPc(message('fromPhone')), rejected);
      final box = b64Decode(m.box);
      box[box.length ~/ 2] ^= 1;
      await expectLater(
        fromPc(SyncMessage(seq: m.seq, nonce: m.nonce, box: b64Encode(box))),
        rejected,
      );
      await expectLater(
        fromPhone(message('fromPhone'), spki: b64Decode(testPhSpki)),
        rejected,
      );
    });

    test('formas inválidas del mensaje', () {
      final ok = v['fromPc'] as Map<String, dynamic>;
      for (final bad in <Object?>[
        null,
        'x',
        {...ok, 'seq': 0},
        {...ok, 'seq': '2'},
        {...ok, 'nonce': ''},
        {...ok, 'box': 7},
        {...ok, 'box': 'A' * 60000},
      ]) {
        expect(() => SyncMessage.fromJson(bad), rejected);
      }
    });
  });

  group('mensajes del celular', () {
    Future<PreparedSync> prepare(
      List<SyncChange> changes, {
      int seq = 9,
      int seen = 4,
    }) => prepareSync(
      mailbox: testMailbox,
      seq: seq,
      seen: seen,
      key: bytes('phoneKey'),
      to: bytes('pcKey'),
      changes: changes,
    );

    test('el PC abre lo que arma el celular', () async {
      final own = await testKeys();
      final prepared = await prepare(const [
        SyncChange.delete('viejo'),
        SyncChange.set('npm', inputTypeSecret, 'clave ñ <&>\u2028"'),
      ]);
      await expectLater(prepared.seal(own), rejected);
      final m = await prepared.seal(
        own,
        signature: await signWithVectorPhoneKey(prepared.signingMessage),
      );
      final batch = await openSyncFromPhone(
        keys: own,
        phoneSpki: b64Decode(testPhSpki),
        mailbox: testMailbox,
        message: SyncMessage.fromJson(jsonDecode(jsonEncode(m.toJson()))),
      );
      expect(batch.signed, isTrue);
      expect(batch.seen, 4);
      expect(batch.ops.first.op, syncDelete);
      expect(await batch.openValues(bytes('pcKeyPriv')), {
        'npm': 'clave ñ <&>\u2028"',
      });
    });

    test('solo los borrados pueden ir sin firma', () async {
      final own = await testKeys();
      final m = await (await prepare(const [SyncChange.delete('viejo')]))
          .seal(own);
      final batch = await openSyncFromPhone(
        keys: own,
        phoneSpki: b64Decode(testPhSpki),
        mailbox: testMailbox,
        message: m,
      );
      expect(batch.signed, isFalse);
    });

    test('rechaza nombres repetidos o inválidos, y valores vacíos', () async {
      for (final changes in const [
        [SyncChange.delete('a'), SyncChange.delete('a')],
        [SyncChange.delete('Con Mayúscula')],
        [SyncChange.set('a', 'otro', 'x')],
        [SyncChange.set('a', inputTypeSecret, '')],
      ]) {
        await expectLater(prepare(changes), rejected);
      }
      await expectLater(
        prepare([for (var i = 0; i < 33; i++) SyncChange.delete('n$i')]),
        rejected,
      );
      await expectLater(prepare(const [], seq: 0), rejected);
    });

    test('parte los grupos grandes y todos caben', () async {
      final big = 'x' * 9000;
      final batches = splitSyncChanges([
        SyncChange.set('a', inputTypeSecret, big),
        SyncChange.set('b', inputTypeSecret, big),
        for (var i = 0; i < 40; i++) SyncChange.delete('n$i'),
      ]);
      expect(batches.map((b) => b.length), [1, 32, 9]);
      for (final batch in batches) {
        await prepare(batch);
      }
      expect(canSyncValue('x' * (maxValuesBytes - 4)), isTrue);
      expect(canSyncValue('x' * (maxValuesBytes - 3)), isFalse);
      expect(canSyncValue(''), isFalse);
      await prepare([
        SyncChange.set('a', inputTypeSecret, 'x' * (maxValuesBytes - 4)),
      ]);
    });
  });

  group('catálogo', () {
    Future<PreparedSync> withCatalog(List<CatalogEntry> catalog) => prepareSync(
      mailbox: testMailbox,
      seq: 9,
      seen: 4,
      key: bytes('phoneKey'),
      to: bytes('pcKey'),
      changes: const [],
      catalog: catalog,
    );

    test('lo que arma el celular lo abre el PC, sin valores', () async {
      final own = await testKeys();
      const catalog = [
        CatalogEntry('a', inputTypeSecret, catalogAutoNone),
        CatalogEntry('b', inputTypeText, catalogAutoForever),
        CatalogEntry('c', inputTypeSecret, 1798466400000),
      ];
      final m = await (await withCatalog(catalog)).seal(own);
      final batch = await openSyncFromPhone(
        keys: own,
        phoneSpki: b64Decode(testPhSpki),
        mailbox: testMailbox,
        message: SyncMessage.fromJson(jsonDecode(jsonEncode(m.toJson()))),
      );
      expect(batch.catalog, catalog);
      expect(batch.ops, isEmpty);
      expect(batch.signed, isFalse);
      // Un catálogo vacío es un dato distinto de no mandarlo.
      final empty = await (await withCatalog(const [])).seal(own);
      final emptyBatch = await openSyncFromPhone(
        keys: own,
        phoneSpki: b64Decode(testPhSpki),
        mailbox: testMailbox,
        message: empty,
      );
      expect(emptyBatch.catalog, isEmpty);
    });

    test('no arma lo que el PC rechazaría', () async {
      for (final bad in <List<CatalogEntry>>[
        const [
          CatalogEntry('b', inputTypeSecret, 0),
          CatalogEntry('a', inputTypeSecret, 0),
        ],
        const [
          CatalogEntry('a', inputTypeSecret, 0),
          CatalogEntry('a', inputTypeText, 0),
        ],
        const [CatalogEntry('Con Mayúscula', inputTypeSecret, 0)],
        const [CatalogEntry('a', 'otro', 0)],
        const [CatalogEntry('a', inputTypeSecret, -2)],
        const [CatalogEntry('a', inputTypeSecret, 9007199254740993)],
        [
          for (var i = 0; i <= maxCatalog; i++)
            CatalogEntry(
              'n${i.toString().padLeft(4, '0')}',
              inputTypeSecret,
              0,
            ),
        ],
      ]) {
        await expectLater(withCatalog(bad), rejected);
      }
      // El PC nunca manda catálogo.
      await expectLater(
        prepareSync(
          mailbox: testMailbox,
          seq: 9,
          seen: 4,
          key: bytes('pcKey'),
          to: bytes('phoneKey'),
          changes: const [],
          direction: syncFromPc,
          catalog: const [],
        ),
        rejected,
      );
    });

    test('el peor caso cabe en lo que acepta el Worker', () async {
      final own = await testKeys();
      final catalog = [
        for (var i = 0; i < maxCatalog; i++)
          CatalogEntry(
            'n${i.toString().padLeft(3, '0')}${'x' * 59}',
            inputTypeSecret,
            9007199254740991,
          ),
      ];
      final m = await (await withCatalog(catalog)).seal(own);
      expect(b64Decode(m.box).length, lessThanOrEqualTo(36 * 1024));
    });

    test('la huella cambia con el contenido', () async {
      const a = [CatalogEntry('a', inputTypeSecret, 0)];
      const b = [CatalogEntry('a', inputTypeSecret, -1)];
      expect(await catalogDigest(a), await catalogDigest(a));
      expect(await catalogDigest(a), isNot(await catalogDigest(b)));
    });
  });
}
