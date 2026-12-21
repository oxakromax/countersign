import 'package:countersign/protocol/protocol.dart';
import 'package:countersign/services/worker_client.dart';
import 'package:countersign/state/app_controller.dart';
import 'package:countersign/state/stored_state.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_pc.dart';
import 'support/fakes.dart';

/// El celular le dice al PC qué credenciales tiene y cuáles responden solas,
/// sin huella y sin valores.
void main() {
  late FakePcVault pc;
  late FakeSecurityService security;
  late FakeWorkerClient worker;
  late FakePushService push;
  late FakeClock clock;

  const nowMs = 1800000000000;
  const nowSeconds = nowMs ~/ 1000;

  setUp(() async {
    pc = await FakePcVault.create();
    security = signingSecurity();
    worker = FakeWorkerClient();
    push = FakePushService();
    clock = FakeClock(DateTime.fromMillisecondsSinceEpoch(nowMs));
  });

  Future<AppController> start(
    StoredPairing pairing, {
    bool syncVaults = true,
  }) async {
    security.storage['csign_state_v1'] = encodeStoredState(
      StoredState(pairings: [pairing], answered: AnsweredIds()),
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

  Future<StoredPairing> pairing({
    List<StoredCredential>? credentials,
    String? deliveredAutoKey = testPhSpki,
  }) async {
    final base = await pc.activePairing(
      credentials:
          credentials ??
          [
            testCredential('npm'),
            testCredential(
              'bw_pass',
              share: CredentialShare.shared,
              autoRule: AutoRule(expiresAt: nowSeconds + 3600, cipher: 'x'),
            ),
            testCredential(
              'usuario',
              autoRule: const AutoRule(expiresAt: null, cipher: 'x'),
            ),
          ],
    );
    return deliveredAutoKey == null
        ? base
        : base.copyWith(deliveredAutoKey: deliveredAutoKey);
  }

  Future<List<CatalogEntry>> lastCatalog() async =>
      (await pc.open(worker.catalogSent.last)).catalog!;

  group('qué se manda', () {
    test('todas, ordenadas, y la regla vigente con su vencimiento', () async {
      await start(await pairing());
      expect(worker.catalogSent, hasLength(1));
      final batch = await pc.open(worker.catalogSent.single);
      expect(batch.signed, isFalse);
      expect(batch.ops, isEmpty);
      expect(batch.catalog, [
        const CatalogEntry(
          'bw_pass',
          inputTypeSecret,
          (nowSeconds + 3600) * 1000,
        ),
        const CatalogEntry('npm', inputTypeSecret, catalogAutoNone),
        const CatalogEntry('usuario', inputTypeSecret, catalogAutoForever),
      ]);
      // Sin huella ni ninguna llave del celular.
      expect(security.authorizeCalls, 0);
      expect(security.completeCalls, 0);
      expect(security.decryptCalls, 0);
    });

    test(
      'una regla vencida o sin la clave entregada no es automática',
      () async {
        await start(
          await pairing(
            credentials: [
              testCredential(
                'vieja',
                autoRule: AutoRule(expiresAt: nowSeconds - 1, cipher: 'x'),
              ),
            ],
          ),
        );
        expect((await lastCatalog()).single.auto, catalogAutoNone);
      },
    );

    test('sin la clave entregada al PC, ninguna lo es', () async {
      await start(await pairing(deliveredAutoKey: null));
      expect((await lastCatalog()).map((e) => e.auto), [0, 0, 0]);
    });

    test('un PC sin sincronización activa no recibe nada', () async {
      await start(testStoredPairing(credentials: [testCredential('npm')]));
      expect(worker.catalogCalls, 0);
    });

    test('el proceso de fondo no manda nada', () async {
      await start(await pairing(), syncVaults: false);
      expect(worker.catalogCalls, 0);
    });
  });

  group('cuándo', () {
    test('lo que no cambió no se vuelve a mandar', () async {
      final controller = await start(await pairing());
      expect(worker.catalogCalls, 1);
      await controller.refresh();
      await pumpEventQueue();
      await controller.refresh();
      await pumpEventQueue();
      expect(worker.catalogCalls, 1);
    });

    test('un cambio manda un solo mensaje, sin huella', () async {
      final controller = await start(await pairing());
      await controller.addCredential(
        mailbox: testMailbox,
        name: 'aaa',
        value: 'v',
        type: inputTypeText,
      );
      await pumpEventQueue();
      expect(worker.catalogCalls, 2);
      expect((await lastCatalog()).map((e) => e.name), [
        'aaa',
        'bw_pass',
        'npm',
        'usuario',
      ]);
      expect((await lastCatalog()).first.type, inputTypeText);
      expect(security.authorizeCalls, 0);
      expect(security.completeCalls, 0);
    });

    test('quitar una regla avisa, también cuando se poda por vencida', () async {
      final controller = await start(await pairing());
      await controller.removeAutoRule(mailbox: testMailbox, name: 'usuario');
      await pumpEventQueue();
      expect(worker.catalogCalls, 2);
      expect(
        (await lastCatalog()).firstWhere((e) => e.name == 'usuario').auto,
        catalogAutoNone,
      );

      // Al vencer, la app quita sola la regla: eso sí se avisa, y solo una vez.
      clock.advance(const Duration(hours: 2));
      await controller.refresh();
      await pumpEventQueue();
      await controller.refresh();
      await pumpEventQueue();
      expect(worker.catalogCalls, 3);
      expect(
        (await lastCatalog()).firstWhere((e) => e.name == 'bw_pass').auto,
        catalogAutoNone,
      );
    });

    test('borrar una compartida lleva el catálogo ya sin ella', () async {
      final controller = await start(await pairing());
      await controller.deleteCredential(mailbox: testMailbox, name: 'bw_pass');
      await pumpEventQueue();
      final delete = worker.syncSent.single;
      final batch = await pc.open(delete);
      expect(batch.ops.single.op, syncDelete);
      expect(batch.catalog!.map((e) => e.name), ['npm', 'usuario']);
    });

    test(
      'compartir con valores no lleva el catálogo (cabría de más)',
      () async {
        final controller = await start(await pairing());
        await controller.shareCredentials(mailbox: testMailbox, names: {'npm'});
        await pumpEventQueue();
        final batch = await pc.open(worker.syncSent.single);
        expect(batch.ops.single.isSet, isTrue);
        expect(batch.catalog, isNull);
      },
    );

    test('con la cola llena no agrega más', () async {
      final base = await pairing();
      final full = base.copyWith(
        sync: base.sync.copyWith(
          outbox: [
            for (var i = 1; i <= 16; i++)
              await (await prepareSync(
                mailbox: testMailbox,
                seq: i,
                seen: 0,
                key: b64Decode(base.sync.phoneKey),
                to: b64Decode(base.sync.pcKey),
                changes: const [],
                catalog: const [],
              )).seal(await testKeys()),
          ],
          seq: 16,
        ),
      );
      worker.syncError = const WorkerException(WorkerErrorKind.offline);
      await start(full);
      final stored = StoredState.decode(
        security.storage['csign_state_v1']!,
        nowSeconds: nowSeconds,
      ).pairings.single;
      expect(stored.sync.outbox, hasLength(16));
      expect(stored.sync.catalogSent, isEmpty);
    });
  });
}
