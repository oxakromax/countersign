import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vistobueno/app.dart';
import 'package:vistobueno/protocol/protocol.dart';
import 'package:vistobueno/services/push_service.dart';
import 'package:vistobueno/services/security_service.dart';
import 'package:vistobueno/services/worker_client.dart';
import 'package:vistobueno/state/app_controller.dart';
import 'package:vistobueno/state/stored_state.dart';
import 'package:vistobueno/ui/pair_screen.dart';
import 'package:vistobueno/ui/request_screen.dart';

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
  bool preload = true,
  int nowSeconds = baseNow,
  List<RequestEnvelope>? envelopes,
  bool initialize = true,
}) async {
  final security = FakeSecurityService();
  final worker = FakeWorkerClient();
  final push = FakePushService();
  final clock = FakeClock(clockFrom(nowSeconds));
  if (preload) {
    security.storage['vb_state_v1'] = encodeStoredState(
      StoredState(
        pairings: pairings ?? <StoredPairing>[testStoredPairing()],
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

Future<void> pumpApp(WidgetTester tester, AppController controller) async {
  await tester.pumpWidget(VistobuenoApp(controller: controller));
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

Future<void> scrollAndTap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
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

void useVectorSigner(FakeSecurityService security) {
  security.onSign = (data, summary) async {
    return SignOutcome.success(await signWithVectorPhoneKey(data));
  };
}

String makeQr({
  String workerUrl = testWorkerUrl,
  String pcName = 'POCO de prueba ñ',
}) {
  return buildPairingQrPayload(
    workerUrl: workerUrl,
    mailbox: testMailbox,
    pairSecret: b64Decode(testPairSecret),
    pcSigPub: b64Decode(testPcPub),
    pcName: pcName,
  );
}

void main() {
  testWidgets('Inicio vacío y sin conexión', (tester) async {
    final empty = await makeHarness(preload: false);
    await pumpApp(tester, empty.controller);
    expect(find.text('Aún no hay ningún PC emparejado'), findsOneWidget);
    expect(find.text('No hay solicitudes pendientes'), findsOneWidget);
    expect(find.byKey(const ValueKey('empty-pair-button')), findsOneWidget);
    expect(find.byTooltip('Ajustes'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await cleanup(tester, empty.controller);

    final offline = await makeHarness();
    offline.worker.offline = true;
    await offline.controller.refresh();
    await pumpApp(tester, offline.controller);
    expect(find.text('Sin conexión'), findsOneWidget);
    expect(find.text('PC de prueba'), findsOneWidget);
    await cleanup(tester, offline.controller);
  });

  testWidgets(
    'Inicio muestra cuenta regresiva, desliza y vuelve a actualizar',
    (tester) async {
      final payload = await testPayload(
        createdAt: baseNow,
        expiresAt: baseNow + 125,
      );
      final envelope = await makeEnvelope(payload: payload);
      final h = await makeHarness(envelopes: [envelope]);
      await pumpApp(tester, h.controller);
      expect(find.text('PC de prueba'), findsOneWidget);
      expect(find.textContaining('NPM_TOKEN'), findsOneWidget);
      expect(find.text('2:05 restantes'), findsOneWidget);

      h.clock.advance(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('2:00 restantes'), findsOneWidget);

      // Deslizar hacia abajo recarga.
      final beforePull = h.worker.getRequestsCalls;
      await tester.fling(find.byType(ListView), const Offset(0, 300), 1000);
      await tester.pumpAndSettle();
      expect(h.worker.getRequestsCalls, greaterThan(beforePull));

      // Volver a la app recarga.
      final beforeResume = h.worker.getRequestsCalls;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(h.worker.getRequestsCalls, greaterThan(beforeResume));

      await cleanup(tester, h.controller);
    },
  );

  testWidgets('Solicitud muestra texto no confiable y comando completo', (
    tester,
  ) async {
    final payload = await testPayload(
      label: 'NPM_\u202ETOKEN',
      requester: 'cl\u0007aude',
      host: 'pc\u202E',
      reason: 'publicar <paquete> \u0007 y \u202Etrampa',
      command: const [
        'npm',
        'publish',
        '--tag',
        'valor\tcon\ttab',
        '\u202Etxt',
        'línea\nnueva',
      ],
      cwd: '/tmp/dir\u0000x',
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await makeEnvelope(payload: payload);
    final h = await makeHarness(envelopes: [envelope]);
    await pumpApp(tester, h.controller);
    await tester.tap(find.textContaining('NPM_'));
    await tester.pumpAndSettle();

    expect(find.text('Solicitud'), findsOneWidget);
    expect(find.textContaining('cl[U+0007]aude'), findsOneWidget);
    expect(find.textContaining('pc[U+202E]'), findsOneWidget);
    expect(find.textContaining('publicar <paquete> [U+0007]'), findsOneWidget);
    expect(find.textContaining('NPM_[U+202E]TOKEN'), findsWidgets);
    expect(find.text('/tmp/dir[U+0000]x'), findsOneWidget);
    expect(find.text('Comando completo'), findsOneWidget);
    for (var i = 0; i < payload.command.length; i++) {
      expect(find.byKey(ValueKey('command-arg-$i')), findsOneWidget);
    }
    expect(find.text('valor[U+0009]con[U+0009]tab'), findsOneWidget);
    expect(find.text('[U+202E]txt'), findsOneWidget);
    expect(find.text('línea[U+000A]nueva'), findsOneWidget);
    expect(find.text('Aprobar'), findsOneWidget);
    expect(find.text('Rechazar'), findsOneWidget);
    expectNoRawControls(tester);
    expect(tester.takeException(), isNull);
    await cleanup(tester, h.controller);
  });

  testWidgets('Solicitud accesible con texto grande y tema oscuro', (
    tester,
  ) async {
    final payload = await testPayload(
      reason: ' motivo largo ' * 8,
      command: const ['comando', '--opcion=valor-muy-largo-para-probar'],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await makeEnvelope(payload: payload);
    final h = await makeHarness(envelopes: [envelope]);
    final pending = h.controller.pending.single;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: true, brightness: Brightness.dark),
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2.0)),
            child: RequestScreen(controller: h.controller, request: pending),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Comando completo'), findsOneWidget);
    expect(find.text('Aprobar'), findsOneWidget);
    expect(find.text('Rechazar'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await cleanup(tester, h.controller);
  });

  testWidgets('Campo secreto oculto y se limpia al enviar y cancelar', (
    tester,
  ) async {
    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await makeEnvelope(payload: payload);
    final h = await makeHarness(envelopes: [envelope]);
    final pending = h.controller.pending.single;
    final completer = Completer<SignOutcome>();
    h.security.onSign = (_, _) => completer.future;

    await tester.pumpWidget(
      MaterialApp(
        home: RequestScreen(controller: h.controller, request: pending),
      ),
    );
    await tester.pumpAndSettle();

    final fieldFinder = find.byKey(const ValueKey('secret-field'));
    final field = tester.widget<TextField>(fieldFinder);
    expect(field.obscureText, isTrue);
    expect(field.enableSuggestions, isFalse);
    expect(field.autocorrect, isFalse);
    expect(field.enableIMEPersonalizedLearning, isFalse);
    expect(field.smartDashesType, SmartDashesType.disabled);
    expect(field.smartQuotesType, SmartQuotesType.disabled);
    expect(field.spellCheckConfiguration?.spellCheckEnabled, isFalse);
    expect(field.autofillHints, isNull);

    await tester.enterText(fieldFinder, 'secreto-falso-1');
    final approveFinder = find.byKey(const ValueKey('approve-button'));
    await tester.ensureVisible(approveFinder);
    await tester.pumpAndSettle();
    await tester.tap(approveFinder);
    for (var i = 0; i < 20 && h.security.signCalls == 0; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    await tester.pump();
    expect(h.security.signCalls, 1);
    expect(tester.widget<TextField>(fieldFinder).controller?.text, isEmpty);
    for (final text in renderedTexts(tester)) {
      expect(text.contains('secreto-falso-1'), isFalse);
    }
    final data = h.security.signHistory.single.data;
    completer.complete(SignOutcome.success(await signWithVectorPhoneKey(data)));
    await tester.pumpAndSettle();
    expect(find.text('Solicitud ya respondida'), findsOneWidget);
    expect(find.byKey(const ValueKey('secret-field')), findsNothing);
    expect(h.worker.responseCalls, hasLength(1));
    await cleanup(tester, h.controller);
  });

  testWidgets(
    'Solicitud se limpia al cancelar la huella y al pasar a segundo plano',
    (tester) async {
      final payload = await testPayload(
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await makeEnvelope(payload: payload);
      final h = await makeHarness(envelopes: [envelope]);
      final pending = h.controller.pending.single;
      h.security.onSign = (_, _) async =>
          const SignOutcome.failure('cancelled');

      await tester.pumpWidget(
        MaterialApp(
          home: RequestScreen(controller: h.controller, request: pending),
        ),
      );
      await tester.pumpAndSettle();

      final fieldFinder = find.byKey(const ValueKey('secret-field'));
      await tester.enterText(fieldFinder, 'secreto-cancelado');
      await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
      expect(find.text('Aprobación cancelada.'), findsOneWidget);
      expect(tester.widget<TextField>(fieldFinder).controller?.text, isEmpty);
      expect(h.worker.responseCalls, isEmpty);

      await tester.enterText(fieldFinder, 'secreto-fondo');
      backgroundApp(tester);
      await tester.pump();
      expect(tester.widget<TextField>(fieldFinder).controller?.text, isEmpty);
      for (final text in renderedTexts(tester)) {
        expect(text.contains('secreto-fondo'), isFalse);
      }
      foregroundApp(tester);
      await tester.pumpAndSettle();
      await cleanup(tester, h.controller);
    },
  );

  testWidgets('Rechazar no pide huella y limpia el secreto', (tester) async {
    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await makeEnvelope(payload: payload);
    final h = await makeHarness(envelopes: [envelope]);
    final pending = h.controller.pending.single;
    await tester.pumpWidget(
      MaterialApp(
        home: RequestScreen(controller: h.controller, request: pending),
      ),
    );
    await tester.pumpAndSettle();

    final fieldFinder = find.byKey(const ValueKey('secret-field'));
    await tester.enterText(fieldFinder, 'no-lo-guardes');
    await scrollAndTap(tester, find.byKey(const ValueKey('deny-button')));
    expect(h.security.signCalls, 0);
    expect(h.worker.responseCalls.single.response.alg, algHS256);
    expect(find.text('Solicitud ya respondida'), findsOneWidget);
    expect(find.textContaining('Rechazada'), findsOneWidget);
    expect(find.byKey(const ValueKey('secret-field')), findsNothing);
    for (final text in renderedTexts(tester)) {
      expect(text.contains('no-lo-guardes'), isFalse);
    }
    await cleanup(tester, h.controller);
  });

  testWidgets('Vencimiento durante la escritura limpia el campo y bloquea', (
    tester,
  ) async {
    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 3,
    );
    final envelope = await makeEnvelope(payload: payload);
    final h = await makeHarness(envelopes: [envelope]);
    final pending = h.controller.pending.single;
    await tester.pumpWidget(
      MaterialApp(
        home: RequestScreen(controller: h.controller, request: pending),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));

    final fieldFinder = find.byKey(const ValueKey('secret-field'));
    await tester.enterText(fieldFinder, 'vencido-mientras-escribo');
    h.clock.advance(const Duration(seconds: 4));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Solicitud vencida'), findsOneWidget);
    expect(find.byKey(const ValueKey('secret-field')), findsNothing);
    expect(find.byKey(const ValueKey('approve-button')), findsNothing);
    expect(find.byKey(const ValueKey('deny-button')), findsNothing);
    expect(h.worker.responseCalls, isEmpty);
    for (final text in renderedTexts(tester)) {
      expect(text.contains('vencido-mientras-escribo'), isFalse);
    }
    await cleanup(tester, h.controller);
  });

  testWidgets(
    'Huella no disponible deshabilita aprobar pero permite rechazar',
    (tester) async {
      final payload = await testPayload(
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await makeEnvelope(payload: payload);
      final h = await makeHarness(envelopes: [envelope]);
      final pending = h.controller.pending.single;
      h.security.biometric = BiometricAvailability.unavailable;
      await h.controller.checkSecurityStatus();

      await tester.pumpWidget(
        MaterialApp(
          home: RequestScreen(controller: h.controller, request: pending),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Huella no disponible'), findsOneWidget);
      final approveButton = tester.widget<FilledButton>(
        find.byKey(const ValueKey('approve-button')),
      );
      expect(approveButton.onPressed, isNull);
      final denyButton = tester.widget<OutlinedButton>(
        find.byKey(const ValueKey('deny-button')),
      );
      expect(denyButton.onPressed, isNotNull);

      await scrollAndTap(tester, find.byKey(const ValueKey('deny-button')));
      expect(h.security.signCalls, 0);
      expect(find.text('Solicitud ya respondida'), findsOneWidget);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets('Ya respondida al recibir 409 del Worker', (tester) async {
    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await makeEnvelope(payload: payload);
    final h = await makeHarness(envelopes: [envelope]);
    useVectorSigner(h.security);
    h.worker.uploadResult = ResponseUploadResult.alreadyAnswered;
    final pending = h.controller.pending.single;

    await tester.pumpWidget(
      MaterialApp(
        home: RequestScreen(controller: h.controller, request: pending),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('secret-field')),
      'secreto-viejo',
    );
    await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
    expect(find.text('Solicitud ya respondida'), findsOneWidget);
    expect(
      find.textContaining('Ya respondiste esta solicitud'),
      findsOneWidget,
    );
    expect(h.controller.isAnswered(testMailbox, payload.id), isTrue);
    await cleanup(tester, h.controller);
  });

  testWidgets('Huella cambiada exige volver a emparejar', (tester) async {
    final h = await makeHarness();
    h.security.biometric = BiometricAvailability.changed;
    await h.controller.refresh();
    expect(h.controller.requiresRepair, isTrue);
    await pumpApp(tester, h.controller);
    expect(find.text('Vuelve a emparejar'), findsOneWidget);
    expect(find.byKey(const ValueKey('repair-pair-button')), findsOneWidget);
    await cleanup(tester, h.controller);

    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await makeEnvelope(payload: payload);
    final h2 = await makeHarness(envelopes: [envelope]);
    h2.security.onSign = (_, _) async => const SignOutcome.failure('changed');
    final pending = h2.controller.pending.single;
    await tester.pumpWidget(
      MaterialApp(
        home: RequestScreen(controller: h2.controller, request: pending),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('secret-field')), 'falso');
    await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
    expect(h2.controller.requiresRepair, isTrue);
    expect(find.text('Vuelve a emparejar'), findsOneWidget);
    expect(find.byKey(const ValueKey('request-repair-button')), findsOneWidget);
    await cleanup(tester, h2.controller);
  });

  testWidgets('Emparejar escanea QR, muestra PC y código de 6 dígitos', (
    tester,
  ) async {
    final h = await makeHarness(preload: false);
    final qr = makeQr(pcName: 'PC\u202Efalso');
    await tester.pumpWidget(
      MaterialApp(
        home: PairScreen(
          controller: h.controller,
          scannerBuilder: (context, onDetected) => ElevatedButton(
            key: const ValueKey('fake-scan'),
            onPressed: () => onDetected(qr),
            child: const Text('Escanear QR'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await scrollAndTap(tester, find.byKey(const ValueKey('fake-scan')));
    expect(find.text('PC[U+202E]falso'), findsOneWidget);
    expect(find.byKey(const ValueKey('pairing-sas')), findsOneWidget);
    expect(find.text('0 7 7 0 9 2'), findsOneWidget);
    expect(h.worker.pairingCalls, hasLength(1));
    expect(h.controller.pairings, hasLength(1));
    await cleanup(tester, h.controller);
  });

  testWidgets('Emparejar rechaza QR inválido, vencido y falta de hardware', (
    tester,
  ) async {
    final h = await makeHarness(preload: false);
    var currentQr = 'no-es-un-qr';
    await tester.pumpWidget(
      MaterialApp(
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
    expect(h.controller.pairings, isEmpty);
    await cleanup(tester, h.controller);
  });

  testWidgets('Ajustes desempareja con confirmación', (tester) async {
    final h = await makeHarness();
    await pumpApp(tester, h.controller);
    await tester.tap(find.byTooltip('Ajustes'));
    await tester.pumpAndSettle();
    expect(find.text('Ajustes'), findsOneWidget);
    expect(find.text('PC de prueba'), findsOneWidget);

    final unpairButton = find.byKey(
      ValueKey('unpair-${testStoredPairing().mailbox}'),
    );
    await tester.tap(unpairButton);
    await tester.pumpAndSettle();
    expect(find.text('¿Desemparejar este PC?'), findsOneWidget);
    await tester.tap(find.text('Cancelar'));
    await tester.pumpAndSettle();
    expect(h.controller.pairings, hasLength(1));
    expect(h.worker.deleteCalls, 0);

    await tester.tap(unpairButton);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('confirm-unpair-button')));
    await tester.pumpAndSettle();
    expect(h.controller.pairings, isEmpty);
    expect(h.worker.deletedMailboxes, [testMailbox]);
    expect(h.security.deleteKeyCalls, 1);
    expect(find.text('No hay PCs emparejados'), findsOneWidget);
    expect(find.text('PC desemparejado.'), findsOneWidget);
    await cleanup(tester, h.controller);
  });

  testWidgets('Notificación de push abre la solicitud', (tester) async {
    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await makeEnvelope(payload: payload);
    final h = await makeHarness(envelopes: [envelope]);
    await pumpApp(tester, h.controller);
    expect(find.text('Inicio'), findsOneWidget);
    h.push.openedController.add(
      PushTarget(mailbox: testMailbox, requestId: payload.id),
    );
    await tester.pumpAndSettle();
    expect(find.text('Solicitud'), findsOneWidget);
    expect(find.text('Quién pide'), findsOneWidget);
    await cleanup(tester, h.controller);
  });
}
