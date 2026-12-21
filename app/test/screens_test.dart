import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:countersign/l10n/l10n.dart';
import 'package:countersign/app.dart';
import 'package:countersign/protocol/protocol.dart';
import 'package:countersign/services/push_service.dart';
import 'package:countersign/services/security_service.dart';
import 'package:countersign/services/worker_client.dart';
import 'package:countersign/state/app_controller.dart';
import 'package:countersign/state/stored_state.dart';
import 'package:countersign/ui/common.dart' show UntrustedText;
import 'package:countersign/ui/credentials_screen.dart';
import 'package:countersign/ui/home_screen.dart';
import 'package:countersign/ui/pair_screen.dart';
import 'package:countersign/ui/request_screen.dart';
import 'package:countersign/ui/settings_screen.dart';
import 'package:countersign/ui/theme.dart';

import 'support/fakes.dart';

const int baseNow = 1800000000;

DateTime clockFrom(int seconds) =>
    DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);

class ScreenHarness {
  ScreenHarness({
    required this.security,
    required this.worker,
    required this.push,
    required this.clock,
    required this.controller,
  });

  final FakeSecurityService security;
  final FakeWorkerClient worker;
  final FakePushService push;
  final FakeClock clock;
  final AppController controller;
}

Future<ScreenHarness> makeHarness({
  List<StoredPairing>? pairings,
  List<PendingPairing>? pendingPairings,
  List<StoredPendingResponse>? pendingResponses,
  bool preload = true,
  int nowSeconds = baseNow,
  List<RequestEnvelope>? envelopes,
  bool initialize = true,
  Duration retryBaseDelay = const Duration(seconds: 2),
  Duration retryMaxDelay = const Duration(seconds: 30),
  bool failRead = false,
}) async {
  final security = FakeSecurityService()..failRead = failRead;
  final worker = FakeWorkerClient();
  final push = FakePushService();
  final clock = FakeClock(clockFrom(nowSeconds));
  if (preload) {
    security.storage['csign_state_v1'] = encodeStoredState(
      StoredState(
        pairings: pairings ?? <StoredPairing>[testStoredPairing()],
        pendingPairings: pendingPairings,
        pendingResponses: pendingResponses,
        answered: AnsweredIds(),
      ),
    );
  }
  if (envelopes != null) {
    worker.envelopesByMailbox[testMailbox] = envelopes;
  }
  final controller = AppController(
    security: security,
    worker: worker,
    push: push,
    clock: clock.call,
    pollInterval: const Duration(hours: 1),
    allowLocalHttp: true,
    retryBaseDelay: retryBaseDelay,
    retryMaxDelay: retryMaxDelay,
  );
  if (initialize) {
    await controller.initialize();
  }
  return ScreenHarness(
    security: security,
    worker: worker,
    push: push,
    clock: clock,
    controller: controller,
  );
}

Future<RequestEnvelope> makeEnvelope({required RequestPayload payload}) async {
  final keys = await testKeys();
  return sealRequest(
    keys: keys,
    pcSeed: b64Decode(testPcSeed),
    mailbox: testMailbox,
    payload: payload,
  );
}

StoredCredential credentialFor({
  required String name,
  required String value,
  int savedAt = baseNow - 500,
  String type = inputTypeSecret,
  int? lastUsedAt,
  String? lastUsedProgram,
  List<CredentialPair> pairs = const <CredentialPair>[],
}) {
  return StoredCredential(
    name: name,
    cipher: fakeCipherFor(testMailbox, name, value),
    savedAt: savedAt,
    type: type,
    lastUsedAt: lastUsedAt,
    lastUsedProgram: lastUsedProgram,
    pairs: pairs,
  );
}

void useVectorSigner(FakeSecurityService security) {
  security.onComplete = (data) async =>
      SignOutcome.success(await signWithVectorPhoneKey(data));
}

void setViewport(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> pumpApp(WidgetTester tester, AppController controller) async {
  tester.platformDispatcher.localesTestValue = const <Locale>[Locale('es')];
  addTearDown(tester.platformDispatcher.clearLocalesTestValue);
  await tester.pumpWidget(CountersignApp(controller: controller));
  await tester.pump();
  await tester.pumpAndSettle();
}

Future<void> pumpScreen(
  WidgetTester tester,
  Widget home, {
  Brightness brightness = Brightness.light,
  double textScale = 1.0,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildCsTheme(brightness),
      locale: const Locale('es'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: home,
    ),
  );
  await tester.pump();
  await tester.pumpAndSettle();
}

Future<void> cleanup(WidgetTester tester, AppController controller) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
  controller.dispose();
}

Iterable<String> renderedTexts(WidgetTester tester) {
  final out = <String>[];
  for (final widget in tester.widgetList<Text>(find.byType(Text))) {
    if (widget.data != null) {
      out.add(widget.data!);
    }
    if (widget.textSpan != null) {
      out.add(widget.textSpan!.toPlainText());
    }
  }
  return out;
}

void expectNoRawControls(WidgetTester tester) {
  const forbidden = <String>[
    '\u0000',
    '\u0007',
    '\u0009',
    '\u000A',
    '\u000D',
    '\u202E',
    '\u202A',
    '\u200F',
    '\u200E',
  ];
  for (final text in renderedTexts(tester)) {
    for (final char in forbidden) {
      expect(text.contains(char), isFalse, reason: 'texto con control: $text');
    }
  }
}

void backgroundApp(WidgetTester tester) {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
}

void foregroundApp(WidgetTester tester) {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
}

String makeQr({
  String workerUrl = testWorkerUrl,
  String mailbox = testMailbox,
  String commit = testPairingCommit,
}) {
  return testPairingQr(workerUrl: workerUrl, mailbox: mailbox, commit: commit);
}

Future<void> scrollAndTap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

/// Abre el menú ⋮ del PC de prueba y elige "Desemparejar".
Future<void> openUnpair(WidgetTester tester) async {
  await scrollAndTap(
    tester,
    find.byKey(ValueKey('pc-menu-${testStoredPairing().mailbox}')),
  );
  await tester.tap(
    find.byKey(ValueKey('unpair-${testStoredPairing().mailbox}')),
  );
  await tester.pumpAndSettle();
}

Future<void> pumpRequest(WidgetTester tester, ScreenHarness h) async {
  await pumpScreen(
    tester,
    RequestScreen(
      controller: h.controller,
      request: h.controller.pending.single,
    ),
  );
}

void main() {
  testWidgets('Inicio vacío, con PC sin solicitudes y sin conexión', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final empty = await makeHarness(preload: false);
    await pumpApp(tester, empty.controller);
    expect(find.text('Empareja tu PC'), findsOneWidget);
    expect(find.byKey(const ValueKey('empty-pair-button')), findsOneWidget);
    expect(find.byKey(const ValueKey('nav-solicitudes')), findsOneWidget);
    expect(find.byKey(const ValueKey('nav-credenciales')), findsOneWidget);
    expect(find.byKey(const ValueKey('nav-ajustes')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await cleanup(tester, empty.controller);

    final paired = await makeHarness();
    await pumpApp(tester, paired.controller);
    expect(find.text('Nada por responder'), findsOneWidget);
    expect(find.textContaining('Última conexión'), findsOneWidget);
    await cleanup(tester, paired.controller);

    final offline = await makeHarness();
    offline.worker.offline = true;
    await offline.controller.refresh();
    await pumpApp(tester, offline.controller);
    expect(find.text('Sin conexión. Reintentando.'), findsOneWidget);
    await cleanup(tester, offline.controller);
  });

  testWidgets('Inicio pide permitir avisos a pantalla completa', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final allowed = await makeHarness();
    await pumpApp(tester, allowed.controller);
    expect(find.byKey(const ValueKey('full-screen-card')), findsNothing);
    await cleanup(tester, allowed.controller);

    final empty = await makeHarness(preload: false);
    empty.push.fullScreen = false;
    await pumpApp(tester, empty.controller);
    expect(find.byKey(const ValueKey('full-screen-card')), findsNothing);
    await cleanup(tester, empty.controller);

    final denied = await makeHarness();
    denied.push
      ..fullScreen = false
      ..grantOnRequest = false;
    await pumpApp(tester, denied.controller);
    expect(find.text('Avisos a pantalla completa'), findsOneWidget);
    await tester.tap(find.text('Permitir'));
    await tester.pumpAndSettle();
    expect(denied.push.fullScreenRequests, 1);
    expect(find.byKey(const ValueKey('full-screen-card')), findsOneWidget);

    denied.push.grantOnRequest = true;
    await tester.tap(find.text('Permitir'));
    await tester.pumpAndSettle();
    expect(denied.push.fullScreenRequests, 2);
    expect(find.byKey(const ValueKey('full-screen-card')), findsNothing);
    await cleanup(tester, denied.controller);
  });

  testWidgets(
    'Inicio muestra cuenta regresiva, desliza y vuelve a actualizar',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        createdAt: baseNow,
        expiresAt: baseNow + 125,
      );
      final envelope = await makeEnvelope(payload: payload);
      final h = await makeHarness(envelopes: [envelope]);
      await pumpApp(tester, h.controller);
      expect(find.text('1 por responder'), findsOneWidget);
      expect(find.textContaining('NPM_TOKEN'), findsNothing);
      expect(find.text('Pide 1 secreto'), findsOneWidget);
      expect(find.text('Vence en 2:05'), findsOneWidget);

      h.clock.advance(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Vence en 2:00'), findsOneWidget);

      final beforePull = h.worker.getRequestsCalls;
      await tester.fling(find.byType(ListView), const Offset(0, 300), 1000);
      await tester.pumpAndSettle();
      expect(h.worker.getRequestsCalls, greaterThan(beforePull));

      final beforeResume = h.worker.getRequestsCalls;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(h.worker.getRequestsCalls, greaterThan(beforeResume));
      await cleanup(tester, h.controller);
    },
  );

  testWidgets('Solicitud escapa texto ajeno y señala el argumento invisible', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final payload = await testPayload(
      requester: 'cl\u0007aude',
      host: 'pc\u202E',
      reason: 'publicar <paquete> \u0007 y \u202Etrampa',
      command: const [
        '/usr/bin/find',
        '/home/ana/demo',
        '-type',
        'f',
        '-name',
        '*.log\u202Egol',
        '-print',
      ],
      cwd: '/tmp/dir\u0000x',
      inputs: [testInput(name: 'NPM_TOKEN', label: 'Token de npm', saved: '')],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await makeEnvelope(payload: payload);
    final h = await makeHarness(envelopes: [envelope]);
    useVectorSigner(h.security);
    await pumpApp(tester, h.controller);
    await scrollAndTap(tester, find.textContaining('publicar <paquete>'));
    expect(find.text('Solicitud'), findsOneWidget);
    expect(find.textContaining('cl[U+0007]aude'), findsWidgets);
    expect(find.textContaining('pc[U+202E]'), findsWidgets);
    expect(find.textContaining('publicar <paquete> [U+0007]'), findsOneWidget);
    expect(find.textContaining('/tmp/dir[U+0000]x'), findsOneWidget);
    expect(find.text('Si apruebas, se ejecuta'), findsOneWidget);
    expect(find.text('/usr/bin/find'), findsOneWidget);
    expect(find.byKey(const ValueKey('command-arg-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('command-arg-6')), findsOneWidget);
    expect(find.text('*.log[U+202E]gol'), findsOneWidget);
    expect(find.byKey(const ValueKey('invisible-warning')), findsOneWidget);
    expect(find.text('Está marcado en el argumento 5.'), findsOneWidget);
    expectNoRawControls(tester);
    await cleanup(tester, h.controller);
  });

  testWidgets(
    'Aprobar se bloquea hasta ver todo el comando y completar campos',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        command: const [
          '/usr/bin/find',
          '/home/ana/demo/tmp',
          '-type',
          'f',
          '-name',
          '*.log',
          '-mtime',
          '+30',
          '-not',
          '-path',
          '*/conservar/*',
          '-size',
          '+1M',
          '-print',
          '-delete',
          'extra1',
          'extra2',
          'extra3',
          'extra4',
          'extra5',
          'extra6',
          'extra7',
          'extra8',
          'extra9',
          'extra10',
          'extra11',
          'extra12',
          'extra13',
          'extra14',
          'extra15',
        ],
        inputs: [
          testInput(
            name: 'NPM_TOKEN',
            label: 'Token de npm',
            saved: 'npm-publicar',
          ),
        ],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await makeEnvelope(payload: payload);
      final h = await makeHarness(envelopes: [envelope]);
      await pumpRequest(tester, h);
      FilledButton approve() => tester.widget<FilledButton>(
        find.byKey(const ValueKey('approve-button')),
      );
      expect(approve().onPressed, isNull);
      expect(
        find.textContaining('Desplázate para ver todo el comando'),
        findsOneWidget,
      );

      await tester.enterText(
        find.byKey(const ValueKey('input-field-NPM_TOKEN')),
        'secreto-falso',
      );
      await tester.pump();
      expect(approve().onPressed, isNull);
      expect(find.textContaining('Falta'), findsNothing);

      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, -4000),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Desplázate'), findsNothing);
      expect(approve().onPressed, isNotNull);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets('Campos incompletos explican qué falta', (tester) async {
    setViewport(tester, const Size(412, 915));
    final payload = await testPayload(
      command: const ['true'],
      inputs: [
        testInput(name: 'A', label: 'Primero', type: inputTypeText, saved: ''),
        testInput(name: 'B', label: 'Segundo', type: inputTypeText, saved: ''),
      ],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await makeEnvelope(payload: payload);
    final h = await makeHarness(envelopes: [envelope]);
    await pumpRequest(tester, h);
    expect(find.text('Faltan 2 datos'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('input-field-A')), 'uno');
    await tester.pump();
    expect(find.textContaining('Falta 1 de 2 datos: Segundo'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('input-field-B')), 'dos');
    await tester.pump();
    final approve = tester.widget<FilledButton>(
      find.byKey(const ValueKey('approve-button')),
    );
    expect(approve.onPressed, isNotNull);
    await cleanup(tester, h.controller);
  });

  testWidgets('Par conocido viene elegido; par nuevo no elige nada y avisa', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final known = credentialFor(
      name: 'npm-publicar',
      value: 'valor-guardado-falso',
      pairs: const [
        CredentialPair(program: '/usr/bin/npm', field: 'NPM_TOKEN'),
      ],
    );
    final payloadKnown = await testPayload(
      command: const ['/usr/bin/npm', 'publish'],
      inputs: [testInput(saved: 'npm-publicar')],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final hKnown = await makeHarness(
      pairings: [
        testStoredPairing(credentials: [known]),
      ],
      envelopes: [await makeEnvelope(payload: payloadKnown)],
    );
    await pumpRequest(tester, hKnown);
    expect(find.text('Usar npm-publicar'), findsOneWidget);
    expect(find.byKey(const ValueKey('input-field-NPM_TOKEN')), findsNothing);
    expect(
      find.byKey(const ValueKey('new-pair-warning-NPM_TOKEN')),
      findsNothing,
    );
    expect(
      tester
          .widget<FilledButton>(find.byKey(const ValueKey('approve-button')))
          .onPressed,
      isNotNull,
    );
    expect(find.textContaining('valor-guardado-falso'), findsNothing);
    await cleanup(tester, hKnown.controller);

    final newPair = credentialFor(
      name: 'npm-publicar',
      value: 'valor-guardado-falso',
      lastUsedProgram: '/usr/bin/npm',
      pairs: const [
        CredentialPair(program: '/usr/bin/npm', field: 'NPM_TOKEN'),
      ],
    );
    final payloadNew = await testPayload(
      command: const ['/usr/bin/curl', 'https://example.test'],
      inputs: [testInput(saved: 'npm-publicar')],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final hNew = await makeHarness(
      pairings: [
        testStoredPairing(credentials: [newPair]),
      ],
      envelopes: [await makeEnvelope(payload: payloadNew)],
    );
    await pumpRequest(tester, hNew);
    expect(
      find.byKey(const ValueKey('new-pair-warning-NPM_TOKEN')),
      findsOneWidget,
    );
    expect(
      find.textContaining('npm-publicar nunca se ha usado con /usr/bin/curl'),
      findsOneWidget,
    );
    expect(find.text('Usar npm-publicar con curl'), findsOneWidget);
    expect(find.byKey(const ValueKey('input-field-NPM_TOKEN')), findsNothing);
    final approve = tester.widget<FilledButton>(
      find.byKey(const ValueKey('approve-button')),
    );
    expect(approve.onPressed, isNull);
    await scrollAndTap(
      tester,
      find.byKey(const ValueKey('opt-saved-NPM_TOKEN')),
    );
    final approveAfter = tester.widget<FilledButton>(
      find.byKey(const ValueKey('approve-button')),
    );
    expect(approveAfter.onPressed, isNotNull);
    await cleanup(tester, hNew.controller);
  });

  testWidgets(
    'Credencial inexistente muestra campo vacío y guardar apagado; se puede elegir otra',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final h = await makeHarness(
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpRequest(tester, h);
      final field = find.byKey(const ValueKey('input-field-NPM_TOKEN'));
      expect(field, findsOneWidget);
      expect(tester.widget<TextField>(field).controller?.text, isEmpty);
      final switchFinder = find.descendant(
        of: find.byKey(const ValueKey('save-NPM_TOKEN')),
        matching: find.byType(Switch),
      );
      expect(tester.widget<Switch>(switchFinder).value, isFalse);
      expect(find.textContaining('Usar npm-publicar'), findsNothing);
      await cleanup(tester, h.controller);

      final other = credentialFor(
        name: 'aws-clave',
        value: 'otra-guardada',
        pairs: const [
          CredentialPair(program: '/usr/bin/npm', field: 'NPM_TOKEN'),
        ],
      );
      final h2 = await makeHarness(
        pairings: [
          testStoredPairing(credentials: [other]),
        ],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpRequest(tester, h2);
      expect(
        find.byKey(const ValueKey('opt-cred-NPM_TOKEN-aws-clave')),
        findsOneWidget,
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('opt-cred-NPM_TOKEN-aws-clave')),
      );
      expect(find.textContaining('Usar aws-clave'), findsOneWidget);
      expect(find.byKey(const ValueKey('input-field-NPM_TOKEN')), findsNothing);
      expect(
        tester
            .widget<FilledButton>(find.byKey(const ValueKey('approve-button')))
            .onPressed,
        isNotNull,
      );
      await cleanup(tester, h2.controller);
    },
  );

  testWidgets('Rechazar está disponible desde el inicio y no pide huella', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final payload = await testPayload(
      command: const [
        '/usr/bin/find',
        '/a',
        '/b',
        '/c',
        '/d',
        '/e',
        '/f',
        '/g',
        '/h',
        '/i',
        '/j',
        '/k',
        '/l',
        '/m',
        '/n',
        '/o',
        '/p',
        '/q',
        '/r',
        '/s',
        '/t',
      ],
      inputs: [testInput(saved: 'npm-publicar')],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final h = await makeHarness(
      envelopes: [await makeEnvelope(payload: payload)],
    );
    await pumpRequest(tester, h);
    final deny = tester.widget<OutlinedButton>(
      find.byKey(const ValueKey('deny-button')),
    );
    expect(deny.onPressed, isNotNull);
    expect(
      find.textContaining('Desplázate para ver todo el comando'),
      findsOneWidget,
    );
    await scrollAndTap(tester, find.byKey(const ValueKey('deny-button')));
    expect(h.security.authorizeCalls, 0);
    expect(h.worker.responseCalls.single.response.alg, algHS256);
    expect(find.text('Rechazaste la solicitud'), findsOneWidget);
    await cleanup(tester, h.controller);
  });

  testWidgets('Solicitud sin comando explica que no se puede comprobar', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final payload = await testPayload(
      reason: '¿Borro la rama feature/vieja?',
      command: const [],
      inputs: const [],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final h = await makeHarness(
      envelopes: [await makeEnvelope(payload: payload)],
    );
    useVectorSigner(h.security);
    await pumpRequest(tester, h);
    expect(find.byKey(const ValueKey('no-command-note')), findsOneWidget);
    expect(
      find.textContaining(
        'no puede comprobar qué hará quien dice ser claude después',
      ),
      findsOneWidget,
    );
    expect(find.text('Si apruebas, se ejecuta'), findsNothing);
    final approve = tester.widget<FilledButton>(
      find.byKey(const ValueKey('approve-button')),
    );
    expect(approve.onPressed, isNotNull);
    await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
    expect(find.text('Aprobaste la solicitud'), findsOneWidget);
    expect(
      find.textContaining('Tu respuesta se envió a PC de prueba'),
      findsOneWidget,
    );
    await cleanup(tester, h.controller);
  });

  testWidgets('Vencimiento mientras se escribe borra lo escrito', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final payload = await testPayload(
      inputs: [testInput(saved: 'npm-publicar')],
      createdAt: baseNow,
      expiresAt: baseNow + 3,
    );
    final h = await makeHarness(
      envelopes: [await makeEnvelope(payload: payload)],
    );
    await pumpRequest(tester, h);
    final field = find.byKey(const ValueKey('input-field-NPM_TOKEN'));
    await tester.enterText(field, 'vencido-mientras-escribo');
    h.clock.advance(const Duration(seconds: 4));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('La solicitud venció'), findsOneWidget);
    expect(find.textContaining('Lo que escribiste se borró'), findsOneWidget);
    expect(find.byKey(const ValueKey('input-field-NPM_TOKEN')), findsNothing);
    expect(find.byKey(const ValueKey('approve-button')), findsNothing);
    expect(h.worker.responseCalls, isEmpty);
    for (final text in renderedTexts(tester)) {
      expect(text.contains('vencido-mientras-escribo'), isFalse);
    }
    await cleanup(tester, h.controller);
  });

  testWidgets(
    'Secreto: se muestra solo manteniendo pulsado; guardar apagado por defecto; limpia al enviar/cancelar/fondo',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final h = await makeHarness(
        envelopes: [await makeEnvelope(payload: payload)],
      );
      final completer = Completer<AuthOutcome>();
      h.security.onAuthorize = (_) => completer.future;
      useVectorSigner(h.security);
      await pumpRequest(tester, h);
      final fieldFinder = find.byKey(const ValueKey('input-field-NPM_TOKEN'));
      TextField field() => tester.widget<TextField>(fieldFinder);
      expect(field().obscureText, isTrue);
      expect(field().enableSuggestions, isFalse);
      expect(field().autocorrect, isFalse);
      expect(field().enableIMEPersonalizedLearning, isFalse);
      expect(field().spellCheckConfiguration?.spellCheckEnabled, isFalse);
      expect(field().autofillHints, isNull);
      expect(
        tester
            .widget<Switch>(
              find.descendant(
                of: find.byKey(const ValueKey('save-NPM_TOKEN')),
                matching: find.byType(Switch),
              ),
            )
            .value,
        isFalse,
      );

      await tester.enterText(fieldFinder, 'secreto-falso-1');
      final reveal = find.byKey(const ValueKey('reveal-NPM_TOKEN'));
      expect(tester.getSize(reveal).width, greaterThanOrEqualTo(48));
      final gesture = await tester.startGesture(tester.getCenter(reveal));
      await tester.pump();
      expect(field().obscureText, isFalse);
      await gesture.up();
      await tester.pump();
      expect(field().obscureText, isTrue);

      await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
      expect(h.security.authorizeCalls, 1);
      // No se vacía al pulsar Aprobar: se limpia cuando la respuesta se envía.
      expect(field().controller?.text, 'secreto-falso-1');
      final data = h.security.completeInputs;
      expect(data, isEmpty);
      completer.complete(const AuthOutcome.success());
      await tester.pumpAndSettle();
      expect(find.text('Aprobaste la solicitud'), findsOneWidget);
      expect(fieldFinder, findsNothing);
      expect(h.worker.responseCalls, hasLength(1));
      for (final text in renderedTexts(tester)) {
        expect(text.contains('secreto-falso-1'), isFalse);
      }
      await cleanup(tester, h.controller);

      // Cancelar huella conserva lo escrito; salir 60 s o más lo borra.
      final h2 = await makeHarness(
        envelopes: [await makeEnvelope(payload: payload)],
      );
      h2.security.onAuthorize = (_) async =>
          const AuthOutcome.failure('cancelled');
      await pumpRequest(tester, h2);
      await tester.enterText(fieldFinder, 'secreto-cancelado');
      await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
      expect(find.textContaining('Aprobación cancelada'), findsOneWidget);
      expect(field().controller?.text, 'secreto-cancelado');
      expect(h2.worker.responseCalls, isEmpty);

      await tester.enterText(fieldFinder, 'secreto-fondo');
      backgroundApp(tester);
      await tester.pump();
      expect(field().controller?.text, 'secreto-fondo');
      await tester.pump(const Duration(seconds: 61));
      expect(field().controller?.text, isEmpty);
      foregroundApp(tester);
      await tester.pumpAndSettle();
      await cleanup(tester, h2.controller);
    },
  );

  testWidgets(
    'Huella no disponible, ya respondida, sin conexión y huellas cambiadas',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await makeEnvelope(payload: payload);

      final unavailable = await makeHarness(envelopes: [envelope]);
      unavailable.security.biometric = BiometricAvailability.unavailable;
      await unavailable.controller.checkSecurityStatus();
      await pumpRequest(tester, unavailable);
      expect(find.text('Huella no disponible'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.byKey(const ValueKey('approve-button')))
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<OutlinedButton>(find.byKey(const ValueKey('deny-button')))
            .onPressed,
        isNotNull,
      );
      await scrollAndTap(tester, find.byKey(const ValueKey('deny-button')));
      expect(unavailable.security.authorizeCalls, 0);
      expect(find.text('Rechazaste la solicitud'), findsOneWidget);
      await cleanup(tester, unavailable.controller);

      final answered = await makeHarness(envelopes: [envelope]);
      useVectorSigner(answered.security);
      answered.worker.uploadResult = ResponseUploadResult.alreadyAnswered;
      await pumpRequest(tester, answered);
      await tester.enterText(
        find.byKey(const ValueKey('input-field-NPM_TOKEN')),
        'secreto',
      );
      await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
      expect(find.text('Aprobaste la solicitud'), findsOneWidget);
      expect(answered.controller.isAnswered(testMailbox, payload.id), isTrue);
      expect(
        answered.controller.finalStateFor(testMailbox, payload.id),
        RequestFinalState.approved,
      );
      await cleanup(tester, answered.controller);

      final offline = await makeHarness(envelopes: [envelope]);
      final pending = offline.controller.pending.single;
      offline.worker.offline = true;
      await offline.controller.refresh();
      expect(offline.controller.offline, isTrue);
      await pumpScreen(
        tester,
        RequestScreen(controller: offline.controller, request: pending),
      );
      expect(find.text('Sin conexión. Reintentando.'), findsOneWidget);
      expect(
        find.text('Podrás responder cuando vuelva la conexión.'),
        findsOneWidget,
      );
      expect(
        tester
            .widget<FilledButton>(find.byKey(const ValueKey('approve-button')))
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<OutlinedButton>(find.byKey(const ValueKey('deny-button')))
            .onPressed,
        isNull,
      );
      await cleanup(tester, offline.controller);

      final changed = await makeHarness(envelopes: [envelope]);
      changed.security.onAuthorize = (_) async =>
          const AuthOutcome.failure('changed');
      await pumpRequest(tester, changed);
      await tester.enterText(
        find.byKey(const ValueKey('input-field-NPM_TOKEN')),
        'secreto',
      );
      await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
      expect(changed.controller.requiresRepair, isTrue);
      expect(
        find.text('Cambiaron las huellas de este celular'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('repair-pair-button')), findsOneWidget);
      await cleanup(tester, changed.controller);
    },
  );

  testWidgets(
    'Credenciales: lista sin valores, agregar, reemplazar, renombrar y borrar',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final credential = credentialFor(
        name: 'npm-publicar',
        value: 'valor-super-secreto-falso',
        savedAt: baseNow - 86400 * 2,
        lastUsedAt: baseNow - 100,
        lastUsedProgram: '/usr/bin/npm',
        pairs: const [
          CredentialPair(program: '/usr/bin/npm', field: 'NPM_TOKEN'),
        ],
      );
      final h = await makeHarness(
        pairings: [
          testStoredPairing(credentials: [credential]),
        ],
      );
      await pumpApp(tester, h.controller);
      await tester.tap(find.byKey(const ValueKey('nav-credenciales')));
      await tester.pumpAndSettle();
      expect(find.text('Credenciales'), findsWidgets);
      expect(find.text('npm-publicar'), findsOneWidget);
      expect(find.textContaining('· guardada'), findsOneWidget);
      expect(find.textContaining('Usada'), findsOneWidget);
      for (final text in renderedTexts(tester)) {
        expect(text.contains('valor-super-secreto-falso'), isFalse);
      }

      // Agregar
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('add-credential-action')),
      );
      await tester.enterText(
        find.byKey(const ValueKey('credential-name-field')),
        'aws-clave',
      );
      await tester.enterText(
        find.byKey(const ValueKey('credential-value-field')),
        'valor-aws-falso',
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('save-credential-button')),
      );
      expect(h.controller.credentialsFor(testMailbox), hasLength(2));
      expect(find.text('aws-clave'), findsOneWidget);
      for (final text in renderedTexts(tester)) {
        expect(text.contains('valor-aws-falso'), isFalse);
      }

      // Reemplazar
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('credential-menu-$testMailbox-npm-publicar')),
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('credential-replace-option')),
      );
      await tester.enterText(
        find.byKey(const ValueKey('credential-value-field')),
        'valor-reemplazado',
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('save-credential-button')),
      );
      expect(h.security.encryptCalls, 2);

      // Renombrar
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('credential-menu-$testMailbox-aws-clave')),
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('credential-rename-option')),
      );
      await tester.enterText(
        find.byKey(const ValueKey('rename-credential-field')),
        'aws-otra',
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('confirm-rename-credential-button')),
      );
      expect(
        h.controller.credentialsFor(testMailbox).map((c) => c.name),
        containsAll(['npm-publicar', 'aws-otra']),
      );
      expect(h.security.reencryptCalls, 1);

      // Borrar
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('credential-menu-$testMailbox-aws-otra')),
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('credential-delete-option')),
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('confirm-delete-credential-button')),
      );
      expect(h.controller.credentialsFor(testMailbox).map((c) => c.name), [
        'npm-publicar',
      ]);
      expect(find.text('Credencial borrada.'), findsOneWidget);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'Emparejar: código, Ya lo escribí comprueba 401/200 y Cancelar borra con pairToken',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final h = await makeHarness(preload: false);
      h.worker.reveal = testReveal(pcName: 'pc de prueba ñ');
      var currentQr = makeQr();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildCsTheme(Brightness.light),
          locale: const Locale('es'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Builder(
            builder: (context) => Center(
              child: ElevatedButton(
                key: const ValueKey('open-pair'),
                onPressed: () => Navigator.of(context).push<void>(
                  MaterialPageRoute<void>(
                    builder: (_) => PairScreen(
                      controller: h.controller,
                      scannerBuilder: (context, onDetected) => ElevatedButton(
                        key: const ValueKey('fake-scan'),
                        onPressed: () => onDetected(currentQr),
                        child: const Text('Escanear QR'),
                      ),
                    ),
                  ),
                ),
                child: const Text('Abrir emparejar'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('open-pair')));
      await tester.pumpAndSettle();
      await scrollAndTap(tester, find.byKey(const ValueKey('fake-scan')));
      expect(find.text('Escribe este código en el PC'), findsOneWidget);
      expect(find.byKey(const ValueKey('pairing-sas')), findsOneWidget);
      expect(find.textContaining('pc de prueba ñ'), findsWidgets);
      expect(find.text('Cancelar'), findsOneWidget);
      expect(find.text('Ya lo escribí'), findsOneWidget);
      expect(h.controller.pairings, isEmpty);
      expect(h.controller.pendingPairings, hasLength(1));

      h.worker.requestError = const WorkerException(
        WorkerErrorKind.unauthorized,
        statusCode: 401,
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('pair-confirmed-button')),
      );
      expect(
        find.text(
          'El PC todavía no confirma. Revisa que escribiste el código.',
        ),
        findsOneWidget,
      );
      expect(h.controller.pairings, isEmpty);
      expect(h.controller.pendingPairings, hasLength(1));

      h.worker.requestError = null;
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('pair-confirmed-button')),
      );
      expect(find.text('Abrir emparejar'), findsOneWidget);
      expect(h.controller.pairings, hasLength(1));
      expect(h.controller.pendingPairings, isEmpty);

      // Cancelar otra vez: borra el buzón con pairToken y lo pendiente.
      final pendingToken =
          (await h.controller.pairings.single.deriveKeys()).phoneToken;
      currentQr = makeQr(mailbox: 'ECESExQVFhcYGRobHB0eHw');
      await tester.tap(find.byKey(const ValueKey('open-pair')));
      await tester.pumpAndSettle();
      await scrollAndTap(tester, find.byKey(const ValueKey('fake-scan')));
      expect(h.controller.pendingPairings, hasLength(1));
      final secondToken = h.controller.pendingPairings.single.pairToken;
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('pair-no-match-button')),
      );
      expect(h.controller.pendingPairings, isEmpty);
      expect(h.controller.pairings, hasLength(1));
      expect(h.worker.deletedMailboxes.last, 'ECESExQVFhcYGRobHB0eHw');
      expect(h.worker.deletedTokens.last, secondToken);
      expect(h.worker.deletedTokens.last, isNot(pendingToken));
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'Emparejar muestra error claro si el compromiso revelado no coincide',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final h = await makeHarness(preload: false);
      h.worker.reveal = testReveal(pcName: 'PC\u202Efalso');
      await pumpScreen(
        tester,
        PairScreen(
          controller: h.controller,
          scannerBuilder: (context, onDetected) => ElevatedButton(
            key: const ValueKey('fake-scan'),
            onPressed: () => onDetected(makeQr()),
            child: const Text('Escanear QR'),
          ),
        ),
      );
      await scrollAndTap(tester, find.byKey(const ValueKey('fake-scan')));
      expect(
        find.textContaining('no coincide con el código QR'),
        findsOneWidget,
      );
      expect(h.controller.pendingPairings, isEmpty);
      expect(h.worker.deletedMailboxes, [testMailbox]);
      expect(h.security.deleteKeyCalls, 1);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets('Emparejar rechaza QR inválido, vencido y falta de hardware', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final h = await makeHarness(preload: false);
    var currentQr = 'no-es-un-qr';
    await tester.pumpWidget(
      MaterialApp(
        theme: buildCsTheme(Brightness.light),
        locale: const Locale('es'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: PairScreen(
          controller: h.controller,
          scannerBuilder: (context, onDetected) => ElevatedButton(
            key: const ValueKey('fake-scan'),
            onPressed: () => onDetected(currentQr),
            child: const Text('Escanear QR'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await scrollAndTap(tester, find.byKey(const ValueKey('fake-scan')));
    expect(find.textContaining('El código QR no es válido'), findsOneWidget);
    expect(find.text('Intentar de nuevo'), findsOneWidget);

    h.worker.pairError = const WorkerException(
      WorkerErrorKind.gone,
      statusCode: 410,
    );
    currentQr = makeQr();
    await scrollAndTap(tester, find.text('Intentar de nuevo'));
    await scrollAndTap(tester, find.byKey(const ValueKey('fake-scan')));
    expect(find.textContaining('El código QR venció'), findsOneWidget);
    expect(h.controller.pairings, isEmpty);

    h.worker.pairError = null;
    h.security.hardwareSupported = false;
    await scrollAndTap(tester, find.text('Intentar de nuevo'));
    await scrollAndTap(tester, find.byKey(const ValueKey('fake-scan')));
    expect(find.textContaining('clave protegida por hardware'), findsOneWidget);
    expect(h.worker.pairingCalls, isEmpty);
    await cleanup(tester, h.controller);
  });

  testWidgets('PC desempareja con confirmación', (tester) async {
    setViewport(tester, const Size(412, 915));
    final h = await makeHarness();
    await pumpApp(tester, h.controller);
    await tester.tap(find.byKey(const ValueKey('nav-ajustes')));
    await tester.pumpAndSettle();
    expect(find.text('Ajustes'), findsWidgets);
    expect(find.text('PC de prueba'), findsOneWidget);
    await openUnpair(tester);
    expect(find.text('¿Desemparejar este PC?'), findsOneWidget);
    expect(find.textContaining('credenciales guardadas'), findsOneWidget);
    await scrollAndTap(tester, find.text('Cancelar'));
    expect(h.controller.pairings, hasLength(1));
    expect(h.worker.deleteCalls, 0);

    await openUnpair(tester);
    await scrollAndTap(
      tester,
      find.byKey(const ValueKey('confirm-unpair-button')),
    );
    expect(h.controller.pairings, isEmpty);
    expect(h.worker.deletedMailboxes, [testMailbox]);
    expect(h.security.deleteKeyCalls, 1);
    expect(find.text('No hay PCs emparejados'), findsOneWidget);
    expect(find.text('PC desemparejado.'), findsOneWidget);
    await cleanup(tester, h.controller);
  });

  testWidgets('Ajustes separa PC emparejados y Aplicación, y abre la bóveda', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final h = await makeHarness();
    h.push
      ..fullScreen = false
      ..grantOnRequest = false;
    await pumpApp(tester, h.controller);
    await tester.tap(find.byKey(const ValueKey('nav-ajustes')));
    await tester.pumpAndSettle();
    expect(find.text('PC emparejados'), findsOneWidget);
    expect(find.text('Aplicación'), findsOneWidget);
    // Desemparejar ya no es un botón suelto en la tarjeta.
    expect(
      find.byKey(ValueKey('unpair-${testStoredPairing().mailbox}')),
      findsNothing,
    );
    // Fila fija de avisos a pantalla completa, con su estado y su botón.
    final fullScreenRow = find.byKey(const ValueKey('full-screen-row'));
    await tester.ensureVisible(fullScreenRow);
    await tester.pumpAndSettle();
    expect(fullScreenRow, findsOneWidget);
    expect(find.byKey(const ValueKey('full-screen-allow')), findsOneWidget);
    // La fila de bóveda abre la pantalla de la bóveda de ese PC.
    final vaultRow = find.byKey(
      ValueKey('vault-row-${testStoredPairing().mailbox}'),
    );
    await scrollAndTap(tester, vaultRow);
    expect(find.textContaining('Bóveda de'), findsWidgets);
    await cleanup(tester, h.controller);
  });

  testWidgets('Ajustes muestra "Permitido" cuando los avisos están activos', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final h = await makeHarness();
    await pumpApp(tester, h.controller);
    await tester.tap(find.byKey(const ValueKey('nav-ajustes')));
    await tester.pumpAndSettle();
    final status = find.byKey(const ValueKey('full-screen-status'));
    await tester.ensureVisible(status);
    expect(find.text('Permitido'), findsOneWidget);
    expect(find.byKey(const ValueKey('full-screen-allow')), findsNothing);
    await cleanup(tester, h.controller);
  });

  testWidgets('Barra inferior cuenta las solicitudes por responder', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final none = await makeHarness();
    await pumpApp(tester, none.controller);
    Badge badgeAt(String key) =>
        tester.widget<Badge>(find.byKey(ValueKey(key)));
    expect(badgeAt('nav-requests-badge').isLabelVisible, isFalse);
    await cleanup(tester, none.controller);

    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 125,
    );
    final envelope = await makeEnvelope(payload: payload);
    final one = await makeHarness(envelopes: [envelope]);
    await pumpApp(tester, one.controller);
    final badge = badgeAt('nav-requests-badge');
    expect(badge.isLabelVisible, isTrue);
    expect((badge.label! as Text).data, '1');
    await cleanup(tester, one.controller);
  });

  testWidgets('Ajustes lleva un punto cuando hay un emparejamiento pendiente', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final quiet = await makeHarness();
    await pumpApp(tester, quiet.controller);
    expect(
      tester
          .widget<Badge>(find.byKey(const ValueKey('nav-settings-badge')))
          .isLabelVisible,
      isFalse,
    );
    await cleanup(tester, quiet.controller);

    final h = await makeHarness(
      pendingPairings: [
        PendingPairing(
          mailbox: 'ECESExQVFhcYGRobHB0eHw',
          workerUrl: testWorkerUrl,
          pcName: testPcName,
          pcSigPub: testPcPub,
          root: testRoot,
          pairToken: '7jEbHd_Lz-kfFYiILCb6yeIBYzapG67EwqYJLAkiqJc',
          createdAt: baseNow,
        ),
      ],
    );
    await pumpApp(tester, h.controller);
    expect(
      tester
          .widget<Badge>(find.byKey(const ValueKey('nav-settings-badge')))
          .isLabelVisible,
      isTrue,
    );
    await cleanup(tester, h.controller);
  });

  testWidgets('Con texto grande, aprobar va arriba de rechazar', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await makeEnvelope(payload: payload);
    final h = await makeHarness(envelopes: [envelope]);
    final approve = find.byKey(const ValueKey('approve-button'));
    final deny = find.byKey(const ValueKey('deny-button'));

    await pumpScreen(
      tester,
      RequestScreen(
        controller: h.controller,
        request: h.controller.pending.single,
      ),
    );
    // Tamaño normal: lado a lado, rechazar a la izquierda.
    expect(tester.getTopLeft(deny).dy, tester.getTopLeft(approve).dy);
    expect(tester.getTopLeft(deny).dx, lessThan(tester.getTopLeft(approve).dx));

    await pumpScreen(
      tester,
      RequestScreen(
        controller: h.controller,
        request: h.controller.pending.single,
      ),
      textScale: 2.0,
    );
    // Texto grande: apiladas, la principal arriba.
    expect(tester.getTopLeft(approve).dy, lessThan(tester.getTopLeft(deny).dy));
    await cleanup(tester, h.controller);
  });

  testWidgets('El botón de actualizar de Inicio vuelve a pedir solicitudes', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final h = await makeHarness();
    await pumpApp(tester, h.controller);
    final before = h.worker.getRequestsCalls;
    await tester.tap(find.byKey(const ValueKey('home-refresh')));
    await tester.pumpAndSettle();
    expect(h.worker.getRequestsCalls, greaterThan(before));
    await cleanup(tester, h.controller);
  });

  testWidgets('Notificación de push abre la solicitud', (tester) async {
    setViewport(tester, const Size(412, 915));
    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final h = await makeHarness(
      envelopes: [await makeEnvelope(payload: payload)],
    );
    await pumpApp(tester, h.controller);
    h.push.openedController.add(
      PushTarget(mailbox: testMailbox, requestId: payload.id),
    );
    await tester.pumpAndSettle();
    expect(find.text('Solicitud'), findsOneWidget);
    expect(find.textContaining('pide un dato'), findsOneWidget);
    await cleanup(tester, h.controller);
  });

  testWidgets('Etiquetas de TalkBack y objetivos de 48 dp', (tester) async {
    setViewport(tester, const Size(412, 915));
    final payload = await testPayload(
      inputs: [testInput(saved: '')],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final h = await makeHarness(
      pairings: [
        testStoredPairing(
          credentials: [
            credentialFor(name: 'npm-publicar', value: 'valor-falso'),
          ],
        ),
      ],
      envelopes: [await makeEnvelope(payload: payload)],
    );
    await pumpRequest(tester, h);
    expect(find.byTooltip('Volver'), findsOneWidget);
    final eyeSemantics = tester.widget<Semantics>(
      find
          .ancestor(
            of: find.byKey(const ValueKey('reveal-NPM_TOKEN')),
            matching: find.byType(Semantics),
          )
          .first,
    );
    expect(
      eyeSemantics.properties.label,
      'Mantén pulsado para mostrar el valor',
    );
    for (final key in [
      const ValueKey('approve-button'),
      const ValueKey('deny-button'),
      const ValueKey('reveal-NPM_TOKEN'),
    ]) {
      final size = tester.getSize(find.byKey(key));
      expect(size.width, greaterThanOrEqualTo(48));
      expect(size.height, greaterThanOrEqualTo(48));
    }
    await cleanup(tester, h.controller);

    final credentials = await makeHarness(
      pairings: [
        testStoredPairing(
          credentials: [
            credentialFor(name: 'npm-publicar', value: 'valor-falso'),
          ],
        ),
      ],
    );
    await pumpScreen(
      tester,
      CredentialsScreen(controller: credentials.controller),
    );
    expect(find.byTooltip('Opciones de npm-publicar'), findsOneWidget);
    final menuSize = tester.getSize(
      find.byKey(const ValueKey('credential-menu-$testMailbox-npm-publicar')),
    );
    expect(menuSize.width, greaterThanOrEqualTo(48));
    expect(menuSize.height, greaterThanOrEqualTo(48));
    await cleanup(tester, credentials.controller);
  });

  testWidgets('Todas las pantallas sin desbordes en claro/oscuro al 200 %', (
    tester,
  ) async {
    final payload = await testPayload(
      reason: 'Publicar la versión 1.2.0 con un motivo largo para probar',
      command: const [
        '/usr/bin/npm',
        'publish',
        '--access',
        'public',
        '--tag',
        'latest',
      ],
      inputs: [
        testInput(
          name: 'NPM_TOKEN',
          label: 'Token de npm',
          saved: 'npm-publicar',
        ),
        testInput(
          name: 'NPM_USER',
          label: 'Usuario de npm',
          type: inputTypeText,
          saved: '',
        ),
      ],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await makeEnvelope(payload: payload);
    for (final size in const [Size(412, 915), Size(360, 640)]) {
      for (final brightness in Brightness.values) {
        setViewport(tester, size);
        final h = await makeHarness(
          pairings: [
            testStoredPairing(
              credentials: [
                credentialFor(
                  name: 'npm-publicar',
                  value: 'valor-falso',
                  pairs: const [
                    CredentialPair(program: '/usr/bin/npm', field: 'NPM_TOKEN'),
                  ],
                ),
              ],
            ),
          ],
          envelopes: [envelope],
        );
        await pumpScreen(
          tester,
          RequestScreen(
            controller: h.controller,
            request: h.controller.pending.single,
          ),
          brightness: brightness,
          textScale: 2.0,
        );
        expect(
          tester.takeException(),
          isNull,
          reason: 'solicitud $size $brightness',
        );
        await cleanup(tester, h.controller);

        final home = await makeHarness(envelopes: [envelope]);
        await pumpScreen(
          tester,
          HomeScreen(controller: home.controller),
          brightness: brightness,
          textScale: 2.0,
        );
        expect(
          tester.takeException(),
          isNull,
          reason: 'inicio $size $brightness',
        );
        await cleanup(tester, home.controller);

        final creds = await makeHarness(
          pairings: [
            testStoredPairing(
              credentials: [
                credentialFor(
                  name: 'npm-publicar',
                  value: 'valor-falso',
                  lastUsedAt: baseNow - 10,
                  lastUsedProgram: '/usr/bin/npm',
                ),
              ],
            ),
          ],
        );
        await pumpScreen(
          tester,
          CredentialsScreen(controller: creds.controller),
          brightness: brightness,
          textScale: 2.0,
        );
        expect(
          tester.takeException(),
          isNull,
          reason: 'credenciales $size $brightness',
        );
        await cleanup(tester, creds.controller);

        final pc = await makeHarness();
        await pumpScreen(
          tester,
          SettingsScreen(controller: pc.controller),
          brightness: brightness,
          textScale: 2.0,
        );
        expect(tester.takeException(), isNull, reason: 'pc $size $brightness');
        await cleanup(tester, pc.controller);
      }
    }
  });

  testWidgets('Estados, aviso y emparejar sin desbordes a 360x640 al 200 %', (
    tester,
  ) async {
    for (final brightness in Brightness.values) {
      setViewport(tester, const Size(360, 640));

      final warningPayload = await testPayload(
        command: const ['/usr/bin/curl', 'https://example.test'],
        inputs: [
          testInput(
            name: 'NPM_TOKEN',
            label: 'Token de npm',
            saved: 'npm-publicar',
          ),
          testInput(
            name: 'REGION',
            label: 'Región',
            type: inputTypeText,
            saved: '',
          ),
        ],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final warning = await makeHarness(
        pairings: [
          testStoredPairing(
            credentials: [
              credentialFor(
                name: 'npm-publicar',
                value: 'valor-falso',
                pairs: const [
                  CredentialPair(program: '/usr/bin/npm', field: 'NPM_TOKEN'),
                ],
              ),
            ],
          ),
        ],
        envelopes: [await makeEnvelope(payload: warningPayload)],
      );
      await pumpScreen(
        tester,
        RequestScreen(
          controller: warning.controller,
          request: warning.controller.pending.single,
        ),
        brightness: brightness,
        textScale: 2.0,
      );
      expect(tester.takeException(), isNull, reason: 'aviso $brightness');
      await cleanup(tester, warning.controller);

      final pair = await makeHarness(preload: false);
      pair.worker.reveal = testReveal();
      await pumpScreen(
        tester,
        PairScreen(
          controller: pair.controller,
          scannerBuilder: (context, onDetected) => ElevatedButton(
            onPressed: () => onDetected(makeQr()),
            child: const Text('Escanear'),
          ),
        ),
        brightness: brightness,
        textScale: 2.0,
      );
      await scrollAndTap(tester, find.text('Escanear'));
      expect(find.byKey(const ValueKey('pairing-sas')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'emparejar $brightness');
      await cleanup(tester, pair.controller);

      final basePayload = await testPayload(
        reason: '¿Borro la rama feature/vieja?',
        command: const [],
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final approved = await makeHarness(
        envelopes: [await makeEnvelope(payload: basePayload)],
      );
      useVectorSigner(approved.security);
      await pumpScreen(
        tester,
        RequestScreen(
          controller: approved.controller,
          request: approved.controller.pending.single,
        ),
        brightness: brightness,
        textScale: 2.0,
      );
      await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
      expect(find.text('Aprobaste la solicitud'), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'aprobada $brightness');
      await cleanup(tester, approved.controller);

      final rejected = await makeHarness(
        envelopes: [await makeEnvelope(payload: basePayload)],
      );
      await pumpScreen(
        tester,
        RequestScreen(
          controller: rejected.controller,
          request: rejected.controller.pending.single,
        ),
        brightness: brightness,
        textScale: 2.0,
      );
      await scrollAndTap(tester, find.byKey(const ValueKey('deny-button')));
      expect(find.text('Rechazaste la solicitud'), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'rechazada $brightness');
      await cleanup(tester, rejected.controller);

      final expired = await makeHarness();
      final expiredPayload = await testPayload(
        command: const ['true'],
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 2,
      );
      final expiredEnvelope = await makeEnvelope(payload: expiredPayload);
      expired.worker.envelopesByMailbox[testMailbox] = [expiredEnvelope];
      await expired.controller.refresh();
      await pumpScreen(
        tester,
        RequestScreen(
          controller: expired.controller,
          request: expired.controller.pending.single,
        ),
        brightness: brightness,
        textScale: 2.0,
      );
      expired.clock.advance(const Duration(seconds: 4));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('La solicitud venció'), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'vencida $brightness');
      await cleanup(tester, expired.controller);

      final repair = await makeHarness();
      repair.security.biometric = BiometricAvailability.changed;
      await repair.controller.checkSecurityStatus();
      await pumpScreen(
        tester,
        HomeScreen(controller: repair.controller),
        brightness: brightness,
        textScale: 2.0,
      );
      expect(
        find.text('Cambiaron las huellas de este celular'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull, reason: 'reparar $brightness');
      await cleanup(tester, repair.controller);
    }
  });

  testWidgets(
    'inactive y paused breve durante la huella no alteran valores ni credencial guardada',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await makeEnvelope(payload: payload);
      final h = await makeHarness(envelopes: [envelope]);
      final gate = Completer<AuthOutcome>();
      h.security.onAuthorize = (_) => gate.future;
      useVectorSigner(h.security);
      List<int>? encryptedValue;
      h.security.onEncryptCredential = (value, aad, prompt) async {
        encryptedValue = value.toList();
        return fakeEncode(value, aad);
      };
      final pending = h.controller.pending.single;
      await pumpScreen(
        tester,
        RequestScreen(controller: h.controller, request: pending),
      );
      final fieldFinder = find.byKey(const ValueKey('input-field-NPM_TOKEN'));
      await tester.enterText(fieldFinder, 'abc');
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('save-NPM_TOKEN')),
          matching: find.byType(Switch),
        ),
      );
      await tester.pump();
      await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
      expect(h.security.authorizeCalls, 1);
      expect(tester.widget<TextField>(fieldFinder).controller?.text, 'abc');
      // Con la huella abierta todavía no se envió nada.
      expect(find.textContaining('No sabemos si llegó'), findsNothing);
      expect(find.text('Tu respuesta está en curso.'), findsOneWidget);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(tester.widget<TextField>(fieldFinder).controller?.text, 'abc');

      backgroundApp(tester);
      await tester.pump(const Duration(seconds: 5));
      expect(tester.widget<TextField>(fieldFinder).controller?.text, 'abc');
      foregroundApp(tester);
      await tester.pump();
      expect(tester.widget<TextField>(fieldFinder).controller?.text, 'abc');

      gate.complete(const AuthOutcome.success());
      await tester.pumpAndSettle();
      expect(find.text('Aprobaste la solicitud'), findsOneWidget);
      expect(encryptedValue, utf8.encode('abc'));
      expect(h.worker.responseCalls, hasLength(1));
      final uploaded = h.worker.responseCalls.single;
      final verified = await verifyResponse(
        keys: await testKeys(),
        phoneSpki: b64Decode(testPhSpki),
        mailbox: testMailbox,
        id: pending.id,
        requestHash: pending.request.requestHash,
        expiresAt: pending.expiresAt,
        inputs: pending.payload.inputs,
        response: uploaded.response,
        nowSeconds: baseNow + 1,
        pcEphemeralPrivateKey: b64Decode(
          'gIGCg4SFhoeIiYqLjI2Oj5CRkpOUlZaXmJmam5ydnp8',
        ),
      );
      expect(verified.values, ['abc']);
      final saved = h.controller.credentialsFor(testMailbox).single;
      expect(
        fakeDecode(saved.cipher, credentialAad(testMailbox, 'npm-publicar')),
        utf8Bytes('abc'),
      );
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'salir 60 s o más, cambiar de pantalla o detached borran lo escrito',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        inputs: [testInput(name: 'NPM_TOKEN', label: 'Token', saved: '')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final h = await makeHarness(
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpRequest(tester, h);
      final field = find.byKey(const ValueKey('input-field-NPM_TOKEN'));
      TextField widget() => tester.widget<TextField>(field);

      await tester.enterText(field, 'uno');
      backgroundApp(tester);
      await tester.pump();
      h.clock.advance(const Duration(seconds: 61));
      foregroundApp(tester);
      await tester.pump();
      expect(widget().controller?.text, isEmpty);

      await tester.enterText(field, 'dos');
      backgroundApp(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
      await tester.pump();
      expect(widget().controller?.text, isEmpty);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'credencial secret no se ofrece en campo text y se explica en una línea',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        command: const ['/usr/bin/npm', 'publish'],
        inputs: [
          testInput(
            name: 'USUARIO',
            label: 'Usuario',
            type: inputTypeText,
            saved: 'npm-publicar',
          ),
        ],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final h = await makeHarness(
        pairings: [
          testStoredPairing(
            credentials: [
              credentialFor(
                name: 'npm-publicar',
                value: 'secreto-falso',
                type: inputTypeSecret,
                pairs: const [
                  CredentialPair(program: '/usr/bin/npm', field: 'USUARIO'),
                ],
              ),
              credentialFor(
                name: 'correo',
                value: 'visible@example.test',
                type: inputTypeText,
                pairs: const [
                  CredentialPair(program: '/usr/bin/npm', field: 'USUARIO'),
                ],
              ),
            ],
          ),
        ],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpRequest(tester, h);
      expect(find.byKey(const ValueKey('opt-saved-USUARIO')), findsNothing);
      expect(
        find.byKey(const ValueKey('opt-cred-USUARIO-npm-publicar')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('credential-type-note-USUARIO')),
        findsOneWidget,
      );
      expect(
        find.textContaining('es una credencial secreta y no se ofrece'),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('opt-cred-USUARIO-correo')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('input-field-USUARIO')), findsOneWidget);
      expect(find.text('Reemplazar npm-publicar guardada'), findsOneWidget);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'interruptor de guardar muestra el nombre y cambia a reemplazar',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        command: const ['/usr/bin/npm', 'publish'],
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final missing = await makeHarness(
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpRequest(tester, missing);
      expect(find.text('Guardar como npm-publicar'), findsOneWidget);
      await cleanup(tester, missing.controller);

      final existing = await makeHarness(
        pairings: [
          testStoredPairing(
            credentials: [
              credentialFor(
                name: 'npm-publicar',
                value: 'valor-falso',
                pairs: const [
                  CredentialPair(program: '/usr/bin/npm', field: 'NPM_TOKEN'),
                ],
              ),
            ],
          ),
        ],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpRequest(tester, existing);
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('opt-write-NPM_TOKEN')),
      );
      expect(find.text('Reemplazar npm-publicar guardada'), findsOneWidget);
      await cleanup(tester, existing.controller);
    },
  );

  testWidgets('Falta un dato cuando hay un solo campo incompleto', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final payload = await testPayload(
      inputs: [testInput(name: 'NPM_TOKEN', label: 'Token de npm', saved: '')],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final h = await makeHarness(
      envelopes: [await makeEnvelope(payload: payload)],
    );
    await pumpRequest(tester, h);
    expect(find.text('Falta un dato: Token de npm'), findsOneWidget);
    await cleanup(tester, h.controller);
  });

  testWidgets(
    'aviso de par nuevo sin comando dice que lo recibe quien lo pide',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        command: const [],
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final h = await makeHarness(
        pairings: [
          testStoredPairing(
            credentials: [
              credentialFor(name: 'npm-publicar', value: 'valor-falso'),
            ],
          ),
        ],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpRequest(tester, h);
      expect(
        find.byKey(const ValueKey('new-pair-warning-NPM_TOKEN')),
        findsOneWidget,
      );
      expect(
        find.textContaining('Quien lo pide recibirá el valor completo.'),
        findsOneWidget,
      );
      expect(find.textContaining('Ese comando recibirá'), findsNothing);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'envío incierto muestra reintento, desactiva botones y luego aprueba',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final h = await makeHarness(
        envelopes: [await makeEnvelope(payload: payload)],
        retryBaseDelay: const Duration(milliseconds: 80),
        retryMaxDelay: const Duration(milliseconds: 160),
      );
      useVectorSigner(h.security);
      final uploads = <RecordedResponse>[];
      var calls = 0;
      h.worker.onUpload = (recorded) async {
        uploads.add(recorded);
        calls++;
        if (calls == 1) {
          throw const WorkerException(WorkerErrorKind.offline);
        }
        return ResponseUploadResult.sent;
      };
      await pumpRequest(tester, h);
      await tester.enterText(
        find.byKey(const ValueKey('input-field-NPM_TOKEN')),
        'secreto-abc',
      );
      await tester.ensureVisible(find.byKey(const ValueKey('approve-button')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('approve-button')));
      for (
        var i = 0;
        i < 30 &&
            !h.controller.isRetrying(
              testMailbox,
              h.controller.pending.isEmpty
                  ? ''
                  : h.controller.pending.single.id,
            );
        i++
      ) {
        await tester.pump(const Duration(milliseconds: 1));
      }
      expect(
        find.text('No sabemos si llegó tu respuesta. Reintentando.'),
        findsOneWidget,
      );
      expect(
        tester
            .widget<FilledButton>(find.byKey(const ValueKey('approve-button')))
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<OutlinedButton>(find.byKey(const ValueKey('deny-button')))
            .onPressed,
        isNull,
      );
      expect(h.security.authorizeCalls, 1);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();
      expect(find.text('Aprobaste la solicitud'), findsOneWidget);
      expect(uploads, hasLength(2));
      expect(uploads[1].response.body, uploads[0].response.body);
      expect(uploads[1].response.sig, uploads[0].response.sig);
      expect(h.security.authorizeCalls, 1);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'si vence mientras se reintenta, no afirma que no se envió nada',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final h = await makeHarness(
        envelopes: [await makeEnvelope(payload: payload)],
        retryBaseDelay: const Duration(seconds: 30),
        retryMaxDelay: const Duration(seconds: 30),
      );
      useVectorSigner(h.security);
      h.worker.onUpload = (_) async =>
          throw const WorkerException(WorkerErrorKind.offline);
      await pumpRequest(tester, h);
      await tester.tap(find.byKey(const ValueKey('approve-button')));
      for (
        var i = 0;
        i < 50 && !h.controller.isRetrying(testMailbox, payload.id);
        i++
      ) {
        await tester.pump(const Duration(milliseconds: 1));
      }
      expect(h.controller.isRetrying(testMailbox, payload.id), isTrue);
      // El reloj avanza antes de que salte el temporizador del reintento.
      h.clock.advance(const Duration(seconds: 301));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.text('La solicitud venció'), findsNothing);
      expect(find.text('No sabemos si llegó tu respuesta'), findsOneWidget);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets('si vence con el envío en camino, espera el resultado', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    for (final llega in <bool>[true, false]) {
      final payload = await testPayload(
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final h = await makeHarness(
        envelopes: [await makeEnvelope(payload: payload)],
      );
      useVectorSigner(h.security);
      final envio = Completer<ResponseUploadResult>();
      var enviando = false;
      h.worker.onUpload = (_) {
        enviando = true;
        return envio.future;
      };
      await pumpRequest(tester, h);
      await tester.tap(find.byKey(const ValueKey('approve-button')));
      for (var i = 0; i < 50 && !enviando; i++) {
        await tester.pump(const Duration(milliseconds: 1));
      }
      expect(enviando, isTrue);
      h.clock.advance(const Duration(seconds: 301));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.text('La solicitud venció'), findsNothing);
      if (llega) {
        envio.complete(ResponseUploadResult.sent);
      } else {
        envio.completeError(const WorkerException(WorkerErrorKind.offline));
      }
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 1));
      }
      expect(
        find.text(
          llega ? 'Aprobaste la solicitud' : 'No sabemos si llegó tu respuesta',
        ),
        findsOneWidget,
      );
      await cleanup(tester, h.controller);
    }
  });

  testWidgets(
    '404 al responder es sin confirmar; cancelada por el PC sin enviar',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await makeEnvelope(payload: payload);
      final h = await makeHarness(envelopes: [envelope]);
      useVectorSigner(h.security);
      h.worker.uploadResult = ResponseUploadResult.cancelledByPc;
      await pumpRequest(tester, h);
      await tester.enterText(
        find.byKey(const ValueKey('input-field-NPM_TOKEN')),
        'abc',
      );
      await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
      expect(find.text('No sabemos si llegó tu respuesta'), findsOneWidget);
      expect(find.textContaining('El PC canceló'), findsNothing);
      expect(find.textContaining('No se envió nada'), findsNothing);
      expect(
        find.textContaining(
          'El PC pudo recibir tu aprobación y los datos. Revísalo en el PC.',
        ),
        findsOneWidget,
      );
      expect(
        find.textContaining('El PC emparejado es PC de prueba'),
        findsOneWidget,
      );
      await cleanup(tester, h.controller);

      final h2 = await makeHarness(envelopes: [envelope]);
      await pumpRequest(tester, h2);
      h2.worker.envelopesByMailbox[testMailbox] = [];
      await h2.controller.refresh();
      await tester.pumpAndSettle();
      expect(find.text('El PC canceló la solicitud'), findsOneWidget);
      await cleanup(tester, h2.controller);
    },
  );

  testWidgets('Emparejar 409 explica que otro celular pudo usar el QR', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final h = await makeHarness(preload: false);
    h.worker.pairError = const WorkerException(WorkerErrorKind.conflict);
    await pumpScreen(
      tester,
      PairScreen(
        controller: h.controller,
        scannerBuilder: (context, onDetected) => ElevatedButton(
          key: const ValueKey('fake-scan'),
          onPressed: () => onDetected(makeQr()),
          child: const Text('Escanear QR'),
        ),
      ),
    );
    await scrollAndTap(tester, find.byKey(const ValueKey('fake-scan')));
    expect(
      find.textContaining(
        'Este código QR ya se usó. Si no fuiste tú, cancela en el PC y genera otro.',
      ),
      findsOneWidget,
    );
    await cleanup(tester, h.controller);
  });

  testWidgets('Cancelar avisa si falla el borrado en el servidor', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final h = await makeHarness(preload: false);
    h.worker.reveal = testReveal();
    await pumpScreen(
      tester,
      PairScreen(
        controller: h.controller,
        scannerBuilder: (context, onDetected) => ElevatedButton(
          key: const ValueKey('fake-scan'),
          onPressed: () => onDetected(makeQr()),
          child: const Text('Escanear QR'),
        ),
      ),
    );
    await scrollAndTap(tester, find.byKey(const ValueKey('fake-scan')));
    expect(find.byKey(const ValueKey('pairing-sas')), findsOneWidget);
    h.worker.offline = true;
    await scrollAndTap(
      tester,
      find.byKey(const ValueKey('pair-no-match-button')),
    );
    expect(find.byKey(const ValueKey('pair-no-match-warning')), findsOneWidget);
    expect(
      find.textContaining('Cancela también el emparejamiento en el PC'),
      findsOneWidget,
    );
    expect(h.controller.pairings, isEmpty);
    expect(h.controller.pendingPairings, isEmpty);
    expect(h.security.deleteKeyCalls, 1);
    await cleanup(tester, h.controller);
  });

  testWidgets(
    'error al leer estado guardado: Reintentar; dañado: borrar con confirmación',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final h = await makeHarness(failRead: true);
      await pumpApp(tester, h.controller);
      expect(
        find.text('No se pudieron leer los datos guardados'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('retry-load-button')), findsOneWidget);
      expect(find.byKey(const ValueKey('reset-load-button')), findsOneWidget);
      final storageBefore = h.security.storage['csign_state_v1'];
      expect(storageBefore, isNotNull);

      h.security.failRead = false;
      await tester.tap(find.byKey(const ValueKey('retry-load-button')));
      await tester.pumpAndSettle();
      expect(
        find.text('No se pudieron leer los datos guardados'),
        findsNothing,
      );
      expect(h.controller.stateLoadFailed, isFalse);
      expect(h.controller.pairings, hasLength(1));
      expect(h.security.storage['csign_state_v1'], storageBefore);
      await cleanup(tester, h.controller);

      final security = FakeSecurityService()
        ..storage['csign_state_v1'] = '{roto';
      final clock = FakeClock(clockFrom(baseNow));
      final corrupt = AppController(
        security: security,
        worker: FakeWorkerClient(),
        push: FakePushService(),
        clock: clock.call,
        pollInterval: const Duration(hours: 1),
      );
      await corrupt.initialize();
      await pumpApp(tester, corrupt);
      expect(find.text('Los datos guardados están dañados'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('reset-corrupt-button')));
      await tester.pumpAndSettle();
      expect(find.text('¿Borrar todo y empezar de nuevo?'), findsOneWidget);
      await tester.tap(find.text('Cancelar'));
      await tester.pumpAndSettle();
      expect(corrupt.stateCorrupt, isTrue);
      await tester.tap(find.byKey(const ValueKey('reset-corrupt-button')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('confirm-reset-corrupt-button')),
      );
      await tester.pumpAndSettle();
      expect(corrupt.stateCorrupt, isFalse);
      expect(find.text('Empareja tu PC'), findsOneWidget);
      await cleanup(tester, corrupt);
    },
  );

  testWidgets('agregar credencial a mano: Dato visible apagado por defecto', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final h = await makeHarness();
    await pumpApp(tester, h.controller);
    await tester.tap(find.byKey(const ValueKey('nav-credenciales')));
    await tester.pumpAndSettle();
    await scrollAndTap(
      tester,
      find.byKey(const ValueKey('add-credential-button')),
    );
    final toggle = find.descendant(
      of: find.byKey(const ValueKey('credential-visible-toggle')),
      matching: find.byType(Switch),
    );
    expect(tester.widget<Switch>(toggle).value, isFalse);
    await tester.enterText(
      find.byKey(const ValueKey('credential-name-field')),
      'correo',
    );
    await tester.enterText(
      find.byKey(const ValueKey('credential-value-field')),
      'visible@example.test',
    );
    await tester.tap(toggle);
    await tester.pump();
    expect(tester.widget<Switch>(toggle).value, isTrue);
    await scrollAndTap(
      tester,
      find.byKey(const ValueKey('save-credential-button')),
    );
    final saved = h.controller.credentialsFor(testMailbox).single;
    expect(saved.name, 'correo');
    expect(saved.type, inputTypeText);
    expect(find.textContaining('visible@example.test'), findsNothing);
    await cleanup(tester, h.controller);
  });

  testWidgets(
    'estado sin confirmar explica lo que la app no sabe, según decisión y datos',
    (tester) async {
      setViewport(tester, const Size(412, 915));

      Future<ScreenHarness> unconfirmedHarness(
        RequestPayload payload, {
        String? inputValue,
      }) async {
        final h = await makeHarness(
          envelopes: [await makeEnvelope(payload: payload)],
          retryBaseDelay: const Duration(milliseconds: 20),
          retryMaxDelay: const Duration(milliseconds: 40),
        );
        useVectorSigner(h.security);
        var calls = 0;
        h.worker.onUpload = (_) async {
          calls++;
          if (calls == 1) {
            throw const WorkerException(WorkerErrorKind.offline);
          }
          return ResponseUploadResult.cancelledByPc;
        };
        await pumpRequest(tester, h);
        if (inputValue != null) {
          await tester.enterText(
            find.byKey(const ValueKey('input-field-NPM_TOKEN')),
            inputValue,
          );
          await tester.pump();
        }
        return h;
      }

      Future<void> waitFinal(ScreenHarness h, String id) async {
        for (var i = 0; i < 40; i++) {
          if (h.controller.finalStateFor(testMailbox, id) != null) {
            break;
          }
          await tester.pump(const Duration(milliseconds: 10));
        }
        await tester.pumpAndSettle();
      }

      final simplePayload = await testPayload(
        reason: 'Publicar la versión 1.2.0',
        command: const ['/usr/bin/npm', 'publish'],
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final simple = await unconfirmedHarness(simplePayload);
      final simpleId = simple.controller.pending.single.id;
      await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
      await waitFinal(simple, simpleId);
      expect(find.text('No sabemos si llegó tu respuesta'), findsOneWidget);
      expect(
        find.text(
          'Se perdió la conexión al enviarla. El PC pudo recibir tu aprobación '
          'y ejecutar el comando. Revísalo en el PC.',
        ),
        findsOneWidget,
      );
      expect(
        find.textContaining('El PC emparejado es PC de prueba'),
        findsOneWidget,
      );
      expect(find.textContaining('No se envió nada'), findsNothing);
      expect(find.textContaining('El PC canceló'), findsNothing);
      await cleanup(tester, simple.controller);

      final dataPayload = await testPayload(
        reason: 'Publicar la versión 1.2.0',
        command: const ['/usr/bin/npm', 'publish'],
        inputs: [testInput(saved: '')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final data = await unconfirmedHarness(
        dataPayload,
        inputValue: 'valor-falso',
      );
      final dataId = data.controller.pending.single.id;
      await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
      await waitFinal(data, dataId);
      expect(
        find.text(
          'Se perdió la conexión al enviarla. El PC pudo recibir tu aprobación '
          'y los datos. Revísalo en el PC.',
        ),
        findsOneWidget,
      );
      expect(
        find.textContaining('El PC emparejado es PC de prueba'),
        findsOneWidget,
      );
      await cleanup(tester, data.controller);

      final noCommandPayload = await testPayload(
        reason: '¿Borro la rama feature/vieja?',
        command: const [],
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final noCommand = await unconfirmedHarness(noCommandPayload);
      final noCommandId = noCommand.controller.pending.single.id;
      await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
      await waitFinal(noCommand, noCommandId);
      expect(
        find.text(
          'Se perdió la conexión al enviarla. El PC pudo recibir tu aprobación. '
          'Revísalo en el PC.',
        ),
        findsOneWidget,
      );
      expect(
        find.textContaining('El PC emparejado es PC de prueba'),
        findsOneWidget,
      );
      expect(find.textContaining('ejecutar el comando'), findsNothing);
      await cleanup(tester, noCommand.controller);

      final deny = await unconfirmedHarness(simplePayload);
      final denyId = deny.controller.pending.single.id;
      await scrollAndTap(tester, find.byKey(const ValueKey('deny-button')));
      await waitFinal(deny, denyId);
      expect(find.text('No sabemos si llegó tu respuesta'), findsOneWidget);
      expect(
        find.text(
          'Se perdió la conexión al enviarla. Si no llegó, la solicitud vence '
          'sola y el comando no se ejecuta.',
        ),
        findsOneWidget,
      );
      expect(
        find.textContaining('El PC emparejado es PC de prueba'),
        findsOneWidget,
      );
      expect(find.textContaining('No se envió nada'), findsNothing);
      expect(find.textContaining('El PC canceló'), findsNothing);
      await cleanup(tester, deny.controller);
    },
  );

  testWidgets(
    'emparejamiento sin confirmar tras reiniciar: aviso, comprobar y borrar',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final pending = PendingPairing(
        mailbox: 'ECESExQVFhcYGRobHB0eHw',
        workerUrl: testWorkerUrl,
        pcName: 'oxa-pc nuevo',
        pcSigPub: testPcPub,
        root: testRoot,
        pairToken: '7jEbHd_Lz-kfFYiILCb6yeIBYzapG67EwqYJLAkiqJc',
        createdAt: baseNow,
      );
      final h = await makeHarness(
        pairings: const <StoredPairing>[],
        pendingPairings: [pending],
      );
      await pumpApp(tester, h.controller);
      expect(find.text('Emparejamiento sin confirmar'), findsWidgets);
      expect(find.textContaining('oxa-pc nuevo'), findsWidgets);
      expect(
        find.byKey(const ValueKey('empty-pending-pair-button')),
        findsOneWidget,
      );
      expect(h.controller.pairings, isEmpty);

      await tester.tap(find.byKey(const ValueKey('open-pc-pending')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('pending-pairing-ECESExQVFhcYGRobHB0eHw')),
        findsOneWidget,
      );
      expect(
        find.text(
          'Sin confirmar. Escribe el código en el PC o comprueba si ya lo aceptó.',
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('check-pending-ECESExQVFhcYGRobHB0eHw')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('delete-pending-ECESExQVFhcYGRobHB0eHw')),
        findsOneWidget,
      );

      h.worker.requestError = const WorkerException(
        WorkerErrorKind.unauthorized,
        statusCode: 401,
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('check-pending-ECESExQVFhcYGRobHB0eHw')),
      );
      expect(
        find.text(
          'El PC todavía no confirma. Revisa que escribiste el código.',
        ),
        findsOneWidget,
      );
      expect(h.controller.pendingPairings, hasLength(1));
      expect(h.controller.pairings, isEmpty);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      h.worker.requestError = null;
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('check-pending-ECESExQVFhcYGRobHB0eHw')),
      );
      expect(find.text('Emparejamiento confirmado.'), findsOneWidget);
      expect(h.controller.pendingPairings, isEmpty);
      expect(h.controller.pairings, hasLength(1));
      expect(h.controller.pairings.single.pcName, 'oxa-pc nuevo');
      expect(find.text('oxa-pc nuevo'), findsOneWidget);
      await cleanup(tester, h.controller);

      final h2 = await makeHarness(
        pairings: const <StoredPairing>[],
        pendingPairings: [pending],
      );
      await pumpApp(tester, h2.controller);
      await tester.tap(find.byKey(const ValueKey('open-pc-pending')));
      await tester.pumpAndSettle();
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('delete-pending-ECESExQVFhcYGRobHB0eHw')),
      );
      expect(
        find.text('¿Borrar emparejamiento sin confirmar?'),
        findsOneWidget,
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('confirm-delete-pending-pairing-button')),
      );
      expect(h2.controller.pendingPairings, isEmpty);
      expect(h2.worker.deletedMailboxes, [pending.mailbox]);
      expect(h2.worker.deletedTokens, [pending.pairToken]);
      await cleanup(tester, h2.controller);
    },
  );

  testWidgets(
    'volver a emparejar explica qué se pierde y pide confirmación antes de borrar',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final pairing = testStoredPairing(
        pcName: 'oxa-pc',
        credentials: [
          credentialFor(
            name: 'npm-publicar',
            value: 'falso',
            savedAt: baseNow - 1,
          ),
        ],
      );
      final h = await makeHarness(pairings: [pairing]);
      h.security.biometric = BiometricAvailability.changed;
      await h.controller.checkSecurityStatus();
      expect(h.controller.pairings, hasLength(1));
      await pumpApp(tester, h.controller);
      expect(
        find.text('Cambiaron las huellas de este celular'),
        findsOneWidget,
      );
      expect(find.textContaining('• oxa-pc (1 credencial)'), findsOneWidget);
      expect(
        find.textContaining('También se borrará la credencial guardada'),
        findsOneWidget,
      );

      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('repair-pair-button')),
      );
      expect(
        find.text('¿Borrar emparejamientos y credenciales?'),
        findsOneWidget,
      );
      await scrollAndTap(tester, find.text('Cancelar'));
      expect(h.controller.pairings, hasLength(1));
      expect(h.security.deleteKeyCalls, 0);

      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('repair-pair-button')),
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('confirm-repair-button')),
      );
      await tester.pumpAndSettle();
      expect(h.controller.pairings, isEmpty);
      expect(h.controller.credentialsFor(testMailbox), isEmpty);
      expect(h.security.deleteKeyCalls, 1);
      expect(h.controller.requiresRepair, isFalse);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets('desemparejar avisa si falla la escritura local', (tester) async {
    setViewport(tester, const Size(412, 915));
    final h = await makeHarness();
    await pumpApp(tester, h.controller);
    await tester.tap(find.byKey(const ValueKey('nav-ajustes')));
    await tester.pumpAndSettle();
    h.security.failWrite = true;
    await openUnpair(tester);
    await scrollAndTap(
      tester,
      find.byKey(const ValueKey('confirm-unpair-button')),
    );
    expect(
      find.textContaining('No se pudo guardar en este teléfono'),
      findsOneWidget,
    );
    expect(find.textContaining('El PC no se desemparejó'), findsOneWidget);
    expect(h.controller.pairings, hasLength(1));
    expect(h.worker.deleteCalls, 0);
    await cleanup(tester, h.controller);
  });

  testWidgets('PC emparejado, dice ser y aviso si el host no coincide', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final payload = await testPayload(
      requester: 'claude',
      host: 'otro-pc',
      reason: '¿Borro la rama feature/vieja?',
      command: const [],
      inputs: const [],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await makeEnvelope(payload: payload);
    final h = await makeHarness(
      pairings: [testStoredPairing(pcName: 'oxa-pc')],
      envelopes: [envelope],
    );
    await pumpApp(tester, h.controller);
    expect(find.textContaining('dice ser claude'), findsWidgets);
    expect(find.textContaining('oxa-pc'), findsWidgets);
    expect(
      find.byKey(ValueKey('card-host-mismatch-${payload.id}')),
      findsOneWidget,
    );
    await tester.tap(find.text('¿Borro la rama feature/vieja?'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('host-mismatch-warning')), findsOneWidget);
    expect(
      find.textContaining(
        'La solicitud dice venir de otro-pc, pero llegó del PC emparejado oxa-pc.',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('dice ser claude'), findsWidgets);
    await scrollAndTap(tester, find.byKey(const ValueKey('deny-button')));
    expect(
      find.textContaining('Tu respuesta se envió a oxa-pc.'),
      findsOneWidget,
    );
    await cleanup(tester, h.controller);
  });

  testWidgets(
    'avisa letras no latinas en comando, carpeta o solicitante; no en el motivo',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      Future<ScreenHarness> harnessFor(RequestPayload payload) async {
        final h = await makeHarness(
          envelopes: [await makeEnvelope(payload: payload)],
        );
        await pumpRequest(tester, h);
        return h;
      }

      final onlyReason = await harnessFor(
        await testPayload(
          reason: 'publicar ñandú 😀',
          command: const ['/usr/bin/npm', 'publish'],
          inputs: const [],
          createdAt: baseNow,
          expiresAt: baseNow + 300,
        ),
      );
      expect(find.byKey(const ValueKey('non-latin-warning')), findsNothing);
      await cleanup(tester, onlyReason.controller);

      final badCommand = await harnessFor(
        await testPayload(
          requester: 'claude',
          command: const ['/usr/bin/npm', 'publish', 'привет'],
          inputs: const [],
          createdAt: baseNow,
          expiresAt: baseNow + 300,
        ),
      );
      expect(find.byKey(const ValueKey('non-latin-warning')), findsOneWidget);
      expect(
        find.text('Hay letras poco comunes en el comando.'),
        findsOneWidget,
      );
      await cleanup(tester, badCommand.controller);

      final badCwdRequester = await harnessFor(
        await testPayload(
          requester: 'сlaude',
          cwd: '/tmp/中文',
          command: const ['/usr/bin/npm'],
          inputs: const [],
          createdAt: baseNow,
          expiresAt: baseNow + 300,
        ),
      );
      expect(find.byKey(const ValueKey('non-latin-warning')), findsOneWidget);
      expect(find.textContaining('la carpeta'), findsOneWidget);
      expect(find.textContaining('el solicitante'), findsOneWidget);
      await cleanup(tester, badCwdRequester.controller);
    },
  );

  testWidgets(
    'ocho campos de 80 caracteres al 200 % e invisibles mantienen los botones',
    (tester) async {
      setViewport(tester, const Size(360, 640));
      final inputs = <RequestInput>[
        for (var i = 0; i < 8; i++)
          testInput(
            name: 'CAMPO_$i',
            label: 'Campo ${'ñ' * 74}',
            type: inputTypeSecret,
            saved: '',
          ),
      ];
      final payload = await testPayload(
        command: const ['/usr/bin/tool', 'a\u202Eb'],
        inputs: inputs,
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final h = await makeHarness(
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpScreen(
        tester,
        RequestScreen(
          controller: h.controller,
          request: h.controller.pending.single,
        ),
        textScale: 2.0,
      );
      expect(tester.takeException(), isNull);
      expect(find.textContaining('Faltan 8 datos'), findsOneWidget);
      final approveRect = tester.getRect(
        find.byKey(const ValueKey('approve-button')),
      );
      final denyRect = tester.getRect(
        find.byKey(const ValueKey('deny-button')),
      );
      expect(approveRect.bottom, lessThanOrEqualTo(640));
      expect(denyRect.bottom, lessThanOrEqualTo(640));
      expect(approveRect.top, greaterThanOrEqualTo(0));
      expect(denyRect.top, greaterThanOrEqualTo(0));
      final hint = tester
          .widget<Text>(find.byKey(const ValueKey('approval-hint')))
          .data!;
      expect(hint, contains('Faltan 8 datos'));
      expect(hint, isNot(contains('CAMPO_')));
      expect(hint, isNot(contains('Campo ')));
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'tipo de credencial en lista y reemplazo; visible exige valor nuevo',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final secret = credentialFor(
        name: 'npm-publicar',
        value: 'secreto-falso',
        savedAt: baseNow - 100,
        type: inputTypeSecret,
      );
      final visible = credentialFor(
        name: 'correo',
        value: 'visible@example.test',
        savedAt: baseNow - 50,
        type: inputTypeText,
      );
      final h = await makeHarness(
        pairings: [
          testStoredPairing(credentials: [secret, visible]),
        ],
      );
      await pumpApp(tester, h.controller);
      await tester.tap(find.byKey(const ValueKey('nav-credenciales')));
      await tester.pumpAndSettle();
      // El tipo se ve como ícono y se lee como texto.
      expect(
        tester
            .widget<Icon>(
              find.byKey(
                const ValueKey('credential-type-$testMailbox-npm-publicar'),
              ),
            )
            .icon,
        Icons.password,
      );
      expect(
        tester
            .widget<Icon>(
              find.byKey(const ValueKey('credential-type-$testMailbox-correo')),
            )
            .icon,
        Icons.text_fields,
      );
      final semantics = tester.ensureSemantics();
      await tester.pump();
      expect(find.bySemanticsLabel(RegExp('Tipo: secreto')), findsOneWidget);
      expect(
        find.bySemanticsLabel(RegExp('Tipo: dato visible')),
        findsOneWidget,
      );
      semantics.dispose();

      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('credential-menu-$testMailbox-npm-publicar')),
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('credential-replace-option')),
      );
      expect(find.text('Tipo: secreto (oculto)'), findsWidgets);
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('credential-visible-toggle')),
      );
      expect(find.text('Tipo: dato visible'), findsWidgets);
      expect(
        find.text('Escribe un valor nuevo para guardarlo como visible.'),
        findsOneWidget,
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('save-credential-button')),
      );
      expect(
        find.text('Para cambiar a dato visible, escribe un valor nuevo.'),
        findsOneWidget,
      );
      expect(
        h.controller.credentialsFor(testMailbox).first.type,
        inputTypeSecret,
      );
      await tester.enterText(
        find.byKey(const ValueKey('credential-value-field')),
        'visible-nuevo',
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('save-credential-button')),
      );
      expect(
        h.controller.credentialsFor(testMailbox).first.type,
        inputTypeText,
      );
      expect(h.security.encryptCalls, 1);

      final encryptsBefore = h.security.encryptCalls;
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('credential-menu-$testMailbox-correo')),
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('credential-replace-option')),
      );
      expect(find.text('Tipo: dato visible'), findsWidgets);
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('credential-visible-toggle')),
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('save-credential-button')),
      );
      expect(
        h.controller
            .credentialsFor(testMailbox)
            .firstWhere((c) => c.name == 'correo')
            .type,
        inputTypeSecret,
      );
      expect(h.security.encryptCalls, encryptsBefore);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets('reenvío pendiente bloquea botones al reabrir la solicitud', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final payload = await testPayload(
      inputs: const [],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final h = await makeHarness(
      envelopes: [await makeEnvelope(payload: payload)],
      retryBaseDelay: const Duration(seconds: 30),
      retryMaxDelay: const Duration(seconds: 30),
    );
    h.worker.onUpload = (_) async =>
        throw const WorkerException(WorkerErrorKind.offline);
    await pumpRequest(tester, h);
    final pending = h.controller.pending.single;
    await scrollAndTap(tester, find.byKey(const ValueKey('deny-button')));
    expect(h.controller.isResponsePending(testMailbox, payload.id), isTrue);
    expect(
      tester
          .widget<OutlinedButton>(find.byKey(const ValueKey('deny-button')))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<FilledButton>(find.byKey(const ValueKey('approve-button')))
          .onPressed,
      isNull,
    );
    await pumpScreen(
      tester,
      RequestScreen(controller: h.controller, request: pending),
    );
    expect(
      tester
          .widget<OutlinedButton>(find.byKey(const ValueKey('deny-button')))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<FilledButton>(find.byKey(const ValueKey('approve-button')))
          .onPressed,
      isNull,
    );
    expect(
      find.textContaining('No sabemos si llegó tu respuesta. Reintentando.'),
      findsOneWidget,
    );
    await cleanup(tester, h.controller);
  });
  testWidgets(
    'Cancelar emparejamiento sin confirmar avisa si falla la escritura local',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final h = await makeHarness(preload: false);
      h.worker.reveal = testReveal();
      await pumpScreen(
        tester,
        PairScreen(
          controller: h.controller,
          scannerBuilder: (context, onDetected) => ElevatedButton(
            key: const ValueKey('fake-scan'),
            onPressed: () => onDetected(makeQr()),
            child: const Text('Escanear QR'),
          ),
        ),
      );
      await scrollAndTap(tester, find.byKey(const ValueKey('fake-scan')));
      expect(h.controller.pendingPairings, hasLength(1));
      h.security.failWrite = true;
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('pair-no-match-button')),
      );
      expect(
        find.textContaining('No se pudo borrar en este teléfono'),
        findsOneWidget,
      );
      expect(h.controller.pendingPairings, hasLength(1));
      expect(h.worker.deletedMailboxes, isEmpty);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'respuesta sin confirmar tras reiniciar: tarjeta sin confirmar y terminal',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        reason: 'Publicar la versión 1.2.0',
        command: const ['/usr/bin/npm', 'publish'],
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await makeEnvelope(payload: payload);
      final h = await makeHarness(
        envelopes: [envelope],
        pendingResponses: [
          StoredPendingResponse(
            mailbox: testMailbox,
            id: payload.id,
            expiresAt: payload.expiresAt,
            decision: decisionApprove,
          ),
        ],
      );
      expect(h.controller.pending, hasLength(1));
      expect(
        h.controller.finalStateFor(testMailbox, payload.id),
        RequestFinalState.unconfirmed,
      );
      await pumpApp(tester, h.controller);
      expect(find.text('Sin confirmar'), findsOneWidget);
      expect(find.text('No sabemos si llegó tu respuesta.'), findsOneWidget);
      expect(find.textContaining('Vence en'), findsNothing);
      await tester.tap(find.text('Publicar la versión 1.2.0'));
      await tester.pumpAndSettle();
      expect(find.text('No sabemos si llegó tu respuesta'), findsOneWidget);
      expect(find.byKey(const ValueKey('approve-button')), findsNothing);
      expect(find.byKey(const ValueKey('deny-button')), findsNothing);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'si el PC cancela con la huella abierta se cierra y no se envía nada',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        inputs: const [],
        command: const ['/usr/bin/rm', 'x'],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final h = await makeHarness(
        envelopes: [await makeEnvelope(payload: payload)],
      );
      final gate = Completer<AuthOutcome>();
      h.security.onAuthorize = (_) => gate.future;
      useVectorSigner(h.security);
      await pumpRequest(tester, h);
      await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
      expect(h.security.authorizeCalls, 1);
      expect(tester.takeException(), isNull);
      h.worker.envelopesByMailbox[testMailbox] = [];
      await tester.runAsync(() => h.controller.refresh());
      await tester.pump();
      expect(find.text('El PC canceló la solicitud'), findsOneWidget);
      expect(h.security.cancelCalls, greaterThanOrEqualTo(1));
      await tester.runAsync(() async {
        gate.complete(const AuthOutcome.success());
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();
      expect(h.worker.responseCalls, isEmpty);
      expect(h.security.completeCalls, 0);
      expect(find.text('El PC canceló la solicitud'), findsOneWidget);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'error definitivo tras enviar muestra No sabemos y no permite rechazar después',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        requester: 'claude',
        reason: 'Publicar la versión 1.2.0',
        command: const ['/usr/bin/rm', 'x'],
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final h = await makeHarness(
        envelopes: [await makeEnvelope(payload: payload)],
      );
      useVectorSigner(h.security);
      h.worker.onUpload = (_) async => throw const WorkerException(
        WorkerErrorKind.unauthorized,
        statusCode: 401,
      );
      await pumpRequest(tester, h);
      await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
      expect(find.text('No sabemos si llegó tu respuesta'), findsOneWidget);
      expect(find.textContaining('Rechazaste'), findsNothing);
      expect(find.byKey(const ValueKey('deny-button')), findsNothing);
      expect(h.worker.responseCalls, hasLength(1));
      h.clock.advance(const Duration(seconds: 301));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('No sabemos si llegó tu respuesta'), findsOneWidget);
      expect(
        find.textContaining('No se envió nada y el comando no se ejecutó'),
        findsNothing,
      );
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'si falla la escritura antes de enviar se dice y no se aprueba ni guarda',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        requester: 'claude',
        reason: 'Publicar la versión 1.2.0',
        command: const ['/usr/bin/npm'],
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final h = await makeHarness(
        envelopes: [await makeEnvelope(payload: payload)],
      );
      useVectorSigner(h.security);
      h.security.failWrite = true;
      await pumpRequest(tester, h);
      await tester.enterText(
        find.byKey(const ValueKey('input-field-NPM_TOKEN')),
        'secreto-falso',
      );
      await tester.tap(find.byKey(const ValueKey('save-NPM_TOKEN')));
      await tester.pump();
      await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
      expect(
        find.textContaining('No se pudo guardar la respuesta en este teléfono'),
        findsOneWidget,
      );
      expect(find.text('Aprobaste la solicitud'), findsNothing);
      expect(h.worker.responseCalls, isEmpty);
      expect(h.controller.hasCredential(testMailbox, 'npm-publicar'), isFalse);
      expect(h.controller.isAnswered(testMailbox, payload.id), isFalse);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'lectura permanente: Reintentar y Borrar y empezar de nuevo con confirmación',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final h = await makeHarness(failRead: true);
      h.security.readErrorCode = 'secureStorePermanent';
      await h.controller.retryLoadState();
      await pumpApp(tester, h.controller);
      expect(h.controller.stateLoadPermanent, isTrue);
      expect(
        find.textContaining('La llave del almacén no está'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('retry-load-button')), findsOneWidget);
      expect(find.byKey(const ValueKey('reset-load-button')), findsOneWidget);
      expect(find.text('Borrar y empezar de nuevo'), findsOneWidget);
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('reset-load-button')),
      );
      expect(find.text('¿Borrar todo y empezar de nuevo?'), findsOneWidget);
      expect(
        find.textContaining('Se borrarán los emparejamientos'),
        findsOneWidget,
      );
      await scrollAndTap(tester, find.text('Cancelar'));
      expect(h.controller.stateLoadFailed, isTrue);
      expect(h.security.storage.containsKey('csign_state_v1'), isTrue);
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('reset-load-button')),
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('confirm-reset-load-button')),
      );
      await tester.pumpAndSettle();
      expect(h.controller.stateLoadFailed, isFalse);
      expect(h.security.storage.containsKey('csign_state_v1'), isFalse);
      expect(h.security.deleteKeyCalls, 1);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'llave ausente con huella disponible muestra volver a emparejar con texto propio',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final h = await makeHarness(
        pairings: [
          testStoredPairing(
            credentials: [
              credentialFor(
                name: 'npm-publicar',
                value: 'falso',
                savedAt: baseNow,
              ),
            ],
          ),
        ],
      );
      h.security.hasKey = false;
      await h.controller.checkSecurityStatus();
      expect(h.controller.requiresRepair, isTrue);
      expect(h.controller.repairReason, RepairReason.missingKey);
      expect(h.controller.biometricUnavailable, isFalse);
      await pumpApp(tester, h.controller);
      expect(
        find.text('No encontramos la llave de este celular'),
        findsOneWidget,
      );
      expect(find.textContaining('reinicia el celular'), findsOneWidget);
      expect(
        find.textContaining('necesitas configurar una huella'),
        findsNothing,
      );
      expect(h.controller.pairings, hasLength(1));
      expect(h.security.deleteKeyCalls, 0);
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('repair-pair-button')),
      );
      expect(
        find.text('¿Borrar emparejamientos y credenciales?'),
        findsOneWidget,
      );
      await scrollAndTap(tester, find.text('Cancelar'));
      expect(h.controller.pairings, hasLength(1));
      expect(h.security.deleteKeyCalls, 0);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'sin conexión conserva solicitudes y notificación no comprobada avisa conexión',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        reason: 'Publicar la versión 1.2.0',
        command: const ['/usr/bin/npm', 'publish'],
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final h = await makeHarness(
        envelopes: [await makeEnvelope(payload: payload)],
      );
      expect(h.controller.pending, hasLength(1));
      h.worker.offline = true;
      await h.controller.refresh();
      await pumpApp(tester, h.controller);
      expect(find.text('Publicar la versión 1.2.0'), findsOneWidget);
      expect(find.text('Nada por responder'), findsNothing);
      expect(find.text('No se pudo comprobar'), findsNothing);
      await cleanup(tester, h.controller);

      final h2 = await makeHarness();
      h2.worker.offline = true;
      await h2.controller.refresh();
      await pumpApp(tester, h2.controller);
      expect(find.text('No se pudo comprobar'), findsOneWidget);
      expect(find.text('Nada por responder'), findsNothing);
      h2.push.openedController.add(
        PushTarget(mailbox: testMailbox, requestId: nextTestId()),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('No se pudo comprobar la solicitud. Revisa la conexión.'),
        findsOneWidget,
      );
      expect(find.textContaining('ya no está disponible'), findsNothing);
      await cleanup(tester, h2.controller);
    },
  );

  testWidgets(
    'dos campos con Guardar al mismo nombre: no se aprueba y se explica junto al campo',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final payload = await testPayload(
        command: const ['/usr/bin/npm'],
        inputs: [
          testInput(name: 'A', label: 'Primero', saved: 'clave'),
          testInput(name: 'B', label: 'Segundo', saved: 'clave'),
        ],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final h = await makeHarness(
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpRequest(tester, h);
      await tester.enterText(
        find.byKey(const ValueKey('input-field-A')),
        'uno',
      );
      await tester.enterText(
        find.byKey(const ValueKey('input-field-B')),
        'dos',
      );
      await tester.pump();
      await scrollAndTap(tester, find.byKey(const ValueKey('save-A')));
      expect(
        tester
            .widget<FilledButton>(find.byKey(const ValueKey('approve-button')))
            .onPressed,
        isNotNull,
      );
      await scrollAndTap(tester, find.byKey(const ValueKey('save-B')));
      expect(
        tester
            .widget<FilledButton>(find.byKey(const ValueKey('approve-button')))
            .onPressed,
        isNull,
      );
      expect(find.byKey(const ValueKey('duplicate-save-A')), findsOneWidget);
      expect(find.byKey(const ValueKey('duplicate-save-B')), findsOneWidget);
      expect(
        find.textContaining('Otro campo también guarda como clave'),
        findsWidgets,
      );
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('approval-hint'))).data,
        contains('Revisa los nombres de guardar duplicados'),
      );
      expect(h.security.authorizeCalls, 0);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets('emparejamiento pendiente vencido muestra el mensaje exacto', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final pending = PendingPairing(
      mailbox: 'ECESExQVFhcYGRobHB0eHw',
      workerUrl: testWorkerUrl,
      pcName: 'oxa-pc nuevo',
      pcSigPub: testPcPub,
      root: testRoot,
      pairToken: '7jEbHd_Lz-kfFYiILCb6yeIBYzapG67EwqYJLAkiqJc',
      createdAt: baseNow - 301,
    );
    final h = await makeHarness(
      pairings: const <StoredPairing>[],
      pendingPairings: [pending],
    );
    h.worker.requestError = const WorkerException(
      WorkerErrorKind.unauthorized,
      statusCode: 401,
    );
    await pumpApp(tester, h.controller);
    await tester.tap(find.byKey(const ValueKey('open-pc-pending')));
    await tester.pumpAndSettle();
    await scrollAndTap(
      tester,
      find.byKey(const ValueKey('check-pending-ECESExQVFhcYGRobHB0eHw')),
    );
    expect(
      find.text(
        'El emparejamiento venció. Bórralo y genera otro código en el PC.',
      ),
      findsOneWidget,
    );
    await cleanup(tester, h.controller);
  });

  testWidgets('desemparejar avisa si no se pudieron borrar las llaves', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final h = await makeHarness();
    await pumpApp(tester, h.controller);
    await tester.tap(find.byKey(const ValueKey('nav-ajustes')));
    await tester.pumpAndSettle();
    h.security.failDeleteKey = true;
    await openUnpair(tester);
    await scrollAndTap(
      tester,
      find.byKey(const ValueKey('confirm-unpair-button')),
    );
    expect(
      find.textContaining('No se pudieron borrar las llaves del teléfono'),
      findsOneWidget,
    );
    expect(find.textContaining('PC desemparejado'), findsNothing);
    expect(h.controller.pairings, hasLength(1));
    expect(
      find.byKey(ValueKey('pairing-${testStoredPairing().mailbox}')),
      findsOneWidget,
    );
    await cleanup(tester, h.controller);
  });
  testWidgets(
    'emparejar pendiente vencido en la pantalla del código muestra el mensaje exacto',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final h = await makeHarness(preload: false);
      h.worker.reveal = testReveal();
      await pumpScreen(
        tester,
        PairScreen(
          controller: h.controller,
          scannerBuilder: (context, onDetected) => ElevatedButton(
            key: const ValueKey('fake-scan'),
            onPressed: () => onDetected(makeQr()),
            child: const Text('Escanear QR'),
          ),
        ),
      );
      await scrollAndTap(tester, find.byKey(const ValueKey('fake-scan')));
      expect(h.controller.pendingPairings, hasLength(1));
      h.clock.advance(const Duration(seconds: 301));
      h.worker.requestError = const WorkerException(
        WorkerErrorKind.unauthorized,
        statusCode: 401,
      );
      await scrollAndTap(
        tester,
        find.byKey(const ValueKey('pair-confirmed-button')),
      );
      expect(
        find.text(
          'El emparejamiento venció. Bórralo y genera otro código en el PC.',
        ),
        findsOneWidget,
      );
      expect(h.controller.pendingPairings, hasLength(1));
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'Credenciales: agregar vive en la barra superior; el botón grande solo en el estado vacío',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final withCredential = await makeHarness(
        pairings: [
          testStoredPairing(
            credentials: [
              credentialFor(name: 'npm-publicar', value: 'valor-falso'),
            ],
          ),
        ],
      );
      await pumpApp(tester, withCredential.controller);
      await tester.tap(find.byKey(const ValueKey('nav-credenciales')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('add-credential-action')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('add-credential-button')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('add-credential-action')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('credential-name-field')),
        findsOneWidget,
      );
      await cleanup(tester, withCredential.controller);

      final empty = await makeHarness();
      await pumpApp(tester, empty.controller);
      await tester.tap(find.byKey(const ValueKey('nav-credenciales')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('add-credential-action')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('add-credential-button')),
        findsOneWidget,
      );
      await cleanup(tester, empty.controller);

      // Sin PC emparejado no hay dónde guardar: ninguno de los dos.
      final unpaired = await makeHarness(preload: false);
      await pumpApp(tester, unpaired.controller);
      await tester.tap(find.byKey(const ValueKey('nav-credenciales')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('add-credential-action')), findsNothing);
      expect(find.byKey(const ValueKey('add-credential-button')), findsNothing);
      await cleanup(tester, unpaired.controller);
    },
  );

  testWidgets('Menú de fila: hoja con íconos, sin Entregar sin preguntar', (
    tester,
  ) async {
    setViewport(tester, const Size(412, 915));
    final h = await makeHarness(
      pairings: [
        testStoredPairing(
          credentials: [
            credentialFor(name: 'npm-publicar', value: 'valor-falso'),
          ],
        ),
      ],
    );
    await pumpApp(tester, h.controller);
    await tester.tap(find.byKey(const ValueKey('nav-credenciales')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('credential-menu-$testMailbox-npm-publicar')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(
      find.byKey(const ValueKey('credential-rename-option')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('credential-replace-option')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('credential-select-option')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('credential-delete-option')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('credential-auto-option')), findsNothing);
    expect(find.text('Entregar sin preguntar'), findsNothing);
    // Lo destructivo va en el color de error.
    final delete = tester.widget<Text>(
      find.descendant(
        of: find.byKey(const ValueKey('credential-delete-option')),
        matching: find.text('Borrar'),
      ),
    );
    expect(delete.style?.color, CsColors.light.bad);

    await tester.tap(find.byKey(const ValueKey('credential-select-option')));
    await tester.pumpAndSettle();
    expect(find.text('1 elegida'), findsOneWidget);
    await cleanup(tester, h.controller);
  });

  testWidgets(
    'Detalle de credencial: el menú de la barra renombra, reemplaza y borra',
    (tester) async {
      setViewport(tester, const Size(412, 915));
      final h = await makeHarness(
        pairings: [
          testStoredPairing(
            credentials: [
              credentialFor(name: 'npm-publicar', value: 'valor-falso'),
            ],
          ),
        ],
      );
      await pumpApp(tester, h.controller);
      await tester.tap(find.byKey(const ValueKey('nav-credenciales')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('credential-row-$testMailbox-npm-publicar')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('credential-detail-name')),
        findsOneWidget,
      );

      Future<void> openMenu() async {
        await tester.tap(find.byKey(const ValueKey('credential-detail-menu')));
        await tester.pumpAndSettle();
      }

      await openMenu();
      expect(find.byKey(const ValueKey('detail-rename')), findsOneWidget);
      expect(find.byKey(const ValueKey('detail-replace')), findsOneWidget);
      expect(find.byKey(const ValueKey('detail-delete')), findsOneWidget);
      final delete = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const ValueKey('detail-delete')),
          matching: find.text('Borrar'),
        ),
      );
      expect(delete.style?.color, CsColors.light.bad);

      // Renombrar: la pantalla sigue con el nombre nuevo.
      await tester.tap(find.byKey(const ValueKey('detail-rename')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('rename-credential-field')),
        'npm-otra',
      );
      await tester.tap(
        find.byKey(const ValueKey('confirm-rename-credential-button')),
      );
      await tester.pumpAndSettle();
      expect(h.controller.credentialsFor(testMailbox).map((c) => c.name), [
        'npm-otra',
      ]);
      expect(
        tester
            .widget<UntrustedText>(
              find.byKey(const ValueKey('credential-detail-name')),
            )
            .text,
        'npm-otra',
      );
      expect(find.text('Credencial no encontrada.'), findsNothing);

      // Reemplazar abre el diálogo del valor.
      await openMenu();
      await tester.tap(find.byKey(const ValueKey('detail-replace')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('credential-value-field')),
        findsOneWidget,
      );
      await tester.tap(find.text('Cancelar'));
      await tester.pumpAndSettle();
      expect(h.controller.credentialsFor(testMailbox), hasLength(1));

      // Borrar pide confirmación y vuelve a la lista.
      await openMenu();
      await tester.tap(find.byKey(const ValueKey('detail-delete')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancelar'));
      await tester.pumpAndSettle();
      expect(h.controller.credentialsFor(testMailbox), hasLength(1));
      await openMenu();
      await tester.tap(find.byKey(const ValueKey('detail-delete')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('confirm-delete-credential-button')),
      );
      await tester.pumpAndSettle();
      expect(h.controller.credentialsFor(testMailbox), isEmpty);
      expect(
        find.byKey(const ValueKey('credential-detail-name')),
        findsNothing,
      );
      await cleanup(tester, h.controller);
    },
  );
}
