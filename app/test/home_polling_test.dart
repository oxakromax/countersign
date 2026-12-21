import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:countersign/l10n/l10n.dart';
import 'package:countersign/protocol/protocol.dart';
import 'package:countersign/services/connectivity_service.dart';
import 'package:countersign/state/app_controller.dart';
import 'package:countersign/state/stored_state.dart';
import 'package:countersign/ui/home_screen.dart';
import 'package:countersign/ui/theme.dart';

import 'support/fakes.dart';

const int baseNow = 1800000000;

DateTime clockFrom(int seconds) =>
    DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);

class CountingController extends AppController {
  CountingController({
    required super.security,
    required super.worker,
    required super.push,
    super.clock,
    super.pollInterval,
    super.fallbackPollInterval,
    super.fcmConfigured,
    super.allowLocalHttp,
    super.retryBaseDelay,
    super.retryMaxDelay,
  });

  int expireCalls = 0;

  @override
  void expireLocally() {
    expireCalls++;
    super.expireLocally();
  }
}

class FakeConnectivityMonitor implements ConnectivityMonitor {
  final StreamController<bool> _controller = StreamController<bool>.broadcast();

  @override
  Stream<bool> get onConnectedChanged => _controller.stream;

  void emit(bool connected) {
    _controller.add(connected);
  }

  Future<void> dispose() => _controller.close();
}

class PollHarness {
  PollHarness({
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
  final CountingController controller;
}

Future<PollHarness> makePollHarness({
  bool fcmConfigured = false,
  String? pushToken,
  Duration pollInterval = const Duration(seconds: 4),
  Duration fallbackPollInterval = const Duration(seconds: 60),
  List<RequestEnvelope>? envelopes,
}) async {
  final security = FakeSecurityService();
  final worker = FakeWorkerClient();
  final push = FakePushService()..token = pushToken;
  final clock = FakeClock(clockFrom(baseNow));
  security.storage['csign_state_v1'] = encodeStoredState(
    StoredState(
      pairings: <StoredPairing>[testStoredPairing()],
      answered: AnsweredIds(),
    ),
  );
  if (envelopes != null) {
    worker.envelopesByMailbox[testMailbox] = envelopes;
  }
  final controller = CountingController(
    security: security,
    worker: worker,
    push: push,
    clock: clock.call,
    pollInterval: pollInterval,
    fallbackPollInterval: fallbackPollInterval,
    fcmConfigured: fcmConfigured,
    allowLocalHttp: true,
    retryBaseDelay: const Duration(seconds: 2),
    retryMaxDelay: const Duration(seconds: 30),
  );
  await controller.initialize();
  return PollHarness(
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

Future<void> pumpHome(
  WidgetTester tester,
  PollHarness h, {
  ConnectivityMonitor connectivity = const NoopConnectivityMonitor(),
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildCsTheme(Brightness.light),
      locale: const Locale('es'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      home: HomeScreen(controller: h.controller, connectivity: connectivity),
    ),
  );
  await tester.pump();
  await tester.pump();
}

Future<void> cleanupHome(WidgetTester tester, PollHarness h) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
  h.controller.dispose();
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

void main() {
  testWidgets(
    'con push disponible no consulta antes de 60 s y sí al pasar el respaldo',
    (tester) async {
      final h = await makePollHarness(
        fcmConfigured: true,
        pushToken: 'token-push',
      );
      expect(h.controller.pushAvailable, isTrue);
      expect(h.controller.effectivePollInterval, const Duration(seconds: 60));
      await pumpHome(tester, h);
      final before = h.worker.getRequestsCalls;
      expect(before, greaterThan(0));

      await tester.pump(const Duration(seconds: 59));
      expect(h.worker.getRequestsCalls, before);

      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(h.worker.getRequestsCalls, greaterThan(before));
      await cleanupHome(tester, h);
    },
  );

  testWidgets('sin push sigue consultando cada pollInterval', (tester) async {
    final h = await makePollHarness(fcmConfigured: true, pushToken: null);
    expect(h.controller.pushAvailable, isFalse);
    expect(h.controller.effectivePollInterval, const Duration(seconds: 4));
    await pumpHome(tester, h);
    final before = h.worker.getRequestsCalls;

    await tester.pump(const Duration(seconds: 3));
    expect(h.worker.getRequestsCalls, before);

    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(h.worker.getRequestsCalls, greaterThan(before));
    await cleanupHome(tester, h);
  });

  testWidgets('sin FCM configurado no usa el respaldo aunque haya token', (
    tester,
  ) async {
    final h = await makePollHarness(
      fcmConfigured: false,
      pushToken: 'token-sin-fcm',
    );
    expect(h.controller.pushAvailable, isFalse);
    expect(h.controller.effectivePollInterval, const Duration(seconds: 4));
    await pumpHome(tester, h);
    final before = h.worker.getRequestsCalls;

    await tester.pump(const Duration(seconds: 3));
    expect(h.worker.getRequestsCalls, before);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(h.worker.getRequestsCalls, greaterThan(before));
    await cleanupHome(tester, h);
  });

  testWidgets('la pantalla reprograma el respaldo cuando cambia el token', (
    tester,
  ) async {
    final h = await makePollHarness(fcmConfigured: true, pushToken: null);
    await pumpHome(tester, h);

    h.push.token = 'token-nuevo';
    h.push.tokenController.add('token-nuevo');
    await tester.pump();
    await tester.pump();
    expect(h.controller.pushAvailable, isTrue);
    expect(h.controller.effectivePollInterval, const Duration(seconds: 60));
    final beforeFallback = h.worker.getRequestsCalls;
    await tester.pump(const Duration(seconds: 30));
    expect(h.worker.getRequestsCalls, beforeFallback);

    h.push.token = null;
    h.push.tokenController.add('');
    await tester.pump();
    await tester.pump();
    expect(h.controller.pushAvailable, isFalse);
    expect(h.controller.effectivePollInterval, const Duration(seconds: 4));
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    expect(h.worker.getRequestsCalls, greaterThan(beforeFallback));
    await cleanupHome(tester, h);
  });

  testWidgets('en pausa no consulta y al volver consulta de inmediato', (
    tester,
  ) async {
    final h = await makePollHarness(fcmConfigured: true, pushToken: null);
    await pumpHome(tester, h);
    final beforePause = h.worker.getRequestsCalls;

    backgroundApp(tester);
    await tester.pump();
    await tester.pump(const Duration(seconds: 20));
    expect(h.worker.getRequestsCalls, beforePause);

    foregroundApp(tester);
    await tester.pump();
    await tester.pump();
    expect(h.worker.getRequestsCalls, greaterThan(beforePause));

    final afterResume = h.worker.getRequestsCalls;
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    expect(h.worker.getRequestsCalls, greaterThan(afterResume));
    await cleanupHome(tester, h);
  });

  testWidgets('en pausa tampoco consulta el respaldo con push', (tester) async {
    final h = await makePollHarness(
      fcmConfigured: true,
      pushToken: 'token-push',
    );
    await pumpHome(tester, h);
    backgroundApp(tester);
    await tester.pump();
    final before = h.worker.getRequestsCalls;
    await tester.pump(const Duration(minutes: 5));
    expect(h.worker.getRequestsCalls, before);
    foregroundApp(tester);
    await tester.pump();
    await tester.pump();
    expect(h.worker.getRequestsCalls, greaterThan(before));
    await cleanupHome(tester, h);
  });

  testWidgets('volver a tener conexión consulta de inmediato', (tester) async {
    final connectivity = FakeConnectivityMonitor();
    addTearDown(connectivity.dispose);
    final h = await makePollHarness(
      fcmConfigured: true,
      pushToken: 'token-push',
      pollInterval: const Duration(hours: 1),
      fallbackPollInterval: const Duration(hours: 1),
    );
    await pumpHome(tester, h, connectivity: connectivity);
    final before = h.worker.getRequestsCalls;

    connectivity.emit(false);
    await tester.pump();
    expect(h.worker.getRequestsCalls, before);

    connectivity.emit(true);
    await tester.pump();
    await tester.pump();
    expect(h.worker.getRequestsCalls, greaterThan(before));

    backgroundApp(tester);
    await tester.pump();
    final paused = h.worker.getRequestsCalls;
    connectivity.emit(false);
    await tester.pump();
    connectivity.emit(true);
    await tester.pump();
    await tester.pump();
    expect(h.worker.getRequestsCalls, paused);
    foregroundApp(tester);
    await tester.pump();
    await tester.pump();
    expect(h.worker.getRequestsCalls, greaterThan(paused));
    await cleanupHome(tester, h);
  });

  testWidgets(
    'el tic de 1 s no corre sin solicitudes y sí con cuenta regresiva',
    (tester) async {
      final empty = await makePollHarness(fcmConfigured: true, pushToken: null);
      await pumpHome(tester, empty);
      expect(empty.controller.expireCalls, 0);
      await tester.pump(const Duration(seconds: 5));
      expect(empty.controller.expireCalls, 0);
      await cleanupHome(tester, empty);

      final payload = await testPayload(
        createdAt: baseNow,
        expiresAt: baseNow + 125,
      );
      final envelope = await makeEnvelope(payload: payload);
      final h = await makePollHarness(
        fcmConfigured: true,
        pushToken: null,
        envelopes: <RequestEnvelope>[envelope],
      );
      await pumpHome(tester, h);
      expect(find.text('Vence en 2:05'), findsOneWidget);
      expect(h.controller.expireCalls, 0);

      await tester.pump(const Duration(seconds: 1));
      expect(h.controller.expireCalls, 1);

      h.clock.advance(const Duration(seconds: 130));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('1 por responder'), findsNothing);
      final afterExpiry = h.controller.expireCalls;
      await tester.pump(const Duration(seconds: 5));
      expect(h.controller.expireCalls, afterExpiry);
      await cleanupHome(tester, h);
    },
  );
}
