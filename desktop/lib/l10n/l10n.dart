import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'app_localizations.dart';

export 'app_localizations.dart';

/// Reemplaza el idioma del PC en las pruebas.
@visibleForTesting
Locale? debugDeviceLocale;

/// Textos en el idioma del PC para código sin [BuildContext]
/// (título, bandeja). En pantallas usa `context.l10n`.
AppLocalizations get deviceL10n => lookupAppLocalizations(
  basicLocaleListResolution(
    debugDeviceLocale == null
        ? PlatformDispatcher.instance.locales
        : <Locale>[debugDeviceLocale!],
    AppLocalizations.supportedLocales,
  ),
);

extension L10nContext on BuildContext {
  AppLocalizations get l10n => AppLocalizations.of(this);
}
