import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Servidor Unix falso para probar [AgentClient] y [AgentWatch].
class UnixTestServer {
  UnixTestServer()
    : _dir = Directory.systemTemp.createTempSync('csign_unix_test_') {
    path = '${_dir.path}/agente.sock';
  }

  final Directory _dir;
  late final String path;
  ServerSocket? _server;
  int connections = 0;
  final List<Map<String, dynamic>> requests = <Map<String, dynamic>>[];
  final List<Socket> sockets = <Socket>[];
  final List<StreamSubscription<String>> _subscriptions =
      <StreamSubscription<String>>[];

  void Function(Socket socket, Map<String, dynamic> request)? onRequest;

  String get directoryPath => _dir.path;

  Future<void> start() async {
    final server = await ServerSocket.bind(
      InternetAddress(path, type: InternetAddressType.unix),
      0,
    );
    _server = server;
    server.listen((socket) {
      connections += 1;
      sockets.add(socket);
      final subscription = socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(
            (line) {
              Map<String, dynamic>? decoded;
              try {
                final value = jsonDecode(line);
                if (value is Map<String, dynamic>) {
                  decoded = value;
                }
              } on Object {
                decoded = null;
              }
              if (decoded != null) {
                requests.add(decoded);
                onRequest?.call(socket, decoded);
              }
            },
            onError: (Object _) {},
            onDone: () {},
            cancelOnError: false,
          );
      _subscriptions.add(subscription);
    });
  }

  void respond(Socket socket, Object body) {
    try {
      socket.write('${jsonEncode(body)}\n');
    } on Object {
      // El cliente pudo cerrar antes.
    }
  }

  void respondRaw(Socket socket, String line) {
    try {
      socket.write('$line\n');
    } on Object {
      // El cliente pudo cerrar antes.
    }
  }

  void cutAll() {
    for (final socket in List<Socket>.of(sockets)) {
      try {
        socket.destroy();
      } on Object {
        // Ignorar.
      }
    }
    sockets.clear();
  }

  Future<void> close() async {
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    _subscriptions.clear();
    cutAll();
    await _server?.close();
    _server = null;
    try {
      if (_dir.existsSync()) {
        _dir.deleteSync(recursive: true);
      }
    } on Object {
      // Ignorar limpieza.
    }
  }
}

Future<void> eventually(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 3),
  Duration step = const Duration(milliseconds: 10),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('La condición no se cumplió a tiempo');
    }
    await Future<void>.delayed(step);
  }
}
