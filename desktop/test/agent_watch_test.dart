import 'package:flutter_test/flutter_test.dart';
import 'package:vb_escritorio/agent/agent_watch.dart';
import 'package:vb_escritorio/agent/models.dart';

import 'support/unix_test_server.dart';

Map<String, Object?> pendingJson({
  String id = 'sol-1',
  String reason = 'Publicar el paquete',
}) {
  return <String, Object?>{
    'id': id,
    'reason': reason,
    'requester': 'claude',
    'command': <String>['/usr/bin/npm', 'publish'],
    'cwd': '/home/ana/proyecto',
    'inputs': <Object?>[
      <String, Object?>{
        'name': 'NPM_TOKEN',
        'label': 'Token de npm',
        'type': 'secret',
        'saved': 'npm-token',
        'fromVault': true,
      },
      <String, Object?>{
        'name': 'USUARIO',
        'label': 'Usuario',
        'type': 'text',
        'saved': '',
        'fromVault': false,
      },
    ],
    'expires': '2026-12-18T12:00:00Z',
  };
}

void main() {
  test('defaultBackoff crece de 1 s a 30 s', () {
    expect(defaultBackoff(0), const Duration(seconds: 1));
    expect(defaultBackoff(1), const Duration(seconds: 2));
    expect(defaultBackoff(2), const Duration(seconds: 4));
    expect(defaultBackoff(3), const Duration(seconds: 8));
    expect(defaultBackoff(4), const Duration(seconds: 16));
    expect(defaultBackoff(5), const Duration(seconds: 30));
    expect(defaultBackoff(20), const Duration(seconds: 30));
  });

  test('watch recibe status, pending, resolved y ping; ignora lo malformado', () async {
    final server = UnixTestServer();
    await server.start();
    addTearDown(server.close);
    server.onRequest = (socket, request) {
      expect(request, <String, Object?>{'op': 'watch'});
      server.respond(socket, <String, Object?>{'ok': true});
    };

    final watch = AgentWatch(
      socketPath: server.path,
      backoff: (_) => const Duration(milliseconds: 20),
      idleTimeout: null,
    );
    addTearDown(watch.dispose);
    final events = <WatchMessage>[];
    watch.messages.listen(events.add);
    watch.start();

    await eventually(() => events.any((e) => e is WatchConnectedEvent));
    final socket = server.sockets.single;

    server.respond(socket, <String, Object?>{
      'event': 'status',
      'status': <String, Object?>{
        'vaultOpen': false,
        'remembered': 1,
        'saved': <String>['npm-token'],
      },
    });
    server.respond(socket, <String, Object?>{
      'event': 'pending',
      'pending': pendingJson(),
    });
    server.respond(socket, <String, Object?>{
      'event': 'resolved',
      'id': 'sol-1',
      'outcome': 'approved',
    });
    server.respond(socket, <String, Object?>{'event': 'ping'});

    await eventually(() => events.length >= 5);

    final statusEvent = events[1] as WatchStatusEvent;
    expect(statusEvent.status.vaultOpen, isFalse);
    expect(statusEvent.status.remembered, 1);
    expect(statusEvent.status.saved, <String>['npm-token']);

    final pendingEvent = events[2] as WatchPendingEvent;
    expect(pendingEvent.pending.id, 'sol-1');
    expect(pendingEvent.pending.reason, 'Publicar el paquete');
    expect(pendingEvent.pending.requester, 'claude');
    expect(pendingEvent.pending.command, <String>['/usr/bin/npm', 'publish']);
    expect(pendingEvent.pending.cwd, '/home/ana/proyecto');
    expect(pendingEvent.pending.expires, DateTime.utc(2026, 12, 18, 12));
    expect(pendingEvent.pending.inputs.length, 2);
    expect(pendingEvent.pending.inputs[0].fromVault, isTrue);
    expect(pendingEvent.pending.inputs[0].vaultEntryName, 'npm-token');
    expect(pendingEvent.pending.inputs[1].type, inputTypeText);

    final resolvedEvent = events[3] as WatchResolvedEvent;
    expect(resolvedEvent.id, 'sol-1');
    expect(resolvedEvent.outcome, 'approved');
    expect(events[4], isA<WatchPingEvent>());

    final before = events.length;
    server.respondRaw(socket, 'esto no es json');
    server.respondRaw(socket, '{"event":"desconocido"}');
    server.respondRaw(
      socket,
      '{"event":"pending","pending":{"id":"incompleto"}}',
    );
    server.respondRaw(
      socket,
      '{"event":"resolved","id":"sol-1","outcome":"quizas"}',
    );
    server.respondRaw(
      socket,
      '{"event":"status","status":{"vaultOpen":"no","remembered":0,"saved":[]}}',
    );
    server.respondRaw(
      socket,
      '{"event":"pending","pending":{"id":"malo","reason":"x","requester":"y",'
      '"command":[],"cwd":"/tmp","expires":"2026-12-18T12:00:00Z",'
      '"inputs":[{"name":"MALO NOMBRE","label":"","type":"text",'
      '"saved":"","fromVault":false}]}}',
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(events.length, before);

    server.respond(socket, <String, Object?>{'event': 'ping'});
    await eventually(() => events.length == before + 1);
    expect(events.last, isA<WatchPingEvent>());
  });

  test('watch se reconecta si el agente se corta', () async {
    final server = UnixTestServer();
    await server.start();
    addTearDown(server.close);
    server.onRequest = (socket, request) {
      expect(request['op'], 'watch');
      server.respond(socket, <String, Object?>{'ok': true});
    };

    final watch = AgentWatch(
      socketPath: server.path,
      backoff: (_) => const Duration(milliseconds: 20),
      idleTimeout: null,
    );
    addTearDown(watch.dispose);
    final events = <WatchMessage>[];
    watch.messages.listen(events.add);
    watch.start();

    await eventually(() => events.whereType<WatchConnectedEvent>().length == 1);
    server.respond(server.sockets.last, <String, Object?>{
      'event': 'status',
      'status': <String, Object?>{
        'vaultOpen': true,
        'remembered': 0,
        'saved': <String>[],
      },
    });
    await eventually(() => events.whereType<WatchStatusEvent>().length == 1);

    server.cutAll();
    await eventually(
      () =>
          events.whereType<WatchDisconnectedEvent>().length == 1 &&
          events.whereType<WatchConnectedEvent>().length == 2,
    );
    expect(server.requests.where((r) => r['op'] == 'watch').length, 2);

    server.respond(server.sockets.last, <String, Object?>{
      'event': 'status',
      'status': <String, Object?>{
        'vaultOpen': false,
        'remembered': 3,
        'saved': <String>['a', 'b', 'c'],
      },
    });
    await eventually(() => events.whereType<WatchStatusEvent>().length == 2);
    final lastStatus = events.whereType<WatchStatusEvent>().last;
    expect(lastStatus.status.remembered, 3);
    expect(lastStatus.status.vaultOpen, isFalse);
  });

  test('watch espera con reintentos si el agente aún no está', () async {
    final server = UnixTestServer();
    addTearDown(server.close);
    final watch = AgentWatch(
      socketPath: server.path,
      backoff: (_) => const Duration(milliseconds: 20),
      idleTimeout: null,
    );
    addTearDown(watch.dispose);
    final events = <WatchMessage>[];
    watch.messages.listen(events.add);
    watch.start();

    await Future<void>.delayed(const Duration(milliseconds: 70));
    expect(events, isEmpty);

    server.onRequest = (socket, request) {
      expect(request['op'], 'watch');
      server.respond(socket, <String, Object?>{'ok': true});
    };
    await server.start();

    await eventually(() => events.whereType<WatchConnectedEvent>().length == 1);
    server.respond(server.sockets.last, <String, Object?>{'event': 'ping'});
    await eventually(() => events.whereType<WatchPingEvent>().length == 1);
  });

  test('watch reintenta si el handshake no es ok', () async {
    final server = UnixTestServer();
    await server.start();
    addTearDown(server.close);
    var watches = 0;
    server.onRequest = (socket, request) {
      watches += 1;
      if (watches == 1) {
        server.respond(socket, <String, Object?>{
          'ok': false,
          'error': 'unavailable',
        });
      } else {
        server.respond(socket, <String, Object?>{'ok': true});
        server.respond(socket, <String, Object?>{
          'event': 'ping',
        });
      }
    };
    final watch = AgentWatch(
      socketPath: server.path,
      backoff: (_) => const Duration(milliseconds: 20),
      idleTimeout: null,
    );
    addTearDown(watch.dispose);
    final events = <WatchMessage>[];
    watch.messages.listen(events.add);
    watch.start();

    await eventually(
      () => events.whereType<WatchPingEvent>().isNotEmpty,
    );
    expect(watches, greaterThanOrEqualTo(2));
    expect(events.whereType<WatchConnectedEvent>().length, 1);
  });

  test('stop cierra la conexión y no vuelve a reconectar', () async {
    final server = UnixTestServer();
    await server.start();
    addTearDown(server.close);
    server.onRequest = (socket, request) {
      server.respond(socket, <String, Object?>{'ok': true});
    };
    final watch = AgentWatch(
      socketPath: server.path,
      backoff: (_) => const Duration(milliseconds: 30),
      idleTimeout: null,
    );
    final events = <WatchMessage>[];
    watch.messages.listen(events.add);
    watch.start();
    await eventually(() => events.whereType<WatchConnectedEvent>().length == 1);
    expect(server.connections, 1);

    watch.stop();
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(server.connections, 1);
    await watch.dispose();
  });

  test('watch tolera UTF-8 inválido sin romperse', () async {
    final server = UnixTestServer();
    await server.start();
    addTearDown(server.close);
    server.onRequest = (socket, request) {
      server.respond(socket, <String, Object?>{'ok': true});
    };
    final watch = AgentWatch(
      socketPath: server.path,
      backoff: (_) => const Duration(milliseconds: 20),
      idleTimeout: null,
    );
    addTearDown(watch.dispose);
    final events = <WatchMessage>[];
    watch.messages.listen(events.add);
    watch.start();
    await eventually(() => events.whereType<WatchConnectedEvent>().isNotEmpty);
    final socket = server.sockets.last;
    socket.add(<int>[0xff, 0xfe, 0x0a]);
    await socket.flush();
    await eventually(
      () => events.whereType<WatchDisconnectedEvent>().isNotEmpty,
    );
    await eventually(() => events.whereType<WatchConnectedEvent>().length == 2);
  });
}
