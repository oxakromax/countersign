import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:intl/intl.dart';

import 'app_localizations.dart';

export 'app_localizations.dart';

/// Reemplaza el idioma del teléfono en las pruebas.
@visibleForTesting
Locale? debugDeviceLocale;

/// Textos en el idioma del teléfono para código sin [BuildContext]
/// (avisos en segundo plano, estado). En pantallas usa `context.l10n`.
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

  /// «hoy a las 14:30», «mañana a las 14:30» o «el 27 dic a las 14:30». Una
  /// hora sola no basta: las reglas pueden durar varios días.
  String formatMoment(DateTime when, {DateTime? now}) {
    final locale = l10n.localeName;
    final local = when.toLocal();
    final today = (now ?? DateTime.now()).toLocal();
    final time = DateFormat.jm(locale).format(local);
    // Días de calendario, no períodos de 24 h (ni de 23 o 25 por el cambio
    // de hora).
    final days = DateTime.utc(
      local.year,
      local.month,
      local.day,
    ).difference(DateTime.utc(today.year, today.month, today.day)).inDays;
    if (days == 0) {
      return l10n.momentToday(time);
    }
    if (days == 1) {
      return l10n.momentTomorrow(time);
    }
    final date = local.year == today.year
        ? DateFormat.MMMd(locale).format(local)
        : DateFormat.yMMMd(locale).format(local);
    return l10n.momentDate(date, time);
  }
}
