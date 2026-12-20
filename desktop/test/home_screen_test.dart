import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:countersign_desktop/agent/models.dart';
import 'package:countersign_desktop/l10n/l10n.dart';
import 'package:countersign_desktop/state/csign_controller.dart';
import 'package:countersign_desktop/ui/home_screen.dart';
import 'package:countersign_desktop/ui/theme.dart';

import 'support/fake_api.dart';

PendingRequest pending(String id, String reason) {
  return PendingRequest(
    id: id,
    reason: reason,
    requester: 'claude',
    command: const <String>['/usr/bin/true'],
    cwd: '/tmp',
    inputs: const <PendingInput>[],
    expires: DateTime.now().toUtc().add(const Duration(minutes: 5)),
  );
}

Future<void> pumpHome(WidgetTester tester, CsignController controller) async {
  await tester.binding.setSurfaceSize(const Size(900, 1600));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('es'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      theme: buildCsTheme(Brightness.light),
      home: HomeScreen(controller: controller),
    ),
  );
  await tester.pump();
}

Future<void> disposeHome(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

void main() {
  testWidgets(
    'muestra agente caído, comandos y solicitudes más recientes arriba',
    (tester) async {
      final api = FakeAgentApi();
      final controller = CsignController(api: api);
      addTearDown(controller.dispose);
      controller.handleWatchMessage(
        WatchPendingEvent(pending('vieja', 'Primera')),
      );
      controller.handleWatchMessage(
        WatchPendingEvent(pending('nueva', 'Segunda')),
      );
      await pumpHome(tester, controller);

      expect(find.text('El agente no está en ejecución'), findsOneWidget);
      expect(find.text('systemctl --user start csign-agente'), findsOneWidget);
      expect(find.text('Bóveda cerrada'), findsOneWidget);
      expect(find.text('No hay valores recordados.'), findsOneWidget);

      final newer = tester.getTopLeft(
        find.byKey(const ValueKey('pending-reason-nueva')),
      );
      final older = tester.getTopLeft(
        find.byKey(const ValueKey('pending-reason-vieja')),
      );
      expect(newer.dy, lessThan(older.dy));

      await tester.tap(find.byKey(const ValueKey('pending-vieja')));
      await tester.pump();
      expect(controller.activeRequest?.id, 'vieja');
      await disposeHome(tester);
    },
  );

  testWidgets('agente en línea permite olvidar lo recordado', (tester) async {
    final api = FakeAgentApi();
    api.statusValue = const AgentStatus(
      vaultOpen: false,
      remembered: 2,
      saved: <String>['a', 'b'],
    );
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);
    controller.handleWatchMessage(WatchStatusEvent(api.statusValue));
    controller.handleWatchMessage(const WatchConnectedEvent());
    await pumpHome(tester, controller);
    await tester.pump();

    expect(find.text('Agente en ejecución'), findsOneWidget);
    expect(find.text('2 valores recordados.'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('forget-button')));
    await tester.pump();
    await tester.pump();
    expect(api.calls.contains('forget'), isTrue);
    expect(find.text('No hay valores recordados.'), findsOneWidget);
    expect(find.text('Se olvidó lo recordado.'), findsOneWidget);
    await disposeHome(tester);
  });

  testWidgets('unlock sin bóveda pasa a crear con PIN y confirmación', (
    tester,
  ) async {
    final api = FakeAgentApi();
    api.unlockError = const AgentException('no_vault');
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);
    await pumpHome(tester, controller);

    await tester.enterText(find.byKey(const ValueKey('unlock-pin')), '123456');
    await tester.tap(find.byKey(const ValueKey('unlock-button')));
    await tester.pump();
    await tester.pump();

    expect(find.text('Crear bóveda'), findsWidgets);
    expect(find.byKey(const ValueKey('unlock-pin')), findsNothing);
    expect(api.calls.contains('unlock'), isTrue);

    await tester.enterText(find.byKey(const ValueKey('create-pin')), '123456');
    await tester.enterText(
      find.byKey(const ValueKey('create-pin-confirm')),
      '654321',
    );
    await tester.tap(find.byKey(const ValueKey('create-button')));
    await tester.pump();
    expect(find.text('Los dos PIN no coinciden.'), findsOneWidget);
    expect(api.calls.contains('vault_create'), isFalse);

    api.unlockError = null;
    await tester.enterText(find.byKey(const ValueKey('create-pin')), '123456');
    await tester.enterText(
      find.byKey(const ValueKey('create-pin-confirm')),
      '123456',
    );
    await tester.tap(find.byKey(const ValueKey('create-button')));
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(api.calls.contains('vault_create'), isTrue);
    expect(api.lastPin, '123456');
    expect(controller.vaultOpen, isTrue);
    expect(find.text('Bóveda abierta'), findsOneWidget);
    expect(find.text('Bóveda creada y abierta.'), findsOneWidget);
    await disposeHome(tester);
  });

  testWidgets('pestaña Bóveda lista, agrega y quita con confirmación', (
    tester,
  ) async {
    final api = FakeAgentApi();
    api.statusValue = const AgentStatus(
      vaultOpen: true,
      remembered: 0,
      saved: <String>[],
    );
    api.entries = <VaultEntry>[
      const VaultEntry(name: 'npm-token', type: inputTypeSecret),
    ];
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);
    controller.handleWatchMessage(WatchStatusEvent(api.statusValue));
    await pumpHome(tester, controller);
    await tester.pump();

    await tester.tap(find.text('Bóveda'));
    await tester.pump();
    expect(find.text('Entradas de la bóveda'), findsOneWidget);
    expect(find.text('npm-token'), findsOneWidget);
    expect(find.text('Secreto'), findsWidgets);

    await tester.enterText(find.byKey(const ValueKey('vault-name')), 'nueva');
    await tester.enterText(
      find.byKey(const ValueKey('vault-value')),
      'valor-oculto',
    );
    await tester.tap(find.text('Texto'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('vault-add')));
    await tester.pump();
    await tester.pump();

    expect(api.lastName, 'nueva');
    expect(api.lastType, inputTypeText);
    expect(api.lastValue, 'valor-oculto');

    await tester.tap(find.byKey(const ValueKey('vault-remove-npm-token')));
    await tester.pump();
    expect(find.text('¿Quitar «npm-token» de la bóveda?'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('remove-confirm')));
    await tester.pump();
    await tester.pump();
    expect(api.lastRemovedName, 'npm-token');
    expect(find.text('npm-token'), findsNothing);
    expect(find.text('Entrada quitada de la bóveda.'), findsOneWidget);
    await disposeHome(tester);
  });

  testWidgets('formulario de bóveda valida nombre y valor sin enviar', (
    tester,
  ) async {
    final api = FakeAgentApi();
    api.statusValue = const AgentStatus(
      vaultOpen: true,
      remembered: 0,
      saved: <String>[],
    );
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);
    controller.handleWatchMessage(WatchStatusEvent(api.statusValue));
    await pumpHome(tester, controller);
    await tester.pump();
    await tester.tap(find.text('Bóveda'));
    await tester.pump();

    await tester.enterText(
      find.byKey(const ValueKey('vault-name')),
      'Mayúscula',
    );
    await tester.enterText(find.byKey(const ValueKey('vault-value')), 'x');
    await tester.tap(find.byKey(const ValueKey('vault-add')));
    await tester.pump();
    expect(find.textContaining('Usa minúsculas'), findsOneWidget);
    expect(api.calls.contains('vault_add'), isFalse);

    await tester.enterText(find.byKey(const ValueKey('vault-name')), 'ok');
    await tester.enterText(find.byKey(const ValueKey('vault-value')), '');
    await tester.tap(find.byKey(const ValueKey('vault-add')));
    await tester.pump();
    expect(find.text('Escribe el valor.'), findsOneWidget);
    expect(api.calls.contains('vault_add'), isFalse);
    await disposeHome(tester);
  });
}
