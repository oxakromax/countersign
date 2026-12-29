import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:countersign_desktop/agent/models.dart';
import 'package:countersign_desktop/l10n/l10n.dart';
import 'package:countersign_desktop/state/csign_controller.dart';
import 'package:countersign_desktop/ui/common.dart';
import 'package:countersign_desktop/ui/home_screen.dart';
import 'package:countersign_desktop/ui/theme.dart';

import 'support/fake_api.dart';
import 'support/nav.dart';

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

Future<void> pumpHome(
  WidgetTester tester,
  CsignController controller, {
  Size size = const Size(900, 1600),
}) async {
  await tester.binding.setSurfaceSize(size);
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
    'muestra agente caído, comando para iniciarlo y solicitudes recientes arriba',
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
      controller.closeRequest();
      await pumpHome(tester, controller);

      // La franja del agente caído se ve en todas las secciones.
      expect(find.text('El agente no está en ejecución'), findsOneWidget);
      expect(find.text('systemctl --user start csign-agente'), findsOneWidget);
      expect(find.byKey(const ValueKey('agent-hint-copy')), findsOneWidget);

      final newer = tester.getTopLeft(
        find.byKey(const ValueKey('pending-reason-nueva')),
      );
      final older = tester.getTopLeft(
        find.byKey(const ValueKey('pending-reason-vieja')),
      );
      expect(newer.dy, lessThan(older.dy));
      expect(find.text('2 por responder'), findsOneWidget);

      await goToSection(tester, 'Este PC');
      expect(find.byType(AgentDownBanner), findsOneWidget);
      expect(find.text('Bóveda cerrada'), findsOneWidget);
      expect(find.text('No hay valores recordados.'), findsOneWidget);

      await goToSection(tester, 'Solicitudes');
      await tester.tap(find.byKey(const ValueKey('pending-vieja')));
      await tester.pump();
      expect(controller.activeRequest?.id, 'vieja');
      await disposeHome(tester);
    },
  );

  testWidgets(
    'maestro-detalle: elegir una fila la muestra y nunca la aprueba',
    (tester) async {
      final api = FakeAgentApi();
      final controller = CsignController(api: api);
      addTearDown(controller.dispose);
      controller.handleWatchMessage(WatchConnectedEvent());
      controller.handleWatchMessage(
        WatchPendingEvent(pending('vieja', 'Primera')),
      );
      controller.handleWatchMessage(
        WatchPendingEvent(pending('nueva', 'Segunda')),
      );
      controller.closeRequest();
      await pumpHome(tester, controller, size: const Size(1100, 720));

      expect(find.byKey(const ValueKey('choose-request')), findsOneWidget);
      expect(find.text('Elige una solicitud'), findsOneWidget);
      expect(find.byKey(const ValueKey('request-approve')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('pending-vieja')));
      await tester.pump();
      expect(controller.activeRequest?.id, 'vieja');
      // La lista sigue a la vista y el detalle muestra quién pide, el comando
      // completo y la carpeta.
      expect(find.byKey(const ValueKey('pending-nueva')), findsOneWidget);
      expect(find.byKey(const ValueKey('request-reason')), findsOneWidget);
      expect(find.text('/usr/bin/true'), findsWidgets);
      expect(find.text('/tmp'), findsOneWidget);
      expect(find.text('claude'), findsWidgets);

      await tester.tap(find.byKey(const ValueKey('pending-nueva')));
      await tester.pump();
      expect(controller.activeRequest?.id, 'nueva');
      expect(api.lastDecideId, isNull);
      expect(controller.pendingCount, 2);
      await disposeHome(tester);
    },
  );

  testWidgets(
    'angosto: la solicitud ocupa la pantalla y se vuelve con la flecha',
    (tester) async {
      final api = FakeAgentApi();
      final controller = CsignController(api: api);
      addTearDown(controller.dispose);
      controller.handleWatchMessage(
        WatchPendingEvent(pending('uno', 'Solo una')),
      );
      await pumpHome(tester, controller, size: const Size(600, 720));

      expect(find.byKey(const ValueKey('request-approve')), findsOneWidget);
      expect(find.byType(NavigationBar), findsNothing);
      expect(find.byKey(const ValueKey('request-countdown')), findsOneWidget);
      await tester.tap(find.byTooltip('Volver a las solicitudes'));
      await tester.pump();
      expect(controller.activeRequest, isNull);
      expect(find.byKey(const ValueKey('pending-uno')), findsOneWidget);
      expect(find.byType(NavigationBar), findsOneWidget);
      await disposeHome(tester);
    },
  );

  group('atajos de teclado', () {
    late FakeAgentApi api;
    late CsignController controller;

    Future<void> openWith(WidgetTester tester, {bool vaultOpen = true}) async {
      api = FakeAgentApi();
      api.statusValue = AgentStatus(
        vaultOpen: vaultOpen,
        remembered: 0,
        saved: const <String>[],
      );
      api.entries = <VaultEntry>[
        const VaultEntry(name: 'uno', type: inputTypeSecret),
      ];
      controller = CsignController(api: api);
      addTearDown(controller.dispose);
      controller.handleWatchMessage(WatchStatusEvent(api.statusValue));
      controller.handleWatchMessage(
        WatchPendingEvent(pending('vieja', 'Primera')),
      );
      controller.handleWatchMessage(
        WatchPendingEvent(pending('nueva', 'Segunda')),
      );
      await pumpHome(tester, controller, size: const Size(1100, 720));
    }

    Future<void> ctrl(WidgetTester tester, LogicalKeyboardKey key) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
    }

    testWidgets('Ctrl+Intro aprueba; Intro solo y Esc no', (tester) async {
      await openWith(tester);
      expect(controller.activeRequest?.id, 'nueva');

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(api.lastDecideId, isNull);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      // Esc cierra el detalle, pero no responde nada.
      expect(controller.activeRequest, isNull);
      expect(api.lastDecideId, isNull);
      expect(controller.pendingCount, 2);

      await tester.tap(find.byKey(const ValueKey('pending-vieja')));
      await tester.pump();
      await ctrl(tester, LogicalKeyboardKey.enter);
      expect(api.lastDecideId, 'vieja');
      expect(api.lastApproved, isTrue);
      await disposeHome(tester);
    });

    testWidgets('Ctrl+Mayús+Supr rechaza', (tester) async {
      await openWith(tester);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(api.lastDecideId, 'nueva');
      expect(api.lastApproved, isFalse);
      await disposeHome(tester);
    });

    testWidgets('con la bóveda cerrada Ctrl+Intro pide el PIN, no aprueba', (
      tester,
    ) async {
      await openWith(tester, vaultOpen: false);
      await ctrl(tester, LogicalKeyboardKey.enter);
      expect(api.lastDecideId, isNull);
      expect(find.byKey(const ValueKey('request-pin')), findsOneWidget);
      // Esc sale del PIN sin cerrar ni rechazar.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byKey(const ValueKey('request-pin')), findsNothing);
      expect(controller.activeRequest?.id, 'nueva');
      expect(api.lastDecideId, isNull);
      await disposeHome(tester);
    });

    testWidgets(
      'fuera de Solicitudes, Ctrl+Intro y Ctrl+Mayús+Supr no responden',
      (tester) async {
        await openWith(tester);
        expect(controller.activeRequest?.id, 'nueva');
        await ctrl(tester, LogicalKeyboardKey.digit2);
        await tester.pumpAndSettle();
        await ctrl(tester, LogicalKeyboardKey.enter);
        expect(api.lastDecideId, isNull);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.delete);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(api.lastDecideId, isNull);
        expect(controller.pendingCount, 2);
        await disposeHome(tester);
      },
    );

    testWidgets('las flechas recorren la lista sin aprobar', (tester) async {
      await openWith(tester);
      expect(controller.activeRequest?.id, 'nueva');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(controller.activeRequest?.id, 'vieja');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(controller.activeRequest?.id, 'nueva');
      expect(api.lastDecideId, isNull);
      await disposeHome(tester);
    });

    testWidgets('Ctrl+2 va a Bóveda, Ctrl+N agrega y Supr pide confirmar', (
      tester,
    ) async {
      await openWith(tester);
      await ctrl(tester, LogicalKeyboardKey.digit2);
      expect(find.text('Entradas de la bóveda'), findsOneWidget);

      await ctrl(tester, LogicalKeyboardKey.keyN);
      expect(find.byKey(const ValueKey('vault-name')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('vault-add-cancel')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('vault-select-uno')));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pumpAndSettle();
      expect(find.text('¿Quitar «uno» de la bóveda?'), findsOneWidget);
      expect(api.calls.contains('vault_remove'), isFalse);
      await tester.tap(find.byKey(const ValueKey('remove-cancel')));
      await tester.pumpAndSettle();

      // Esc quita la selección.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byKey(const ValueKey('vault-selection')), findsNothing);

      await ctrl(tester, LogicalKeyboardKey.digit1);
      expect(find.byKey(const ValueKey('pending-vieja')), findsOneWidget);
      await disposeHome(tester);
    });
  });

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

    expect(find.byType(AgentDownBanner), findsNothing);
    await goToSection(tester, 'Este PC');
    expect(find.text('Agente en ejecución'), findsOneWidget);
    expect(find.text('2 valores recordados.'), findsOneWidget);
    // Lo que borra va en un menú, no a la vista.
    expect(find.byKey(const ValueKey('forget-button')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('remembered-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('forget-button')));
    await tester.pumpAndSettle();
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
    await goToSection(tester, 'Bóveda');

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
    expect(find.byKey(const ValueKey('create-pin')), findsNothing);
    expect(find.text('Bóveda creada y abierta.'), findsOneWidget);
    await goToSection(tester, 'Este PC');
    expect(find.text('Bóveda abierta'), findsOneWidget);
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

    await goToSection(tester, 'Bóveda');
    expect(find.text('Entradas de la bóveda'), findsOneWidget);
    expect(find.text('npm-token'), findsOneWidget);
    expect(find.text('Secreto'), findsWidgets);

    await tester.tap(find.byKey(const ValueKey('vault-add-open')));
    await tester.pumpAndSettle();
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

    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('vault-menu-npm-token')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('vault-remove-npm-token')));
    await tester.pumpAndSettle();
    expect(find.text('¿Quitar «npm-token» de la bóveda?'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('remove-confirm')));
    await tester.pumpAndSettle();
    expect(api.lastRemoved, ['npm-token']);
    expect(find.text('npm-token'), findsNothing);
    expect(find.text('Entrada quitada de la bóveda.'), findsOneWidget);
    await disposeHome(tester);
  });

  testWidgets('agregar: el valor va oculto y se borra al cancelar', (
    tester,
  ) async {
    final api = FakeAgentApi();
    api.statusValue = const AgentStatus(
      vaultOpen: true,
      remembered: 0,
      saved: <String>[],
    );
    api.entries = <VaultEntry>[
      const VaultEntry(name: 'uno', type: inputTypeSecret),
    ];
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);
    controller.handleWatchMessage(WatchStatusEvent(api.statusValue));
    await pumpHome(tester, controller);
    await tester.pump();
    await goToSection(tester, 'Bóveda');

    await tester.tap(find.byKey(const ValueKey('vault-add-open')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('vault-name')), 'nueva');
    await tester.enterText(
      find.byKey(const ValueKey('vault-value')),
      'valor-secreto',
    );
    final value = tester.widget<TextField>(
      find.byKey(const ValueKey('vault-value')),
    );
    expect(value.obscureText, isTrue);
    final valueController = value.controller!;
    expect(valueController.text, 'valor-secreto');

    await tester.tap(find.byKey(const ValueKey('vault-add-cancel')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('vault-value')), findsNothing);
    expect(valueController.text, isEmpty);
    expect(api.calls.contains('vault_add'), isFalse);
    await disposeHome(tester);
  });

  testWidgets('quitar varias lista hasta 6 nombres y resume el resto', (
    tester,
  ) async {
    final api = FakeAgentApi();
    api.statusValue = const AgentStatus(
      vaultOpen: true,
      remembered: 0,
      saved: <String>[],
    );
    api.entries = <VaultEntry>[
      for (var i = 1; i <= 8; i++)
        VaultEntry(name: 'entrada-$i', type: inputTypeSecret),
    ];
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);
    controller.handleWatchMessage(WatchStatusEvent(api.statusValue));
    await pumpHome(tester, controller);
    await tester.pump();
    await goToSection(tester, 'Bóveda');
    await tester.pumpAndSettle();
    for (var i = 1; i <= 8; i++) {
      await tester.tap(find.byKey(ValueKey('vault-select-entrada-$i')));
    }
    await tester.pump();
    // La selección reemplaza la cabecera.
    expect(find.byKey(const ValueKey('vault-add-open')), findsNothing);
    expect(find.text('8 elegidas'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('vault-remove-selected')));
    await tester.pumpAndSettle();
    expect(find.text('y 2 más'), findsOneWidget);
    expect(find.text('entrada-6'), findsWidgets);
    await tester.tap(find.byKey(const ValueKey('remove-cancel')));
    await tester.pumpAndSettle();
    expect(api.calls.contains('vault_remove'), isFalse);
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
    await goToSection(tester, 'Bóveda');
    await tester.tap(find.byKey(const ValueKey('vault-add-empty')));
    await tester.pumpAndSettle();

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

  testWidgets('con ancho angosto hay barra inferior y con ancho el riel', (
    tester,
  ) async {
    final controller = CsignController(api: FakeAgentApi());
    addTearDown(controller.dispose);
    await pumpHome(tester, controller, size: const Size(600, 720));
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(find.byType(NavigationRail), findsNothing);
    await disposeHome(tester);

    await pumpHome(tester, controller, size: const Size(1100, 720));
    expect(find.byType(NavigationRail), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
    // Los mismos tres destinos, en el mismo orden.
    final labels = tester
        .widgetList<Text>(
          find.descendant(
            of: find.byType(NavigationRail),
            matching: find.byType(Text),
          ),
        )
        .map((text) => text.data)
        .toList();
    expect(
      labels,
      containsAllInOrder(<String>['Solicitudes', 'Bóveda', 'Este PC']),
    );
    await disposeHome(tester);
  });

  testWidgets('la insignia de Solicitudes cuenta las pendientes', (
    tester,
  ) async {
    final controller = CsignController(api: FakeAgentApi());
    addTearDown(controller.dispose);
    await pumpHome(tester, controller);
    Finder badgeText(String text) => find.descendant(
      of: find.byType(NavigationRail),
      matching: find.text(text),
    );
    expect(badgeText('1'), findsNothing);
    expect(badgeText('2'), findsNothing);

    controller.handleWatchMessage(WatchPendingEvent(pending('a', 'Primera')));
    controller.handleWatchMessage(WatchPendingEvent(pending('b', 'Segunda')));
    controller.closeRequest();
    await tester.pump();
    expect(badgeText('2'), findsOneWidget);

    controller.resolveRequest('a', 'denied');
    await tester.pump();
    expect(badgeText('1'), findsOneWidget);
    await disposeHome(tester);
  });

  testWidgets('Abrir bóveda… de la bandeja va a Bóveda con el PIN a mano', (
    tester,
  ) async {
    final controller = CsignController(api: FakeAgentApi());
    addTearDown(controller.dispose);
    await pumpHome(tester, controller);
    expect(find.byKey(const ValueKey('unlock-pin')), findsNothing);

    controller.showVault();
    await tester.pump();
    await tester.pump();
    final pin = tester.widget<TextField>(
      find.byKey(const ValueKey('unlock-pin')),
    );
    expect(pin.focusNode!.hasFocus, isTrue);
    expect(pin.obscureText, isTrue);
    await disposeHome(tester);
  });

  group('sin hueco a un lado', () {
    /// Espacio libre a cada lado de [finder] dentro del área de contenido.
    (double, double) gaps(WidgetTester tester, Finder finder, double left) {
      final rect = tester.getRect(finder);
      final width =
          tester.view.physicalSize.width / tester.view.devicePixelRatio;
      return (rect.left - left, width - rect.right);
    }

    double contentLeft(WidgetTester tester) {
      final rail = find.byType(NavigationRail);
      return rail.evaluate().isEmpty ? 0 : tester.getRect(rail).right + 1;
    }

    for (final width in <double>[420, 558, 800, 1100, 1920]) {
      testWidgets('ventana de $width', (tester) async {
        tester.view.physicalSize = Size(width, 865);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final controller = CsignController(api: FakeAgentApi());
        addTearDown(controller.dispose);
        await pumpHome(tester, controller, size: Size(width, 865));

        await goToSection(tester, 'Bóveda');
        final card = find.ancestor(
          of: find.byKey(const ValueKey('unlock-pin')),
          matching: find.byType(CsCard),
        );
        var (left, right) = gaps(tester, card, contentLeft(tester));
        expect(left, moreOrLessEquals(right, epsilon: 1));
        if (width <= 558) {
          expect(left, CsSpace.screenPadding);
        }

        await goToSection(tester, 'Este PC');
        final list = find.byType(CsCard).first;
        (left, right) = gaps(tester, list, contentLeft(tester));
        expect(left, moreOrLessEquals(right, epsilon: 1));
        if (width <= 1100) {
          expect(left, CsSpace.screenPadding);
        }
        final title = find.descendant(
          of: find.byType(AppBar),
          matching: find.text('Este PC'),
        );
        expect(
          tester.getRect(title).left,
          moreOrLessEquals(tester.getRect(list).left, epsilon: 1),
        );
        await disposeHome(tester);
      });
    }

    testWidgets('bóveda abierta y solicitud a 1920', (tester) async {
      tester.view.physicalSize = const Size(1920, 865);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final api = FakeAgentApi()
        ..statusValue = const AgentStatus(
          vaultOpen: true,
          remembered: 0,
          saved: <String>[],
        )
        ..entries = <VaultEntry>[
          const VaultEntry(name: 'npm-token', type: inputTypeSecret),
        ];
      final controller = CsignController(api: api);
      addTearDown(controller.dispose);
      controller.handleWatchMessage(WatchStatusEvent(api.statusValue));
      await pumpHome(tester, controller, size: const Size(1920, 865));
      await tester.pump();

      await goToSection(tester, 'Bóveda');
      final card = find.byKey(const ValueKey('vault-entry-npm-token'));
      final (left, right) = gaps(tester, card, contentLeft(tester));
      expect(left, moreOrLessEquals(right, epsilon: 1));
      final cardLeft = tester.getRect(card).left;
      final title = find.descendant(
        of: find.byType(AppBar),
        matching: find.text('Bóveda'),
      );
      expect(
        tester.getRect(title).left,
        moreOrLessEquals(cardLeft, epsilon: 1),
      );
      final header = find.text('Entradas de la bóveda');
      expect(
        tester.getRect(header).left,
        moreOrLessEquals(cardLeft, epsilon: 1),
      );

      controller.handleWatchMessage(WatchPendingEvent(pending('a', 'Uno')));
      controller.openRequest('a');
      await goToSection(tester, 'Solicitudes');
      await tester.pump();
      // El comando y los botones terminan en el mismo borde, y el hueco es
      // igual a los dos lados del detalle.
      final command = tester.getRect(
        find
            .ancestor(
              of: find.byKey(const ValueKey('request-command')),
              matching: find.byType(CsCard),
            )
            .first,
      );
      final approve = tester.getRect(
        find.byKey(const ValueKey('request-approve')),
      );
      final detailLeft = contentLeft(tester) + CsSpace.masterWidth + 1;
      expect(
        command.left - detailLeft,
        moreOrLessEquals(1920 - command.right, epsilon: 1),
      );
      expect(approve.right, moreOrLessEquals(command.right, epsilon: 1));
      await disposeHome(tester);
    });

    testWidgets('la rueda del mouse sirve a los lados del PIN', (tester) async {
      final controller = CsignController(api: FakeAgentApi());
      addTearDown(controller.dispose);
      await pumpHome(tester, controller, size: const Size(700, 320));
      controller.showVault();
      // Al tomar el foco, el campo se desplaza solo hasta quedar a la vista.
      await tester.pumpAndSettle();
      final pin = find.byKey(const ValueKey('unlock-pin'));
      final before = tester.getRect(pin).top;
      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      final pane = tester.getRect(find.byType(CenteredPane));
      final beside = Offset(pane.left + 8, pane.center.dy);
      await tester.sendEventToBinding(mouse.hover(beside));
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, -40)));
      await tester.pump();
      expect(tester.getRect(pin).top, greaterThan(before));
      await disposeHome(tester);
    });
  });
}
