import 'dart:async';

import 'package:flutter/foundation.dart';

import '../services/update_service.dart';

enum UpdatePhase {
  /// Nada que mostrar.
  idle,

  /// Hay una versión más nueva y espera el toque de la persona.
  available,

  /// Descargando y verificando.
  downloading,

  /// Falta el permiso de Android para instalar desde Countersign.
  needsPermission,

  /// Verificada y con permiso: falta el toque en «Instalar».
  ready,

  /// Se abrió el instalador de Android.
  installerOpened,

  failed,
}

/// Qué falló, para que la pantalla lo diga en palabras claras.
enum UpdateProblem { network, invalid, storage, permission, other }

/// Estado de las actualizaciones para la pantalla. Se crea una vez y solo vive en
/// el motor de la actividad; el isolate de fondo de FCM no lo usa.
class UpdateController extends ChangeNotifier {
  UpdateController({required this.service});

  final UpdateService service;

  UpdatePhase _phase = UpdatePhase.idle;
  UpdateInfo? _info;
  int? _dismissedCode;
  UpdateProblem? _problem;
  String? _installedName;
  int _received = 0;
  int _total = 0;
  bool _checking = false;
  bool _started = false;
  bool _disposed = false;

  UpdatePhase get phase => _phase;
  UpdateInfo? get info => _info;
  UpdateProblem? get problem => _problem;
  String? get installedVersion => _installedName;
  bool get checking => _checking;

  /// Avance de la descarga entre 0 y 1; `null` si todavía no se conoce.
  double? get progress => _total <= 0 ? null : (_received / _total).clamp(0, 1);

  /// El aviso de la pantalla principal: oculto si se cerró para esta versión.
  bool get bannerVisible {
    final info = _info;
    if (info == null || _phase == UpdatePhase.idle) return false;
    // Una descarga o un permiso a medias no se esconden aunque se hubiera cerrado.
    if (_phase == UpdatePhase.available ||
        _phase == UpdatePhase.failed ||
        _phase == UpdatePhase.installerOpened) {
      final dismissed = _dismissedCode;
      return dismissed == null || info.versionCode > dismissed;
    }
    return true;
  }

  /// Hay versión nueva y la persona puede actuar (ajustes la muestra aunque el
  /// aviso esté cerrado).
  bool get hasUpdate => _info != null && _phase != UpdatePhase.idle;

  /// Al abrir la app: limpia restos, recupera la ficha guardada y consulta si toca.
  Future<void> checkOnStart() async {
    if (_started) return;
    _started = true;
    await service.platform.cleanup();
    final stored = await service.loadState();
    _dismissedCode = stored.dismissedCode;
    await _loadInstalled();
    final latest = await service.storedAvailable();
    if (latest != null && _phase == UpdatePhase.idle) {
      _info = latest;
      _phase = UpdatePhase.available;
      _notify();
    }
    await _check(force: false);
  }

  /// Al volver a la app: si estaba esperando el permiso lo revisa; si no, consulta
  /// solo cuando pasaron 6 horas.
  Future<void> onResumed() async {
    if (_phase == UpdatePhase.needsPermission) {
      if (await service.platform.canRequestInstall()) {
        _phase = UpdatePhase.ready;
        _notify();
      }
      return;
    }
    if (_busyPhase) return;
    await _check(force: false);
  }

  /// «Buscar actualizaciones»: no espera las 6 horas y vuelve a mostrar el aviso.
  Future<UpdateCheckStatus> checkNow() async {
    if (_busyPhase) return UpdateCheckStatus.skipped;
    await _loadInstalled();
    final status = await _check(force: true, manual: true);
    return status;
  }

  bool get _busyPhase =>
      _phase == UpdatePhase.downloading ||
      _phase == UpdatePhase.needsPermission;

  Future<void> _loadInstalled() async {
    try {
      _installedName = (await service.platform.installedApp()).versionName;
      _notify();
    } on Object {
      // Sin la versión instalada no se muestra en ajustes; nada más cambia.
    }
  }

  Future<UpdateCheckStatus> _check({
    required bool force,
    bool manual = false,
  }) async {
    if (_checking) return UpdateCheckStatus.skipped;
    _checking = true;
    _notify();
    try {
      final result = await service.check(force: force);
      switch (result.status) {
        case UpdateCheckStatus.available:
          final info = result.info!;
          if (manual) {
            // Pedirlo a mano es querer verlo: se vuelve a mostrar el aviso.
            _dismissedCode = null;
            await _persistDismissed();
          }
          _info = info;
          if (_phase == UpdatePhase.idle ||
              _phase == UpdatePhase.available ||
              _phase == UpdatePhase.failed) {
            _phase = UpdatePhase.available;
            _problem = null;
          }
        case UpdateCheckStatus.upToDate:
          if (_phase == UpdatePhase.available) {
            _phase = UpdatePhase.idle;
            _info = null;
          }
        case UpdateCheckStatus.failed || UpdateCheckStatus.skipped:
          break;
      }
      return result.status;
    } finally {
      _checking = false;
      _notify();
    }
  }

  /// Cierra el aviso hasta que aparezca una versión más nueva.
  Future<void> dismiss() async {
    final info = _info;
    if (info == null) return;
    _dismissedCode = info.versionCode;
    _notify();
    await _persistDismissed();
  }

  Future<void> _persistDismissed() async {
    final stored = await service.loadState();
    await service.store.save(
      UpdateStoredState(
        lastCheck: stored.lastCheck,
        dismissedCode: _dismissedCode,
        latest: stored.latest,
      ),
    );
  }

  /// Toque en «Actualizar»: descarga, verifica y, con permiso, abre el instalador.
  Future<void> startUpdate() async {
    final info = _info;
    if (info == null ||
        _phase == UpdatePhase.downloading ||
        _phase == UpdatePhase.installerOpened) {
      return;
    }
    _problem = null;
    _received = 0;
    _total = info.size;
    _phase = UpdatePhase.downloading;
    _notify();
    try {
      await service.platform.download(
        info,
        onProgress: (received, total) {
          _received = received;
          _total = total;
          _notify();
        },
      );
    } on UpdateException catch (error) {
      _fail(error.failure);
      return;
    } on Object {
      _fail(UpdateFailure.other);
      return;
    }
    await _install(info);
  }

  /// Toque en «Instalar» cuando ya estaba verificada.
  Future<void> install() async {
    final info = _info;
    if (info == null || _phase != UpdatePhase.ready) return;
    await _install(info);
  }

  Future<void> _install(UpdateInfo info) async {
    if (!await service.platform.canRequestInstall()) {
      _phase = UpdatePhase.needsPermission;
      _notify();
      return;
    }
    try {
      await service.platform.install(info);
    } on UpdateException catch (error) {
      if (error.failure == UpdateFailure.permission) {
        _phase = UpdatePhase.needsPermission;
        _notify();
        return;
      }
      _fail(error.failure);
      return;
    } on Object {
      _fail(UpdateFailure.other);
      return;
    }
    _phase = UpdatePhase.installerOpened;
    _notify();
  }

  /// Toque en «Abrir ajustes»: Android pide permitir instalar desde Countersign.
  Future<void> openInstallSettings() async {
    if (_phase != UpdatePhase.needsPermission) return;
    try {
      await service.platform.openInstallSettings();
    } on Object {
      _fail(UpdateFailure.other);
    }
  }

  /// Después de abrir el instalador la persona puede cancelarlo: se vuelve a ofrecer.
  void installerClosed() {
    if (_phase == UpdatePhase.installerOpened) {
      _phase = UpdatePhase.available;
      _notify();
    }
  }

  void _fail(UpdateFailure failure) {
    _problem = switch (failure) {
      UpdateFailure.network => UpdateProblem.network,
      UpdateFailure.invalid => UpdateProblem.invalid,
      UpdateFailure.storage => UpdateProblem.storage,
      UpdateFailure.permission => UpdateProblem.permission,
      UpdateFailure.other => UpdateProblem.other,
    };
    _phase = UpdatePhase.failed;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    service.dispose();
    super.dispose();
  }
}
