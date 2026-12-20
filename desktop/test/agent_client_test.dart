import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:countersign_desktop/agent/agent_client.dart';
import 'package:countersign_desktop/agent/models.dart';

import 'support/unix_test_server.dart';

void main() {
  late UnixTestServer server;

  setUp(() async {
    server = UnixTestServer();
    await server.start();
  });

  tearDown(() async {
    await server.close();
  });

  test('status lee el estado y abre una conexión nueva por orden', () async {
    server.onRequest = (socket, request) {
      if (request['op'] == 'status') {
        server.respond(socket, <String, Object?>{
          'ok': true,
          'status': <String, Object?>{
            'vaultOpen': true,
            'remembered': 2,
            'saved': <String>['npm-token', 'usuario'],
          },
        });
      } else {
        server.respond(socket, <String, Object?>{'ok': true});
      }
    };
    final client = AgentClient(socketPath: server.path);

    final status = await client.status();
    expect(status.vaultOpen, isTrue);
    expect(status.remembered, 2);
    expect(status.saved, <String>['npm-token', 'usuario']);
    expect(server.connections, 1);

    await client.lock();
    expect(server.connections, 2);
    expect(server.requests.last, <String, Object?>{'op': 'lock'});
    expect(server.requests.first, <String, Object?>{'op': 'status'});
  });

  test('unlock envía el PIN y propaga cada código de error', () async {
    for (final code in <String>[
      'wrong_pin',
      'rate_limited',
      'no_vault',
      'invalid_pin',
    ]) {
      server.onRequest = (socket, request) {
        expect(request['op'], 'unlock');
        expect(request['pin'], 'secreto123');
        server.respond(socket, <String, Object?>{'ok': false, 'error': code});
      };
      final client = AgentClient(socketPath: server.path);
      await expectLater(
        client.unlock('secreto123'),
        throwsA(isA<AgentException>().having((e) => e.code, 'code', code)),
      );
      server.requests.clear();
    }
  });

  test('unlock acepta ok true sin adivinar campos extra', () async {
    server.onRequest = (socket, request) {
      expect(request, <String, Object?>{'op': 'unlock', 'pin': '123456'});
      server.respond(socket, <String, Object?>{'ok': true});
    };
    final client = AgentClient(socketPath: server.path);
    await client.unlock('123456');
    expect(server.requests.single['pin'], '123456');
  });

  test('respuestas malformadas no filtran su contenido', () async {
    const secretRaw =
        '{"ok":false,"error":"MALO","detalle":"TOKEN_SUPER_SECRETO"}';
    final cases = <String>[secretRaw, 'esto no es json', '{"ok":"si"}', ''];

    for (final raw in cases) {
      server.onRequest = (socket, request) {
        server.respondRaw(socket, raw);
      };
      final client = AgentClient(socketPath: server.path);
      try {
        await client.status();
        fail('Debió fallar con $raw');
      } on AgentException catch (error) {
        expect(error.code, 'malformed');
        expect(error.toString(), isNot(contains('TOKEN_SUPER_SECRETO')));
        expect(error.toString(), isNot(contains('esto no es json')));
      }
    }
  });

  test('status y vault_list rechazan estructuras inválidas', () async {
    var response = <String, Object?>{
      'ok': true,
      'status': <String, Object?>{
        'vaultOpen': 'sí',
        'remembered': 0,
        'saved': <String>[],
      },
    };
    server.onRequest = (socket, request) {
      server.respond(socket, response);
    };
    final client = AgentClient(socketPath: server.path);
    await expectLater(
      client.status(),
      throwsA(isA<AgentException>().having((e) => e.code, 'code', 'malformed')),
    );

    response = <String, Object?>{'ok': true, 'entries': 'no'};
    await expectLater(
      client.vaultList(),
      throwsA(isA<AgentException>().having((e) => e.code, 'code', 'malformed')),
    );

    response = <String, Object?>{
      'ok': true,
      'entries': <Object?>[
        <String, Object?>{'name': 'ok', 'type': 'otro'},
      ],
    };
    await expectLater(
      client.vaultList(),
      throwsA(isA<AgentException>().having((e) => e.code, 'code', 'malformed')),
    );
  });

  test(
    'vault_list, vault_add, vault_remove y gui_decide usan el protocolo',
    () async {
      final syncs = <String?>[];
      server.onRequest = (socket, request) {
        switch (request['op']) {
          case 'vault_list':
            server.respond(socket, <String, Object?>{
              'ok': true,
              'entries': <Object?>[
                <String, Object?>{'name': 'npm-token', 'type': 'secret'},
                <String, Object?>{'name': 'usuario', 'type': 'text'},
              ],
            });
          case 'vault_add':
            expect(request, <String, Object?>{
              'op': 'vault_add',
              'name': 'nueva',
              'type': 'secret',
              'value': 'valor-secreto',
            });
            server.respond(socket, <String, Object?>{'ok': true});
          case 'vault_remove':
            expect(request, <String, Object?>{
              'op': 'vault_remove',
              'names': <String>['nueva', 'otra'],
            });
            server.respond(socket, <String, Object?>{'ok': true});
          case 'vault_send':
            expect(request, <String, Object?>{
              'op': 'vault_send',
              'names': <String>['npm-token'],
            });
            server.respond(socket, <String, Object?>{'ok': true});
          case 'sync':
            syncs.add(request['type'] as String?);
            server.respond(socket, <String, Object?>{'ok': true});
          case 'gui_decide':
            expect(request, <String, Object?>{
              'op': 'gui_decide',
              'id': 'sol-1',
              'approved': true,
              'values': <String>['', 'ana'],
            });
            server.respond(socket, <String, Object?>{'ok': true});
          default:
            fail('Orden inesperada: ${request['op']}');
        }
      };
      final client = AgentClient(socketPath: server.path);

      final entries = await client.vaultList();
      expect(entries.length, 2);
      expect(entries[0].name, 'npm-token');
      expect(entries[0].isSecret, isTrue);
      expect(entries[1].isSecret, isFalse);

      await client.vaultAdd(
        name: 'nueva',
        type: 'secret',
        value: 'valor-secreto',
      );
      await client.vaultRemove(['nueva', 'otra']);
      await client.vaultSend(['npm-token']);
      await client.sync();
      await client.sync(auto: true);
      expect(syncs, [null, 'auto']);
      await client.guiDecide(
        id: 'sol-1',
        approved: true,
        values: const <String>['', 'ana'],
      );
      expect(server.connections, 7);
    },
  );

  test('la sincronización se valida y es opcional', () {
    Map<String, Object?> status(Object? sync) => <String, Object?>{
      'vaultOpen': true,
      'remembered': 0,
      'saved': <String>[],
      'sync': ?sync,
    };
    expect(AgentStatus.fromJson(status(null)).sync, isNull);
    final sync = AgentStatus.fromJson(status({'state': 'ok', 'pending': 2}))
        .sync!;
    expect((sync.active, sync.pending), (true, 2));
    expect(
      AgentStatus.fromJson(status({'state': 'waiting'})).sync!.active,
      isFalse,
    );
    for (final bad in <Object>[
      'ok',
      {'state': 'otro'},
      {'state': 'ok', 'pending': -1},
    ]) {
      expect(() => AgentStatus.fromJson(status(bad)), throwsFormatException);
    }
    VaultEntry entry(Object? sync) =>
        VaultEntry.fromJson({'name': 'a', 'type': 'secret', 'sync': ?sync});
    expect(entry(null).onPhone, isFalse);
    expect(entry('sent').onPhone, isTrue);
    expect(entry('skip').canSend, isFalse);
    expect(() => entry('otro'), throwsFormatException);
  });

  test('errores de orden conocidos se propagan por código', () async {
    server.onRequest = (socket, request) {
      final op = request['op'];
      final error = switch (op) {
        'vault_add' => 'entry_exists',
        'vault_remove' => 'not_found',
        'gui_decide' => 'unavailable',
        'vault_create' => 'vault_exists',
        'forget' => 'offline_ish',
        _ => 'invalid',
      };
      server.respond(socket, <String, Object?>{'ok': false, 'error': error});
    };
    final client = AgentClient(socketPath: server.path);
    await expectLater(
      client.vaultAdd(name: 'a', type: 'text', value: 'b'),
      throwsA(
        isA<AgentException>().having((e) => e.code, 'code', 'entry_exists'),
      ),
    );
    await expectLater(
      client.vaultRemove(['a']),
      throwsA(isA<AgentException>().having((e) => e.code, 'code', 'not_found')),
    );
    await expectLater(
      client.guiDecide(id: 'x', approved: false, values: const <String>[]),
      throwsA(
        isA<AgentException>().having((e) => e.code, 'code', 'unavailable'),
      ),
    );
    await expectLater(
      client.vaultCreate('123456'),
      throwsA(
        isA<AgentException>().having((e) => e.code, 'code', 'vault_exists'),
      ),
    );
  });

  test('agente ausente y tiempo agotado dan offline', () async {
    final missing = AgentClient(
      socketPath: '${server.directoryPath}/no-existe.sock',
    );
    await expectLater(
      missing.status(),
      throwsA(isA<AgentException>().having((e) => e.code, 'code', 'offline')),
    );

    server.onRequest = (socket, request) {
      // No responde nada.
    };
    final slow = AgentClient(
      socketPath: server.path,
      timeout: const Duration(milliseconds: 150),
    );
    await expectLater(
      slow.status(),
      throwsA(isA<AgentException>().having((e) => e.code, 'code', 'offline')),
    );
  });

  test('una respuesta cortada sin salto de línea es malformada', () async {
    server.onRequest = (socket, request) {
      socket.write('{"ok":true');
      unawaited(socket.flush().then((_) => socket.destroy()));
    };
    final client = AgentClient(socketPath: server.path);
    await expectLater(
      client.status(),
      throwsA(isA<AgentException>().having((e) => e.code, 'code', 'malformed')),
    );
  });
}
