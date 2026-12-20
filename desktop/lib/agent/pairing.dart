import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';

/// Avance de un emparejamiento. Lo informa el agente por la conexión que lo
/// pidió y por ninguna otra.
sealed class PairingProgress {
  const PairingProgress();

  factory PairingProgress.fromJson(Object? json) {
    if (json is! Map) {
      throw const FormatException('pair');
    }
    switch (json['state']) {
      case 'qr':
        final uri = json['uri'];
        final expires = json['expires'];
        if (uri is! String || !_uriPattern.hasMatch(uri)) {
          throw const FormatException('pair.uri');
        }
        final parsed = expires is String ? DateTime.tryParse(expires) : null;
        if (parsed == null) {
          throw const FormatException('pair.expires');
        }
        return PairingQr(uri: uri, expires: parsed.toUtc());
      case 'code':
        final left = json['left'];
        if (left is! int || left < 1) {
          throw const FormatException('pair.left');
        }
        return PairingCode(phone: _phone(json['phone']), left: left);
      case 'done':
        return PairingDone(phone: _phone(json['phone']));
      case 'failed':
        return PairingFailed(parseErrorCode(json['reason']));
      default:
        throw const FormatException('pair.state');
    }
  }

  static final RegExp _uriPattern = RegExp(
    r'^countersign://pair\?d=[A-Za-z0-9_-]{1,1024}$',
  );

  static String _phone(Object? value) {
    if (value == null) {
      return '';
    }
    if (value is! String || value.length > 256) {
      throw const FormatException('pair.phone');
    }
    return value;
  }
}

/// Hay que escanear el código. [uri] contiene un secreto de un solo uso: solo
/// se dibuja, nunca se registra ni se muestra como texto.
final class PairingQr extends PairingProgress {
  const PairingQr({required this.uri, required this.expires});

  final String uri;
  final DateTime expires;
}

/// El celular ya respondió: falta escribir aquí los 6 dígitos que muestra.
final class PairingCode extends PairingProgress {
  const PairingCode({required this.phone, required this.left});

  final String phone;
  final int left;
}

final class PairingDone extends PairingProgress {
  const PairingDone({required this.phone});

  final String phone;
}

final class PairingFailed extends PairingProgress {
  const PairingFailed(this.reason);

  final String reason;
}

/// Un emparejamiento en curso.
abstract interface class PairingConnection {
  /// Termina después de [PairingDone] o [PairingFailed].
  Stream<PairingProgress> get progress;

  void sendCode(String code);

  /// Cierra la conexión. Si no había terminado, el agente cancela y borra el
  /// buzón.
  Future<void> close();
}

/// Emparejamiento sobre el socket del agente, que queda abierto mientras dura.
class SocketPairing implements PairingConnection {
  SocketPairing._(this._socket);

  static const int _maxLineBytes = 64 * 1024;

  final Socket _socket;
  final StreamController<PairingProgress> _progress =
      StreamController<PairingProgress>();
  final Completer<void> _accepted = Completer<void>();
  final List<int> _buffer = <int>[];
  StreamSubscription<List<int>>? _subscription;
  bool _finished = false;

  /// Pide emparejar. Lanza [AgentException] si el agente lo rechaza.
  static Future<SocketPairing> start(
    Socket socket, {
    required Duration timeout,
  }) async {
    final pairing = SocketPairing._(socket);
    // Un fallo al escribir ya se ve en la lectura.
    socket.done.ignore();
    pairing._subscription = socket.listen(
      pairing._onData,
      onError: (Object _) => pairing._fail('offline'),
      onDone: () => pairing._fail('offline'),
      cancelOnError: false,
    );
    try {
      socket.write('${jsonEncode(const <String, Object?>{'op': 'pair'})}\n');
      await pairing._accepted.future.timeout(
        timeout,
        onTimeout: () => throw const AgentException('offline'),
      );
      return pairing;
    } on Object catch (error) {
      await pairing.close();
      throw error is AgentException ? error : const AgentException('offline');
    }
  }

  @override
  Stream<PairingProgress> get progress => _progress.stream;

  @override
  void sendCode(String code) {
    if (_finished) {
      return;
    }
    try {
      _socket.write(
        '${jsonEncode(<String, Object?>{'op': 'pair_code', 'value': code})}\n',
      );
    } on Object {
      _fail('offline');
    }
  }

  @override
  Future<void> close() async {
    _finished = true;
    _buffer.clear();
    await _subscription?.cancel();
    _socket.destroy();
    unawaited(_progress.close());
  }

  void _onData(List<int> chunk) {
    for (final byte in chunk) {
      if (_finished) {
        return;
      }
      if (byte != 0x0a) {
        _buffer.add(byte);
        if (_buffer.length > _maxLineBytes) {
          _fail('malformed');
        }
        continue;
      }
      final line = List<int>.of(_buffer);
      _buffer.clear();
      _onLine(line);
    }
  }

  void _onLine(List<int> line) {
    try {
      final json = jsonDecode(utf8.decode(line));
      if (!_accepted.isCompleted) {
        parseOkResponse(json);
        _accepted.complete();
        return;
      }
      if (json is! Map || json['event'] != 'pair') {
        throw const FormatException('event');
      }
      final progress = PairingProgress.fromJson(json['pair']);
      _progress.add(progress);
      if (progress is PairingDone || progress is PairingFailed) {
        unawaited(close());
      }
    } on AgentException catch (error) {
      _fail(error.code);
    } on Object {
      _fail('malformed');
    }
  }

  void _fail(String code) {
    if (_finished) {
      return;
    }
    if (!_accepted.isCompleted) {
      _finished = true;
      _accepted.completeError(AgentException(code));
      return;
    }
    _progress.add(PairingFailed(code));
    unawaited(close());
  }
}
