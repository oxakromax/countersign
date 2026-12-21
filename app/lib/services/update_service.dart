import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'security_service.dart';

/// Origen fijo de las actualizaciones. No sale de lo que escribe la persona ni de
/// nada que se haya observado: una app que se actualiza sola no puede dejar que
/// otro le diga de dónde bajar el instalador.
const String updateOrigin = 'https://countersign.slimes.dev';
const String updateInfoPath = '/countersign.json';
const String updateApkPath = '/countersign.apk';

const int maxUpdateInfoBytes = 8 * 1024;
const int maxUpdateApkBytes = 200 * 1024 * 1024;
const Duration updateCheckInterval = Duration(hours: 6);
const Duration updateRequestTimeout = Duration(seconds: 10);

final RegExp _hex64 = RegExp(r'^[0-9a-f]{64}$');
final RegExp _versionName = RegExp(r'^\d+\.\d+\.\d+$');

/// Ficha de la versión publicada, ya validada.
class UpdateInfo {
  const UpdateInfo({
    required this.version,
    required this.versionCode,
    required this.size,
    required this.sha256,
    required this.certSha256,
  });

  final String version;
  final int versionCode;
  final int size;
  final String sha256;
  final String certSha256;

  /// `null` ante cualquier problema: sin ficha válida no se ofrece nada.
  static UpdateInfo? tryParse(Object? decoded) {
    if (decoded is! Map<String, dynamic>) return null;
    final version = decoded['version'];
    final versionCode = decoded['versionCode'];
    final size = decoded['size'];
    final sha256 = decoded['sha256'];
    final certSha256 = decoded['certSha256'];
    final url = decoded['url'];
    if (version is! String || !_versionName.hasMatch(version)) return null;
    if (versionCode is! int || versionCode <= 0) return null;
    if (size is! int || size < 1 || size > maxUpdateApkBytes) return null;
    if (sha256 is! String || !_hex64.hasMatch(sha256)) return null;
    if (certSha256 is! String || !_hex64.hasMatch(certSha256)) return null;
    // La descarga siempre es la ruta fija; una ficha que apunte a otra parte
    // no es la que publica el Worker.
    if (url != updateApkPath) return null;
    return UpdateInfo(
      version: version,
      versionCode: versionCode,
      size: size,
      sha256: sha256,
      certSha256: certSha256,
    );
  }

  Map<String, Object> toJson() => <String, Object>{
    'version': version,
    'versionCode': versionCode,
    'size': size,
    'sha256': sha256,
    'certSha256': certSha256,
    'url': updateApkPath,
  };

  @override
  bool operator ==(Object other) =>
      other is UpdateInfo &&
      other.version == version &&
      other.versionCode == versionCode &&
      other.size == size &&
      other.sha256 == sha256 &&
      other.certSha256 == certSha256;

  @override
  int get hashCode => Object.hash(versionCode, sha256);
}

class InstalledApp {
  const InstalledApp({required this.versionCode, required this.versionName});

  final int versionCode;
  final String versionName;
}

/// Lo que se guarda entre sesiones: sin secretos ni identificadores.
class UpdateStoredState {
  const UpdateStoredState({this.lastCheck, this.dismissedCode, this.latest});

  /// Instante del último intento de consulta.
  final DateTime? lastCheck;

  /// `versionCode` de la versión cuyo aviso se cerró.
  final int? dismissedCode;

  /// Última ficha válida vista, para mostrar el aviso sin volver a consultar.
  final UpdateInfo? latest;

  UpdateStoredState copyWith({
    DateTime? lastCheck,
    int? dismissedCode,
    UpdateInfo? latest,
    bool clearLatest = false,
  }) => UpdateStoredState(
    lastCheck: lastCheck ?? this.lastCheck,
    dismissedCode: dismissedCode ?? this.dismissedCode,
    latest: clearLatest ? null : (latest ?? this.latest),
  );

  String encode() => jsonEncode(<String, Object?>{
    'lastCheck': lastCheck?.millisecondsSinceEpoch,
    'dismissedCode': dismissedCode,
    'latest': latest?.toJson(),
  });

  /// Un valor ilegible equivale a no tener nada guardado.
  static UpdateStoredState decode(String? raw) {
    if (raw == null) return const UpdateStoredState();
    try {
      final map = jsonDecode(raw);
      if (map is! Map<String, dynamic>) return const UpdateStoredState();
      final last = map['lastCheck'];
      final dismissed = map['dismissedCode'];
      return UpdateStoredState(
        lastCheck: last is int
            ? DateTime.fromMillisecondsSinceEpoch(last, isUtc: true)
            : null,
        dismissedCode: dismissed is int && dismissed > 0 ? dismissed : null,
        latest: UpdateInfo.tryParse(map['latest']),
      );
    } on FormatException {
      return const UpdateStoredState();
    }
  }
}

abstract class UpdateStore {
  Future<UpdateStoredState> load();
  Future<void> save(UpdateStoredState state);
}

/// Guarda la hora de la última consulta y el aviso cerrado en el almacén de la
/// app, en una clave aparte: el estado de los emparejamientos no se toca.
class SecureUpdateStore implements UpdateStore {
  SecureUpdateStore(this._security);

  static const String key = 'update.v1';

  final SecurityService _security;

  @override
  Future<UpdateStoredState> load() async {
    try {
      return UpdateStoredState.decode(await _security.readSecure(key));
    } on Object {
      return const UpdateStoredState();
    }
  }

  @override
  Future<void> save(UpdateStoredState state) async {
    try {
      await _security.writeSecure(key, state.encode());
    } on Object {
      // Perder esto solo cuesta una consulta de más.
    }
  }
}

enum UpdateFailure {
  /// Sin red o el servidor no respondió bien.
  network,

  /// La descarga no coincide con la ficha o no es Countersign firmada por la misma llave.
  invalid,

  /// No hay dónde guardar el archivo.
  storage,

  /// Android no deja instalar desde Countersign todavía.
  permission,

  /// No hay instalador disponible o ya hay una descarga en curso.
  other,
}

class UpdateException implements Exception {
  const UpdateException(this.failure);

  final UpdateFailure failure;

  @override
  String toString() => 'UpdateException($failure)';
}

/// Parte nativa: versión instalada, descarga verificada e instalador.
abstract class UpdatePlatform {
  Future<InstalledApp> installedApp();

  /// Descarga el APK fijo, comprueba tamaño, hash, paquete, versión y firma, y lo
  /// deja listo. Lanza [UpdateException] si algo no cuadra.
  Future<void> download(
    UpdateInfo info, {
    required void Function(int received, int total) onProgress,
  });

  Future<bool> canRequestInstall();
  Future<void> openInstallSettings();

  /// Vuelve a verificar el archivo y abre el instalador de Android.
  Future<void> install(UpdateInfo info);

  /// Borra descargas parciales o viejas.
  Future<void> cleanup();
}

class MethodChannelUpdatePlatform implements UpdatePlatform {
  MethodChannelUpdatePlatform({MethodChannel? channel})
    : _channel =
          channel ?? const MethodChannel('dev.slimes.countersign/update');

  final MethodChannel _channel;

  void Function(int received, int total)? _onProgress;

  Future<void> _ensureHandler() async {
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'progress') return null;
      final args = call.arguments;
      if (args is Map && args['received'] is num && args['total'] is num) {
        _onProgress?.call(
          (args['received'] as num).toInt(),
          (args['total'] as num).toInt(),
        );
      }
      return null;
    });
  }

  Map<String, Object> _args(UpdateInfo info) => <String, Object>{
    'version': info.version,
    'versionCode': info.versionCode,
    'size': info.size,
    'sha256': info.sha256,
    'certSha256': info.certSha256,
  };

  UpdateException _map(PlatformException error) =>
      UpdateException(switch (error.code) {
        'network' => UpdateFailure.network,
        'invalid' || 'missing' => UpdateFailure.invalid,
        'storage' => UpdateFailure.storage,
        'permission' => UpdateFailure.permission,
        _ => UpdateFailure.other,
      });

  @override
  Future<InstalledApp> installedApp() async {
    final raw = await _channel.invokeMapMethod<String, Object?>('installedApp');
    final code = raw?['versionCode'];
    final name = raw?['versionName'];
    if (code is! int || code <= 0 || name is! String) {
      throw const UpdateException(UpdateFailure.other);
    }
    return InstalledApp(versionCode: code, versionName: name);
  }

  @override
  Future<void> download(
    UpdateInfo info, {
    required void Function(int received, int total) onProgress,
  }) async {
    _onProgress = onProgress;
    await _ensureHandler();
    try {
      await _channel.invokeMethod<void>('download', _args(info));
    } on PlatformException catch (error) {
      throw _map(error);
    } on MissingPluginException {
      throw const UpdateException(UpdateFailure.other);
    } finally {
      _onProgress = null;
    }
  }

  @override
  Future<bool> canRequestInstall() async {
    try {
      return await _channel.invokeMethod<bool>('canRequestInstall') ?? false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<void> openInstallSettings() async {
    try {
      await _channel.invokeMethod<void>('openInstallSettings');
    } on PlatformException catch (error) {
      throw _map(error);
    }
  }

  @override
  Future<void> install(UpdateInfo info) async {
    try {
      await _channel.invokeMethod<void>('install', _args(info));
    } on PlatformException catch (error) {
      throw _map(error);
    }
  }

  @override
  Future<void> cleanup() async {
    try {
      await _channel.invokeMethod<void>('cleanup');
    } on PlatformException {
      // Se vuelve a intentar en el próximo arranque.
    } on MissingPluginException {
      // Sin canal nativo (pruebas o escritorio) no hay nada que borrar.
    }
  }
}

enum UpdateCheckStatus { available, upToDate, failed, skipped }

class UpdateCheckResult {
  const UpdateCheckResult(this.status, [this.info]);

  final UpdateCheckStatus status;
  final UpdateInfo? info;
}

/// Consulta la ficha publicada y decide si hay una versión más nueva que la instalada.
class UpdateService {
  UpdateService({
    required this.platform,
    required this.store,
    http.Client? client,
    DateTime Function()? clock,
    this.interval = updateCheckInterval,
    this.timeout = updateRequestTimeout,
  }) : _client = client ?? http.Client(),
       _clock = clock ?? DateTime.now;

  final UpdatePlatform platform;
  final UpdateStore store;
  final Duration interval;
  final Duration timeout;
  final http.Client _client;
  final DateTime Function() _clock;

  static final Uri infoUri = Uri.parse('$updateOrigin$updateInfoPath');

  Future<UpdateStoredState> loadState() => store.load();

  /// Con [force] ignora el límite de [interval] (consulta manual).
  Future<UpdateCheckResult> check({bool force = false}) async {
    final stored = await store.load();
    final now = _clock().toUtc();
    final last = stored.lastCheck;
    // Una hora guardada en el futuro (reloj movido) no frena la consulta.
    final due =
        force ||
        last == null ||
        last.isAfter(now) ||
        now.difference(last) >= interval;
    if (!due) {
      return const UpdateCheckResult(UpdateCheckStatus.skipped);
    }
    final InstalledApp installed;
    try {
      installed = await platform.installedApp();
    } on Object {
      return const UpdateCheckResult(UpdateCheckStatus.failed);
    }
    // Se anota el intento antes de salir a la red: así un fallo no se repite en
    // cada vuelta a la app.
    var state = stored.copyWith(lastCheck: now);
    await store.save(state);
    final info = await _fetch();
    if (info == null) {
      return const UpdateCheckResult(UpdateCheckStatus.failed);
    }
    if (info.versionCode <= installed.versionCode) {
      state = state.copyWith(clearLatest: true);
      await store.save(state);
      return const UpdateCheckResult(UpdateCheckStatus.upToDate);
    }
    await store.save(state.copyWith(latest: info));
    return UpdateCheckResult(UpdateCheckStatus.available, info);
  }

  Future<UpdateInfo?> _fetch() async {
    try {
      final request = http.Request('GET', infoUri)
        ..followRedirects = false
        ..headers['accept'] = 'application/json';
      final response = await _client.send(request).timeout(timeout);
      if (response.statusCode != 200) {
        unawaited(response.stream.drain<void>().catchError((Object _) {}));
        return null;
      }
      final declared = response.contentLength;
      if (declared != null && declared > maxUpdateInfoBytes) return null;
      final bytes = <int>[];
      await for (final chunk in response.stream.timeout(timeout)) {
        bytes.addAll(chunk);
        if (bytes.length > maxUpdateInfoBytes) return null;
      }
      return UpdateInfo.tryParse(jsonDecode(utf8.decode(bytes)));
    } on Object {
      // Red, tiempo, JSON o UTF-8 inválidos: no se ofrece nada y no se registra nada.
      return null;
    }
  }

  /// La ficha guardada de una sesión anterior, solo si sigue siendo más nueva.
  Future<UpdateInfo?> storedAvailable() async {
    final stored = await store.load();
    final latest = stored.latest;
    if (latest == null) return null;
    try {
      final installed = await platform.installedApp();
      return latest.versionCode > installed.versionCode ? latest : null;
    } on Object {
      return null;
    }
  }

  void dispose() => _client.close();
}
