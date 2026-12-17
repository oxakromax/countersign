import 'package:flutter/material.dart';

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

const List<String> _monthsEs = <String>[
  'ene',
  'feb',
  'mar',
  'abr',
  'may',
  'jun',
  'jul',
  'ago',
  'sep',
  'oct',
  'nov',
  'dic',
];

String formatShortDate(int seconds) {
  final date = DateTime.fromMillisecondsSinceEpoch(seconds * 1000).toLocal();
  return '${date.day} ${_monthsEs[date.month - 1]}';
}

String programDisplayName(String program) {
  if (program.isEmpty) {
    return 'sin comando';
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

String formatLastConnection(int? lastConnectedAt, int nowSeconds) {
  if (lastConnectedAt == null) {
    return 'Sin conexión todavía';
  }
  final diff = nowSeconds - lastConnectedAt;
  if (diff < 60) {
    return 'hace un momento';
  }
  if (diff < 3600) {
    final minutes = diff ~/ 60;
    return 'hace $minutes ${minutes == 1 ? 'minuto' : 'minutos'}';
  }
  final hours = diff ~/ 3600;
  return 'hace $hours ${hours == 1 ? 'hora' : 'horas'}';
}

class VbIconButton extends StatelessWidget {
  const VbIconButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: VbSpace.iconTarget,
      height: VbSpace.iconTarget,
      child: IconButton(
        icon: Icon(icon, size: VbSpace.iconSize),
        tooltip: label,
        onPressed: onPressed,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(
          minWidth: VbSpace.iconTarget,
          minHeight: VbSpace.iconTarget,
        ),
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
    this.rounded = true,
  });

  final IconData icon;
  final String? title;
  final String message;
  final Widget? action;
  final bool liveRegion;
  final bool rounded;

  @override
  Widget build(BuildContext context) {
    final colors = VbColors.of(context);
    final content = Container(
      decoration: BoxDecoration(
        color: colors.warningBackground,
        border: Border.all(color: colors.warningBorder),
        borderRadius: rounded
            ? BorderRadius.circular(VbSpace.radiusField)
            : BorderRadius.zero,
      ),
      padding: const EdgeInsets.all(VbSpace.s14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ExcludeSemantics(
            child: Icon(
              icon,
              color: colors.warningText,
              size: VbSpace.iconSize,
            ),
          ),
          const SizedBox(width: VbSpace.s12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (title != null)
                  Text(
                    title!,
                    style: VbType.label.copyWith(
                      color: colors.warningText,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                if (title != null) const SizedBox(height: VbSpace.s2),
                Text(
                  message,
                  style: VbType.secondary.copyWith(color: colors.warningText),
                ),
                if (action != null) ...[
                  const SizedBox(height: VbSpace.s10),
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

class VbCard extends StatelessWidget {
  const VbCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(VbSpace.cardPadding),
    this.onTap,
    this.semanticLabel,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final colors = VbColors.of(context);
    final container = Container(
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border.all(color: colors.line),
        borderRadius: BorderRadius.circular(VbSpace.radiusCard),
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(VbSpace.radiusCard),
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

class VbSectionLabel extends StatelessWidget {
  const VbSectionLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final colors = VbColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: VbSpace.s6),
      child: Semantics(
        header: true,
        child: Text(
          text,
          style: VbType.secondary.copyWith(
            color: colors.secondary,
            fontWeight: FontWeight.w500,
          ),
        ),
      ),
    );
  }
}
