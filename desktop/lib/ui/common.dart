import 'package:flutter/material.dart';

import '../agent/models.dart';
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

class VbCard extends StatelessWidget {
  const VbCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(VbSpace.cardPadding),
  });

  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final colors = VbColors.of(context);
    return Container(
      width: double.infinity,
      padding: padding,
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border.all(color: colors.line),
        borderRadius: BorderRadius.circular(VbSpace.radiusCard),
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

String spokenRemaining(int seconds) {
  if (seconds <= 0) {
    return '0 segundos';
  }
  final minutes = seconds ~/ 60;
  final rest = seconds % 60;
  final parts = <String>[
    if (minutes > 0) '$minutes ${minutes == 1 ? 'minuto' : 'minutos'}',
    if (rest > 0) '$rest ${rest == 1 ? 'segundo' : 'segundos'}',
  ];
  return parts.join(' y ');
}

String inputTitle(PendingInput input) {
  final label = input.label.trim();
  return label.isEmpty ? input.name : label;
}

/// Traduce los códigos del agente a textos claros. Nunca muestra contenido
/// crudo de una respuesta.
String agentErrorMessage(Object error) {
  if (error is AgentException) {
    return switch (error.code) {
      'wrong_pin' => 'PIN incorrecto.',
      'rate_limited' =>
        'Demasiados intentos. Espera un momento antes de intentar de nuevo.',
      'no_vault' =>
        'No hay bóveda en este PC. Créala desde la pantalla principal.',
      'invalid_pin' => 'El PIN debe tener entre 6 y 64 caracteres.',
      'vault_exists' => 'Ya existe una bóveda en este PC.',
      'entry_exists' => 'Ya existe una entrada con ese nombre.',
      'not_found' => 'La solicitud ya no está pendiente.',
      'invalid' => 'Los datos de la solicitud no son válidos.',
      'unavailable' =>
        'La bóveda está cerrada. Ábrela para poder aprobar.',
      'locked' || 'vault_locked' => 'La bóveda está cerrada.',
      'offline' =>
        'No se pudo conectar con el agente. Revisa que esté en ejecución.',
      'malformed' => 'El agente respondió de una forma inesperada.',
      _ => 'El agente rechazó la operación.',
    };
  }
  return 'Ocurrió un problema inesperado.';
}
