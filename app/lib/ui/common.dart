import 'package:flutter/material.dart';

import '../text/untrusted.dart';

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

class MessageCard extends StatelessWidget {
  const MessageCard({
    super.key,
    required this.icon,
    required this.title,
    required this.message,
    this.action,
    this.liveRegion = false,
    this.tone,
  });

  final IconData icon;
  final String title;
  final String message;
  final Widget? action;
  final bool liveRegion;
  final Color? tone;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = tone ?? scheme.primary;
    final content = Card(
      color: tone?.withValues(alpha: 0.10),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 4,
              children: [
                Icon(icon, color: color, semanticLabel: title),
                Text(
                  title,
                  style: Theme.of(context).textTheme.titleMedium
                      ?.copyWith(color: color, fontWeight: FontWeight.w700),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(message, softWrap: true),
            if (action != null) ...[const SizedBox(height: 12), action!],
          ],
        ),
      ),
    );
    if (liveRegion) {
      return Semantics(liveRegion: true, child: content);
    }
    return content;
  }
}

class SectionTitle extends StatelessWidget {
  const SectionTitle(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 16, bottom: 8),
      child: Semantics(
        header: true,
        child: Text(
          text,
          style: Theme.of(context).textTheme.titleLarge
              ?.copyWith(fontWeight: FontWeight.w700),
        ),
      ),
    );
  }
}
