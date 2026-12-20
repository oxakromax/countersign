import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Garantiza una sola copia de la app por sesión.
///
/// La primera copia escucha en un socket Unix dentro de
/// `$XDG_RUNTIME_DIR/countersign/` (carpeta 0700 del usuario). Una segunda
/// copia se conecta, pide mostrar la ventana si no se abrió con `--oculta`, y
/// termina.
class SingleInstance {
  SingleInstance._(this._server, this._path);

  final ServerSocket _server;
  final String _path;

  static const String showCommand = 'mostrar';
  static const String quietCommand = 'nada';

  /// Ruta por defecto del socket, o null si no hay `XDG_RUNTIME_DIR`.
  static String? defaultPath() {
    final runtime = Platform.environment['XDG_RUNTIME_DIR'];
    if (runtime == null || runtime.isEmpty || !runtime.startsWith('/')) {
      return null;
    }
    return '$runtime/countersign/escritorio.sock';
  }

  /// Devuelve la instancia si esta copia es la primera, o null si ya había
  /// otra (a la que se le avisó). [onShow] se llama cuando otra copia pide
  /// mostrar la ventana.
  static Future<SingleInstance?> acquire({
    required String path,
    required bool show,
    required void Function() onShow,
  }) async {
    if (await _notifyExisting(path, show)) {
      return null;
    }
    final dir = Directory(File(path).parent.path);
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
      await Process.run('chmod', <String>['0700', dir.path]);
    }
    final stale = File(path);
    if (stale.existsSync()) {
      // Nadie respondió: queda de una copia que terminó mal.
      stale.deleteSync();
    }
    final ServerSocket server;
    try {
      server = await ServerSocket.bind(
        InternetAddress(path, type: InternetAddressType.unix),
        0,
      );
    } on SocketException {
      // Otra copia ganó la carrera justo ahora.
      if (await _notifyExisting(path, show)) {
        return null;
      }
      rethrow;
    }
    final instance = SingleInstance._(server, path);
    server.listen((client) {
      client
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .take(1)
          .listen(
            (line) {
              if (line.trim() == showCommand) {
                onShow();
              }
            },
            onError: (Object _) {},
            onDone: () => client.destroy(),
            cancelOnError: true,
          );
    }, onError: (Object _) {});
    return instance;
  }

  static Future<bool> _notifyExisting(String path, bool show) async {
    if (!File(path).existsSync()) {
      return false;
    }
    Socket socket;
    try {
      socket = await Socket.connect(
        InternetAddress(path, type: InternetAddressType.unix),
        0,
        timeout: const Duration(seconds: 1),
      );
    } on SocketException {
      return false;
    }
    try {
      socket.write('${show ? showCommand : quietCommand}\n');
      await socket.flush();
    } on SocketException {
      // La otra copia existe aunque no haya leído el aviso.
    } finally {
      await socket.close();
      socket.destroy();
    }
    return true;
  }

  Future<void> close() async {
    await _server.close();
    final file = File(_path);
    if (file.existsSync()) {
      file.deleteSync();
    }
  }
}
