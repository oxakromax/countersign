import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:countersign/l10n/l10n.dart';
import 'package:countersign/protocol/protocol.dart';
import 'package:countersign/services/security_service.dart';
import 'package:countersign/state/app_controller.dart';
import 'package:countersign/state/stored_state.dart';
import 'package:countersign/ui/request_screen.dart';
import 'package:countersign/ui/theme.dart';

import 'support/fakes.dart';

void main() {
  testWidgets('perder el foco con el diálogo de huella no altera el valor', (
    tester,
  ) async {
    const now = 1800000000;
    final security = FakeSecurityService();
    final worker = FakeWorkerClient();
    String? savedCipherInput;
    security.storage['csign_state_v1'] = encodeStoredState(
      StoredState(pairings: [testStoredPairing()], answered: AnsweredIds()),
    );
    final controller = AppController(
      security: security,
      worker: worker,
      push: FakePushService(),
      clock: FakeClock(
        DateTime.fromMillisecondsSinceEpoch(now * 1000, isUtc: true),
      ).call,
      pollInterval: const Duration(hours: 1),
      allowLocalHttp: true,
    );
    late PendingRequest pending;
    await tester.runAsync(() async {
      await controller.initialize();
      pending = await testPendingRequest(
        payload: await testPayload(
          inputs: const [
            RequestInput(
              name: 'NPM_TOKEN',
              label: '',
              type: 'secret',
              saved: 'npm',
            ),
          ],
          createdAt: now - 5,
          expiresAt: now + 295,
        ),
      );
    });
    final gate = Completer<AuthOutcome>();
    security.onAuthorize = (_) => gate.future;
    security.onEncryptCredential = (value, aad, prompt) async {
      savedCipherInput = value.toString();
      return 'x.y';
    };
    await tester.pumpWidget(
      MaterialApp(
        theme: buildCsTheme(Brightness.light),
        locale: const Locale('es'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: RequestScreen(controller: controller, request: pending),
      ),
    );
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey('input-field-NPM_TOKEN')),
      'abc',
    );
    await tester.tap(
      find.byKey(const ValueKey('save-NPM_TOKEN')),
      warnIfMissed: false,
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('approve-button')));
    await tester.pump();
    // Lo que envía Flutter cuando BiometricPrompt toma el foco.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.runAsync(() async {
      gate.complete(const AuthOutcome.success());
      await Future<void>.delayed(const Duration(milliseconds: 400));
    });
    await tester.pump();
    expect(savedCipherInput, '[97, 98, 99]');
    controller.dispose();
  });
}
