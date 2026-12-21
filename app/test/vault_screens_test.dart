import 'package:countersign/app.dart';
import 'package:countersign/protocol/protocol.dart';
import 'package:countersign/services/security_service.dart';
import 'package:countersign/state/app_controller.dart';
import 'package:countersign/state/stored_state.dart';
import 'package:countersign/ui/credentials_screen.dart';
import 'package:countersign/ui/vault_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_pc.dart';
import 'support/fakes.dart';

const otherMailbox = 'BBBBBBBBBBBBBBBBBBBBBA';

void main() {
  late FakePcVault pc;
  late FakeSecurityService security;
  late FakeWorkerClient worker;
  late AppController controller;

  Finder key(String value) => find.byKey(ValueKey(value));

  Future<void> tap(WidgetTester tester, String value) async {
    if (key(value).evaluate().isEmpty) {
      await tester.scrollUntilVisible(
        key(value),
        200,
        scrollable: find.byType(Scrollable).last,
      );
    }
    await tester.ensureVisible(key(value));
    await tester.pumpAndSettle();
    await tester.tap(key(value));
    await tester.pumpAndSettle();
  }

  Future<void> open(
    WidgetTester tester,
    StoredPairing pairing, {
    List<SyncMessage> fromPc = const <SyncMessage>[],
    List<StoredPairing> others = const <StoredPairing>[],
  }) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.localesTestValue = const [Locale('es')];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
    security = signingSecurity();
    worker = FakeWorkerClient()..vaultChanges[testMailbox] = [...fromPc];
    security.storage['csign_state_v1'] = encodeStoredState(
      StoredState(pairings: [pairing, ...others], answered: AnsweredIds()),
    );
    controller = AppController(
      security: security,
      worker: worker,
      push: FakePushService(),
      clock: FakeClock(DateTime.fromMillisecondsSinceEpoch(1800000000000)).call,
      pollInterval: const Duration(hours: 1),
      fcmConfigured: false,
    );
    await tester.pumpWidget(CountersignApp(controller: controller));
    await tester.pumpAndSettle();
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    controller.dispose();
  }

  StoredPairing current() => controller.pairingForMailbox(testMailbox)!;

  setUp(() async => pc = await FakePcVault.create());

  testWidgets('el aviso del inicio lleva a activar con la huella', (
    tester,
  ) async {
    await open(tester, testStoredPairing(), fromPc: [await pc.greeting()]);
    await tap(tester, 'vault-card-$testMailbox');
    expect(find.byType(VaultScreen), findsOneWidget);
    expect(key('vault-changed'), findsNothing);

    security.onAuthorize = (_) async => const AuthOutcome.failure('cancelled');
    await tap(tester, 'vault-activate');
    expect(current().sync.active, isFalse);
    expect(find.byType(SnackBar), findsOneWidget);

    security.onAuthorize = null;
    await tap(tester, 'vault-activate');
    expect(current().sync.active, isTrue);
    expect(key('vault-empty'), findsOneWidget);
    await close(tester);
  });

  testWidgets('«Ahora no» quita el aviso del inicio', (tester) async {
    await open(tester, testStoredPairing(), fromPc: [await pc.greeting()]);
    await tap(tester, 'vault-card-$testMailbox');
    await tap(tester, 'vault-dismiss');
    expect(key('vault-dismiss'), findsNothing);
    expect(key('vault-activate'), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(key('vault-card-$testMailbox'), findsNothing);
    await close(tester);
  });

  testWidgets('otra bóveda avisa antes de activar', (tester) async {
    final pairing = await pc.activePairing();
    final other = await FakePcVault.create();
    await open(tester, pairing, fromPc: [await other.greeting()]);
    await tap(tester, 'vault-card-$testMailbox');
    expect(key('vault-changed'), findsOneWidget);
    await close(tester);
  });

  testWidgets('lo del PC llega sellado: sin elegir, sin huella y sin verse', (
    tester,
  ) async {
    final pairing = await pc.activePairing(credentials: [testCredential('a')]);
    await open(
      tester,
      pairing,
      fromPc: [
        await pc.send(const [
          SyncChange.set('a', inputTypeSecret, 'secreto-uno'),
          SyncChange.set('b', inputTypeSecret, 'secreto-dos'),
        ]),
      ],
    );
    expect(security.confirmCalls + security.authorizeCalls, 0);
    expect(current().credentials.map((item) => item.name), ['a', 'b']);
    expect(current().credentials.every((item) => item.isSealed), isTrue);
    // Ya no hay nada que elegir ni guardar con una huella.
    await tap(tester, 'vault-card-$testMailbox');
    expect(key('vault-save'), findsNothing);
    expect(key('vault-discard'), findsNothing);
    expect(key('incoming-a'), findsNothing);
    // El valor propio que el PC reemplazó se puede recuperar.
    expect(key('restore-a'), findsOneWidget);
    expect(find.textContaining('secreto-'), findsNothing);
    await close(tester);
  });

  testWidgets('la lista muestra lo sellado con su aviso', (tester) async {
    final pairing = await pc.activePairing();
    await open(tester, pairing, fromPc: [await pc.set('b', 'secreto-dos')]);
    Navigator.of(tester.element(find.byType(Scaffold).first)).push(
      MaterialPageRoute<void>(
        builder: (_) => CredentialsScreen(controller: controller),
      ),
    );
    await tester.pumpAndSettle();
    expect(key('credential-sealed-$testMailbox-b'), findsOneWidget);
    expect(find.textContaining('secreto-'), findsNothing);
    await close(tester);
  });

  testWidgets('lo borrado desde el PC se recupera o se borra confirmando', (
    tester,
  ) async {
    DeletedCredential deleted(String name) => DeletedCredential(
      name: name,
      cipher: fakeCipherFor(testMailbox, name, 'valor'),
      type: inputTypeSecret,
      deletedAt: 1800000000 - 60,
    );
    await open(
      tester,
      await pc.activePairing(deleted: [deleted('a'), deleted('b')]),
    );
    await tap(tester, 'vault-card-$testMailbox');
    await tap(tester, 'restore-a');
    expect(current().credentials.single.name, 'a');
    await tap(tester, 'purge-b');
    expect(current().deleted, hasLength(1));
    await tap(tester, 'confirm-purge');
    expect(current().deleted, isEmpty);
    await close(tester);
  });

  testWidgets('al salir, lo borrado deja de avisar en el inicio', (
    tester,
  ) async {
    final item = DeletedCredential(
      name: 'a',
      cipher: fakeCipherFor(testMailbox, 'a', 'valor'),
      type: inputTypeSecret,
      deletedAt: 1800000000 - 60,
    );
    await open(tester, await pc.activePairing(deleted: [item]));
    await tap(tester, 'vault-card-$testMailbox');
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(key('vault-card-$testMailbox'), findsNothing);
    expect(current().deleted.single.seen, isTrue);
    await close(tester);
  });

  testWidgets('borra varias con una confirmación y avisa al PC', (
    tester,
  ) async {
    final pairing = await pc.activePairing(
      credentials: [
        testCredential('a', share: CredentialShare.shared),
        testCredential('b', share: CredentialShare.shared),
        testCredential('c'),
      ],
    );
    await open(tester, pairing);
    await tap(tester, 'nav-credenciales');
    await tester.longPress(key('credential-row-$testMailbox-a'));
    await tester.pumpAndSettle();
    await tap(tester, 'credential-row-$testMailbox-b');
    await tap(tester, 'selection-delete');
    expect(key('delete-shared-note'), findsOneWidget);
    expect(key('delete-everywhere'), findsNothing);
    expect(worker.syncSent, isEmpty);
    await tap(tester, 'confirm-delete-credential-button');
    expect(current().credentials.single.name, 'c');
    final sent = await pc.open(worker.syncSent.single);
    expect(sent.ops.map((op) => (op.op, op.name)), [
      ('delete', 'a'),
      ('delete', 'b'),
    ]);
    expect(key('selection-delete'), findsNothing);
    await close(tester);
  });

  testWidgets('cancelar no borra y volver sale de la selección', (
    tester,
  ) async {
    await open(tester, testStoredPairing(credentials: [testCredential('a')]));
    await tap(tester, 'nav-credenciales');
    await tester.longPress(key('credential-row-$testMailbox-a'));
    await tester.pumpAndSettle();
    await tap(tester, 'selection-delete');
    expect(key('delete-shared-note'), findsNothing);
    await tester.tap(find.text('Cancelar'));
    await tester.pumpAndSettle();
    expect(current().credentials, hasLength(1));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(key('selection-delete'), findsNothing);
    await close(tester);
  });

  for (final everywhere in [false, true]) {
    testWidgets('mismo nombre en otro PC, en todos: $everywhere', (
      tester,
    ) async {
      final other = StoredPairing.fromJson({
        ...testStoredPairing(
          pcName: 'otro-pc',
          credentials: [testCredential('a'), testCredential('b')],
        ).toJson(),
        'mailbox': otherMailbox,
      });
      await open(
        tester,
        testStoredPairing(credentials: [testCredential('a')]),
        others: [other],
      );
      await tap(tester, 'nav-credenciales');
      await tester.longPress(key('credential-row-$testMailbox-a'));
      await tester.pumpAndSettle();
      await tap(tester, 'selection-delete');
      expect(find.textContaining('otro-pc'), findsWidgets);
      if (everywhere) {
        await tap(tester, 'delete-everywhere');
      }
      await tap(tester, 'confirm-delete-credential-button');
      expect(current().credentials, isEmpty);
      expect(
        controller
            .pairingForMailbox(otherMailbox)!
            .credentials
            .map((item) => item.name),
        everywhere ? ['b'] : ['a', 'b'],
      );
      await close(tester);
    });
  }

  testWidgets('el detalle comparte con huella y deja de compartir', (
    tester,
  ) async {
    await open(
      tester,
      await pc.activePairing(credentials: [testCredential('a')]),
    );
    await tap(tester, 'nav-credenciales');
    await tap(tester, 'credential-row-$testMailbox-a');
    await tap(tester, 'share-switch');
    expect(current().credentials.single.share, CredentialShare.shared);
    expect(await pc.values(worker.syncSent.single), {'a': 'valor'});

    await tap(tester, 'share-switch');
    expect(current().credentials.single.isShared, isTrue);
    await tap(tester, 'confirm-unshare');
    expect(current().credentials.single.isShared, isFalse);
    expect((await pc.open(worker.syncSent.last)).ops.single.op, 'delete');
    await close(tester);
  });

  testWidgets('sin bóveda activa no se puede compartir', (tester) async {
    await open(tester, testStoredPairing(credentials: [testCredential('a')]));
    await tap(tester, 'nav-credenciales');
    await tap(tester, 'credential-row-$testMailbox-a');
    final tile = tester.widget<SwitchListTile>(key('share-switch'));
    expect(tile.onChanged, isNull);
    await close(tester);
  });

  testWidgets('una atrasada ofrece enviar el valor nuevo', (tester) async {
    await open(
      tester,
      await pc.activePairing(
        credentials: [
          testCredential('a', value: 'nuevo', share: CredentialShare.outdated),
        ],
      ),
    );
    await tap(tester, 'nav-credenciales');
    await tap(tester, 'credential-row-$testMailbox-a');
    await tap(tester, 'share-update');
    expect(current().credentials.single.share, CredentialShare.shared);
    expect(await pc.values(worker.syncSent.single), {'a': 'nuevo'});
    expect(key('share-update'), findsNothing);
    await close(tester);
  });
}
