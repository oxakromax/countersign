import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../protocol/protocol.dart';
import '../services/push_service.dart';
import '../services/security_service.dart';
import '../services/worker_client.dart';
import '../text/untrusted.dart';
import 'stored_state.dart';

class PendingRequest {
  const PendingRequest({required this.pairing, required this.request});

  final StoredPairing pairing;
  final DecryptedRequest request;

  String get mailbox => pairing.mailbox;
  String get id => request.id;
  String get key => '$mailbox/$id';
  RequestPayload get payload => request.payload;
  int get expiresAt => request.expiresAt;

  String get program => payload.command.isNotEmpty ? payload.command.first : '';
}

class PairingResult {
  const PairingResult({
    required this.pairing,
    required this.pcName,
    required this.sas,
  });

  final StoredPairing pairing;
  final String pcName;
  final String sas;
}

class PairingException implements Exception {
  const PairingException(this.code);

  final String code;
}

class CredentialException implements Exception {
  const CredentialException(this.code);

  final String code;
}

class ApprovalInputChoice {
  const ApprovalInputChoice.saved(String this.credentialName)
    : typedValue = null,
      save = false;

  const ApprovalInputChoice.typed(
    Uint8List this.typedValue, {
    this.save = false,
  }) : credentialName = null;

  final String? credentialName;
  final Uint8List? typedValue;
  final bool save;
}

enum SubmitOutcome {
  sent,
  alreadyAnswered,
  expired,
  cancelled,
  biometricUnavailable,
  locked,
  requiresRepair,
  invalidInput,
  offline,
  uncertain,
  cancelledByPc,
  failed,
}

enum RequestFinalState {
  approved,
  rejected,
  expired,
  cancelledByPc,
  unconfirmed,
}

enum StateLoadProblem { none, failed, corrupt }

class SubmitResult {
  const SubmitResult(this.outcome, [this.message]);

  final SubmitOutcome outcome;
  final String? message;
}

/// AAD local para cifrar cada credencial con su nombre y su emparejamiento.
Uint8List credentialAad(String mailbox, String credentialName) => lp([
  utf8Bytes('${protocolPrefix}credential'),
  utf8Bytes(mailbox),
  utf8Bytes(credentialName),
]);

String buildApprovalSummary(PendingRequest pending) {
  final payload = pending.payload;
  final requester = escapeUntrusted(payload.requester);
  final host = escapeUntrusted(payload.host);
  final reason = escapeUntrusted(payload.reason);
  final command = payload.command.map(escapeUntrusted).join(' ');
  final action = payload.inputs.isEmpty
      ? 'Aprobar la solicitud'
      : 'Entregar ${payload.inputs.length} '
            '${payload.inputs.length == 1 ? 'dato' : 'datos'}: '
            '${payload.inputs.map((input) {
              final title = input.label.isEmpty ? input.name : '${input.label} (${input.name})';
              return escapeUntrusted(title);
            }).join(', ')}';
  return 'Para $requester en $host\n'
      'Acción: $action\n'
      'Motivo: $reason\n'
      'Comando: ${command.isEmpty ? '(sin comando)' : command}';
}

class _PendingCredentialSave {
  const _PendingCredentialSave({required this.name, required this.cipher});

  final String name;
  final String cipher;
}

class _OwnedChoice {
  const _OwnedChoice({
    required this.credentialName,
    required this.typed,
    required this.save,
  });

  final String? credentialName;
  final Uint8List? typed;
  final bool save;
}

class _PendingUpload {
  _PendingUpload({
    required this.request,
    required this.wire,
    required this.applyOnSent,
    required this.finalOnSent,
  });

  final PendingRequest request;
  final WireResponse wire;
  final void Function()? applyOnSent;
  final RequestFinalState finalOnSent;
  int attempt = 0;
  bool sending = false;
  Timer? timer;
}

class AppController extends ChangeNotifier {
  static const int _finalRetentionSeconds = 24 * 60 * 60;

  AppController({
    required this.security,
    required this.worker,
    required this.push,
    DateTime Function()? clock,
    this.pollInterval = const Duration(seconds: 4),
    bool? allowLocalHttp,
    this.retryBaseDelay = const Duration(seconds: 2),
    this.retryMaxDelay = const Duration(seconds: 30),
  }) : _clock = clock ?? DateTime.now,
       _allowLocalHttp = allowLocalHttp ?? kDebugMode;

  static const String _stateKey = 'vb_state_v1';

  final SecurityService security;
  final WorkerClient worker;
  final PushService push;
  final DateTime Function() _clock;
  final Duration pollInterval;
  final bool _allowLocalHttp;
  final Duration retryBaseDelay;
  final Duration retryMaxDelay;

  final StreamController<PushTarget> _openTargetController =
      StreamController<PushTarget>.broadcast();
  final List<StreamSubscription<dynamic>> _subscriptions =
      <StreamSubscription<dynamic>>[];

  List<StoredPairing> _pairings = <StoredPairing>[];
  List<PendingRequest> _pending = <PendingRequest>[];
  AnsweredIds _answered = AnsweredIds();

  bool _initialized = false;
  bool _loading = false;
  bool _refreshing = false;
  bool _offline = false;
  bool _syncError = false;
  bool _requiresRepair = false;
  bool _disposed = false;
  SecurityStatus? _securityStatus;
  Future<void>? _initializeFuture;
  int? _lastConnectedAt;
  StateLoadProblem _stateLoadProblem = StateLoadProblem.none;
  bool _approvalInProgress = false;
  bool _pushSetupDone = false;
  final Map<String, _PendingUpload> _pendingUploads =
      <String, _PendingUpload>{};
  final Map<String, RequestFinalState> _requestFinals =
      <String, RequestFinalState>{};
  final Map<String, int> _requestFinalExpiry = <String, int>{};
  final Map<String, bool> _requestFinalApproving = <String, bool>{};
  final Set<String> _inFlightKeys = <String>{};

  bool get isInitialized => _initialized;
  bool get isLoading => _loading;
  bool get offline => _offline;
  bool get hasSyncError => _syncError;
  bool get requiresRepair => _requiresRepair;
  SecurityStatus? get securityStatus => _securityStatus;
  int? get lastConnectedAt => _lastConnectedAt;
  bool get debugAllowsLocalHttp => _allowLocalHttp;
  List<StoredPairing> get pairings =>
      List<StoredPairing>.unmodifiable(_pairings);
  List<PendingRequest> get pending =>
      List<PendingRequest>.unmodifiable(_pending);
  Stream<PushTarget> get openTargets => _openTargetController.stream;

  bool get biometricUnavailable =>
      _securityStatus?.biometric == BiometricAvailability.unavailable;
  bool get stateLoadFailed => _stateLoadProblem == StateLoadProblem.failed;
  bool get stateCorrupt => _stateLoadProblem == StateLoadProblem.corrupt;
  bool get storageBlocked => _stateLoadProblem != StateLoadProblem.none;

  bool isRetrying(String mailbox, String id) =>
      _pendingUploads.containsKey('$mailbox/$id');

  /// Hay una respuesta firmada en camino o esperando reintento: aunque el plazo
  /// venza, todavía no se puede afirmar que no se envió nada.
  bool isResponsePending(String mailbox, String id) =>
      _pendingUploads.containsKey('$mailbox/$id') ||
      _inFlightKeys.contains('$mailbox/$id');

  RequestFinalState? finalStateFor(String mailbox, String id) =>
      _requestFinals['$mailbox/$id'];

  bool? finalWasApproval(String mailbox, String id) =>
      _requestFinalApproving['$mailbox/$id'];

  int nowSeconds() => _clock().millisecondsSinceEpoch ~/ 1000;

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  Future<void> initialize() {
    if (_initialized) {
      return Future<void>.value();
    }
    return _initializeFuture ??= _doInitialize();
  }

  Future<void> _doInitialize() async {
    _loading = true;
    _notify();
    try {
      final loaded = await _loadState();
      if (!loaded) {
        return;
      }
      await _refreshSecurity();
      await _setupPushOnce();
      if (_pairings.isNotEmpty && !_requiresRepair) {
        await refresh();
      } else {
        _pruneExpiredLocal();
      }
    } finally {
      _initialized = true;
      _loading = false;
      _notify();
    }
  }

  Future<void> retryLoadState() async {
    if (!stateLoadFailed) {
      return;
    }
    _loading = true;
    _notify();
    try {
      final loaded = await _loadState();
      if (loaded) {
        await _refreshSecurity();
        await _setupPushOnce();
        if (_pairings.isNotEmpty && !_requiresRepair) {
          await refresh();
        } else {
          _pruneExpiredLocal();
        }
      }
    } finally {
      _loading = false;
      _notify();
    }
  }

  Future<void> resetCorruptState() async {
    if (!stateCorrupt) {
      return;
    }
    try {
      await security.deleteSecure(_stateKey);
    } catch (_) {
      throw const CredentialException('secureStore');
    }
    try {
      await security.deletePhoneKey();
    } catch (_) {
      // Se regenerarán al emparejar de nuevo.
    }
    _pairings = <StoredPairing>[];
    _pending = <PendingRequest>[];
    _answered = AnsweredIds();
    _requiresRepair = false;
    _stateLoadProblem = StateLoadProblem.none;
    _notify();
  }

  Future<bool> _loadState() async {
    String? raw;
    try {
      raw = await security.readSecure(_stateKey);
    } on SecurityException {
      _stateLoadProblem = StateLoadProblem.failed;
      return false;
    } catch (_) {
      _stateLoadProblem = StateLoadProblem.failed;
      return false;
    }
    if (raw == null) {
      _pairings = <StoredPairing>[];
      _answered = AnsweredIds();
      _stateLoadProblem = StateLoadProblem.none;
      return true;
    }
    try {
      final state = StoredState.decode(raw, nowSeconds: nowSeconds());
      _pairings = List<StoredPairing>.of(state.pairings);
      _answered = state.answered;
      _stateLoadProblem = StateLoadProblem.none;
      return true;
    } on StoredStateCorruptException {
      _stateLoadProblem = StateLoadProblem.corrupt;
      return false;
    } catch (_) {
      _stateLoadProblem = StateLoadProblem.corrupt;
      return false;
    }
  }

  Future<void> _persist() async {
    if (storageBlocked) {
      throw const SecurityException('stateUnavailable');
    }
    final state = StoredState(pairings: _pairings, answered: _answered);
    await security.writeSecure(_stateKey, encodeStoredState(state));
  }

  Future<void> _persistSafe() async {
    if (storageBlocked) {
      return;
    }
    try {
      await _persist();
    } catch (_) {
      // Se conserva el estado en memoria; se reintentará en la próxima escritura.
    }
  }

  Future<void> _setupPushOnce() async {
    if (_pushSetupDone) {
      return;
    }
    _pushSetupDone = true;
    _subscriptions.add(
      push.onMessage.listen((_) {
        unawaited(refresh());
      }),
    );
    _subscriptions.add(
      push.onNotificationOpened.listen((target) {
        if (!_disposed && !_openTargetController.isClosed) {
          _openTargetController.add(target);
        }
      }),
    );
    _subscriptions.add(
      push.onTokenRefresh.listen((token) {
        unawaited(updatePushTokens(token));
      }),
    );
    try {
      await push.initialize();
    } catch (_) {
      // El push es opcional; la app sigue funcionando.
    }
    if (_pairings.isNotEmpty) {
      try {
        final token = await push.getToken();
        if (token != null && token.isNotEmpty) {
          await updatePushTokens(token);
        }
      } catch (_) {
        // Sin token de push.
      }
    }
  }

  Future<SecurityStatus> checkSecurityStatus() async {
    if (_approvalInProgress) {
      return _securityStatus ??
          const SecurityStatus(
            biometric: BiometricAvailability.available,
            hasKey: true,
          );
    }
    SecurityStatus status;
    try {
      status = await security.status();
    } catch (_) {
      status = const SecurityStatus(
        biometric: BiometricAvailability.unavailable,
        hasKey: true,
      );
    }
    _securityStatus = status;
    if (_pairings.isNotEmpty &&
        (status.biometric == BiometricAvailability.changed || !status.hasKey)) {
      await _requireRepair();
    } else {
      _notify();
    }
    return status;
  }

  Future<void> _refreshSecurity() => checkSecurityStatus();

  Future<void> _requireRepair() async {
    _requiresRepair = true;
    _pairings = <StoredPairing>[];
    _pending = <PendingRequest>[];
    _answered = AnsweredIds();
    try {
      await _persist();
    } catch (_) {
      // Se borra igualmente en memoria.
    }
    try {
      await security.deletePhoneKey();
    } catch (_) {
      // Las claves inválidas ya no sirven; se regenerarán al emparejar.
    }
    _notify();
  }

  void _pruneExpiredLocal() {
    final now = nowSeconds();
    _answered.prune(now);
    _pending = _pending
        .where((pending) => now < pending.expiresAt)
        .toList(growable: false);
  }

  /// Cierra como «sin confirmar» los reintentos cuyo plazo venció. Los que van
  /// en camino se dejan terminar: su resultado dice más que el reloj.
  void settleExpiredUploads() {
    final now = nowSeconds();
    for (final key in List<String>.of(_pendingUploads.keys)) {
      final pending = _pendingUploads[key];
      if (pending != null &&
          !pending.sending &&
          now >= pending.request.expiresAt) {
        unawaited(_finishPendingUpload(key, RequestFinalState.unconfirmed));
      }
    }
  }

  /// Quita solicitudes vencidas de la lista visible y recuerda los vencimientos.
  void expireLocally() {
    final before = _pending.length;
    final now = nowSeconds();
    _answered.prune(now);
    _pruneSignals(now);
    settleExpiredUploads();
    _pending = _pending
        .where((pending) => now < pending.expiresAt)
        .toList(growable: false);
    if (_pending.length != before) {
      _notify();
    }
  }

  Future<void> refresh() async {
    if (_refreshing || storageBlocked) {
      return;
    }
    _refreshing = true;
    try {
      if (_pairings.isEmpty) {
        _pending = <PendingRequest>[];
        _offline = false;
        _syncError = false;
        _notify();
        return;
      }
      final now = nowSeconds();
      _answered.prune(now);
      _pruneSignals(now);
      final found = <String, PendingRequest>{};
      final fetchedMailboxes = <String>{};
      var hadOffline = false;
      var hadError = false;
      for (final pairing in List<StoredPairing>.of(_pairings)) {
        try {
          final keys = await pairing.deriveKeys();
          final envelopes = await worker.getRequests(
            baseUrl: pairing.baseUrl,
            mailbox: pairing.mailbox,
            phoneToken: keys.phoneToken,
          );
          fetchedMailboxes.add(pairing.mailbox);
          for (final envelope in envelopes) {
            try {
              final request = await openRequest(
                keys: keys,
                pcSigPub: pairing.pcSigPubBytes,
                mailbox: pairing.mailbox,
                envelope: envelope,
                nowSeconds: now,
                answered: _answered,
              );
              if (now < request.expiresAt) {
                final pending = PendingRequest(
                  pairing: pairing,
                  request: request,
                );
                found[pending.key] = pending;
              }
            } on ProtocolException {
              // Cualquier fallo de verificación se descarta sin mostrar nada.
            }
          }
        } on WorkerException catch (error) {
          if (error.kind == WorkerErrorKind.offline) {
            hadOffline = true;
          } else {
            hadError = true;
          }
        } on ProtocolException {
          hadError = true;
        } on SecurityException {
          hadError = true;
        }
      }
      for (final old in List<PendingRequest>.of(_pending)) {
        if (now >= old.expiresAt) {
          continue;
        }
        if (!fetchedMailboxes.contains(old.mailbox)) {
          continue;
        }
        if (found.containsKey(old.key)) {
          continue;
        }
        if (_answered.isAnswered(old.mailbox, old.id, now)) {
          continue;
        }
        if (_pendingUploads.containsKey(old.key) ||
            _inFlightKeys.contains(old.key) ||
            _requestFinals.containsKey(old.key)) {
          continue;
        }
        _requestFinals[old.key] = RequestFinalState.cancelledByPc;
        _requestFinalExpiry[old.key] = old.expiresAt;
      }
      final list = found.values.toList()
        ..sort((a, b) {
          final byExpiry = a.expiresAt.compareTo(b.expiresAt);
          if (byExpiry != 0) {
            return byExpiry;
          }
          return a.payload.createdAt.compareTo(b.payload.createdAt);
        });
      _pending = list;
      _offline = hadOffline;
      _syncError = hadError;
      if (!hadOffline && !hadError) {
        _lastConnectedAt = now;
      }
    } finally {
      _refreshing = false;
      _notify();
    }
  }

  Future<PairingResult> pairWithInvite(PairingInvite invite) async {
    if (storageBlocked) {
      throw const PairingException('stateUnavailable');
    }
    try {
      validateWorkerUrl(
        invite.workerUrl.toString(),
        allowLocalHttp: _allowLocalHttp,
      );
    } on ProtocolException {
      throw const PairingException('invalidQr');
    }
    final PhoneKey phoneKey;
    try {
      phoneKey = await security.ensurePhoneKey();
      if (!phoneKey.isHardwareBacked) {
        throw const SecurityException('noHardware');
      }
    } on SecurityException {
      throw const PairingException('hardware');
    }
    String phoneName = 'Celular Android';
    try {
      final raw = await security.deviceName();
      if (raw.trim().isNotEmpty) {
        phoneName = raw;
      }
    } catch (_) {
      // Nombre genérico.
    }
    String pushToken = '';
    try {
      pushToken = (await push.getToken()) ?? '';
    } catch (_) {
      pushToken = '';
    }
    final mac = await pairMac(
      invite.keys.kMac,
      invite.mailbox,
      phoneKey.spki,
      phoneName,
    );
    try {
      await worker.putPairing(
        baseUrl: invite.workerUrl,
        mailbox: invite.mailbox,
        phoneToken: invite.keys.phoneToken,
        spki: b64Encode(phoneKey.spki),
        name: phoneName,
        mac: b64Encode(mac),
        pushToken: pushToken,
      );
    } on WorkerException catch (error) {
      throw PairingException(switch (error.kind) {
        WorkerErrorKind.offline => 'offline',
        WorkerErrorKind.conflict => 'alreadyPaired',
        WorkerErrorKind.gone => 'expired',
        WorkerErrorKind.unauthorized => 'unauthorized',
        WorkerErrorKind.notFound => 'unknown',
        WorkerErrorKind.badResponse => 'unknown',
        WorkerErrorKind.server => 'unknown',
      });
    }
    final sas = await sasCode(invite.mailbox, invite.pcSigPub, phoneKey.spki);
    final stored = StoredPairing(
      mailbox: invite.mailbox,
      workerUrl: invite.workerUrl.toString(),
      pcName: invite.pcName,
      pcSigPub: b64Encode(invite.pcSigPub),
      pairSecret: b64Encode(invite.pairSecret),
    );
    final previous = List<StoredPairing>.of(_pairings);
    _pairings = <StoredPairing>[
      ..._pairings.where((pairing) => pairing.mailbox != stored.mailbox),
      stored,
    ];
    _requiresRepair = false;
    try {
      await _persist();
    } catch (_) {
      _pairings = previous;
      throw const PairingException('secureStore');
    }
    try {
      _securityStatus = await security.status();
    } catch (_) {
      // Se volverá a comprobar al abrir la solicitud.
    }
    _notify();
    return PairingResult(pairing: stored, pcName: invite.pcName, sas: sas);
  }

  Future<void> updatePushTokens(String token) async {
    if (token.isEmpty || storageBlocked) {
      return;
    }
    for (final pairing in List<StoredPairing>.of(_pairings)) {
      try {
        final keys = await pairing.deriveKeys();
        await worker.putPush(
          baseUrl: pairing.baseUrl,
          mailbox: pairing.mailbox,
          phoneToken: keys.phoneToken,
          pushToken: token,
        );
      } catch (_) {
        // Un fallo de push no rompe nada.
      }
    }
  }

  Future<bool> unpair(StoredPairing pairing) async {
    if (storageBlocked) {
      return false;
    }
    _pairings = _pairings
        .where((item) => item.mailbox != pairing.mailbox)
        .toList();
    _pending = _pending
        .where((pending) => pending.mailbox != pairing.mailbox)
        .toList();
    _answered.forgetMailbox(pairing.mailbox);
    await _persistSafe();
    if (_pairings.isEmpty) {
      try {
        await security.deletePhoneKey();
      } catch (_) {
        // Las claves se regenerarán al emparejar de nuevo.
      }
    }
    _notify();
    try {
      final keys = await pairing.deriveKeys();
      await worker.deleteMailbox(
        baseUrl: pairing.baseUrl,
        mailbox: pairing.mailbox,
        phoneToken: keys.phoneToken,
      );
      return true;
    } on WorkerException {
      return false;
    } on ProtocolException {
      return false;
    } catch (_) {
      return false;
    }
  }

  bool isAnswered(String mailbox, String id) {
    return _answered.isAnswered(mailbox, id, nowSeconds());
  }

  PendingRequest? findPending(String mailbox, String id) {
    final now = nowSeconds();
    if (_answered.isAnswered(mailbox, id, now)) {
      return null;
    }
    if (_requestFinals.containsKey('$mailbox/$id')) {
      return null;
    }
    for (final pending in _pending) {
      if (pending.mailbox == mailbox &&
          pending.id == id &&
          now < pending.expiresAt) {
        return pending;
      }
    }
    return null;
  }

  Future<PendingRequest?> resolvePushTarget(PushTarget target) async {
    await initialize();
    var found = findPending(target.mailbox, target.requestId);
    if (found != null) {
      return found;
    }
    await refresh();
    found = findPending(target.mailbox, target.requestId);
    return found;
  }

  void _pruneSignals(int now) {
    _requestFinalExpiry.removeWhere((key, expiry) {
      // Se conservan un rato después de vencer para que una pantalla abierta
      // alcance a mostrar el resultado real y no solo «venció».
      if (now >= expiry + _finalRetentionSeconds) {
        _requestFinals.remove(key);
        _requestFinalApproving.remove(key);
        return true;
      }
      return false;
    });
  }

  void _setFinal(String key, RequestFinalState state, int expiresAt) {
    _requestFinals[key] = state;
    _requestFinalExpiry[key] = expiresAt;
  }

  void _removePendingUpload(String key) {
    final pending = _pendingUploads.remove(key);
    pending?.timer?.cancel();
  }

  bool _isUncertainWorkerError(WorkerException error) {
    switch (error.kind) {
      case WorkerErrorKind.offline:
      case WorkerErrorKind.badResponse:
        return true;
      case WorkerErrorKind.conflict:
      case WorkerErrorKind.unauthorized:
      case WorkerErrorKind.notFound:
      case WorkerErrorKind.gone:
        return false;
      case WorkerErrorKind.server:
        final status = error.statusCode;
        if (status == 429) {
          return true;
        }
        // Los demás 4xx son definitivos; un 5xx o una respuesta inesperada
        // deja la duda de si el Worker alcanzó a guardar la respuesta.
        return !(status != null && status >= 400 && status <= 499);
    }
  }

  Future<void> _finishPendingUpload(String key, RequestFinalState state) async {
    final pending = _pendingUploads.remove(key);
    pending?.timer?.cancel();
    if (pending == null) {
      return;
    }
    if (state == RequestFinalState.unconfirmed) {
      _markAnswered(pending.request);
      pending.applyOnSent?.call();
      _requestFinalApproving[key] =
          pending.finalOnSent == RequestFinalState.approved;
    } else if (state == RequestFinalState.expired ||
        state == RequestFinalState.cancelledByPc) {
      _removePending(pending.request);
    }
    _setFinal(key, state, pending.request.expiresAt);
    _notify();
    if (state == RequestFinalState.unconfirmed) {
      await _persistSafe();
    }
  }

  Duration _retryDelayFor(int attempt) {
    var delay = retryBaseDelay;
    for (var i = 1; i < attempt; i++) {
      if (delay >= retryMaxDelay) {
        return retryMaxDelay;
      }
      delay = delay * 2;
    }
    return delay > retryMaxDelay ? retryMaxDelay : delay;
  }

  void _queuePendingUpload(
    PendingRequest request,
    WireResponse wire, {
    void Function()? applyOnSent,
    required RequestFinalState finalOnSent,
  }) {
    final key = request.key;
    _requestFinals.remove(key);
    _requestFinalExpiry.remove(key);
    _requestFinalApproving.remove(key);
    final pending = _PendingUpload(
      request: request,
      wire: wire,
      applyOnSent: applyOnSent,
      finalOnSent: finalOnSent,
    );
    _pendingUploads[key] = pending;
    _scheduleRetry(pending);
    _notify();
  }

  void _scheduleRetry(_PendingUpload pending) {
    if (_disposed) {
      return;
    }
    final key = pending.request.key;
    if (_pendingUploads[key] != pending) {
      return;
    }
    final remaining = pending.request.expiresAt - nowSeconds();
    if (remaining <= 0) {
      unawaited(_finishPendingUpload(key, RequestFinalState.unconfirmed));
      return;
    }
    pending.attempt++;
    var delay = _retryDelayFor(pending.attempt);
    final remainingDuration = Duration(seconds: remaining);
    if (delay > remainingDuration) {
      delay = remainingDuration;
    }
    pending.timer?.cancel();
    pending.timer = Timer(delay, () {
      pending.timer = null;
      if (!_disposed) {
        unawaited(_attemptPendingUpload(key));
      }
    });
  }

  Future<void> _attemptPendingUpload(String key) async {
    final pending = _pendingUploads[key];
    if (pending == null || pending.sending || _disposed) {
      return;
    }
    if (nowSeconds() >= pending.request.expiresAt) {
      await _finishPendingUpload(key, RequestFinalState.unconfirmed);
      return;
    }
    pending.sending = true;
    _inFlightKeys.add(key);
    Keys keys;
    try {
      keys = await pending.request.pairing.deriveKeys();
    } on ProtocolException {
      _inFlightKeys.remove(key);
      pending.sending = false;
      await _finishPendingUpload(key, RequestFinalState.unconfirmed);
      return;
    }
    try {
      final result = await worker.putResponse(
        baseUrl: pending.request.pairing.baseUrl,
        mailbox: pending.request.mailbox,
        phoneToken: keys.phoneToken,
        requestId: pending.request.id,
        response: pending.wire,
      );
      _inFlightKeys.remove(key);
      pending.sending = false;
      if (_pendingUploads[key] != pending) {
        return;
      }
      switch (result) {
        case ResponseUploadResult.sent:
        case ResponseUploadResult.alreadyAnswered:
          _markAnswered(pending.request);
          pending.applyOnSent?.call();
          await _persistSafe();
          _removePendingUpload(key);
          _setFinal(key, pending.finalOnSent, pending.request.expiresAt);
          _notify();
        case ResponseUploadResult.expired:
        case ResponseUploadResult.cancelledByPc:
          await _finishPendingUpload(key, RequestFinalState.unconfirmed);
      }
    } on WorkerException catch (error) {
      _inFlightKeys.remove(key);
      pending.sending = false;
      if (_pendingUploads[key] != pending) {
        return;
      }
      if (_isUncertainWorkerError(error)) {
        _scheduleRetry(pending);
        return;
      }
      if (error.kind == WorkerErrorKind.conflict) {
        _markAnswered(pending.request);
        pending.applyOnSent?.call();
        await _persistSafe();
        _removePendingUpload(key);
        _setFinal(key, pending.finalOnSent, pending.request.expiresAt);
        _notify();
        return;
      }
      // 404, 410, 401 u otro 4xx definitivo tras un envío incierto.
      await _finishPendingUpload(key, RequestFinalState.unconfirmed);
    } catch (_) {
      _inFlightKeys.remove(key);
      pending.sending = false;
      if (_pendingUploads[key] == pending) {
        _scheduleRetry(pending);
      }
    }
  }

  void _markAnswered(PendingRequest pending) {
    _answered.remember(pending.mailbox, pending.id, pending.expiresAt);
    _pending = _pending
        .where((item) => item.key != pending.key)
        .toList(growable: false);
  }

  void _removePending(PendingRequest pending) {
    _pending = _pending
        .where((item) => item.key != pending.key)
        .toList(growable: false);
  }

  Future<SubmitResult> _upload(
    PendingRequest request,
    WireResponse wire, {
    void Function()? applyOnSent,
    required RequestFinalState finalOnSent,
  }) async {
    Keys keys;
    try {
      keys = await request.pairing.deriveKeys();
    } on ProtocolException {
      return const SubmitResult(SubmitOutcome.failed);
    }
    final key = request.key;
    _inFlightKeys.add(key);
    try {
      final result = await worker.putResponse(
        baseUrl: request.pairing.baseUrl,
        mailbox: request.mailbox,
        phoneToken: keys.phoneToken,
        requestId: request.id,
        response: wire,
      );
      switch (result) {
        case ResponseUploadResult.sent:
          _markAnswered(request);
          applyOnSent?.call();
          _setFinal(key, finalOnSent, request.expiresAt);
          await _persistSafe();
          _notify();
          return const SubmitResult(SubmitOutcome.sent);
        case ResponseUploadResult.alreadyAnswered:
          _markAnswered(request);
          await _persistSafe();
          _notify();
          return const SubmitResult(SubmitOutcome.alreadyAnswered);
        case ResponseUploadResult.expired:
          _removePending(request);
          _setFinal(key, RequestFinalState.expired, request.expiresAt);
          _notify();
          return const SubmitResult(SubmitOutcome.expired);
        case ResponseUploadResult.cancelledByPc:
          _removePending(request);
          _setFinal(key, RequestFinalState.cancelledByPc, request.expiresAt);
          _notify();
          return const SubmitResult(SubmitOutcome.cancelledByPc);
      }
    } on WorkerException catch (error) {
      if (_isUncertainWorkerError(error)) {
        _queuePendingUpload(
          request,
          wire,
          applyOnSent: applyOnSent,
          finalOnSent: finalOnSent,
        );
        return const SubmitResult(SubmitOutcome.uncertain);
      }
      switch (error.kind) {
        case WorkerErrorKind.conflict:
          _markAnswered(request);
          await _persistSafe();
          _notify();
          return const SubmitResult(SubmitOutcome.alreadyAnswered);
        case WorkerErrorKind.gone:
          _removePending(request);
          _setFinal(key, RequestFinalState.expired, request.expiresAt);
          _notify();
          return const SubmitResult(SubmitOutcome.expired);
        case WorkerErrorKind.notFound:
          _removePending(request);
          _setFinal(key, RequestFinalState.cancelledByPc, request.expiresAt);
          _notify();
          return const SubmitResult(SubmitOutcome.cancelledByPc);
        default:
          return const SubmitResult(SubmitOutcome.failed);
      }
    } finally {
      _inFlightKeys.remove(key);
    }
  }

  // ------------------------------------------------------------------
  // Credenciales guardadas (por emparejamiento)
  // ------------------------------------------------------------------

  StoredPairing? pairingForMailbox(String mailbox) {
    for (final pairing in _pairings) {
      if (pairing.mailbox == mailbox) {
        return pairing;
      }
    }
    return null;
  }

  List<StoredCredential> credentialsFor(String mailbox) {
    return pairingForMailbox(mailbox)?.credentials ??
        const <StoredCredential>[];
  }

  bool hasCredential(String mailbox, String name) {
    return pairingForMailbox(mailbox)?.credentialByName(name) != null;
  }

  bool isCredentialNameAvailable(
    String mailbox,
    String name, {
    String? except,
  }) {
    if (!isValidCredentialName(name)) {
      return false;
    }
    for (final credential in credentialsFor(mailbox)) {
      if (credential.name == name && credential.name != except) {
        return false;
      }
    }
    return true;
  }

  Uint8List _validateCredentialValue(String value) {
    if (value.isEmpty) {
      throw const CredentialException('empty');
    }
    final bytes = Uint8List.fromList(utf8.encode(value));
    if (bytes.length > maxValuesBytes) {
      bytes.fillRange(0, bytes.length, 0);
      throw const CredentialException('tooLong');
    }
    return bytes;
  }

  String _mappedSecurityError(SecurityException error) {
    return switch (error.code) {
      'cancelled' => 'cancelled',
      'unavailable' || 'no_key' => 'unavailable',
      'changed' => 'changed',
      'locked' => 'locked',
      'noHardware' => 'noHardware',
      _ => 'error',
    };
  }

  Future<void> _storeCredentialUpdate(
    String mailbox,
    StoredPairing Function(StoredPairing current) update,
  ) async {
    final index = _pairings.indexWhere((p) => p.mailbox == mailbox);
    if (index < 0) {
      throw const CredentialException('missingPairing');
    }
    final previous = _pairings;
    final next = List<StoredPairing>.of(_pairings);
    next[index] = update(next[index]);
    _pairings = next;
    try {
      await _persist();
    } catch (_) {
      _pairings = previous;
      throw const CredentialException('secureStore');
    }
    _notify();
  }

  Future<void> addCredential({
    required String mailbox,
    required String name,
    required String value,
    String type = inputTypeSecret,
  }) async {
    if (storageBlocked) {
      throw const CredentialException('stateUnavailable');
    }
    if (type != inputTypeSecret && type != inputTypeText) {
      throw const CredentialException('invalidType');
    }
    if (!isValidCredentialName(name)) {
      throw const CredentialException('invalidName');
    }
    if (!isCredentialNameAvailable(mailbox, name)) {
      throw const CredentialException('duplicateName');
    }
    final bytes = _validateCredentialValue(value);
    try {
      final cipher = await security.encryptCredential(
        value: bytes,
        aad: credentialAad(mailbox, name),
        prompt: 'Guardar credencial',
      );
      final record = StoredCredential(
        name: name,
        cipher: cipher,
        savedAt: nowSeconds(),
        type: type,
      );
      await _storeCredentialUpdate(
        mailbox,
        (pairing) => pairing.copyWith(
          credentials: List<StoredCredential>.unmodifiable([
            ...pairing.credentials,
            record,
          ]),
        ),
      );
    } on SecurityException catch (error) {
      if (error.code == 'changed') {
        await _requireRepair();
      }
      throw CredentialException(_mappedSecurityError(error));
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  Future<void> replaceCredential({
    required String mailbox,
    required String name,
    required String value,
  }) async {
    if (storageBlocked) {
      throw const CredentialException('stateUnavailable');
    }
    if (!isValidCredentialName(name)) {
      throw const CredentialException('invalidName');
    }
    if (!hasCredential(mailbox, name)) {
      throw const CredentialException('missing');
    }
    final bytes = _validateCredentialValue(value);
    try {
      final cipher = await security.encryptCredential(
        value: bytes,
        aad: credentialAad(mailbox, name),
        prompt: 'Reemplazar credencial',
      );
      await _storeCredentialUpdate(mailbox, (pairing) {
        final credentials = <StoredCredential>[];
        for (final credential in pairing.credentials) {
          if (credential.name == name) {
            credentials.add(
              credential.copyWith(
                cipher: cipher,
                savedAt: nowSeconds(),
                clearLastUsed: true,
                pairs: const <CredentialPair>[],
              ),
            );
          } else {
            credentials.add(credential);
          }
        }
        return pairing.copyWith(
          credentials: List<StoredCredential>.unmodifiable(credentials),
        );
      });
    } on SecurityException catch (error) {
      if (error.code == 'changed') {
        await _requireRepair();
      }
      throw CredentialException(_mappedSecurityError(error));
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  Future<void> renameCredential({
    required String mailbox,
    required String oldName,
    required String newName,
  }) async {
    if (storageBlocked) {
      throw const CredentialException('stateUnavailable');
    }
    if (!isValidCredentialName(newName)) {
      throw const CredentialException('invalidName');
    }
    if (oldName == newName) {
      return;
    }
    if (!isCredentialNameAvailable(mailbox, newName)) {
      throw const CredentialException('duplicateName');
    }
    final pairing = pairingForMailbox(mailbox);
    final credential = pairing?.credentialByName(oldName);
    if (pairing == null || credential == null) {
      throw const CredentialException('missing');
    }
    try {
      final cipher = await security.reencryptCredential(
        ciphertext: credential.cipher,
        oldAad: credentialAad(mailbox, oldName),
        newAad: credentialAad(mailbox, newName),
        prompt: 'Renombrar credencial',
      );
      await _storeCredentialUpdate(mailbox, (current) {
        final credentials = <StoredCredential>[];
        for (final item in current.credentials) {
          if (item.name == oldName) {
            credentials.add(item.copyWith(name: newName, cipher: cipher));
          } else {
            credentials.add(item);
          }
        }
        return current.copyWith(
          credentials: List<StoredCredential>.unmodifiable(credentials),
        );
      });
    } on SecurityException catch (error) {
      if (error.code == 'changed') {
        await _requireRepair();
      }
      throw CredentialException(_mappedSecurityError(error));
    }
  }

  Future<void> deleteCredential({
    required String mailbox,
    required String name,
  }) async {
    if (storageBlocked) {
      throw const CredentialException('stateUnavailable');
    }
    if (!hasCredential(mailbox, name)) {
      return;
    }
    await _storeCredentialUpdate(mailbox, (pairing) {
      return pairing.copyWith(
        credentials: List<StoredCredential>.unmodifiable(
          pairing.credentials.where((credential) => credential.name != name),
        ),
      );
    });
  }

  // ------------------------------------------------------------------
  // Respuestas
  // ------------------------------------------------------------------

  SubmitResult _securityFailureToSubmit(String? code) {
    return switch (code) {
      'changed' || 'no_key' => const SubmitResult(SubmitOutcome.requiresRepair),
      'unavailable' => const SubmitResult(SubmitOutcome.biometricUnavailable),
      'cancelled' => const SubmitResult(SubmitOutcome.cancelled),
      'locked' => const SubmitResult(SubmitOutcome.locked),
      _ => const SubmitResult(SubmitOutcome.failed),
    };
  }

  Future<SubmitResult> _handleCredentialSecurityFailure(
    SecurityException error,
  ) async {
    switch (error.code) {
      case 'changed':
        await _requireRepair();
        return const SubmitResult(SubmitOutcome.requiresRepair);
      case 'unavailable':
        await checkSecurityStatus();
        return const SubmitResult(SubmitOutcome.biometricUnavailable);
      case 'cancelled':
        return const SubmitResult(SubmitOutcome.cancelled);
      case 'locked':
        return const SubmitResult(SubmitOutcome.locked);
      default:
        return const SubmitResult(SubmitOutcome.failed);
    }
  }

  void _applyCredentialUsage({
    required String mailbox,
    required RequestPayload payload,
    required List<_OwnedChoice> choices,
    required List<_PendingCredentialSave> pendingSaves,
    required int decidedAt,
  }) {
    final index = _pairings.indexWhere((p) => p.mailbox == mailbox);
    if (index < 0) {
      return;
    }
    final pairing = _pairings[index];
    final credentials = List<StoredCredential>.of(pairing.credentials);
    final program = payload.command.isNotEmpty ? payload.command.first : '';
    final savesByName = <String, String>{
      for (final save in pendingSaves) save.name: save.cipher,
    };
    for (var i = 0; i < payload.inputs.length; i++) {
      final input = payload.inputs[i];
      final choice = choices[i];
      final savedName = choice.credentialName;
      if (savedName != null) {
        final existingIndex = credentials.indexWhere(
          (item) => item.name == savedName,
        );
        if (existingIndex >= 0) {
          final existing = credentials[existingIndex];
          final pairs = existing.hasPair(program, input.name)
              ? existing.pairs
              : <CredentialPair>[
                  ...existing.pairs,
                  CredentialPair(program: program, field: input.name),
                ];
          credentials[existingIndex] = existing.copyWith(
            lastUsedAt: decidedAt,
            lastUsedProgram: program,
            pairs: List<CredentialPair>.unmodifiable(pairs),
          );
        }
      } else if (choice.save) {
        final name = input.saved;
        final cipher = savesByName[name];
        if (cipher == null) {
          continue;
        }
        final record = StoredCredential(
          name: name,
          cipher: cipher,
          savedAt: decidedAt,
          type: input.type,
          lastUsedAt: decidedAt,
          lastUsedProgram: program,
          pairs: List<CredentialPair>.unmodifiable([
            CredentialPair(program: program, field: input.name),
          ]),
        );
        final existingIndex = credentials.indexWhere(
          (item) => item.name == name,
        );
        if (existingIndex >= 0) {
          credentials[existingIndex] = record;
        } else {
          credentials.add(record);
        }
      }
    }
    final updated = List<StoredPairing>.of(_pairings);
    updated[index] = pairing.copyWith(
      credentials: List<StoredCredential>.unmodifiable(credentials),
    );
    _pairings = updated;
  }

  Future<SubmitResult> approve({
    required PendingRequest request,
    List<ApprovalInputChoice>? choices,
  }) async {
    var authorized = false;
    var finished = false;
    final decrypted = <Uint8List>[];
    final ownedCopies = <Uint8List>[];
    final inputs = request.payload.inputs;
    List<_OwnedChoice>? ownedChoices;
    if (choices != null) {
      ownedChoices = <_OwnedChoice>[];
      for (final choice in choices) {
        Uint8List? copy;
        if (choice.typedValue != null) {
          copy = Uint8List.fromList(choice.typedValue!);
          ownedCopies.add(copy);
        }
        ownedChoices.add(
          _OwnedChoice(
            credentialName: choice.credentialName,
            typed: copy,
            save: choice.save,
          ),
        );
      }
    }
    try {
      if (storageBlocked) {
        return const SubmitResult(
          SubmitOutcome.failed,
          'No se pudieron leer los datos guardados.',
        );
      }
      final now = nowSeconds();
      if (now >= request.expiresAt) {
        return const SubmitResult(SubmitOutcome.expired);
      }
      if (_answered.isAnswered(request.mailbox, request.id, now) ||
          _pendingUploads.containsKey(request.key)) {
        return const SubmitResult(SubmitOutcome.alreadyAnswered);
      }
      if (_requiresRepair ||
          !_pairings.any((pairing) => pairing.mailbox == request.mailbox)) {
        return const SubmitResult(SubmitOutcome.requiresRepair);
      }
      final status = await checkSecurityStatus();
      if (_requiresRepair) {
        return const SubmitResult(SubmitOutcome.requiresRepair);
      }
      if (status.biometric != BiometricAvailability.available) {
        return const SubmitResult(SubmitOutcome.biometricUnavailable);
      }
      if (inputs.isEmpty) {
        if (ownedChoices != null && ownedChoices.isNotEmpty) {
          return const SubmitResult(SubmitOutcome.invalidInput);
        }
      } else {
        if (ownedChoices == null || ownedChoices.length != inputs.length) {
          return const SubmitResult(
            SubmitOutcome.invalidInput,
            'Completa todos los campos.',
          );
        }
        for (var i = 0; i < inputs.length; i++) {
          final input = inputs[i];
          final choice = ownedChoices[i];
          final hasSaved =
              choice.credentialName != null &&
              choice.credentialName!.isNotEmpty;
          final hasTyped = choice.typed != null;
          if (hasSaved == hasTyped) {
            return const SubmitResult(
              SubmitOutcome.invalidInput,
              'Completa todos los campos.',
            );
          }
          if (hasSaved) {
            final pairingForCheck = pairingForMailbox(request.mailbox);
            final credential = pairingForCheck?.credentialByName(
              choice.credentialName!,
            );
            if (credential == null) {
              return const SubmitResult(
                SubmitOutcome.invalidInput,
                'La credencial ya no está guardada.',
              );
            }
            if (input.type == inputTypeText &&
                credential.type != inputTypeText) {
              return const SubmitResult(
                SubmitOutcome.invalidInput,
                'Esa credencial es secreta y no se puede usar en un campo visible.',
              );
            }
          }
          if (hasTyped) {
            if (choice.typed!.isEmpty) {
              return const SubmitResult(
                SubmitOutcome.invalidInput,
                'Completa todos los campos.',
              );
            }
            if (choice.typed!.contains(0)) {
              return const SubmitResult(
                SubmitOutcome.invalidInput,
                'El valor contiene un carácter no permitido (U+0000).',
              );
            }
            if (choice.save) {
              final saveName = input.saved;
              if (!isValidCredentialName(saveName)) {
                return const SubmitResult(
                  SubmitOutcome.invalidInput,
                  'Esta solicitud no tiene un nombre de credencial para guardar.',
                );
              }
            }
          }
        }
      }

      _approvalInProgress = true;
      final auth = await security.authorizeApproval(
        summary: buildApprovalSummary(request),
      );
      if (!auth.succeeded) {
        final mapped = _securityFailureToSubmit(auth.errorCode);
        if (mapped.outcome == SubmitOutcome.requiresRepair) {
          await _requireRepair();
        } else if (mapped.outcome == SubmitOutcome.biometricUnavailable) {
          await checkSecurityStatus();
        }
        return mapped;
      }
      authorized = true;

      final afterAuth = nowSeconds();
      if (afterAuth >= request.expiresAt) {
        return const SubmitResult(SubmitOutcome.expired);
      }
      if (_answered.isAnswered(request.mailbox, request.id, afterAuth)) {
        return const SubmitResult(SubmitOutcome.alreadyAnswered);
      }

      final pairing = pairingForMailbox(request.mailbox);
      if (pairing == null) {
        return const SubmitResult(SubmitOutcome.requiresRepair);
      }
      final values = <String>[];
      final pendingSaves = <_PendingCredentialSave>[];
      if (inputs.isNotEmpty) {
        final list = ownedChoices!;
        for (var i = 0; i < inputs.length; i++) {
          final input = inputs[i];
          final choice = list[i];
          if (choice.credentialName != null) {
            final credential = pairing.credentialByName(choice.credentialName!);
            if (credential == null) {
              return const SubmitResult(
                SubmitOutcome.invalidInput,
                'La credencial ya no está guardada.',
              );
            }
            if (input.type == inputTypeText &&
                credential.type != inputTypeText) {
              return const SubmitResult(
                SubmitOutcome.invalidInput,
                'Esa credencial es secreta y no se puede usar en un campo visible.',
              );
            }
            try {
              final plain = await security.decryptCredential(
                ciphertext: credential.cipher,
                aad: credentialAad(request.mailbox, credential.name),
                prompt: 'Usar ${credential.name}',
              );
              decrypted.add(plain);
              if (plain.contains(0)) {
                return const SubmitResult(
                  SubmitOutcome.invalidInput,
                  'El valor contiene un carácter no permitido (U+0000).',
                );
              }
              final value = _decodeUtf8(plain);
              if (value == null || value.isEmpty) {
                return const SubmitResult(SubmitOutcome.failed);
              }
              values.add(value);
            } on SecurityException catch (error) {
              return await _handleCredentialSecurityFailure(error);
            }
          } else {
            final bytes = choice.typed!;
            if (bytes.contains(0)) {
              return const SubmitResult(
                SubmitOutcome.invalidInput,
                'El valor contiene un carácter no permitido (U+0000).',
              );
            }
            final value = _decodeUtf8(bytes);
            if (value == null || value.isEmpty) {
              return const SubmitResult(SubmitOutcome.failed);
            }
            values.add(value);
            if (choice.save) {
              final saveName = input.saved;
              try {
                final cipher = await security.encryptCredential(
                  value: bytes,
                  aad: credentialAad(request.mailbox, saveName),
                  prompt: 'Guardar credencial',
                );
                pendingSaves.add(
                  _PendingCredentialSave(name: saveName, cipher: cipher),
                );
              } on SecurityException catch (error) {
                return await _handleCredentialSecurityFailure(error);
              }
            }
          }
        }
      }

      PreparedApproval prepared;
      try {
        if (inputs.isNotEmpty) {
          final valuesLength = utf8.encode(jsonEncode(values)).length;
          if (valuesLength > maxValuesBytes) {
            return const SubmitResult(
              SubmitOutcome.invalidInput,
              'Los valores son demasiado largos (máximo 16384 bytes).',
            );
          }
        }
        final decidedAt = nowSeconds();
        prepared = await prepareApproval(
          mailbox: request.mailbox,
          request: request.request,
          decidedAt: decidedAt,
          values: inputs.isEmpty ? null : values,
        );
        if (nowSeconds() >= request.expiresAt) {
          return const SubmitResult(SubmitOutcome.expired);
        }
        final signOutcome = await security.completeApproval(
          data: prepared.signingMessage,
        );
        if (!signOutcome.succeeded) {
          finished = true;
          final mapped = _securityFailureToSubmit(signOutcome.errorCode);
          if (mapped.outcome == SubmitOutcome.requiresRepair) {
            await _requireRepair();
          } else if (mapped.outcome == SubmitOutcome.biometricUnavailable) {
            await checkSecurityStatus();
          }
          return mapped;
        }
        finished = true;
        final wire = completeApproval(prepared, signOutcome.signature!);
        final usageChoices = ownedChoices ?? const <_OwnedChoice>[];
        return await _upload(
          request,
          wire,
          finalOnSent: RequestFinalState.approved,
          applyOnSent: () => _applyCredentialUsage(
            mailbox: request.mailbox,
            payload: request.payload,
            choices: usageChoices,
            pendingSaves: pendingSaves,
            decidedAt: decidedAt,
          ),
        );
      } on ProtocolException {
        return const SubmitResult(SubmitOutcome.failed);
      }
    } finally {
      for (final bytes in decrypted) {
        bytes.fillRange(0, bytes.length, 0);
      }
      for (final bytes in ownedCopies) {
        bytes.fillRange(0, bytes.length, 0);
      }
      if (authorized && !finished) {
        try {
          await security.cancelApproval();
        } catch (_) {
          // No hay firma pendiente.
        }
      }
      _approvalInProgress = false;
    }
  }

  String? _decodeUtf8(Uint8List bytes) {
    try {
      return utf8.decode(bytes, allowMalformed: false);
    } catch (_) {
      return null;
    }
  }

  Future<SubmitResult> deny({required PendingRequest request}) async {
    if (storageBlocked) {
      return const SubmitResult(
        SubmitOutcome.failed,
        'No se pudieron leer los datos guardados.',
      );
    }
    final now = nowSeconds();
    if (now >= request.expiresAt) {
      return const SubmitResult(SubmitOutcome.expired);
    }
    if (_answered.isAnswered(request.mailbox, request.id, now) ||
        _pendingUploads.containsKey(request.key)) {
      return const SubmitResult(SubmitOutcome.alreadyAnswered);
    }
    if (_requiresRepair ||
        !_pairings.any((pairing) => pairing.mailbox == request.mailbox)) {
      return const SubmitResult(SubmitOutcome.requiresRepair);
    }
    final Keys keys;
    try {
      keys = await request.pairing.deriveKeys();
    } on ProtocolException {
      return const SubmitResult(SubmitOutcome.failed);
    }
    final WireResponse wire;
    try {
      wire = await buildDeny(
        keys: keys,
        mailbox: request.mailbox,
        request: request.request,
        decidedAt: now,
      );
    } on ProtocolException {
      return const SubmitResult(SubmitOutcome.failed);
    }
    return _upload(request, wire, finalOnSent: RequestFinalState.rejected);
  }

  @override
  void dispose() {
    _disposed = true;
    for (final pending in _pendingUploads.values) {
      pending.timer?.cancel();
    }
    _pendingUploads.clear();
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    unawaited(push.dispose());
    unawaited(_openTargetController.close());
    super.dispose();
  }
}
