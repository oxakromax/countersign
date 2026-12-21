import 'dart:async';
import 'dart:io';

import 'package:countersign_desktop/agent/agent_client.dart';
import 'package:countersign_desktop/agent/models.dart';
import 'package:countersign_desktop/agent/pairing.dart';
import 'package:countersign_desktop/l10n/l10n.dart';
import 'package:countersign_desktop/state/csign_controller.dart';
import 'package:countersign_desktop/ui/home_screen.dart';
import 'package:countersign_desktop/ui/pairing_dialog.dart';
import 'package:countersign_desktop/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_api.dart';
import 'support/nav.dart';
import 'support/unix_test_server.dart';

const String fakeUri = 'countersign://pair?d=ZmFsc28';

Map<String, Object?> event(Map<String, Object?> pair) => <String, Object?>{
  'event': 'pair',
  'pair': pair,
};

PairingQr qr() => PairingQr(
  uri: fakeUri,
  expires: DateTime.now().toUtc().add(const Duration(minutes: 5)),
);

void main() {
  group('estado', () {
    test('lee el emparejamiento y tolera un agente que no lo informa', () {
      const base = <String, Object?>{
        'vaultOpen': false,
        'remembered': 0,
        'saved': <String>[],
      };
      expect(AgentStatus.fromJson(base).paired, isNull);
      final status = AgentStatus.fromJson(<String, Object?>{
        ...base,
        'paired': true,
        'phone': 'Mi celular',
      });
      expect(status.paired, isTrue);
      expect(status.copyWith(vaultOpen: true).phone, 'Mi celular');
      expect(
        () => AgentStatus.fromJson(<String, Object?>{...base, 'paired': 'si'}),
        throwsFormatException,
      );
    });
  });

  group('conexión', () {
    late UnixTestServer server;
    late AgentClient client;

    setUp(() async {
      server = UnixTestServer();
      await server.start();
      client = AgentClient(
        socketPath: server.path,
        pairTimeout: const Duration(milliseconds: 500),
      );
    });

    tearDown(() => server.close());

    test('recorre QR, código y final por la misma conexión', () async {
      server.onRequest = (socket, request) {
        if (request['op'] == 'pair') {
          server
            ..respond(socket, <String, Object?>{'ok': true})
            ..respond(
              socket,
              event(<String, Object?>{
                'state': 'qr',
                'uri': fakeUri,
                'expires': '2026-12-20T12:00:00Z',
              }),
            )
            ..respond(
              socket,
              event(<String, Object?>{
                'state': 'code',
                'phone': 'A',
                'left': 3,
              }),
            );
        } else {
          server.respond(
            socket,
            event(<String, Object?>{'state': 'done', 'phone': 'A'}),
          );
        }
      };
      final pairing = await client.pair();
      final seen = <PairingProgress>[];
      await for (final progress in pairing.progress) {
        seen.add(progress);
        if (progress is PairingCode) {
          pairing.sendCode('123456');
        }
      }
      expect((seen[0] as PairingQr).uri, fakeUri);
      expect((seen[1] as PairingCode).left, 3);
      expect((seen[2] as PairingDone).phone, 'A');
      expect(seen, hasLength(3));
      expect(server.connections, 1);
      expect(server.requests.last, <String, Object?>{
        'op': 'pair_code',
        'value': '123456',
      });
    });

    test('un rechazo inicial conserva su código', () async {
      server.onRequest = (socket, _) => server.respond(
        socket,
        <String, Object?>{'ok': false, 'error': 'pair_busy'},
      );
      await expectLater(
        client.pair(),
        throwsA(
          isA<AgentException>().having((e) => e.code, 'code', 'pair_busy'),
        ),
      );
    });

    test('sin respuesta a tiempo se rinde y cierra', () async {
      await expectLater(client.pair(), throwsA(isA<AgentException>()));
    });

    test('cerrar corta la conexión, que es como se cancela', () async {
      final closed = Completer<void>();
      final raw = await ServerSocket.bind(
        InternetAddress(
          '${server.directoryPath}/otro.sock',
          type: InternetAddressType.unix,
        ),
        0,
      );
      addTearDown(raw.close);
      raw.listen((socket) {
        socket.write('{"ok":true}\n');
        socket.listen((_) {}, onDone: closed.complete, onError: (_) {});
      });
      final pairing = await AgentClient(
        socketPath: '${server.directoryPath}/otro.sock',
      ).pair();
      await pairing.close();
      await closed.future.timeout(const Duration(seconds: 3));
    });

    test('si el agente se cae o responde mal, falla cerrado', () async {
      for (final (line, reason) in <(String?, String)>[
        (null, 'offline'),
        ('{"event":"status"}', 'malformed'),
        ('{"event":"pair","pair":{"state":"raro"}}', 'malformed'),
        (
          '{"event":"pair","pair":{"state":"qr","uri":"https://malo.example",'
              '"expires":"2026-12-20T12:00:00Z"}}',
          'malformed',
        ),
      ]) {
        server.onRequest = (socket, _) {
          server.respond(socket, <String, Object?>{'ok': true});
          if (line == null) {
            unawaited(socket.close());
          } else {
            server.respondRaw(socket, line);
          }
        };
        final pairing = await client.pair();
        final last = await pairing.progress.last;
        expect((last as PairingFailed).reason, reason, reason: '$line');
      }
    });
  });

  group('controlador', () {
    test('lo que llega de un intento cancelado se descarta', () async {
      final api = FakeAgentApi();
      final controller = CsignController(api: api);
      addTearDown(controller.dispose);
      await controller.startPairing();
      final first = api.pairings.single;
      controller.cancelPairing();
      expect(first.closed, isTrue);
      first.events.add(const PairingDone(phone: 'viejo'));
      await Future<void>.delayed(Duration.zero);
      expect(controller.pairing, isA<PairingIdle>());

      // Cancelar antes de que el agente acepte también cierra la conexión.
      final pending = controller.startPairing();
      controller.cancelPairing();
      await pending;
      expect(api.pairings.last.closed, isTrue);
      expect(controller.pairing, isA<PairingIdle>());
    });
  });

  group('diálogo', () {
    late FakeAgentApi api;
    late CsignController controller;

    Future<void> pump(WidgetTester tester, {bool? paired = false}) async {
      api = FakeAgentApi()
        ..statusValue = AgentStatus(
          vaultOpen: false,
          remembered: 0,
          saved: const <String>[],
          paired: paired,
          phone: paired ?? false ? 'Mi \u202ecelular' : '',
        );
      controller = CsignController(api: api);
      controller.handleWatchMessage(const WatchConnectedEvent());
      await tester.binding.setSurfaceSize(const Size(900, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('es'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          theme: buildCsTheme(Brightness.light),
          home: HomeScreen(controller: controller),
        ),
      );
      await tester.pump();
      await tester.pump();
    }

    Future<void> send(WidgetTester tester, PairingProgress progress) async {
      api.pairings.last.events.add(progress);
      await tester.pump();
      await tester.pump();
    }

    Future<void> finish(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    }

    testWidgets('no se ofrece si ya está emparejado o no se sabe', (
      tester,
    ) async {
      await pump(tester, paired: true);
      await goToSection(tester, 'Este PC');
      expect(find.byKey(const ValueKey('pair-open')), findsNothing);
      expect(find.text('Emparejado con «Mi [U+202E]celular».'), findsOneWidget);
      await finish(tester);
      await pump(tester, paired: null);
      await goToSection(tester, 'Este PC');
      expect(find.byKey(const ValueKey('pair-open')), findsNothing);
      expect(find.byKey(const ValueKey('paired-status')), findsNothing);
      expect(find.byKey(const ValueKey('no-phone-status')), findsNothing);
      await finish(tester);
    });

    testWidgets('sin celular se invita a emparejar en Solicitudes y Este PC', (
      tester,
    ) async {
      await pump(tester);
      expect(find.byKey(const ValueKey('pair-open-empty')), findsOneWidget);
      await goToSection(tester, 'Este PC');
      expect(find.text('Sin celular emparejado'), findsOneWidget);
      expect(find.byKey(const ValueKey('install-page')), findsOneWidget);
      expect(find.byKey(const ValueKey('pair-open')), findsOneWidget);
      await finish(tester);
    });

    testWidgets('empareja de punta a punta', (tester) async {
      await pump(tester);
      await goToSection(tester, 'Este PC');
      await tester.tap(find.byKey(const ValueKey('pair-open')));
      await tester.pump();
      await tester.pump();
      expect(find.byKey(const ValueKey('pairing-dialog')), findsOneWidget);
      await send(tester, qr());
      expect(find.byType(QrView), findsOneWidget);
      expect(find.textContaining('Vence en '), findsOneWidget);
      // El secreto del QR nunca aparece como texto.
      expect(find.textContaining('ZmFsc28'), findsNothing);

      await send(tester, const PairingCode(phone: 'Mi celular', left: 3));
      expect(find.byType(QrView), findsNothing);
      expect(find.text('Respondió «Mi celular».'), findsOneWidget);

      final field = find.byKey(const ValueKey('pair-code'));
      final confirm = find.byKey(const ValueKey('pair-confirm'));
      await tester.enterText(field, '123');
      await tester.tap(confirm);
      await tester.pump();
      expect(api.pairings.single.codes, isEmpty);
      expect(find.textContaining('Escribe los 6 dígitos'), findsOneWidget);

      await tester.enterText(field, '111 222');
      await tester.tap(confirm);
      await tester.pump();
      expect(api.pairings.single.codes, ['111222']);
      await send(tester, const PairingCode(phone: 'Mi celular', left: 2));
      expect(
        find.text('El código no coincide. Quedan 2 intentos.'),
        findsOneWidget,
      );
      expect(find.text('111 222'), findsNothing);

      await tester.enterText(field, '333444');
      await tester.tap(confirm);
      await tester.pump();
      await send(tester, const PairingDone(phone: 'Mi celular'));
      controller.handleWatchMessage(
        const WatchStatusEvent(
          AgentStatus(
            vaultOpen: false,
            remembered: 0,
            saved: <String>[],
            paired: true,
            phone: 'Mi celular',
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Celular conectado'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('pair-close')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('pairing-dialog')), findsNothing);
      expect(find.byKey(const ValueKey('pair-open')), findsNothing);
      expect(find.text('Emparejado con «Mi celular».'), findsOneWidget);
      await finish(tester);
    });

    testWidgets('un fallo se explica y permite reintentar o cancelar', (
      tester,
    ) async {
      await pump(tester);
      await goToSection(tester, 'Este PC');
      api.pairError = const AgentException('keyring');
      await tester.tap(find.byKey(const ValueKey('pair-open')));
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('El llavero del sistema'), findsOneWidget);
      api.pairError = null;
      await tester.tap(find.byKey(const ValueKey('pair-retry')));
      await tester.pump();
      await send(tester, qr());
      await tester.tap(find.byKey(const ValueKey('pair-cancel')));
      await tester.pumpAndSettle();
      expect(api.pairings.single.closed, isTrue);
      expect(find.byKey(const ValueKey('pairing-dialog')), findsNothing);
      expect(find.byKey(const ValueKey('pair-open')), findsOneWidget);
      await finish(tester);
    });
  });
}
