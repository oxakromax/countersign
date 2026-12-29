import 'package:countersign_desktop/agent/models.dart';
import 'package:countersign_desktop/app.dart';
import 'package:countersign_desktop/state/csign_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_api.dart';
import 'support/nav.dart';

final _keys = <LogicalKeyboardKey, String>{
  LogicalKeyboardKey.numpad0: '0',
  LogicalKeyboardKey.numpad1: '1',
  LogicalKeyboardKey.numpad2: '2',
  LogicalKeyboardKey.numpad3: '3',
  LogicalKeyboardKey.numpad4: '4',
  LogicalKeyboardKey.numpad5: '5',
  LogicalKeyboardKey.numpad6: '6',
  LogicalKeyboardKey.numpad7: '7',
  LogicalKeyboardKey.numpad8: '8',
  LogicalKeyboardKey.numpad9: '9',
};

final _linux = TargetPlatformVariant.only(TargetPlatform.linux);

/// Abre la app completa. Bloq Num queda «apagado» para Flutter, que es como
/// arranca su cuenta.
Future<CsignController> _openApp(WidgetTester tester) async {
  await tester.binding.setSurfaceSize(const Size(900, 900));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  tester.platformDispatcher.localesTestValue = const [Locale('es')];
  addTearDown(tester.platformDispatcher.clearLocalesTestValue);
  final controller = CsignController(api: FakeAgentApi());
  addTearDown(controller.dispose);
  await tester.pumpWidget(CsApp(controller: controller));
  await tester.pump();
  expect(
    HardwareKeyboard.instance.lockModesEnabled,
    isNot(contains(KeyboardLockMode.numLock)),
  );
  return controller;
}

Future<void> _openVaultPin(WidgetTester tester) async {
  await _openApp(tester);
  await goToSection(tester, 'Bóveda');
  await tester.showKeyboard(find.byKey(const ValueKey('unlock-pin')));
  await tester.pump();
}

/// Si Flutter dice que atendió la tecla, el sistema no escribe el dígito.
Future<void> _expectDigitsPass(WidgetTester tester) async {
  for (final MapEntry(:key, :value) in _keys.entries) {
    expect(
      await tester.sendKeyDownEvent(key, character: value),
      isFalse,
      reason: 'tecla $value',
    );
    expect(
      await tester.sendKeyRepeatEvent(key, character: value),
      isFalse,
      reason: 'tecla $value repetida',
    );
    await tester.sendKeyUpEvent(key);
  }
}

Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

void main() {
  testWidgets('Flutter no se come los dígitos del numpad al abrir la bóveda', (
    tester,
  ) async {
    await _openVaultPin(tester);
    await _expectDigitsPass(tester);
    await _close(tester);
  }, variant: _linux);

  testWidgets('ni en el PIN que se pide al aprobar', (tester) async {
    final controller = await _openApp(tester);
    controller.handleWatchMessage(
      WatchPendingEvent(
        PendingRequest(
          id: 'sol-1',
          reason: 'Publicar',
          requester: 'claude',
          command: const <String>['/usr/bin/true'],
          cwd: '/tmp',
          inputs: const <PendingInput>[],
          expires: DateTime.now().toUtc().add(const Duration(minutes: 5)),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('request-approve')));
    await tester.pump();
    await tester.showKeyboard(find.byKey(const ValueKey('request-pin')));
    await tester.pump();
    await _expectDigitsPass(tester);
    await _close(tester);
  }, variant: _linux);

  testWidgets('con Bloq Num apagado de verdad el numpad mueve el cursor', (
    tester,
  ) async {
    await _openVaultPin(tester);
    await tester.enterText(find.byKey(const ValueKey('unlock-pin')), '135');
    final field = tester.state<EditableTextState>(
      find.descendant(
        of: find.byKey(const ValueKey('unlock-pin')),
        matching: find.byType(EditableText),
      ),
    );
    expect(field.textEditingValue.selection.baseOffset, 3);
    // El sistema no manda carácter en este caso.
    await simulateKeyDownEvent(LogicalKeyboardKey.numpad4, character: '');
    await simulateKeyUpEvent(LogicalKeyboardKey.numpad4);
    await tester.pump();
    expect(field.textEditingValue.selection.baseOffset, 2);
    await _close(tester);
  }, variant: _linux);
}
