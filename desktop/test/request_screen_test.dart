import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:countersign_desktop/agent/models.dart';
import 'package:countersign_desktop/l10n/l10n.dart';
import 'package:countersign_desktop/state/csign_controller.dart';
import 'package:countersign_desktop/ui/request_screen.dart';
import 'package:countersign_desktop/ui/theme.dart';

import 'support/fake_api.dart';

PendingRequest makeRequest({
  String id = 'sol-1',
  String reason = 'Publicar el paquete',
  String requester = 'claude',
  List<String> command = const <String>['/usr/bin/npm', 'publish'],
  String cwd = '/home/ana/proyecto',
  List<PendingInput> inputs = const <PendingInput>[],
  DateTime? expires,
}) {
  return PendingRequest(
    id: id,
    reason: reason,
    requester: requester,
    command: command,
    cwd: cwd,
    inputs: inputs,
    expires: expires ?? DateTime.now().toUtc().add(const Duration(minutes: 5)),
  );
}

Future<void> pumpRequest(
  WidgetTester tester,
  CsignController controller,
  PendingRequest request, {
  Size? size,
}) async {
  if (size != null) {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
  }
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('es'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      theme: buildCsTheme(Brightness.light),
      home: RequestScreen(controller: controller, request: request),
    ),
  );
  await tester.pump();
}

Future<void> disposeRequest(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

void main() {
  testWidgets('sin datos que pedir no hay columna derecha vacía', (
    tester,
  ) async {
    final controller = CsignController(api: FakeAgentApi());
    addTearDown(controller.dispose);
    final request = makeRequest();
    controller.handleWatchMessage(WatchPendingEvent(request));
    await pumpRequest(tester, controller, request, size: const Size(720, 720));
    final command = tester.getRect(
      find.byKey(const ValueKey('request-command')),
    );
    final approve = tester.getTopLeft(
      find.byKey(const ValueKey('request-approve')),
    );
    // Una sola columna: Aprobar queda en la barra inferior, debajo del comando.
    expect(approve.dy, greaterThan(command.bottom));
    await disposeRequest(tester);
  });

  testWidgets('con datos y 640 px o más hay dos columnas; con menos, barra', (
    tester,
  ) async {
    final api = FakeAgentApi();
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);
    final request = makeRequest(
      inputs: const <PendingInput>[
        PendingInput(
          name: 'USUARIO',
          label: 'Usuario',
          type: inputTypeText,
          saved: '',
          fromVault: false,
        ),
      ],
    );
    controller.handleWatchMessage(WatchPendingEvent(request));

    await pumpRequest(tester, controller, request, size: const Size(720, 720));
    var approve = tester.getTopLeft(
      find.byKey(const ValueKey('request-approve')),
    );
    var command = tester.getTopLeft(
      find.byKey(const ValueKey('request-command')),
    );
    // Aprobar queda en la columna derecha (320 px), a la derecha del comando.
    expect(approve.dx, greaterThan(720 - 320));
    expect(command.dx, lessThan(720 - 320));
    await disposeRequest(tester);

    await pumpRequest(tester, controller, request, size: const Size(600, 720));
    approve = tester.getTopLeft(find.byKey(const ValueKey('request-approve')));
    command = tester.getTopLeft(find.byKey(const ValueKey('request-command')));
    // En angosto Aprobar va en la barra inferior, debajo del comando.
    expect(approve.dy, greaterThan(command.dy));
    expect(approve.dx, greaterThan(600 / 2));
    await disposeRequest(tester);
  });

  testWidgets('muestra la solicitud, usa fromVault y aprueba con valores', (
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
    final request = makeRequest(
      inputs: const <PendingInput>[
        PendingInput(
          name: 'NPM_TOKEN',
          label: 'Token de npm',
          type: inputTypeSecret,
          saved: 'npm-token',
          fromVault: true,
        ),
        PendingInput(
          name: 'USUARIO',
          label: 'Usuario',
          type: inputTypeText,
          saved: '',
          fromVault: false,
        ),
        PendingInput(
          name: 'CLAVE',
          label: 'Clave',
          type: inputTypeSecret,
          saved: '',
          fromVault: false,
        ),
      ],
    );
    controller.handleWatchMessage(WatchPendingEvent(request));
    await pumpRequest(tester, controller, request);

    expect(find.text('Publicar el paquete'), findsOneWidget);
    expect(find.text('claude'), findsOneWidget);
    expect(find.text('/usr/bin/npm publish'), findsOneWidget);
    expect(find.text('/home/ana/proyecto'), findsOneWidget);
    expect(find.text('Se usará «npm-token» de la bóveda'), findsOneWidget);
    expect(find.byKey(const ValueKey('input-NPM_TOKEN')), findsNothing);
    expect(find.textContaining('Vence en '), findsOneWidget);

    final usuario = tester.widget<TextField>(
      find.byKey(const ValueKey('input-USUARIO')),
    );
    final clave = tester.widget<TextField>(
      find.byKey(const ValueKey('input-CLAVE')),
    );
    expect(usuario.obscureText, isFalse);
    expect(clave.obscureText, isTrue);

    var approve = tester.widget<FilledButton>(
      find.byKey(const ValueKey('request-approve')),
    );
    expect(approve.onPressed, isNull);

    await tester.enterText(find.byKey(const ValueKey('input-USUARIO')), 'ana');
    await tester.enterText(find.byKey(const ValueKey('input-CLAVE')), 's3cret');
    await tester.pump();
    approve = tester.widget<FilledButton>(
      find.byKey(const ValueKey('request-approve')),
    );
    expect(approve.onPressed, isNotNull);

    await tester.tap(find.byKey(const ValueKey('request-approve')));
    await tester.pump();
    await tester.pump();

    expect(api.lastDecideId, 'sol-1');
    expect(api.lastApproved, isTrue);
    expect(api.lastValues, <String>['', 'ana', 's3cret']);
    expect(find.text('Solicitud aprobada'), findsOneWidget);
    expect(controller.outcomeFor('sol-1'), 'approved');

    await tester.tap(find.byKey(const ValueKey('request-close')));
    await tester.pump();
    expect(controller.activeRequest, isNull);
    await disposeRequest(tester);
  });

  testWidgets('el reenvío con fromVault actualiza la pantalla abierta', (
    tester,
  ) async {
    final api = FakeAgentApi();
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);
    PendingRequest withVault(bool fromVault) => makeRequest(
      inputs: <PendingInput>[
        PendingInput(
          name: 'NPM_TOKEN',
          label: 'Token de npm',
          type: inputTypeSecret,
          saved: 'npm-token',
          fromVault: fromVault,
        ),
      ],
    );
    final first = withVault(false);
    controller.handleWatchMessage(WatchPendingEvent(first));
    await pumpRequest(tester, controller, first);
    expect(find.byKey(const ValueKey('input-NPM_TOKEN')), findsOneWidget);
    expect(find.text('Se usará «npm-token» de la bóveda'), findsNothing);
    await tester.enterText(
      find.byKey(const ValueKey('input-NPM_TOKEN')),
      'valor-viejo',
    );
    await tester.pump();

    // Se abrió la bóveda: el agente reenvía la solicitud con fromVault.
    controller.handleWatchMessage(WatchPendingEvent(withVault(true)));
    await tester.pump();
    expect(find.byKey(const ValueKey('input-NPM_TOKEN')), findsNothing);
    expect(find.text('Se usará «npm-token» de la bóveda'), findsOneWidget);

    // Y al revés, si se quita de la bóveda vuelve a pedir el valor, vacío.
    controller.handleWatchMessage(WatchPendingEvent(withVault(false)));
    await tester.pump();
    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('input-NPM_TOKEN')),
    );
    expect(field.controller!.text, isEmpty);
    final approve = tester.widget<FilledButton>(
      find.byKey(const ValueKey('request-approve')),
    );
    expect(approve.onPressed, isNull);
    await disposeRequest(tester);
  });

  testWidgets('con la bóveda cerrada pide el PIN en la misma pantalla', (
    tester,
  ) async {
    final api = FakeAgentApi();
    api.statusValue = const AgentStatus(
      vaultOpen: false,
      remembered: 0,
      saved: <String>[],
    );
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);
    final request = makeRequest(id: 'sol-2');
    controller.handleWatchMessage(WatchPendingEvent(request));
    await pumpRequest(tester, controller, request);

    expect(find.byKey(const ValueKey('vault-closed-hint')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('request-approve')));
    await tester.pump();
    expect(find.text('Abre la bóveda para aprobar'), findsOneWidget);
    final pinField = tester.widget<TextField>(
      find.byKey(const ValueKey('request-pin')),
    );
    expect(pinField.obscureText, isTrue);

    api.unlockError = const AgentException('wrong_pin');
    await tester.enterText(find.byKey(const ValueKey('request-pin')), '654321');
    await tester.tap(find.byKey(const ValueKey('pin-approve')));
    await tester.pump();
    await tester.pump();

    expect(api.lastPin, '654321');
    expect(find.text('PIN incorrecto.'), findsOneWidget);
    expect(api.calls.contains('gui_decide'), isFalse);
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('request-pin')))
          .controller!
          .text,
      isEmpty,
    );
    expect(find.text('Abre la bóveda para aprobar'), findsOneWidget);

    api.unlockError = null;
    await tester.enterText(find.byKey(const ValueKey('request-pin')), '123456');
    await tester.tap(find.byKey(const ValueKey('pin-approve')));
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(api.lastPin, '123456');
    expect(api.lastApproved, isTrue);
    expect(api.lastValues, isEmpty);
    expect(find.text('Solicitud aprobada'), findsOneWidget);
    expect(controller.outcomeFor('sol-2'), 'approved');
    await disposeRequest(tester);
  });

  testWidgets('rechazar no pide PIN ni bóveda abierta', (tester) async {
    final api = FakeAgentApi();
    api.statusValue = const AgentStatus(
      vaultOpen: false,
      remembered: 0,
      saved: <String>[],
    );
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);
    final request = makeRequest(
      id: 'sol-3',
      inputs: const <PendingInput>[
        PendingInput(
          name: 'CLAVE',
          label: 'Clave',
          type: inputTypeSecret,
          saved: '',
          fromVault: false,
        ),
      ],
    );
    controller.handleWatchMessage(WatchPendingEvent(request));
    await pumpRequest(tester, controller, request);

    await tester.enterText(find.byKey(const ValueKey('input-CLAVE')), 'algo');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('request-deny')));
    await tester.pump();
    await tester.pump();

    expect(api.calls.contains('unlock'), isFalse);
    expect(api.lastDecideId, 'sol-3');
    expect(api.lastApproved, isFalse);
    expect(api.lastValues, <String>['']);
    expect(find.text('Solicitud rechazada'), findsOneWidget);
    expect(find.text('No se envió ningún valor al agente.'), findsOneWidget);
    expect(controller.outcomeFor('sol-3'), 'denied');
    await disposeRequest(tester);
  });

  testWidgets('una resolución externa (celular) cambia a resultado', (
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
    final request = makeRequest(
      id: 'sol-4',
      inputs: const <PendingInput>[
        PendingInput(
          name: 'USUARIO',
          label: 'Usuario',
          type: inputTypeText,
          saved: '',
          fromVault: false,
        ),
      ],
    );
    controller.handleWatchMessage(WatchPendingEvent(request));
    await pumpRequest(tester, controller, request);

    await tester.enterText(
      find.byKey(const ValueKey('input-USUARIO')),
      'borrador',
    );
    await tester.pump();

    controller.handleWatchMessage(
      const WatchResolvedEvent(id: 'sol-4', outcome: 'cancelled'),
    );
    await tester.pump();

    expect(find.text('Solicitud cancelada'), findsOneWidget);
    expect(find.textContaining('celular'), findsOneWidget);
    expect(find.byKey(const ValueKey('input-USUARIO')), findsNothing);
    expect(find.byKey(const ValueKey('request-deny')), findsNothing);
    expect(controller.outcomeFor('sol-4'), 'cancelled');

    await tester.tap(find.byKey(const ValueKey('request-close')));
    await tester.pump();
    expect(controller.activeRequest, isNull);
    await disposeRequest(tester);
  });

  testWidgets('una solicitud vencida muestra que venció', (tester) async {
    final api = FakeAgentApi();
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);
    final request = makeRequest(
      id: 'sol-5',
      expires: DateTime.now().toUtc().subtract(const Duration(seconds: 2)),
    );
    controller.handleWatchMessage(WatchPendingEvent(request));
    await pumpRequest(tester, controller, request);
    await tester.pump();

    expect(find.text('Solicitud vencida'), findsOneWidget);
    expect(controller.outcomeFor('sol-5'), 'expired');
    await disposeRequest(tester);
  });

  testWidgets('si no hay bóveda, unlock no_vault avisa sin aprobar', (
    tester,
  ) async {
    final api = FakeAgentApi();
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);
    final request = makeRequest(id: 'sol-6');
    controller.handleWatchMessage(WatchPendingEvent(request));
    await pumpRequest(tester, controller, request);

    await tester.tap(find.byKey(const ValueKey('request-approve')));
    await tester.pump();
    api.unlockError = const AgentException('no_vault');
    await tester.enterText(find.byKey(const ValueKey('request-pin')), '123456');
    await tester.tap(find.byKey(const ValueKey('pin-approve')));
    await tester.pump();
    await tester.pump();

    expect(
      find.text(
        'No hay bóveda en este PC. Créala desde la pantalla principal.',
      ),
      findsOneWidget,
    );
    expect(api.calls.contains('gui_decide'), isFalse);
    expect(controller.outcomeFor('sol-6'), isNull);
    expect(find.text('Abre la bóveda para aprobar'), findsOneWidget);
    await disposeRequest(tester);
  });

  testWidgets('cancelar el PIN vuelve a los botones sin enviar nada', (
    tester,
  ) async {
    final api = FakeAgentApi();
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);
    final request = makeRequest(id: 'sol-7');
    controller.handleWatchMessage(WatchPendingEvent(request));
    await pumpRequest(tester, controller, request);

    await tester.tap(find.byKey(const ValueKey('request-approve')));
    await tester.pump();
    await tester.enterText(find.byKey(const ValueKey('request-pin')), '123456');
    await tester.tap(find.byKey(const ValueKey('pin-cancel')));
    await tester.pump();

    expect(find.text('Abre la bóveda para aprobar'), findsNothing);
    expect(find.byKey(const ValueKey('request-approve')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('request-approve')));
    await tester.pump();
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('request-pin')))
          .controller!
          .text,
      isEmpty,
    );
    expect(api.calls.contains('unlock'), isFalse);
    expect(api.calls.contains('gui_decide'), isFalse);
    await disposeRequest(tester);
  });
}
