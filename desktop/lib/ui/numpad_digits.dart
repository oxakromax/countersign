import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Deja que el teclado numérico escriba cuando la tecla ya trae su carácter.
///
/// Flutter en Linux decide si el teclado numérico mueve el cursor según su
/// propia cuenta de Bloq Num, que puede desfasarse del teclado real. Entonces
/// se come todos los dígitos menos 0 y 5, y el PIN queda incompleto sin aviso.
/// El carácter viene del sistema y no depende de esa cuenta: si llega un
/// dígito, se escribe. Con Bloq Num apagado de verdad no llega ninguno.
class NumpadDigits extends StatelessWidget {
  const NumpadDigits({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Shortcuts(
      shortcuts: const <ShortcutActivator, Intent>{
        _NumpadCharacter(): DoNothingAndStopPropagationTextIntent(),
      },
      child: child,
    );
  }
}

class _NumpadCharacter extends ShortcutActivator {
  const _NumpadCharacter();

  static final Set<LogicalKeyboardKey> _keys = <LogicalKeyboardKey>{
    LogicalKeyboardKey.numpad0,
    LogicalKeyboardKey.numpad1,
    LogicalKeyboardKey.numpad2,
    LogicalKeyboardKey.numpad3,
    LogicalKeyboardKey.numpad4,
    LogicalKeyboardKey.numpad5,
    LogicalKeyboardKey.numpad6,
    LogicalKeyboardKey.numpad7,
    LogicalKeyboardKey.numpad8,
    LogicalKeyboardKey.numpad9,
  };

  static final RegExp _typed = RegExp(r'^[0-9]$');

  @override
  Iterable<LogicalKeyboardKey> get triggers => _keys;

  @override
  bool accepts(KeyEvent event, HardwareKeyboard state) {
    return event is! KeyUpEvent &&
        _keys.contains(event.logicalKey) &&
        _typed.hasMatch(event.character ?? '') &&
        !state.isControlPressed &&
        !state.isAltPressed &&
        !state.isMetaPressed;
  }

  // Sin el valor de la tecla: esto podría terminar en un registro.
  @override
  String debugDescribeKeys() => 'numpad';
}
