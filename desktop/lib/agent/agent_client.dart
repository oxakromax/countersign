import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'agent_api.dart';
import 'models.dart';
import 'pairing.dart';

/// Ruta del socket del agente en la sesión gráfica del usuario.
String defaultAgentSocketPath() {
  final runtimeDir = Platform.environment['XDG_RUNTIME_DIR'];
  if (runtimeDir != null && runtimeDir.isNotEmpty) {
    return '$runtimeDir/countersign/agente.sock';
  }
  return '/run/user/${Platform.environment['UID'] ?? '1000'}/countersign/agente.sock';
}

/// Cliente del socket Unix de `csign agente`: JSON por líneas, una orden por
/// conexión. Los errores solo llevan un código corto; nunca el cuerpo crudo.
class AgentClient implements AgentApi {
  AgentClient({
    String? socketPath,
    this.timeout = const Duration(seconds: 10),
    this.pairTimeout = const Duration(seconds: 60),
  }) : socketPath = socketPath ?? defaultAgentSocketPath();

  static const int _maxResponseBytes = 1024 * 1024;

  final String socketPath;
  final Duration timeout;

  /// Emparejar primero crea el buzón en el servidor, que puede reintentar.
  final Duration pairTimeout;

  Future<Socket> _connect() async {
    try {
      return await Socket.connect(
        InternetAddress(socketPath, type: InternetAddressType.unix),
        0,
      ).timeout(timeout);
    } on Object {
      throw const AgentException('offline');
    }
  }

  Future<Map<String, dynamic>> _request(Map<String, Object?> payload) async {
    Socket? socket;
    StreamSubscription<Uint8List>? subscription;
    try {
      socket = await _connect();
      final completer = Completer<String>();
      final buffer = BytesBuilder(copy: false);
      var settled = false;

      void fail(String code) {
        if (settled) {
          return;
        }
        settled = true;
        if (!completer.isCompleted) {
          completer.completeError(AgentException(code));
        }
      }

      subscription = socket.listen(
        (chunk) {
          if (settled) {
            return;
          }
          final newline = chunk.indexOf(0x0a);
          if (newline < 0) {
            buffer.add(chunk);
            if (buffer.length > _maxResponseBytes) {
              fail('malformed');
            }
            return;
          }
          buffer.add(chunk.sublist(0, newline));
          if (buffer.length > _maxResponseBytes) {
            fail('malformed');
            return;
          }
          final raw = buffer.takeBytes();
          var line = '';
          try {
            line = utf8.decode(raw);
          } on Object {
            fail('malformed');
            return;
          }
          if (line.endsWith('\r')) {
            line = line.substring(0, line.length - 1);
          }
          settled = true;
          if (!completer.isCompleted) {
            completer.complete(line);
          }
        },
        onError: (Object _) => fail('offline'),
        onDone: () {
          if (!settled) {
            fail('malformed');
          }
        },
        cancelOnError: false,
      );

      socket.write('${jsonEncode(payload)}\n');
      await socket.flush().timeout(timeout);

      final line = await completer.future.timeout(
        timeout,
        onTimeout: () => throw const AgentException('offline'),
      );
      Object? decoded;
      try {
        decoded = jsonDecode(line);
      } on Object {
        throw const AgentException('malformed');
      }
      try {
        return parseOkResponse(decoded);
      } on AgentException {
        rethrow;
      } on Object {
        throw const AgentException('malformed');
      }
    } on AgentException {
      rethrow;
    } on Object {
      throw const AgentException('offline');
    } finally {
      await subscription?.cancel();
      socket?.destroy();
    }
  }

  @override
  Future<AgentStatus> status() async {
    final response = await _request(<String, Object?>{'op': 'status'});
    try {
      return AgentStatus.fromJson(response['status']);
    } on Object {
      throw const AgentException('malformed');
    }
  }

  @override
  Future<void> unlock(String pin) async {
    await _request(<String, Object?>{'op': 'unlock', 'pin': pin});
  }

  @override
  Future<void> lock() async {
    await _request(<String, Object?>{'op': 'lock'});
  }

  @override
  Future<void> forget() async {
    await _request(<String, Object?>{'op': 'forget'});
  }

  @override
  Future<void> vaultCreate(String pin) async {
    await _request(<String, Object?>{'op': 'vault_create', 'pin': pin});
  }

  @override
  Future<List<VaultEntry>> vaultList() async {
    final response = await _request(<String, Object?>{'op': 'vault_list'});
    try {
      final entries = response['entries'];
      if (entries is! List) {
        throw const FormatException('entries');
      }
      return List<VaultEntry>.unmodifiable(entries.map(VaultEntry.fromJson));
    } on Object {
      throw const AgentException('malformed');
    }
  }

  @override
  Future<void> vaultAdd({
    required String name,
    required String type,
    required String value,
  }) async {
    await _request(<String, Object?>{
      'op': 'vault_add',
      'name': name,
      'type': type,
      'value': value,
    });
  }

  @override
  Future<void> vaultRemove(List<String> names) async {
    await _request(<String, Object?>{'op': 'vault_remove', 'names': names});
  }

  @override
  Future<void> vaultSend(List<String> names) async {
    await _request(<String, Object?>{'op': 'vault_send', 'names': names});
  }

  @override
  Future<void> sync({bool auto = false}) async {
    await _request(<String, Object?>{'op': 'sync', if (auto) 'type': 'auto'});
  }

  @override
  Future<void> guiDecide({
    required String id,
    required bool approved,
    required List<String> values,
  }) async {
    await _request(<String, Object?>{
      'op': 'gui_decide',
      'id': id,
      'approved': approved,
      'values': values,
    });
  }

  @override
  Future<PairingConnection> pair() async {
    return SocketPairing.start(await _connect(), timeout: pairTimeout);
  }
}
