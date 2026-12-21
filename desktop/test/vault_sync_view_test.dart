import 'package:countersign_desktop/agent/models.dart';
import 'package:countersign_desktop/app.dart';
import 'package:countersign_desktop/state/csign_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_api.dart';
import 'support/nav.dart';

void main() {
  late FakeAgentApi api;
  late CsignController controller;

  Finder key(String value) => find.byKey(ValueKey(value));

  AgentStatus status(SyncStatus? sync) => AgentStatus(
    vaultOpen: true,
    remembered: 0,
    saved: const <String>[],
    paired: true,
    phone: 'Celular',
    sync: sync,
  );

  Future<void> tell(WidgetTester tester, SyncStatus? sync) async {
    api.statusValue = status(sync);
    controller.handleWatchMessage(WatchStatusEvent(api.statusValue));
    // Con «Sincronizando» hay un spinner que no termina: no se espera a que
    // se asiente.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> open(WidgetTester tester, SyncStatus? sync) async {
    await tester.binding.setSurfaceSize(const Size(900, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    api = FakeAgentApi()
      ..entries = const <VaultEntry>[
        VaultEntry(name: 'a', type: inputTypeSecret, sync: 'sent'),
        VaultEntry(name: 'b', type: inputTypeSecret),
        VaultEntry(name: 'c', type: inputTypeText, sync: 'skip'),
      ];
    controller = CsignController(api: api);
    addTearDown(controller.dispose);
    tester.platformDispatcher.localesTestValue = const [Locale('es')];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
    await tester.pumpWidget(CsApp(controller: controller));
    await tell(tester, sync);
    await goToSection(tester, 'Bóveda');
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String value) async {
    await tester.tap(key(value));
    await tester.pumpAndSettle();
  }

  testWidgets('sin celular no habla de sincronizar ni de enviar', (
    tester,
  ) async {
    await open(tester, null);
    expect(key('vault-sync'), findsNothing);
    await tap(tester, 'vault-menu-a');
    expect(key('vault-remove-a'), findsOneWidget);
    expect(key('vault-send-a'), findsNothing);
    await tester.tapAt(Offset.zero);
    await tester.pumpAndSettle();
    await tap(tester, 'vault-select-a');
    expect(key('vault-send-selected'), findsNothing);
    expect(key('vault-remove-selected'), findsOneWidget);
  });

  testWidgets('muestra cómo va y deja sincronizar', (tester) async {
    await open(tester, const SyncStatus(state: SyncStatus.waiting));
    expect(find.textContaining('abre Countersign en el celular'), findsOne);
    await tell(tester, const SyncStatus(state: SyncStatus.ok, pending: 1));
    expect(find.text('Falta enviar 1 cambio al celular'), findsOne);
    expect(find.text('Enviada al celular'), findsOne);
    expect(find.text('Por enviar al celular'), findsOne);
    expect(find.text('No cabe en un envío al celular'), findsOne);
    await tap(tester, 'vault-menu-c');
    expect(key('vault-remove-c'), findsOneWidget);
    expect(key('vault-send-c'), findsNothing);
    await tester.tapAt(Offset.zero);
    await tester.pumpAndSettle();
    await tap(tester, 'vault-sync-now');
    expect(api.calls, contains('sync'));

    api.syncError = const AgentException('offline');
    await tap(tester, 'vault-sync-now');
    expect(find.byType(SnackBar), findsOne);

    await tell(tester, const SyncStatus(state: SyncStatus.syncing));
    expect(tester.widget<TextButton>(key('vault-sync-now')).onPressed, isNull);
  });

  testWidgets('quita varias con una confirmación que avisa del celular', (
    tester,
  ) async {
    await open(tester, const SyncStatus(state: SyncStatus.ok));
    await tap(tester, 'vault-select-a');
    await tap(tester, 'vault-select-b');
    await tap(tester, 'vault-remove-selected');
    final note = tester.widget<Text>(key('remove-on-phone')).data!;
    expect(note, endsWith(': a.'));
    expect(api.calls, isNot(contains('vault_remove')));
    await tap(tester, 'remove-cancel');
    expect(api.calls, isNot(contains('vault_remove')));
    await tap(tester, 'vault-remove-selected');
    await tap(tester, 'remove-confirm');
    expect(api.lastRemoved, ['a', 'b']);
    expect(controller.entries.single.name, 'c');
    expect(key('vault-selection'), findsNothing);
  });

  testWidgets('envía las elegidas que caben', (tester) async {
    await open(tester, const SyncStatus(state: SyncStatus.ok));
    await tap(tester, 'vault-select-a');
    await tap(tester, 'vault-select-c');
    await tap(tester, 'vault-send-selected');
    expect(api.lastSent, ['a']);
    await tap(tester, 'vault-menu-b');
    await tap(tester, 'vault-send-b');
    expect(api.lastSent, ['b']);
  });

  testWidgets('lo que cambia desde el celular aparece solo', (tester) async {
    await open(tester, const SyncStatus(state: SyncStatus.ok));
    api.entries = const <VaultEntry>[
      VaultEntry(name: 'nueva', type: inputTypeSecret, sync: 'sent'),
    ];
    await tell(tester, const SyncStatus(state: SyncStatus.ok));
    expect(find.text('nueva'), findsOne);
    expect(find.text('a'), findsNothing);

    // Si releer falla, no se vacía la lista.
    api.vaultListError = const AgentException('offline');
    await tell(tester, const SyncStatus(state: SyncStatus.ok));
    expect(find.text('nueva'), findsOne);
  });

  testWidgets('al volver a la ventana sincroniza solo si hay celular', (
    tester,
  ) async {
    Future<void> comeBack() async {
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pumpAndSettle();
    }

    await open(tester, null);
    await comeBack();
    expect(api.calls, isNot(contains('sync_auto')));
    await tell(tester, const SyncStatus(state: SyncStatus.ok));
    await comeBack();
    expect(api.calls, contains('sync_auto'));
  });
}
