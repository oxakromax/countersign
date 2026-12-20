import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:countersign/l10n/l10n.dart';
import 'package:countersign/protocol/protocol.dart';
import 'package:countersign/services/security_service.dart';
import 'package:countersign/state/app_controller.dart';
import 'package:countersign/state/stored_state.dart';
import 'package:countersign/ui/credential_detail_screen.dart';
import 'package:countersign/ui/credentials_screen.dart';
import 'package:countersign/ui/request_screen.dart';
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

Future<ScreenHarness> makeHarness({List<StoredPairing>? pairings}) async {
  final security = FakeSecurityService();
  final worker = FakeWorkerClient();
  final push = FakePushService();
  final clock = FakeClock(clockFrom(baseNow));
  security.storage['csign_state_v1'] = encodeStoredState(
    StoredState(
      pairings: pairings ?? <StoredPairing>[testStoredPairing()],
      answered: AnsweredIds(),
    ),
  );
  final controller = AppController(
    security: security,
    worker: worker,
    push: push,
    clock: clock.call,
    pollInterval: const Duration(hours: 1),
    allowLocalHttp: true,
    retryBaseDelay: const Duration(seconds: 2),
    retryMaxDelay: const Duration(seconds: 30),
  );
  await controller.initialize();
  return ScreenHarness(
    security: security,
    worker: worker,
    push: push,
    clock: clock,
    controller: controller,
  );
}

void useVectorSigner(FakeSecurityService security) {
  security.onComplete = (data) async =>
      SignOutcome.success(await signWithVectorPhoneKey(data));
}

Future<void> pumpScreen(
  WidgetTester tester,
  Widget home, {
  double textScale = 1,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildCsTheme(Brightness.light),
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

StoredPairing savedPairing({String name = 'npm-publicar'}) {
  return testStoredPairing(
    credentials: <StoredCredential>[
      StoredCredential(
        name: name,
        cipher: fakeCipherFor(testMailbox, name, 'valor-secreto'),
        savedAt: baseNow - 500,
        pairs: const <CredentialPair>[
          CredentialPair(program: '', field: 'NPM_TOKEN'),
        ],
      ),
    ],
  );
}

Future<PendingRequest> pendingRememberRequest(
  ScreenHarness h, {
  required int version,
  required List<RequestInput> inputs,
}) async {
  final payload = await testPayload(
    v: version,
    command: const <String>[],
    inputs: inputs,
    createdAt: baseNow,
    expiresAt: baseNow + 300,
  );
  return testPendingRequest(
    payload: payload,
    pairing: h.controller.pairings.single,
    nowSeconds: baseNow,
    keys: await testKeys(),
  );
}

void main() {
  testWidgets(
    'Recordar en este PC: solo v2 con campos saved, apagado por defecto y opciones 1 h / 8 h',
    (tester) async {
      final h = await makeHarness(pairings: <StoredPairing>[savedPairing()]);
      useVectorSigner(h.security);
      final pending = await pendingRememberRequest(
        h,
        version: requestVersionV2,
        inputs: <RequestInput>[testInput(saved: 'npm-publicar')],
      );
      await pumpScreen(
        tester,
        RequestScreen(controller: h.controller, request: pending),
      );

      expect(find.text('Recordar en este PC'), findsOneWidget);
      expect(find.text('1 h'), findsOneWidget);
      expect(find.text('8 h'), findsOneWidget);
      expect(find.byKey(const ValueKey('remember-in-pc-help')), findsOneWidget);
      final switchFinder = find.descendant(
        of: find.byKey(const ValueKey('remember-in-pc-toggle')),
        matching: find.byType(Switch),
      );
      expect(tester.widget<Switch>(switchFinder).value, isFalse);

      // Aprobar sin activarlo produce remember 0.
      await tester.ensureVisible(find.byKey(const ValueKey('approve-button')));
      await tester.tap(find.byKey(const ValueKey('approve-button')));
      await tester.pumpAndSettle();
      expect(h.worker.responseCalls, hasLength(1));
      final body = jsonDecode(
        utf8.decode(b64Decode(h.worker.responseCalls.single.response.body)),
      ) as Map<String, dynamic>;
      expect(body['v'], 2);
      expect(body['remember'], 0);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets('Recordar en este PC: activar 1 h y 8 h produce 3600 / 28800', (
    tester,
  ) async {
    for (final option in <(String, int)>[('1 h', 3600), ('8 h', 28800)]) {
      final h = await makeHarness(pairings: <StoredPairing>[savedPairing()]);
      useVectorSigner(h.security);
      final pending = await pendingRememberRequest(
        h,
        version: requestVersionV2,
        inputs: <RequestInput>[testInput(saved: 'npm-publicar')],
      );
      await pumpScreen(
        tester,
        RequestScreen(controller: h.controller, request: pending),
      );

      final toggle = find.byKey(const ValueKey('remember-in-pc-toggle'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pump();
      final optionKey = option.$1 == '1 h'
          ? const ValueKey('remember-option-1h')
          : const ValueKey('remember-option-8h');
      await tester.ensureVisible(find.byKey(optionKey));
      await tester.tap(find.byKey(optionKey));
      await tester.pump();
      await tester.ensureVisible(find.byKey(const ValueKey('approve-button')));
      await tester.tap(find.byKey(const ValueKey('approve-button')));
      await tester.pumpAndSettle();
      expect(h.worker.responseCalls, hasLength(1));
      final body = jsonDecode(
        utf8.decode(b64Decode(h.worker.responseCalls.single.response.body)),
      ) as Map<String, dynamic>;
      expect(body['remember'], option.$2);
      await cleanup(tester, h.controller);
    }
  });

  testWidgets(
    'Recordar en este PC no aparece en v1 ni en v2 sin campos saved',
    (tester) async {
      // v1 con saved.
      var h = await makeHarness(pairings: <StoredPairing>[savedPairing()]);
      var pending = await pendingRememberRequest(
        h,
        version: requestVersionV1,
        inputs: <RequestInput>[testInput(saved: 'npm-publicar')],
      );
      await pumpScreen(
        tester,
        RequestScreen(controller: h.controller, request: pending),
      );
      expect(find.text('Recordar en este PC'), findsNothing);
      await cleanup(tester, h.controller);

      // v2 con campo sin saved.
      h = await makeHarness(pairings: <StoredPairing>[savedPairing()]);
      pending = await pendingRememberRequest(
        h,
        version: requestVersionV2,
        inputs: <RequestInput>[testInput(saved: '')],
      );
      await pumpScreen(
        tester,
        RequestScreen(controller: h.controller, request: pending),
      );
      expect(find.text('Recordar en este PC'), findsNothing);
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'Detalle de credencial: Entregar sin preguntar pide huella, vence y se quita',
    (tester) async {
      tester.view.physicalSize = const Size(2400, 3600);
      addTearDown(tester.view.resetPhysicalSize);
      final h = await makeHarness(pairings: <StoredPairing>[savedPairing()]);
      await pumpScreen(tester, CredentialsScreen(controller: h.controller));
      final row = find.byKey(
        ValueKey('credential-row-$testMailbox-npm-publicar'),
      );
      await tester.ensureVisible(row);
      await tester.tap(row);
      await tester.pumpAndSettle();

      expect(find.text('Entregar sin preguntar'), findsOneWidget);
      expect(find.byKey(const ValueKey('auto-rule-risk')), findsOneWidget);
      expect(find.text('1 h'), findsOneWidget);
      expect(find.text('8 h'), findsOneWidget);
      expect(find.text('24 h'), findsOneWidget);
      expect(find.text('7 días'), findsOneWidget);
      expect(find.text('Hasta que la quite'), findsOneWidget);

      final sevenDays = find.byKey(const ValueKey('auto-rule-duration-604800'));
      await tester.ensureVisible(sevenDays);
      await tester.tap(sevenDays);
      await tester.pump();
      final enable = find.byKey(const ValueKey('enable-auto-rule-button'));
      await tester.ensureVisible(enable);
      await tester.tap(enable);
      await tester.pumpAndSettle();

      expect(h.security.confirmCalls, 1);
      expect(
        h.controller.isAutoRuleActive(testMailbox, 'npm-publicar'),
        isTrue,
      );
      final rule = h.controller.autoRuleFor(testMailbox, 'npm-publicar')!;
      expect(rule.expiresAt, baseNow + 604800);
      // Al activar vuelve a la lista, avisa y marca la credencial.
      expect(
        find.byKey(const ValueKey('enable-auto-rule-button')),
        findsNothing,
      );
      expect(
        find.textContaining('Entrega automática activada para npm-publicar'),
        findsOneWidget,
      );
      expect(
        find.textContaining('próxima aprobación con huella'),
        findsOneWidget,
      );
      expect(
        find.byKey(ValueKey('credential-auto-$testMailbox-npm-publicar')),
        findsOneWidget,
      );
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('auto-rule-active')), findsOneWidget);
      expect(
        find.textContaining(
          RegExp(r'^Vence el \d+ \w+( \d{4})? a las \d+:\d\d \(en 7 días\)$'),
        ),
        findsOneWidget,
      );

      final remove = find.byKey(const ValueKey('remove-auto-rule-button'));
      await tester.ensureVisible(remove);
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(h.controller.autoRuleFor(testMailbox, 'npm-publicar'), isNull);
      expect(h.security.autoKeys.containsKey(testMailbox), isFalse);
      expect(h.security.deleteAutoKeyCalls, 1);
      expect(
        find.textContaining('npm-publicar vuelve a pedir tu huella'),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('remove-auto-rule-button')),
        findsNothing,
      );
      expect(
        find.byKey(ValueKey('credential-auto-$testMailbox-npm-publicar')),
        findsNothing,
      );
      await cleanup(tester, h.controller);
    },
  );

  testWidgets(
    'Detalle de credencial: Hasta que la quite no tiene vencimiento',
    (tester) async {
      tester.view.physicalSize = const Size(2400, 3600);
      addTearDown(tester.view.resetPhysicalSize);
      final h = await makeHarness(pairings: <StoredPairing>[savedPairing()]);
      await pumpScreen(tester, CredentialsScreen(controller: h.controller));
      await tester.tap(
        find.byKey(ValueKey('credential-row-$testMailbox-npm-publicar')),
      );
      await tester.pumpAndSettle();

      final forever = find.byKey(const ValueKey('auto-rule-duration-forever'));
      await tester.ensureVisible(forever);
      await tester.tap(forever);
      await tester.pump();
      final enable = find.byKey(const ValueKey('enable-auto-rule-button'));
      await tester.ensureVisible(enable);
      await tester.tap(enable);
      await tester.pumpAndSettle();

      expect(
        h.controller.autoRuleFor(testMailbox, 'npm-publicar')!.expiresAt,
        isNull,
      );
      expect(find.textContaining('hasta que la quites'), findsWidgets);
      expect(
        find.text('Entrega sin preguntar, hasta que la quites'),
        findsOneWidget,
      );
      await cleanup(tester, h.controller);
    },
  );

  testWidgets('Detalle y recordar caben al 200 % de texto', (tester) async {
    final h = await makeHarness(pairings: <StoredPairing>[savedPairing()]);
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await pumpScreen(
      tester,
      CredentialDetailScreen(
        controller: h.controller,
        mailbox: testMailbox,
        credentialName: 'npm-publicar',
      ),
      textScale: 2,
    );
    await cleanup(tester, h.controller);
  });
}
