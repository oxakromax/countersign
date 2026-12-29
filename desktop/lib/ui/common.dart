import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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

/// Tamaño de un ícono que acompaña al texto: crece con él, hasta 1,5 veces.
double scaledIcon(BuildContext context, double size) =>
    MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.5).scale(size);

/// Margen lateral para que el contenido llene [available] y, si sobra más
/// allá de [CsSpace.maxBodyWidth], quede centrado y no pegado a un lado.
double readingMargin(double available) {
  final centered = (available - CsSpace.maxBodyWidth) / 2;
  return centered > CsSpace.screenPadding ? centered : CsSpace.screenPadding;
}

/// Lista con scroll con los márgenes de [readingMargin]; la barra de
/// desplazamiento sigue en el borde de la ventana.
class ReadingList extends StatelessWidget {
  const ReadingList({super.key, required this.children, this.top = CsSpace.s8});

  final List<Widget> children;
  final double top;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final margin = readingMargin(constraints.maxWidth);
        return ListView(
          padding: EdgeInsets.fromLTRB(margin, top, margin, CsSpace.s24),
          children: children,
        );
      },
    );
  }
}

/// Pone [child] con los mismos márgenes laterales que [ReadingList], para que
/// los bordes coincidan. [padding] es el que lleva cuando no hay que centrar.
class ReadingWidth extends StatelessWidget {
  const ReadingWidth({super.key, required this.padding, required this.child});

  final EdgeInsets padding;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final extra =
            readingMargin(constraints.maxWidth) - CsSpace.screenPadding;
        return Padding(
          padding: padding + EdgeInsets.symmetric(horizontal: extra),
          child: SizedBox(width: double.infinity, child: child),
        );
      },
    );
  }
}

/// Contenido corto y único en la sección (el PIN, un estado vacío): centrado
/// en los dos ejes, hasta [CsSpace.paneWidth], y con scroll si no cabe.
class CenteredPane extends StatelessWidget {
  const CenteredPane({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    // El scroll ocupa todo el ancho: la rueda del mouse sirve también a los
    // lados del contenido.
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraints.maxHeight),
          child: Center(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                CsSpace.screenPadding,
                CsSpace.s8,
                CsSpace.screenPadding,
                CsSpace.s24,
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: CsSpace.paneWidth),
                child: SizedBox(width: double.infinity, child: child),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Estado vacío: ícono, título y detalle, centrados.
class EmptyState extends StatelessWidget {
  const EmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.detail,
    this.action,
    this.titleKey,
  });

  final IconData icon;
  final String title;
  final String? detail;
  final Widget? action;
  final Key? titleKey;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final iconSize = MediaQuery.textScalerOf(context)
        .clamp(maxScaleFactor: 1.5)
        .scale(40);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: CsSpace.s24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(icon, size: iconSize, color: colors.secondary),
          const SizedBox(height: CsSpace.s12),
          Text(
            title,
            key: titleKey,
            textAlign: TextAlign.center,
            style: CsType.cardHeading.copyWith(color: colors.text),
          ),
          if (detail != null) ...[
            const SizedBox(height: CsSpace.s4),
            Text(
              detail!,
              textAlign: TextAlign.center,
              style: CsType.secondary.copyWith(color: colors.secondary),
            ),
          ],
          if (action != null) ...[const SizedBox(height: CsSpace.s16), action!],
        ],
      ),
    );
  }
}

/// Franja ámbar bajo la barra cuando el agente no está en ejecución: dice cómo
/// iniciarlo y deja copiar el comando.
class AgentDownBanner extends StatelessWidget {
  const AgentDownBanner({super.key});

  static const String startCommand = 'systemctl --user start csign-agente';

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    return Container(
      key: const ValueKey('agent-banner'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(
        horizontal: CsSpace.screenPadding,
        vertical: CsSpace.s10,
      ),
      decoration: BoxDecoration(
        color: colors.warningBackground,
        border: Border(
          top: BorderSide(color: colors.warningBorder),
          bottom: BorderSide(color: colors.warningBorder),
        ),
      ),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: CsSpace.s12,
        runSpacing: CsSpace.s4,
        children: [
          Icon(
            Icons.warning_amber_rounded,
            size: MediaQuery.textScalerOf(context)
                .clamp(maxScaleFactor: 1.5)
                .scale(20),
            color: colors.warningText,
          ),
          Text(
            l10n.homeAgentStopped,
            style: CsType.sectionTitle.copyWith(color: colors.warningText),
          ),
          Text(
            l10n.homeAgentStartHint,
            style: CsType.secondary.copyWith(color: colors.warningText),
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: SelectableText(
                  startCommand,
                  key: const ValueKey('agent-hint'),
                  style: CsType.monoSmall.copyWith(color: colors.warningText),
                ),
              ),
              IconButton(
                key: const ValueKey('agent-hint-copy'),
                tooltip: l10n.homeCopyCommand,
                icon: Icon(
                  Icons.copy_outlined,
                  size: scaledIcon(context, 18),
                  color: colors.warningText,
                ),
                onPressed: () async {
                  final messenger = ScaffoldMessenger.of(context);
                  await Clipboard.setData(
                    const ClipboardData(text: startCommand),
                  );
                  messenger
                    ..hideCurrentSnackBar()
                    ..showSnackBar(
                      SnackBar(content: Text(l10n.homeCommandCopied)),
                    );
                },
              ),
            ],
          ),
        ],
      ),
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
