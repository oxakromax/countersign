import 'dart:convert';
import 'dart:io';

import 'package:countersign/l10n/l10n.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> arb(String locale) =>
    jsonDecode(File('lib/l10n/app_$locale.arb').readAsStringSync())
        as Map<String, dynamic>;

/// Nombres de datos: `{x}` o `{x, plural, …}`, sin las ramas del plural.
Set<String> placeholders(String message) =>
    RegExp(r'(?<!other|=\d)\{(\w+)(?=[,}])')
        .allMatches(message)
        .map((match) => match.group(1)!)
        .toSet();

void main() {
  test('los tres idiomas tienen los mismos textos y datos', () {
    final es = arb('es')..removeWhere((key, _) => key.startsWith('@'));
    for (final locale in <String>['en', 'pt']) {
      final other = arb(locale)..removeWhere((key, _) => key.startsWith('@'));
      expect(other.keys.toSet(), es.keys.toSet(), reason: locale);
      for (final MapEntry(:key, :value) in es.entries) {
        final text = other[key] as String;
        expect(text.trim(), isNotEmpty, reason: '$locale $key');
        expect(
          placeholders(text),
          placeholders(value as String),
          reason: '$locale $key',
        );
      }
    }
  });

  testWidgets('el vencimiento dice el día, no solo la hora', (tester) async {
    Future<List<String>> moments(Locale locale) async {
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          locale: locale,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Builder(
            builder: (value) {
              context = value;
              return const SizedBox();
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      final now = DateTime(2026, 12, 20, 23, 50);
      return <DateTime>[
        DateTime(2026, 12, 20, 23, 59),
        // Faltan 20 minutos, pero ya es otro día.
        DateTime(2026, 12, 21, 0, 10),
        DateTime(2026, 12, 27, 14, 30),
        DateTime(2027, 1, 3, 14, 30),
      ].map((when) => context.formatMoment(when, now: now)).toList();
    }

    expect(await moments(const Locale('es')), <String>[
      'hoy a las 23:59',
      'mañana a las 0:10',
      'el 27 dic a las 14:30',
      'el 3 ene 2027 a las 14:30',
    ]);
    expect(
      (await moments(const Locale('en')))[2],
      startsWith('Dec 27 at 2:30'),
    );
    expect((await moments(const Locale('pt')))[1], 'amanhã às 00:10');
  });
}
