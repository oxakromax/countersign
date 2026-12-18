import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'agent_client.dart';
import 'models.dart';

typedef SocketConnector = Future<Socket> Function(String path);
typedef ReconnectBackoff = Duration Function(int attempt);

Duration defaultBackoff(int attempt) {
  final seconds = math.min(30, 1 << math.min(attempt, 5));
  return Duration(seconds: seconds);
}

/// Mantiene una conexión `watch` con el agente, recibe sus eventos y se
/// reconecta con espera creciente si el agente no está o se corta.
///
/// No hace sondeos: solo abre y mantiene esta conexión.
class AgentWatch {
  AgentWatch({
    String? socketPath,
    SocketConnector? connector,
    ReconnectBackoff? backoff,
    this.handshakeTimeout = const Duration(seconds: 10),
    this.idleTimeout = const Duration(seconds: 90),
  }) : socketPath = socketPath ?? defaultAgentSocketPath(),
       _connector = connector ?? _defaultConnector,
       _backoff = backoff ?? defaultBackoff;

  static Future<Socket> _defaultConnector(String path) {
    return Socket.connect(
      InternetAddress(path, type: InternetAddressType.unix),
      0,
    );
  }

  final String socketPath;
  final SocketConnector _connector;
  final ReconnectBackoff _backoff;
  final Duration handshakeTimeout;
  final Duration? idleTimeout;

  final StreamController<WatchMessage> _events =
      StreamController<WatchMessage>.broadcast();

  bool _started = false;
  bool _stopped = false;
  int _attempt = 0;
  void Function()? _forceClose;
  Timer? _reconnectTimer;
  Completer<void>? _waitCompleter;

  Stream<WatchMessage> get messages => _events.stream;

  void start() {
    if (_started) {
      return;
    }
    _started = true;
    _stopped = false;
    unawaited(_loop());
  }

  void stop() {
    if (_stopped) {
      return;
    }
    _stopped = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    final waiter = _waitCompleter;
    _waitCompleter = null;
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete();
    }
    _forceClose?.call();
  }

  Future<void> dispose() async {
    stop();
    if (!_events.isClosed) {
      await _events.close();
    }
  }

  void _emit(WatchMessage message) {
    if (!_events.isClosed) {
      _events.add(message);
    }
  }

  Future<Socket?> _connect() async {
    try {
      final socket = await _connector(socketPath).timeout(handshakeTimeout);
      if (_stopped) {
        socket.destroy();
        return null;
      }
      return socket;
    } on Object {
      return null;
    }
  }

  Future<void> _loop() async {
    while (!_stopped) {
      try {
        final socket = await _connect();
        if (_stopped) {
          socket?.destroy();
          break;
        }
        var connected = false;
        if (socket != null) {
          connected = await _serve(socket);
        }
        if (_stopped) {
          break;
        }
        if (connected) {
          _emit(const WatchDisconnectedEvent());
        }
      } on Object {
        // Cualquier fallo de esta vuelta se trata como desconexión.
        if (_stopped) {
          break;
        }
        _forceClose?.call();
      }
      if (_stopped) {
        break;
      }
      final delay = _backoff(_attempt);
      _attempt = math.min(_attempt + 1, 30);
      await _wait(delay);
    }
  }

  Future<void> _wait(Duration duration) {
    if (_stopped) {
      return Future<void>.value();
    }
    final completer = Completer<void>();
    _waitCompleter = completer;
    _reconnectTimer = Timer(duration, () {
      if (!completer.isCompleted) {
        completer.complete();
      }
    });
    return completer.future.whenComplete(() {
      if (identical(_waitCompleter, completer)) {
        _waitCompleter = null;
        _reconnectTimer = null;
      }
    });
  }

  Future<bool> _serve(Socket socket) async {
    final done = Completer<void>();
    var closed = false;
    var connected = false;
    Timer? handshakeTimer;
    Timer? idleTimer;
    StreamSubscription<String>? subscription;

    void finish() {
      if (closed) {
        return;
      }
      closed = true;
      handshakeTimer?.cancel();
      idleTimer?.cancel();
      if (!done.isCompleted) {
        done.complete();
      }
    }

    void resetIdle() {
      idleTimer?.cancel();
      final limit = idleTimeout;
      if (limit == null) {
        return;
      }
      idleTimer = Timer(limit, () {
        finish();
        socket.destroy();
      });
    }

    _forceClose = () {
      finish();
      socket.destroy();
    };

    void handleLine(String line) {
      if (closed) {
        return;
      }
      resetIdle();
      Object? decoded;
      try {
        decoded = jsonDecode(line);
      } on Object {
        if (!connected) {
          finish();
          socket.destroy();
        }
        return;
      }
      if (!connected) {
        if (decoded is Map && decoded['ok'] == true) {
          connected = true;
          _attempt = 0;
          handshakeTimer?.cancel();
          handshakeTimer = null;
          _emit(const WatchConnectedEvent());
        } else {
          finish();
          socket.destroy();
        }
        return;
      }
      final event = parseWatchEvent(decoded);
      if (event != null) {
        _emit(event);
      }
    }

    try {
      subscription = socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(
            handleLine,
            onError: (Object _) {
              finish();
              socket.destroy();
            },
            onDone: finish,
            cancelOnError: false,
          );
      socket.write('${jsonEncode(<String, Object?>{'op': 'watch'})}\n');
      await socket.flush();
      resetIdle();
      if (!connected) {
        handshakeTimer = Timer(handshakeTimeout, () {
          if (!connected) {
            finish();
            socket.destroy();
          }
        });
      }
      await done.future;
    } on Object {
      finish();
      socket.destroy();
    } finally {
      handshakeTimer?.cancel();
      idleTimer?.cancel();
      _forceClose = null;
      await subscription?.cancel();
      socket.destroy();
    }
    return connected;
  }
}
