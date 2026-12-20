import 'package:flutter/material.dart';

import '../agent/models.dart';
import '../l10n/l10n.dart';
import '../text/untrusted.dart';
import 'theme.dart';

export '../text/untrusted.dart' show escapeUntrusted;

class UntrustedText extends StatelessWidget {
  const UntrustedText(
    this.text, {
    super.key,
    this.style,
    this.textAlign,
    this.maxLines,
    this.overflow,
  });

  final String text;
  final TextStyle? style;
  final TextAlign? textAlign;
  final int? maxLines;
  final TextOverflow? overflow;

  @override
  Widget build(BuildContext context) {
    return Text(
      escapeUntrusted(text),
      style: style,
      textAlign: textAlign,
      maxLines: maxLines,
      overflow: overflow,
      textDirection: TextDirection.ltr,
      softWrap: true,
    );
  }
}

class CsCard extends StatelessWidget {
  const CsCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(CsSpace.cardPadding),
  });

  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    return Container(
      width: double.infinity,
      padding: padding,
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border.all(color: colors.line),
        borderRadius: BorderRadius.circular(CsSpace.radiusCard),
      ),
      child: child,
    );
  }
}

String formatRemaining(int seconds) {
  if (seconds <= 0) {
    return '0:00';
  }
  final minutes = seconds ~/ 60;
  final rest = seconds % 60;
  return '$minutes:${rest.toString().padLeft(2, '0')}';
}

String spokenRemaining(int seconds, AppLocalizations l10n) {
  if (seconds <= 0) {
    return l10n.commonSpokenSeconds(0);
  }
  final minutes = seconds ~/ 60;
  final rest = seconds % 60;
  if (minutes > 0 && rest > 0) {
    return l10n.commonSpokenMinutesSeconds(minutes, rest);
  }
  if (minutes > 0) {
    return l10n.commonSpokenMinutes(minutes);
  }
  return l10n.commonSpokenSeconds(rest);
}

String inputTitle(PendingInput input) {
  final label = input.label.trim();
  return label.isEmpty ? input.name : label;
}

/// Traduce los códigos del agente a textos claros. Nunca muestra contenido
/// crudo de una respuesta.
String agentErrorMessage(Object error, AppLocalizations l10n) {
  if (error is AgentException) {
    return switch (error.code) {
      'wrong_pin' => l10n.commonErrorWrongPin,
      'rate_limited' => l10n.commonErrorRateLimited,
      'no_vault' => l10n.commonErrorNoVault,
      'invalid_pin' => l10n.commonErrorInvalidPin,
      'vault_exists' => l10n.commonErrorVaultExists,
      'entry_exists' => l10n.commonErrorEntryExists,
      'not_found' => l10n.commonErrorNotFound,
      'invalid' => l10n.commonErrorInvalid,
      'unavailable' => l10n.commonErrorUnavailable,
      'locked' || 'vault_locked' => l10n.commonErrorLocked,
      'offline' => l10n.commonErrorOffline,
      'malformed' => l10n.commonErrorMalformed,
      _ => l10n.commonErrorRejected,
    };
  }
  return l10n.commonErrorUnexpected;
}
