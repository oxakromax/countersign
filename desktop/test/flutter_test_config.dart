import 'dart:async';
import 'dart:ui';

import 'package:countersign_desktop/l10n/l10n.dart';

/// Las pruebas comparan textos en español, sin importar el idioma del equipo.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  debugDeviceLocale = const Locale('es');
  await testMain();
}
