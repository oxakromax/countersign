import 'dart:convert';
import 'dart:io';

import 'package:countersign_desktop/l10n/l10n.dart';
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

  test('plurales 0, 1 y 2 en los tres idiomas', () {
    final es = lookupAppLocalizations(const Locale('es'));
    final en = lookupAppLocalizations(const Locale('en'));
    final pt = lookupAppLocalizations(const Locale('pt'));

    expect(
      [for (var n = 0; n <= 2; n++) es.homeRememberedStatus(n)],
      [
        'No hay valores recordados.',
        '1 valor recordado.',
        '2 valores recordados.',
      ],
    );
    expect(
      [for (var n = 0; n <= 2; n++) en.homeRememberedStatus(n)],
      ['No remembered values.', '1 remembered value.', '2 remembered values.'],
    );
    expect(
      [for (var n = 0; n <= 2; n++) pt.homeRememberedStatus(n)],
      ['Nenhum valor lembrado.', '1 valor lembrado.', '2 valores lembrados.'],
    );

    expect(
      [for (var n = 0; n <= 2; n++) es.commonSpokenSeconds(n)],
      ['0 segundos', '1 segundo', '2 segundos'],
    );
    expect(
      [for (var n = 0; n <= 2; n++) en.commonSpokenSeconds(n)],
      ['0 seconds', '1 second', '2 seconds'],
    );
    expect(
      [for (var n = 0; n <= 2; n++) pt.commonSpokenSeconds(n)],
      ['0 segundos', '1 segundo', '2 segundos'],
    );

    expect(
      [for (var n = 0; n <= 2; n++) es.commonSpokenMinutes(n)],
      ['0 minutos', '1 minuto', '2 minutos'],
    );
    expect(
      [for (var n = 0; n <= 2; n++) en.commonSpokenMinutes(n)],
      ['0 minutes', '1 minute', '2 minutes'],
    );
    expect(
      [for (var n = 0; n <= 2; n++) pt.commonSpokenMinutes(n)],
      ['0 minutos', '1 minuto', '2 minutos'],
    );

    expect(es.commonSpokenMinutesSeconds(0, 0), '0 minutos y 0 segundos');
    expect(es.commonSpokenMinutesSeconds(1, 1), '1 minuto y 1 segundo');
    expect(es.commonSpokenMinutesSeconds(1, 2), '1 minuto y 2 segundos');
    expect(es.commonSpokenMinutesSeconds(2, 1), '2 minutos y 1 segundo');
    expect(en.commonSpokenMinutesSeconds(0, 0), '0 minutes and 0 seconds');
    expect(en.commonSpokenMinutesSeconds(1, 1), '1 minute and 1 second');
    expect(en.commonSpokenMinutesSeconds(1, 2), '1 minute and 2 seconds');
    expect(en.commonSpokenMinutesSeconds(2, 1), '2 minutes and 1 second');
    expect(pt.commonSpokenMinutesSeconds(0, 0), '0 minutos e 0 segundos');
    expect(pt.commonSpokenMinutesSeconds(1, 1), '1 minuto e 1 segundo');
    expect(pt.commonSpokenMinutesSeconds(1, 2), '1 minuto e 2 segundos');
    expect(pt.commonSpokenMinutesSeconds(2, 1), '2 minutos e 1 segundo');

    expect(
      es.pairingCodeWrong(0),
      'El código no coincide. No quedan intentos.',
    );
    expect(es.pairingCodeWrong(1), 'El código no coincide. Queda 1 intento.');
    expect(es.pairingCodeWrong(2), 'El código no coincide. Quedan 2 intentos.');
    expect(en.pairingCodeWrong(0), "The code doesn't match. No attempts left.");
    expect(en.pairingCodeWrong(1), "The code doesn't match. 1 attempt left.");
    expect(en.pairingCodeWrong(2), "The code doesn't match. 2 attempts left.");
    expect(
      pt.pairingCodeWrong(0),
      'O código não coincide. Não restam tentativas.',
    );
    expect(pt.pairingCodeWrong(1), 'O código não coincide. Resta 1 tentativa.');
    expect(
      pt.pairingCodeWrong(2),
      'O código não coincide. Restam 2 tentativas.',
    );

    expect(
      [for (var n = 0; n <= 2; n++) es.hostTrayPending(n)],
      [
        'Countersign',
        'Countersign — 1 solicitud pendiente',
        'Countersign — 2 solicitudes pendientes',
      ],
    );
    expect(
      [for (var n = 0; n <= 2; n++) en.hostTrayPending(n)],
      [
        'Countersign',
        'Countersign — 1 pending request',
        'Countersign — 2 pending requests',
      ],
    );
    expect(
      [for (var n = 0; n <= 2; n++) pt.hostTrayPending(n)],
      [
        'Countersign',
        'Countersign — 1 solicitação pendente',
        'Countersign — 2 solicitações pendentes',
      ],
    );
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
