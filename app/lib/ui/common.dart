import 'package:flutter/material.dart';
import 'package:intl/intl.dart' show DateFormat;

import '../l10n/l10n.dart';
import '../text/untrusted.dart';
import 'theme.dart';

export '../text/untrusted.dart' show escapeUntrusted;

class UntrustedText extends StatelessWidget {
  const UntrustedText(this.text, {super.key, this.style, this.textAlign});

  final String text;
  final TextStyle? style;
  final TextAlign? textAlign;

  @override
  Widget build(BuildContext context) {
    return Text(
      escapeUntrusted(text),
      style: style,
      textAlign: textAlign,
      textDirection: TextDirection.ltr,
      softWrap: true,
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
    return l10n.commonDurationSeconds(0);
  }
  final minutes = seconds ~/ 60;
  final rest = seconds % 60;
  if (minutes > 0 && rest > 0) {
    return l10n.commonDurationMinutesAndSeconds(minutes, rest);
  }
  if (minutes > 0) {
    return l10n.commonDurationMinutes(minutes);
  }
  return l10n.commonDurationSeconds(rest);
}

String formatShortDate(int seconds, AppLocalizations l10n) {
  final date = DateTime.fromMillisecondsSinceEpoch(seconds * 1000).toLocal();
  return DateFormat.MMMd(l10n.localeName).format(date);
}

String programDisplayName(String program, AppLocalizations l10n) {
  if (program.isEmpty) {
    return l10n.commonNoCommand;
  }
  final normalized = program.replaceAll('\\', '/');
  final parts = normalized.split('/');
  for (var i = parts.length - 1; i >= 0; i--) {
    if (parts[i].isNotEmpty) {
      return parts[i];
    }
  }
  return program;
}

String formatLastConnection(
  int? lastConnectedAt,
  int nowSeconds,
  AppLocalizations l10n,
) {
  if (lastConnectedAt == null) {
    return l10n.commonNeverConnected;
  }
  final diff = nowSeconds - lastConnectedAt;
  if (diff < 60) {
    return l10n.commonJustNow;
  }
  if (diff < 3600) {
    return l10n.commonMinutesAgo(diff ~/ 60);
  }
  return l10n.commonHoursAgo(diff ~/ 3600);
}

class CsIconButton extends StatelessWidget {
  const CsIconButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.color,
    this.visualDensity,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;

  /// Color del ícono; por omisión el del tema.
  final Color? color;

  /// Densidad compacta (40 dp en vez de 48) para filas apretadas.
  final VisualDensity? visualDensity;

  @override
  Widget build(BuildContext context) {
    final side =
        CsSpace.iconTarget + (visualDensity?.baseSizeAdjustment.dx ?? 0);
    return SizedBox(
      width: side,
      height: side,
      child: IconButton(
        icon: Icon(icon, size: CsSpace.iconSize, color: color),
        tooltip: label,
        onPressed: onPressed,
        visualDensity: visualDensity,
        padding: EdgeInsets.zero,
        constraints: BoxConstraints(minWidth: side, minHeight: side),
      ),
    );
  }
}

class WarningNotice extends StatelessWidget {
  const WarningNotice({
    super.key,
    required this.icon,
    required this.message,
    this.title,
    this.action,
    this.liveRegion = false,
    this.fullBleed = false,
  });

  final IconData icon;
  final String? title;
  final String message;
  final Widget? action;
  final bool liveRegion;

  /// A todo el ancho de la pantalla, sin esquinas ni bordes laterales: solo
  /// la línea de abajo. Es para avisos fijos pegados a la barra superior.
  final bool fullBleed;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final content = Container(
      decoration: BoxDecoration(
        color: colors.warningBackground,
        border: fullBleed
            ? Border(bottom: BorderSide(color: colors.warningBorder))
            : Border.all(color: colors.warningBorder),
        borderRadius: fullBleed
            ? BorderRadius.zero
            : BorderRadius.circular(CsSpace.radiusField),
      ),
      padding: fullBleed
          ? const EdgeInsets.symmetric(
              horizontal: CsSpace.screenPadding,
              vertical: CsSpace.s14,
            )
          : const EdgeInsets.all(CsSpace.s14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ExcludeSemantics(
            child: Icon(
              icon,
              color: colors.warningText,
              size: CsSpace.iconSize,
            ),
          ),
          const SizedBox(width: CsSpace.s12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (title != null)
                  Text(
                    title!,
                    style: CsType.sectionTitle.copyWith(
                      color: colors.warningText,
                    ),
                  ),
                if (title != null) const SizedBox(height: CsSpace.s2),
                Text(
                  message,
                  style: CsType.secondary.copyWith(color: colors.warningText),
                ),
                if (action != null) ...[
                  const SizedBox(height: CsSpace.s10),
                  action!,
                ],
              ],
            ),
          ),
        ],
      ),
    );
    if (liveRegion) {
      return Semantics(liveRegion: true, child: content);
    }
    return content;
  }
}

class CsCard extends StatelessWidget {
  const CsCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(CsSpace.cardPadding),
    this.onTap,
    this.semanticLabel,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final container = Container(
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border.all(color: colors.line),
        borderRadius: BorderRadius.circular(CsSpace.radiusCard),
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(CsSpace.radiusCard),
          onTap: onTap,
          child: Padding(padding: padding, child: child),
        ),
      ),
    );
    if (semanticLabel != null) {
      return Semantics(
        button: onTap != null,
        label: semanticLabel,
        child: container,
      );
    }
    return container;
  }
}

class CsSectionLabel extends StatelessWidget {
  const CsSectionLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: CsSpace.s6),
      child: Semantics(
        header: true,
        child: Text(
          text,
          style: CsType.sectionTitle.copyWith(color: colors.secondary),
        ),
      ),
    );
  }
}

/// Acción principal y secundaria: lado a lado, o apiladas con texto grande
/// (la principal arriba).
class ActionPair extends StatelessWidget {
  const ActionPair({
    super.key,
    required this.stacked,
    required this.primary,
    required this.secondary,
  });

  final bool stacked;
  final Widget primary;
  final Widget secondary;

  @override
  Widget build(BuildContext context) {
    if (stacked) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          primary,
          const SizedBox(height: CsSpace.s8),
          secondary,
        ],
      );
    }
    return Row(
      children: [
        Expanded(child: secondary),
        const SizedBox(width: CsSpace.s12),
        Expanded(child: primary),
      ],
    );
  }
}
