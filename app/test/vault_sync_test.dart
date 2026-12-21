import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:countersign/protocol/protocol.dart';
import 'package:countersign/services/push_service.dart';
import 'package:countersign/services/security_service.dart';
import 'package:countersign/services/worker_client.dart';
import 'package:countersign/state/app_controller.dart';
import 'package:countersign/state/stored_state.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_pc.dart';
import 'support/fakes.dart';

void main() {
  late FakePcVault pc;
  late FakeSecurityService security;
  late FakeWorkerClient worker;
  late FakePushService push;
  late FakeClock clock;

  setUp(() async {
    pc = await FakePcVault.create();
    security = signingSecurity();
    worker = FakeWorkerClient();
    push = FakePushService();
    clock = FakeClock(DateTime.fromMillisecondsSinceEpoch(1800000000000));
  });

  Future<AppController> start(
    StoredPairing pairing, {
    List<StoredPairing> others = const <StoredPairing>[],
    bool syncVaults = true,
  }) async {
    security.storage['csign_state_v1'] = encodeStoredState(
      StoredState(pairings: [pairing, ...others], answered: AnsweredIds()),
    );
    final controller = AppController(
      security: security,
      worker: worker,
      push: push,
      clock: clock.call,
      fcmConfigured: false,
      syncVaults: syncVaults,
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    await pumpEventQueue();
    return controller;
  }

  void fromPc(SyncMessage message) =>
      worker.vaultChanges.putIfAbsent(testMailbox, () => []).add(message);

  Future<void> refresh(AppController controller) async {
    await controller.refresh();
    await pumpEventQueue();
  }

  StoredPairing pairingOf(AppController controller) =>
      controller.pairingForMailbox(testMailbox)!;
  List<String> names(AppController controller) =>
      controller.credentialsFor(testMailbox).map((item) => item.name).toList();
  List<String> sealedNames(AppController controller) =>
      pairingOf(controller).credentials
          .where((item) => item.isSealed)
          .map((item) => item.name)
          .toList();
  String valueOf(AppController controller, String name) {
    final item = pairingOf(controller).credentialByName(name)!;
    return utf8.decode(
      fakeDecode(item.cipher, credentialAad(testMailbox, name)),
    );
  }

  Matcher fails(String code) => throwsA(
    isA<CredentialException>().having((error) => error.code, 'code', code),
  );

  /// Lo que quedaría al reiniciar la app.
  StoredPairing stored() => StoredState.decode(
    security.storage['csign_state_v1']!,
    nowSeconds: 1800000000,
  ).pairings.first;

  /// Recibir del PC no usa nada de la huella ni de las llaves del celular.
  void expectNoBiometrics() {
    expect(security.confirmCalls, 0);
    expect(security.authorizeCalls, 0);
    expect(security.completeCalls, 0);
    expect(security.encryptCalls, 0);
    expect(security.decryptCalls, 0);
    expect(security.reencryptCalls, 0);
  }

  group('activación', () {
    test('el saludo solo ofrece; la huella fija la clave y responde', () async {
      fromPc(await pc.greeting());
      final controller = await start(testStoredPairing());
      expect(controller.vaultNews.single.offer, isTrue);
      expect(controller.vaultNews.single.changedVault, isFalse);
      expect(pairingOf(controller).sync.active, isFalse);
      expect(security.authorizeCalls, 0);

      await controller.activateVaultSync(testMailbox);
      await pumpEventQueue();
      expect(controller.vaultNews, isEmpty);
      final batch = await pc.open(worker.syncSent.single);
      expect(batch.signed, isTrue);
      expect(batch.to, pc.key.publicKey);
      expect(b64Encode(batch.key), pairingOf(controller).sync.phoneKey);
      expect(stored().sync.pcKey, b64Encode(pc.key.publicKey));
      expect(stored().sync.outbox, isEmpty);
      // La clave privada queda bajo la llave de huella, nunca en claro.
      final own = fakeDecode(
        stored().sync.phoneKeyCipher,
        syncKeyAad(testMailbox),
      );
      expect(
        security.storage['csign_state_v1'],
        isNot(contains(b64Encode(own))),
      );
    });

    test('cancelar la huella no fija nada', () async {
      fromPc(await pc.greeting());
      final controller = await start(testStoredPairing());
      security.onAuthorize = (_) async =>
          const AuthOutcome.failure('cancelled');
      await expectLater(
        controller.activateVaultSync(testMailbox),
        fails('cancelled'),
      );
      expect(pairingOf(controller).sync.active, isFalse);
      expect(worker.syncSent, isEmpty);
    });

    test('si no se puede firmar o guardar, tampoco', () async {
      fromPc(await pc.greeting());
      final controller = await start(testStoredPairing());
      security.failWrite = true;
      await expectLater(
        controller.activateVaultSync(testMailbox),
        fails('secureStore'),
      );
      security.failWrite = false;
      security.onComplete = (_) async => const SignOutcome.failure('locked');
      await expectLater(
        controller.activateVaultSync(testMailbox),
        fails('locked'),
      );
      await pumpEventQueue();
      expect(pairingOf(controller).sync.active, isFalse);
      expect(worker.syncSent, isEmpty);
    });

    test('«Ahora no» deja de avisar y se puede activar después', () async {
      fromPc(await pc.greeting());
      final controller = await start(testStoredPairing());
      await controller.dismissVaultOffer(testMailbox);
      expect(controller.vaultNews, isEmpty);
      await controller.activateVaultSync(testMailbox);
      expect(pairingOf(controller).sync.active, isTrue);
    });

    test(
      'otra bóveda avisa, no recibe nada y no hereda lo compartido',
      () async {
        final pairing = await pc.activePairing(
          credentials: [testCredential('npm', share: CredentialShare.shared)],
        );
        final controller = await start(pairing);
        final other = await FakePcVault.create();
        other.phoneKey = pc.phoneKey;
        fromPc(await other.send(const [SyncChange.delete('npm')]));
        await refresh(controller);
        expect(controller.vaultNews.single.changedVault, isTrue);
        expect(names(controller), ['npm']);

        await controller.activateVaultSync(testMailbox);
        await pumpEventQueue();
        expect((await other.open(worker.syncSent.single)).ops, isEmpty);
        expect(pairingOf(controller).credentials.single.isShared, isFalse);
      },
    );
  });

  group('del PC al celular', () {
    test('llega sellado, compartido y sin tocar la huella', () async {
      final controller = await start(
        await pc.activePairing(credentials: [testCredential('mia')]),
      );
      final message = await pc.send(const [
        SyncChange.set('npm', inputTypeSecret, 'uno'),
        SyncChange.set('usuario', inputTypeText, 'ñandú'),
      ]);
      fromPc(message);
      await refresh(controller);
      expect(names(controller), ['mia', 'npm', 'usuario']);
      expect(sealedNames(controller), ['npm', 'usuario']);
      expectNoBiometrics();
      // Nada en claro: ni el valor ni lo que tenga que ver con él.
      expect(security.storage['csign_state_v1'], isNot(contains('ñandú')));
      expect(security.storage['csign_state_v1'], isNot(contains('uno')));
      for (final item in [
        pairingOf(controller).credentialByName('npm')!,
        stored().credentialByName('usuario')!,
      ]) {
        expect(item.sealedSeq, message.seq);
        expect(item.cipher, isEmpty);
        expect(item.share, CredentialShare.shared);
      }
      expect(stored().sync.sealed.single.seq, message.seq);
      expect(stored().sync.ack, message.seq);
      expect(pairingOf(controller).credentialByName('mia')!.isSealed, isFalse);
    });

    test('lo que no se puede verificar no guarda nada', () async {
      final controller = await start(await pc.activePairing());
      final good = await pc.set('npm', 'uno');
      final forged = b64Encode(Uint8List.fromList(List.filled(32, 7)));
      final bad = <String, SyncMessage>{
        'caja alterada': SyncMessage(
          seq: good.seq + 1,
          nonce: good.nonce,
          box: (good.box.startsWith('A') ? 'B' : 'A') + good.box.substring(1),
        ),
        'otro seq': SyncMessage(
          seq: good.seq + 50,
          nonce: good.nonce,
          box: good.box,
        ),
        'firma de otro': await pc.send(const [
          SyncChange.set('aws', inputTypeSecret, 'x'),
        ], pcSeed: forged),
      };
      for (final entry in bad.entries) {
        push.syncController.add(
          SyncPush(mailbox: testMailbox, message: entry.value),
        );
        await pumpEventQueue();
        fromPc(entry.value);
        await refresh(controller);
        expect(names(controller), isEmpty, reason: entry.key);
        expect(stored().sync.sealed, isEmpty, reason: entry.key);
        expect(stored().sync.ack, 0, reason: entry.key);
        expect(pairingOf(controller).deleted, isEmpty, reason: entry.key);
      }
      // Auténtico pero cifrado a otra clave del celular: no se guarda nada.
      final elsewhere = await pc.send(const [
        SyncChange.set('aws', inputTypeSecret, 'x'),
      ], to: (await newSyncKeyPair()).publicKey);
      fromPc(elsewhere);
      await refresh(controller);
      expect(names(controller), isEmpty);
      expect(stored().sync.sealed, isEmpty);
      expectNoBiometrics();
      // Lo rechazado no mueve el orden: el siguiente bueno entra.
      final next = await pc.set('npm', 'uno');
      fromPc(next);
      await refresh(controller);
      expect(sealedNames(controller), ['npm']);
      // Y repetirlo no duplica nada.
      push.syncController.add(SyncPush(mailbox: testMailbox, message: next));
      await pumpEventQueue();
      expect(stored().sync.sealed, hasLength(1));
      expect(names(controller), ['npm']);
    });

    test('de una bóveda que nadie aceptó no se guarda: se ofrece', () async {
      final controller = await start(await pc.activePairing());
      final other = await FakePcVault.create();
      other.phoneKey = pc.phoneKey;
      fromPc(
        await other.send(const [SyncChange.set('npm', inputTypeSecret, 'x')]),
      );
      await refresh(controller);
      expect(controller.vaultNews.single.changedVault, isTrue);
      expect(names(controller), isEmpty);
      expect(stored().sync.sealed, isEmpty);
      expectNoBiometrics();
    });

    test('el valor más nuevo gana y un borrado se va a la papelera', () async {
      final controller = await start(await pc.activePairing());
      fromPc(
        await pc.send(const [
          SyncChange.set('npm', inputTypeSecret, 'viejo'),
          SyncChange.set('aws', inputTypeSecret, 'clave'),
        ]),
      );
      final newest = await pc.set('npm', 'nuevo');
      fromPc(newest);
      fromPc(await pc.send(const [SyncChange.delete('aws')]));
      await refresh(controller);
      expect(sealedNames(controller), ['npm']);
      expect(
        pairingOf(controller).credentialByName('npm')!.sealedSeq,
        newest.seq,
      );
      // 'aws' se borró, pero su valor sigue en el mensaje que lo trajo.
      final trash = pairingOf(controller).deleted.single;
      expect(trash.name, 'aws');
      expect(trash.isSealed, isTrue);
      expect(stored().sync.sealed.map((m) => m.seq), contains(trash.sealedSeq));

      await controller.purgeDeleted(mailbox: testMailbox, name: 'aws');
      // Sin credencial que lo cite, el mensaje sellado se descarta.
      expect(stored().sync.sealed.map((m) => m.seq), [newest.seq]);
    });

    test('un borrado solo alcanza a las compartidas y se recupera', () async {
      final controller = await start(
        await pc.activePairing(
          credentials: [
            testCredential('mia'),
            testCredential('npm', share: CredentialShare.shared),
          ],
        ),
      );
      fromPc(
        await pc.send(const [
          SyncChange.delete('mia'),
          SyncChange.delete('npm'),
        ]),
      );
      await refresh(controller);
      expect(names(controller), ['mia']);
      expect(controller.vaultNews.single.deleted.single.name, 'npm');

      await controller.markDeletedSeen(testMailbox);
      expect(controller.vaultNews, isEmpty);
      await controller.restoreDeleted(mailbox: testMailbox, name: 'npm');
      expect(valueOf(controller, 'npm'), 'valor');
      expect(pairingOf(controller).credentialByName('npm')!.isShared, isFalse);
      expect(pairingOf(controller).deleted, isEmpty);
    });

    test('la papelera se vacía a los 30 días', () async {
      final controller = await start(
        await pc.activePairing(
          deleted: [
            DeletedCredential(
              name: 'npm',
              cipher: 'x',
              type: inputTypeSecret,
              deletedAt: 1800000000,
            ),
          ],
        ),
      );
      clock.advance(const Duration(days: 29));
      await refresh(controller);
      expect(pairingOf(controller).deleted, hasLength(1));
      clock.advance(const Duration(days: 1));
      await refresh(controller);
      expect(pairingOf(controller).deleted, isEmpty);
    });
  });

  group('abrir lo que llegó sellado', () {
    Future<AppController> withSealed({
      String name = 'npm',
      Map<String, String> more = const {'usuario': 'ñandú'},
    }) async {
      final controller = await start(await pc.activePairing());
      fromPc(
        await pc.send([
          SyncChange.set(name, inputTypeSecret, 'uno'),
          for (final entry in more.entries)
            SyncChange.set(entry.key, inputTypeText, entry.value),
        ]),
      );
      await refresh(controller);
      expect(sealedNames(controller), isNotEmpty);
      expectNoBiometrics();
      return controller;
    }

    test(
      'con la huella de la regla automática: una vez, y abre todas',
      () async {
        final controller = await withSealed();
        await controller.enableAutoRule(mailbox: testMailbox, name: 'npm');
        expect(security.confirmCalls, 1);
        expect(security.authorizeCalls, 0);
        expect(security.encryptCreateFlags, everyElement(isFalse));
        expect(sealedNames(controller), isEmpty);
        expect(valueOf(controller, 'npm'), 'uno');
        expect(valueOf(controller, 'usuario'), 'ñandú');
        expect(stored().sync.sealed, isEmpty);
        expect(stored().credentialByName('npm')!.isSealed, isFalse);
        expect(controller.autoRuleFor(testMailbox, 'npm'), isNotNull);
      },
    );

    test('al responder con la credencial, una sola huella', () async {
      worker.fallbackEnvelopes.add(await testEnvelope());
      final controller = await withSealed(name: 'npm-publicar');
      final result = await controller.approve(
        request: controller.pending.single,
        choices: const [ApprovalInputChoice.saved('npm-publicar')],
      );
      expect(result.outcome, SubmitOutcome.sent);
      expect(security.authorizeCalls, 1);
      expect(security.confirmCalls, 0);
      expect(sealedNames(controller), isEmpty);
      expect(valueOf(controller, 'npm-publicar'), 'uno');
      expect(valueOf(controller, 'usuario'), 'ñandú');
      expect(stored().sync.sealed, isEmpty);
    });

    test('al renombrar, con la huella de la propia operación', () async {
      final controller = await withSealed();
      await controller.renameCredential(
        mailbox: testMailbox,
        oldName: 'usuario',
        newName: 'usuario-2',
      );
      await pumpEventQueue();
      expect(security.authorizeCalls, 1);
      expect(sealedNames(controller), isEmpty);
      expect(valueOf(controller, 'usuario-2'), 'ñandú');
      expect(valueOf(controller, 'npm'), 'uno');
      // Y el PC recibe el nombre nuevo con el valor que él mismo mandó.
      expect(await pc.values(worker.syncSent.single), {'usuario-2': 'ñandú'});
    });

    test('sin huella no se abre nada y sigue sellado', () async {
      final controller = await withSealed();
      security.onConfirmBiometric = (_) async =>
          const AuthOutcome.failure('cancelled');
      await expectLater(
        controller.enableAutoRule(mailbox: testMailbox, name: 'npm'),
        fails('cancelled'),
      );
      expect(security.decryptCalls, 0);
      expect(security.encryptCalls, 0);
      expect(sealedNames(controller), ['npm', 'usuario']);
      expect(stored().sync.sealed, hasLength(1));
    });

    test(
      'si no se puede guardar lo abierto, sigue sellado e intacto',
      () async {
        final controller = await withSealed();
        security.failWrite = true;
        await expectLater(
          controller.enableAutoRule(mailbox: testMailbox, name: 'npm'),
          throwsA(anything),
        );
        security.failWrite = false;
        expect(sealedNames(controller), ['npm', 'usuario']);
        expect(stored().sync.sealed, hasLength(1));
      },
    );

    test('lo que cambia con la huella abierta no se pierde', () async {
      final controller = await withSealed();
      final newer = await pc.set('npm', 'nuevo');
      var injected = false;
      security.onDecryptCredential = (cipher, aad, prompt) async {
        if (!injected) {
          // El PC manda otro valor justo mientras se abre el anterior.
          injected = true;
          push.syncController.add(
            SyncPush(mailbox: testMailbox, message: newer),
          );
          await pumpEventQueue();
        }
        return fakeDecode(cipher, aad);
      };
      await controller.enableAutoRule(mailbox: testMailbox, name: 'usuario');
      await pumpEventQueue();
      // El valor nuevo sigue sellado: el viejo no lo pisó al abrirse.
      expect(
        pairingOf(controller).credentialByName('npm')!.sealedSeq,
        newer.seq,
      );
      expect(sealedNames(controller), ['npm']);
      expect(valueOf(controller, 'usuario'), 'ñandú');
    });
  });

  group('conflictos: gana el PC', () {
    test('un valor distinto del celular va a la papelera', () async {
      final controller = await start(
        await pc.activePairing(credentials: [testCredential('npm')]),
      );
      fromPc(await pc.set('npm', 'del pc'));
      await refresh(controller);
      expect(sealedNames(controller), ['npm']);
      final old = pairingOf(controller).deleted.single;
      expect(old.name, 'npm');
      expect(old.isSealed, isFalse);
      expect(old.deletedAt, 1800000000);
      expect(old.seen, isFalse);
      expect(
        utf8.decode(fakeDecode(old.cipher, credentialAad(testMailbox, 'npm'))),
        'valor',
      );
      expect(controller.vaultNews.single.deleted.single.name, 'npm');
      expectNoBiometrics();
    });

    test('también la que quedó desactualizada', () async {
      final controller = await start(
        await pc.activePairing(
          credentials: [testCredential('npm', share: CredentialShare.outdated)],
        ),
      );
      fromPc(await pc.set('npm', 'del pc'));
      await refresh(controller);
      expect(pairingOf(controller).deleted.single.name, 'npm');
      expect(sealedNames(controller), ['npm']);
    });

    test('lo que ya era del PC se reemplaza sin papelera', () async {
      final controller = await start(
        await pc.activePairing(
          credentials: [testCredential('npm', share: CredentialShare.shared)],
        ),
      );
      fromPc(await pc.set('npm', 'uno'));
      await refresh(controller);
      fromPc(await pc.set('npm', 'dos'));
      await refresh(controller);
      expect(sealedNames(controller), ['npm']);
      expect(pairingOf(controller).deleted, isEmpty);
      expect(stored().sync.sealed, hasLength(1));
    });

    Future<AppController> changedHere() async {
      final controller = await start(
        await pc.activePairing(
          credentials: [testCredential('npm', share: CredentialShare.shared)],
        ),
      );
      await controller.replaceCredential(
        mailbox: testMailbox,
        name: 'npm',
        value: 'nuevo',
      );
      await pumpEventQueue();
      expect(worker.syncSent, hasLength(1));
      expect(
        pairingOf(controller).credentialByName('npm')!.localSeq,
        worker.syncSent.single.seq,
      );
      return controller;
    }

    test('lo que cambié aquí y el PC no había visto no se pierde', () async {
      final controller = await changedHere();
      // El PC contesta sin haber visto mi mensaje (seen = 0).
      fromPc(await pc.set('npm', 'del pc'));
      await refresh(controller);
      expect(sealedNames(controller), ['npm']);
      final old = pairingOf(controller).deleted.single;
      expect(old.name, 'npm');
      expect(
        utf8.decode(fakeDecode(old.cipher, credentialAad(testMailbox, 'npm'))),
        'nuevo',
      );
      // El valor del PC no hereda la marca; sobrevive a reiniciar.
      expect(pairingOf(controller).credentialByName('npm')!.localSeq, isNull);
      expect(stored().credentialByName('npm')!.localSeq, isNull);
    });

    test('lo que el PC ya había visto se reemplaza sin copia', () async {
      final controller = await changedHere();
      pc.seen = worker.syncSent.single.seq;
      fromPc(await pc.set('npm', 'del pc'));
      await refresh(controller);
      expect(sealedNames(controller), ['npm']);
      expect(pairingOf(controller).deleted, isEmpty);
    });

    test('reemplazar quita la regla automática y su clave', () async {
      final rule = AutoRule(
        expiresAt: null,
        cipher: fakeEncode(utf8Bytes('x'), autoRuleAad(testMailbox, 'npm')),
      );
      final controller = await start(
        await pc.activePairing(
          credentials: [testCredential('npm', autoRule: rule)],
        ),
      );
      fromPc(await pc.set('npm', 'otro'));
      await refresh(controller);
      expect(controller.autoRuleFor(testMailbox, 'npm'), isNull);
      expect(security.deletedAutoKeyMailboxes, [testMailbox]);
    });

    test('un valor que el PC mandó durante la firma no se pisa', () async {
      final controller = await start(
        await pc.activePairing(credentials: [testCredential('npm')]),
      );
      fromPc(await pc.set('npm', 'del pc'));
      final sign = security.onComplete!;
      security.onComplete = (data) async {
        await controller.refresh();
        return sign(data);
      };
      await expectLater(
        controller.shareCredentials(mailbox: testMailbox, names: {'npm'}),
        fails('incomingConflict'),
      );
      await pumpEventQueue();
      expect(worker.syncSent, isEmpty);
      expect(sealedNames(controller), ['npm']);
      expect(pairingOf(controller).deleted.single.name, 'npm');
    });
  });

  group('llamadas al Worker', () {
    test('recibir no agrega ninguna: viene con las solicitudes', () async {
      final controller = await start(await pc.activePairing());
      final message = await pc.set('npm', 'uno');
      fromPc(message);
      await refresh(controller);
      await refresh(controller);
      expect(worker.syncCalls, 0);
      expect(worker.syncAcks, [0, 0, message.seq]);
    });

    test('un aviso con el cambio adentro tampoco', () async {
      final controller = await start(await pc.activePairing());
      final calls = worker.getRequestsCalls;
      push.syncController.add(
        SyncPush(mailbox: testMailbox, message: await pc.set('npm', 'uno')),
      );
      await pumpEventQueue();
      expect(sealedNames(controller), ['npm']);
      expect(worker.syncCalls, 0);
      expect(worker.getRequestsCalls, calls);
    });

    test('un aviso vacío los pide', () async {
      final controller = await start(await pc.activePairing());
      fromPc(await pc.set('npm', 'uno'));
      push.syncController.add(const SyncPush(mailbox: testMailbox));
      await pumpEventQueue();
      expect(sealedNames(controller), ['npm']);
      expect(worker.syncCalls, 1);
    });

    test('no confirma lo que no pudo guardar', () async {
      final controller = await start(await pc.activePairing());
      fromPc(await pc.set('npm', 'uno'));
      security.failWrite = true;
      await refresh(controller);
      expect(sealedNames(controller), isEmpty);
      security.failWrite = false;
      await refresh(controller);
      expect(worker.syncAcks, [0, 0, 0]);
      expect(sealedNames(controller), ['npm']);
    });

    test('no confirma mientras no termine de guardar', () async {
      final controller = await start(await pc.activePairing());
      final message = await pc.set('npm', 'uno');
      final gate = Completer<void>();
      var writes = 0;
      security.onWrite = () async {
        if (writes++ == 0) {
          await gate.future;
          throw const SecurityException('secureStore');
        }
      };
      push.syncController.add(SyncPush(mailbox: testMailbox, message: message));
      await pumpEventQueue();
      expect(writes, 1);
      fromPc(message);
      final refreshing = controller.refresh();
      await pumpEventQueue();
      expect(worker.syncAcks, [0]); // solo la consulta del arranque
      gate.complete();
      await refreshing;
      await pumpEventQueue();
      expect(worker.syncAcks, [0, 0]);
      expect(sealedNames(controller), ['npm']);
      expect(stored().sync.ack, message.seq);
    });

    test('un guardado que falla no deshace otro que sí se guardó', () async {
      final controller = await start(
        await pc.activePairing(credentials: [testCredential('a')]),
      );
      final message = await pc.set('npm', 'uno');
      final gate = Completer<void>();
      var writes = 0;
      security.onWrite = () async {
        if (writes++ == 0) {
          await gate.future;
          throw const SecurityException('secureStore');
        }
      };
      final deleting = expectLater(
        controller.deleteCredential(mailbox: testMailbox, name: 'a'),
        fails('secureStore'),
      );
      await pumpEventQueue();
      push.syncController.add(SyncPush(mailbox: testMailbox, message: message));
      await pumpEventQueue();
      gate.complete();
      await deleting;
      await pumpEventQueue();
      expect(names(controller), ['a', 'npm']);
      expect(sealedNames(controller), ['npm']);
      expect(stored().sync.ack, message.seq);
    });

    test('el proceso de fondo no pisa lo que guardó la app', () async {
      final pairing = await pc.activePairing(
        credentials: [testCredential('npm')],
      );
      worker.fallbackEnvelopes.add(await testEnvelope());
      final background = await start(pairing, syncVaults: false);
      final saved = pairing.copyWith(
        credentials: [testCredential('npm', value: 'nuevo')],
        sync: pairing.sync.copyWith(ack: 77, seq: 88),
      );
      security.storage['csign_state_v1'] = encodeStoredState(
        StoredState(pairings: [saved], answered: AnsweredIds()),
      );
      await background.deny(request: background.pending.single);
      await pumpEventQueue();
      expect(stored().sync.ack, 77);
      expect(stored().sync.seq, 88);
      expect(
        stored().credentials.single.cipher,
        saved.credentials.single.cipher,
      );
    });

    test('un envío rechazado se reintenta cada vez más espaciado', () async {
      final controller = await start(
        await pc.activePairing(
          credentials: [testCredential('a', share: CredentialShare.shared)],
        ),
      );
      worker.syncError = const WorkerException(
        WorkerErrorKind.server,
        statusCode: 429,
      );
      await controller.deleteCredential(mailbox: testMailbox, name: 'a');
      await pumpEventQueue();
      expect(worker.syncCalls, 1);
      Future<void> after(int seconds) async {
        clock.advance(Duration(seconds: seconds));
        await refresh(controller);
      }

      await after(4);
      expect(worker.syncCalls, 1);
      await after(27);
      expect(worker.syncCalls, 2);
      await after(31);
      expect(worker.syncCalls, 2);
      worker.syncError = null;
      await after(31);
      expect(worker.syncCalls, 3);
      expect(pairingOf(controller).sync.outbox, isEmpty);
    });

    test('el proceso de fondo no recoge ni confirma', () async {
      final pairing = await pc.activePairing();
      fromPc(await pc.set('npm', 'uno'));
      final controller = await start(pairing, syncVaults: false);
      expect(worker.syncAcks, [null]);
      expect(sealedNames(controller), isEmpty);
    });

    test(
      'una página grande pide la siguiente, sin quedarse en bucle',
      () async {
        final controller = await start(await pc.activePairing());
        fromPc(await pc.set('npm', 'x' * 12000));
        await refresh(controller);
        expect(sealedNames(controller), ['npm']);
        expect(worker.syncCalls, 1);
      },
    );
  });

  group('del celular al PC', () {
    test('marcar una la manda con huella', () async {
      final controller = await start(
        await pc.activePairing(credentials: [testCredential('npm')]),
      );
      await controller.shareCredentials(mailbox: testMailbox, names: {'npm'});
      await pumpEventQueue();
      expect(security.authorizeCalls, 1);
      expect(await pc.values(worker.syncSent.single), {'npm': 'valor'});
      expect(
        pairingOf(controller).credentials.single.share,
        CredentialShare.shared,
      );
      expect(pairingOf(controller).sync.outbox, isEmpty);
    });

    test('sin sincronización activa no se manda nada', () async {
      final controller = await start(
        testStoredPairing(credentials: [testCredential('npm')]),
      );
      await expectLater(
        controller.shareCredentials(mailbox: testMailbox, names: {'npm'}),
        fails('syncInactive'),
      );
      expect(security.cancelCalls, 1);
      expect(worker.syncSent, isEmpty);
    });
    test('dice hasta dónde había visto los cambios del PC', () async {
      final controller = await start(
        await pc.activePairing(
          credentials: [
            testCredential('npm'),
            testCredential('vieja', share: CredentialShare.shared),
          ],
        ),
      );
      final last = await pc.set('otra', 'del pc');
      fromPc(last);
      await refresh(controller);
      await controller.shareCredentials(mailbox: testMailbox, names: {'npm'});
      await pumpEventQueue();
      await controller.deleteCredential(mailbox: testMailbox, name: 'vieja');
      await pumpEventQueue();
      expect(worker.syncSent, hasLength(2));
      for (final message in worker.syncSent) {
        expect((await pc.open(message)).seen, last.seq);
      }
    });

    test(
      'cambiar una sellada la abre con la misma huella y llega al PC',
      () async {
        final controller = await start(await pc.activePairing());
        fromPc(
          await pc.send(const [
            SyncChange.set('npm', inputTypeSecret, 'uno'),
            SyncChange.set('otra', inputTypeText, 'ñandú'),
          ]),
        );
        await refresh(controller);
        await controller.replaceCredential(
          mailbox: testMailbox,
          name: 'npm',
          value: 'nuevo',
        );
        await pumpEventQueue();
        expect(security.authorizeCalls, 1);
        expect(await pc.values(worker.syncSent.single), {'npm': 'nuevo'});
        expect(sealedNames(controller), isEmpty);
        expect(valueOf(controller, 'npm'), 'nuevo');
        expect(valueOf(controller, 'otra'), 'ñandú');
      },
    );

    test(
      'cambiar el tipo de una sellada manda el valor que el PC mandó',
      () async {
        final controller = await start(await pc.activePairing());
        fromPc(
          await pc.send(const [SyncChange.set('npm', inputTypeText, 'uno')]),
        );
        await refresh(controller);
        await controller.setCredentialType(
          mailbox: testMailbox,
          name: 'npm',
          type: inputTypeSecret,
        );
        await pumpEventQueue();
        expect(security.authorizeCalls, 1);
        expect(await pc.values(worker.syncSent.single), {'npm': 'uno'});
        expect(
          pairingOf(controller).credentialByName('npm')!.type,
          inputTypeSecret,
        );
        expect(sealedNames(controller), isEmpty);
      },
    );

    test('no abre dos huellas a la vez', () async {
      final controller = await start(
        await pc.activePairing(
          credentials: [testCredential('npm'), testCredential('otra')],
        ),
      );
      fromPc(await pc.set('nueva', 'del pc'));
      await refresh(controller);
      final sign = security.onComplete!;
      security.onComplete = (data) async {
        await expectLater(
          controller.shareCredentials(mailbox: testMailbox, names: {'otra'}),
          fails('error'),
        );
        return sign(data);
      };
      await controller.shareCredentials(mailbox: testMailbox, names: {'npm'});
      expect(security.authorizeCalls, 1);
    });

    test('reemplazar, renombrar y cambiar el tipo llegan al PC', () async {
      final controller = await start(
        await pc.activePairing(
          credentials: [testCredential('npm', share: CredentialShare.shared)],
        ),
      );
      await controller.replaceCredential(
        mailbox: testMailbox,
        name: 'npm',
        value: 'nuevo',
        type: inputTypeText,
      );
      await controller.setCredentialType(
        mailbox: testMailbox,
        name: 'npm',
        type: inputTypeSecret,
      );
      await controller.renameCredential(
        mailbox: testMailbox,
        oldName: 'npm',
        newName: 'npm-2',
      );
      await pumpEventQueue();
      expect(security.authorizeCalls, 3);
      final batches = [for (final m in worker.syncSent) await pc.open(m)];
      expect(
        [
          for (final b in batches)
            b.ops.map((op) => '${op.op} ${op.name} ${op.type}').toList(),
        ],
        [
          ['set npm text'],
          ['set npm secret'],
          ['delete npm ', 'set npm-2 secret'],
        ],
      );
      for (final message in worker.syncSent) {
        expect((await pc.values(message)).values, ['nuevo']);
      }
      expect(valueOf(controller, 'npm-2'), 'nuevo');
      expect(
        pairingOf(controller).credentials.single.share,
        CredentialShare.shared,
      );
    });

    test('las que no se comparten no salen del celular', () async {
      final controller = await start(
        await pc.activePairing(credentials: [testCredential('npm')]),
      );
      await controller.replaceCredential(
        mailbox: testMailbox,
        name: 'npm',
        value: 'nuevo',
      );
      await controller.deleteCredential(mailbox: testMailbox, name: 'npm');
      await pumpEventQueue();
      expect(worker.syncCalls, 0);
    });

    test(
      'guardar una nueva al responder la deja desactualizada en el PC',
      () async {
        worker.fallbackEnvelopes.add(await testEnvelope());
        final controller = await start(
          await pc.activePairing(
            credentials: [
              testCredential('npm-publicar', share: CredentialShare.shared),
            ],
          ),
        );
        final result = await controller.approve(
          request: controller.pending.single,
          choices: [ApprovalInputChoice.typed(utf8Bytes('rotada'), save: true)],
        );
        expect(result.outcome, SubmitOutcome.sent);
        final item = pairingOf(controller).credentials.single;
        expect(item.share, CredentialShare.outdated);
        expect(worker.syncSent, isEmpty);

        await controller.shareCredentials(
          mailbox: testMailbox,
          names: {item.name},
        );
        await pumpEventQueue();
        expect(
          (await pc.values(worker.syncSent.single))['npm-publicar'],
          'rotada',
        );
      },
    );
  });

  group('borrar', () {
    test(
      'un lote se confirma una vez y solo propaga las compartidas',
      () async {
        final controller = await start(
          await pc.activePairing(
            credentials: [
              testCredential('a', share: CredentialShare.shared),
              testCredential('b', share: CredentialShare.outdated),
              testCredential('c'),
              testCredential('d', share: CredentialShare.shared),
            ],
          ),
        );
        await controller.deleteCredentials(
          mailbox: testMailbox,
          names: {'a', 'b', 'c'},
        );
        await pumpEventQueue();
        expect(names(controller), ['d']);
        final batch = await pc.open(worker.syncSent.single);
        expect(batch.signed, isFalse);
        expect(batch.ops.map((op) => op.name), ['a', 'b']);
        expect(b64Encode(batch.key), pairingOf(controller).sync.phoneKey);
        expect(security.authorizeCalls, 0);
      },
    );

    test('en los demás PC solo si se pide', () async {
      const otherMailbox = 'AAECAwQFBgcICQoLDA0ODw';
      final other = StoredPairing(
        mailbox: otherMailbox,
        workerUrl: testWorkerUrl,
        pcName: 'otro pc',
        pcSigPub: testPcPub,
        root: testRoot,
        credentials: [testCredential('npm'), testCredential('aws')],
      );
      final controller = await start(
        await pc.activePairing(
          credentials: [testCredential('npm'), testCredential('aws')],
        ),
        others: [other],
      );
      expect(
        controller.otherPairingsWith(testMailbox, {'npm'}).single.pcName,
        'otro pc',
      );
      await controller.deleteCredentials(mailbox: testMailbox, names: {'npm'});
      expect(controller.hasCredential(otherMailbox, 'npm'), isTrue);
      await controller.deleteCredentials(
        mailbox: testMailbox,
        names: {'aws'},
        everywhere: true,
      );
      expect(controller.hasCredential(otherMailbox, 'aws'), isFalse);
      expect(names(controller), isEmpty);
    });

    test(
      'sin conexión queda en cola, sobrevive al reinicio y sale una vez',
      () async {
        final controller = await start(
          await pc.activePairing(
            credentials: [testCredential('a', share: CredentialShare.shared)],
          ),
        );
        worker.offline = true;
        await controller.deleteCredential(mailbox: testMailbox, name: 'a');
        await pumpEventQueue();
        expect(stored().sync.outbox, hasLength(1));
        worker.offline = false;
        await refresh(controller);
        expect(worker.syncSent, hasLength(1));
        expect(stored().sync.outbox, isEmpty);
        await refresh(controller);
        expect(worker.syncSent, hasLength(1));
      },
    );

    test(
      'un 409 significa que ya había llegado; otros errores se reintentan',
      () async {
        final controller = await start(
          await pc.activePairing(
            credentials: [
              testCredential('a', share: CredentialShare.shared),
              testCredential('b', share: CredentialShare.shared),
            ],
          ),
        );
        worker.syncError = const WorkerException(
          WorkerErrorKind.server,
          statusCode: 429,
        );
        await controller.deleteCredential(mailbox: testMailbox, name: 'a');
        await pumpEventQueue();
        expect(pairingOf(controller).sync.outbox, hasLength(1));
        worker.syncError = const WorkerException(
          WorkerErrorKind.conflict,
          statusCode: 409,
        );
        clock.advance(const Duration(seconds: 30));
        await refresh(controller);
        expect(pairingOf(controller).sync.outbox, isEmpty);
      },
    );

    test('quitar del PC la deja en el celular', () async {
      final controller = await start(
        await pc.activePairing(
          credentials: [testCredential('a', share: CredentialShare.shared)],
        ),
      );
      fromPc(await pc.set('a', 'del pc'));
      await refresh(controller);
      await controller.unshareCredential(mailbox: testMailbox, name: 'a');
      await pumpEventQueue();
      expect(sealedNames(controller), ['a']);
      expect(names(controller), ['a']);
      expect(pairingOf(controller).credentials.single.isShared, isFalse);
      expect((await pc.open(worker.syncSent.single)).ops.single.op, syncDelete);
    });
  });

  group('guardado', () {
    test('un estado anterior a la sincronización se lee igual', () {
      final json = testStoredPairing(
        credentials: [testCredential('npm')],
      ).toJson()..remove('sync');
      final pairing = StoredPairing.fromJson(json);
      expect(pairing.sync.active, isFalse);
      expect(pairing.deleted, isEmpty);
      expect(pairing.credentials.single.isShared, isFalse);
    });

    Future<(StoredPairing, SyncMessage)> sealedPairing() async {
      final base = await pc.activePairing(
        credentials: [
          testCredential(
            'a',
            share: CredentialShare.outdated,
          ).copyWith(localSeq: 3),
        ],
      );
      final message = await pc.set('c', 'x');
      final pairing = base.copyWith(
        deleted: [
          const DeletedCredential(
            name: 'b',
            cipher: 'x',
            type: inputTypeText,
            deletedAt: 5,
            seen: true,
          ),
          DeletedCredential(
            name: 'd',
            cipher: '',
            type: inputTypeText,
            deletedAt: 6,
            sealedSeq: message.seq,
          ),
        ],
      );
      final full = pairing.copyWith(
        credentials: [
          ...pairing.credentials,
          StoredCredential(
            name: 'c',
            cipher: '',
            savedAt: 1800000000,
            share: CredentialShare.shared,
            sealedSeq: message.seq,
          ),
        ],
        sync: pairing.sync.copyWith(
          offeredKey: pairing.sync.pcKey,
          offerDismissed: true,
          seq: 7,
          ack: 8,
          outbox: [message],
          sealed: [message],
        ),
      );
      return (full, message);
    }

    test('ida y vuelta completa, y rechazo de lo inválido', () async {
      final (full, _) = await sealedPairing();
      final json = jsonEncode(full.toJson());
      expect(
        jsonEncode(
          StoredPairing.fromJson(jsonDecode(json) as Map<String, dynamic>)
              .toJson(),
        ),
        json,
      );
      expect(full.credentials.first.localSeq, 3);
      Map<String, dynamic> fresh() => jsonDecode(json) as Map<String, dynamic>;
      Map<String, dynamic> syncOf(Map<String, dynamic> map) =>
          map['sync'] as Map<String, dynamic>;
      final mutations = <String, void Function(Map<String, dynamic>)>{
        'pcKey': (map) => syncOf(map)['pcKey'] = 'AAAA',
        'phoneKey': (map) => syncOf(map)['phoneKey'] = '',
        'seq': (map) => syncOf(map)['seq'] = -1,
        'ack': (map) => syncOf(map)['ack'] = '1',
        'outbox': (map) => syncOf(map)['outbox'] = [1],
        'sealed no es lista': (map) => syncOf(map)['sealed'] = 1,
        'sealed vacío': (map) => syncOf(map)['sealed'] = [<String, Object>{}],
        'sealed repetido': (map) {
          final list = syncOf(map)['sealed'] as List;
          syncOf(map)['sealed'] = [...list, ...list];
        },
        'credencial sin su mensaje': (map) =>
            ((map['credentials'] as List)[1] as Map)['sealed'] = 99,
        'sellada con cifrado': (map) =>
            ((map['credentials'] as List)[1] as Map)['cipher'] = 'x',
        'sellada sin número': (map) =>
            ((map['credentials'] as List)[1] as Map)['sealed'] = 'x',
        'sellada con regla automática': (map) =>
            ((map['credentials'] as List)[1] as Map)['autoRule'] = {
              'expiresAt': null,
              'cipher': 'x',
            },
        'papelera sin su mensaje': (map) =>
            ((map['deleted'] as List)[1] as Map)['sealed'] = 99,
        'papelera sellada con cifrado': (map) =>
            ((map['deleted'] as List)[1] as Map)['cipher'] = 'x',
        'localSeq cero': (map) =>
            ((map['credentials'] as List)[0] as Map)['localSeq'] = 0,
        'localSeq texto': (map) =>
            ((map['credentials'] as List)[0] as Map)['localSeq'] = 'x',
        'sellada con localSeq': (map) =>
            ((map['credentials'] as List)[1] as Map)['localSeq'] = 5,
        'sin sellar y sin cifrado': (map) =>
            ((map['credentials'] as List)[0] as Map)['cipher'] = '',
      };
      for (final entry in mutations.entries) {
        final map = fresh();
        entry.value(map);
        expect(
          () => StoredPairing.fromJson(map),
          throwsA(isA<ProtocolException>()),
          reason: entry.key,
        );
      }
    });

    test('un mensaje sellado que nadie cita se descarta al guardar', () async {
      final (full, _) = await sealedPairing();
      final bare = full.copyWith(
        credentials: [full.credentials.first],
        deleted: [full.deleted.first],
      );
      expect(bare.sync.sealed, isEmpty);
    });

    test('un estado de 1.3.0 con valores en espera pasa a sellado', () async {
      final base = await pc.activePairing(
        credentials: [
          testCredential('npm'),
          testCredential('mia'),
          testCredential('aws', share: CredentialShare.shared),
        ],
      );
      final waitingMessage = await pc.send(const [
        SyncChange.set('npm', inputTypeSecret, 'uno'),
        SyncChange.set('aws', inputTypeText, 'dos'),
      ]);
      final map = jsonDecode(
        encodeStoredState(
          StoredState(pairings: [base], answered: AnsweredIds()),
        ),
      ) as Map<String, dynamic>;
      final sync =
          ((map['pairings'] as List).single as Map<String, dynamic>)['sync']
              as Map<String, dynamic>;
      sync['incoming'] = [
        {
          'message': waitingMessage.toJson(),
          'pending': [
            {'npm': inputTypeSecret},
            {'aws': inputTypeText},
          ],
        },
      ];
      final state = StoredState.decode(jsonEncode(map), nowSeconds: 1800000000);
      final pairing = state.pairings.single;
      expect(pairing.credentialByName('npm')!.sealedSeq, waitingMessage.seq);
      expect(pairing.credentialByName('aws')!.sealedSeq, waitingMessage.seq);
      expect(pairing.credentialByName('mia')!.isSealed, isFalse);
      expect(
        pairing.credentials.where((c) => c.isSealed).every((c) => c.isShared),
        isTrue,
      );
      expect(pairing.sync.sealed.single.seq, waitingMessage.seq);
      // El valor propio distinto del PC va a la papelera; el ya compartido, no.
      expect(pairing.deleted.map((item) => item.name), ['npm']);
      expect(pairing.sync.legacyIncoming, isEmpty);
      expect(jsonEncode(pairing.toJson()), isNot(contains('incoming')));
      expect(state.migrated, isTrue);
    });
  });

  group('con la app cerrada', () {
    List<String> notified = [];

    setUp(() => notified = []);

    Future<void> receive(SyncPush sync) => processBackgroundSyncPush(
      sync,
      security: security,
      worker: worker,
      push: push,
      clock: clock.call,
      notify: (mailbox) async => notified.add(mailbox),
    );

    Future<void> install(StoredPairing pairing) async {
      security.storage['csign_state_v1'] = encodeStoredState(
        StoredState(pairings: [pairing], answered: AnsweredIds()),
      );
    }

    test('guarda sellado lo que viene en el aviso y no avisa', () async {
      await install(await pc.activePairing());
      final message = await pc.set('npm', 'uno');
      await receive(SyncPush(mailbox: testMailbox, message: message));
      expect(notified, isEmpty);
      expect(worker.syncCalls, 0);
      expect(stored().credentialByName('npm')!.sealedSeq, message.seq);
      expect(stored().credentialByName('npm')!.isShared, isTrue);
      expect(stored().sync.ack, message.seq);
      expectNoBiometrics();
      expect(security.storage['csign_state_v1'], isNot(contains('uno')));
    });

    test('con el aviso vacío lo pide al Worker', () async {
      await install(await pc.activePairing());
      final message = await pc.set('npm', 'uno');
      fromPc(message);
      await receive(const SyncPush(mailbox: testMailbox));
      expect(notified, isEmpty);
      expect(worker.syncCalls, 1);
      expect(stored().credentialByName('npm')!.sealedSeq, message.seq);
      expectNoBiometrics();
    });

    test('lo que no se puede verificar no se guarda ni avisa', () async {
      await install(await pc.activePairing());
      final good = await pc.set('npm', 'uno');
      final forged = await pc.send(const [
        SyncChange.set('aws', inputTypeSecret, 'x'),
      ], pcSeed: b64Encode(Uint8List.fromList(List.filled(32, 7))));
      for (final message in [
        SyncMessage(seq: good.seq + 50, nonce: good.nonce, box: good.box),
        forged,
      ]) {
        await receive(SyncPush(mailbox: testMailbox, message: message));
      }
      expect(notified, isEmpty);
      expect(stored().credentials, isEmpty);
      expect(stored().sync.sealed, isEmpty);
      expect(stored().sync.ack, 0);
      // Auténtico pero cifrado a otra clave del celular: tampoco guarda nada.
      final elsewhere = await pc.send(const [
        SyncChange.set('aws', inputTypeSecret, 'x'),
      ], to: (await newSyncKeyPair()).publicKey);
      await receive(SyncPush(mailbox: testMailbox, message: elsewhere));
      expect(notified, isEmpty);
      expect(stored().credentials, isEmpty);
      expect(stored().sync.sealed, isEmpty);
      expectNoBiometrics();
    });

    test(
      'si no puede guardar, avisa como antes y el cambio sigue en el Worker',
      () async {
        await install(await pc.activePairing());
        final message = await pc.set('npm', 'uno');
        fromPc(message);
        security.failWrite = true;
        await receive(const SyncPush(mailbox: testMailbox));
        security.failWrite = false;
        expect(notified, [testMailbox]);
        expect(stored().credentials, isEmpty);
        expect(stored().sync.ack, 0);
        // La app lo recoge al abrirse: el Worker no lo había confirmado.
        final controller = await start(stored());
        expect(sealedNames(controller), ['npm']);
      },
    );

    test('una bóveda nueva sin aceptar avisa y no guarda', () async {
      await install(await pc.activePairing());
      final other = await FakePcVault.create();
      other.phoneKey = pc.phoneKey;
      await receive(
        SyncPush(
          mailbox: testMailbox,
          message: await other.send(const [
            SyncChange.set('npm', inputTypeSecret, 'x'),
          ]),
        ),
      );
      expect(notified, [testMailbox]);
      expect(stored().credentials, isEmpty);
    });

    test('un emparejamiento que no existe avisa sin tocar nada', () async {
      await install(await pc.activePairing());
      final before = security.storage['csign_state_v1'];
      await receive(
        SyncPush(
          mailbox: 'AAECAwQFBgcICQoLDA0ODw',
          message: await pc.set('npm', 'uno'),
        ),
      );
      expect(notified, ['AAECAwQFBgcICQoLDA0ODw']);
      expect(security.storage['csign_state_v1'], before);
    });

    test(
      'la app lo ve al abrirse, sellado, y lo abre con una huella',
      () async {
        await install(await pc.activePairing());
        await receive(
          SyncPush(mailbox: testMailbox, message: await pc.set('npm', 'uno')),
        );
        final controller = await start(stored());
        expect(sealedNames(controller), ['npm']);
        await controller.enableAutoRule(mailbox: testMailbox, name: 'npm');
        expect(security.confirmCalls, 1);
        expect(valueOf(controller, 'npm'), 'uno');
      },
    );

    test(
      'lo que la app guarda mientras el proceso de fondo consulta se conserva',
      () async {
        final pairing = await pc.activePairing();
        final controller = await start(pairing);
        final message = await pc.set('npm', 'uno');
        fromPc(message);
        worker.onSync = () async {
          await controller.addCredential(
            mailbox: testMailbox,
            name: 'propia',
            value: 'mía',
          );
        };
        await receive(const SyncPush(mailbox: testMailbox));
        worker.onSync = null;
        expect(notified, isEmpty);
        expect(stored().credentials.map((c) => c.name).toSet(), {
          'npm',
          'propia',
        });
        expect(stored().credentialByName('npm')!.isSealed, isTrue);
      },
    );

    test('una app con copia vieja adopta lo del fondo y no lo pisa', () async {
      final controller = await start(await pc.activePairing());
      final message = await pc.set('npm', 'uno');
      await receive(SyncPush(mailbox: testMailbox, message: message));
      // La app no sabía nada: escribe a partir de su copia en memoria.
      expect(names(controller), isEmpty);
      await controller.addCredential(
        mailbox: testMailbox,
        name: 'propia',
        value: 'mía',
      );
      expect(sealedNames(controller), ['npm']);
      expect(names(controller).toSet(), {'npm', 'propia'});
      expect(stored().credentialByName('npm')!.sealedSeq, message.seq);
      expect(stored().sync.sealed.single.seq, message.seq);
      expect(stored().sync.ack, message.seq);
      expect(stored().credentialByName('propia'), isNotNull);
      // Y como ya lo tiene, no lo vuelve a pedir ni lo confirma de menos.
      await refresh(controller);
      expect(worker.syncAcks.last, message.seq);
    });
  });

  test('el aviso de FCM se lee sin confiar en él', () async {
    final message = await pc.greeting();
    Map<String, dynamic> data(String sync) => {'m': testMailbox, 'sync': sync};
    final full = syncPushFromData(data(jsonEncode(message.toJson())))!;
    expect(full.message!.box, message.box);
    expect(syncPushFromData(data(''))!.message, isNull);
    expect(syncPushFromData(data('{"seq":"x"}'))!.message, isNull);
    expect(syncPushFromData({'m': testMailbox, 'id': 'x'}), isNull);
    expect(syncPushFromData({'sync': ''}), isNull);
    expect(pushTargetFromData(data('')), isNull);
    expect(decodeSyncPayload(encodeSyncPayload(testMailbox)), testMailbox);
    expect(decodeSyncPayload('{"m":"a","id":"b"}'), isNull);
  });
}
