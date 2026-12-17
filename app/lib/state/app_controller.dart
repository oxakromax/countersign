import 'dart:async';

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
  failed,
}

class SubmitResult {
  const SubmitResult(this.outcome, [this.message]);

  final SubmitOutcome outcome;
  final String? message;
}

String buildApprovalSummary(PendingRequest pending) {
  final payload = pending.payload;
  final requester = escapeUntrusted(payload.requester);
  final host = escapeUntrusted(payload.host);
  final reason = escapeUntrusted(payload.reason);
  final action = payload.kind == kindSecret
      ? 'Entregar el secreto ${payload.label.isEmpty ? '(sin etiqueta)' : escapeUntrusted(payload.label)}'
      : 'Aprobar el comando';
  return 'Para $requester en $host\n'
      'Acción: $action\n'
      'Motivo: $reason';
}

class AppController extends ChangeNotifier {
  AppController({
    required this.security,
    required this.worker,
    required this.push,
    DateTime Function()? clock,
    this.pollInterval = const Duration(seconds: 4),
    bool? allowLocalHttp,
  }) : _clock = clock ?? DateTime.now,
       _allowLocalHttp = allowLocalHttp ?? kDebugMode;

  static const String _stateKey = 'vb_state_v1';

  final SecurityService security;
  final WorkerClient worker;
  final PushService push;
  final DateTime Function() _clock;
  final Duration pollInterval;
  final bool _allowLocalHttp;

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

  bool get isInitialized => _initialized;
  bool get isLoading => _loading;
  bool get offline => _offline;
  bool get hasSyncError => _syncError;
  bool get requiresRepair => _requiresRepair;
  SecurityStatus? get securityStatus => _securityStatus;
  bool get debugAllowsLocalHttp => _allowLocalHttp;
  List<StoredPairing> get pairings =>
      List<StoredPairing>.unmodifiable(_pairings);
  List<PendingRequest> get pending =>
      List<PendingRequest>.unmodifiable(_pending);
  Stream<PushTarget> get openTargets => _openTargetController.stream;

  bool get biometricUnavailable =>
      _securityStatus?.biometric == BiometricAvailability.unavailable;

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
      await _loadState();
      await _refreshSecurity();
      await _setupPush();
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

  Future<void> _loadState() async {
    String? raw;
    try {
      raw = await security.readSecure(_stateKey);
    } catch (_) {
      raw = null;
    }
    final state = StoredState.decode(raw, nowSeconds: nowSeconds());
    _pairings = List<StoredPairing>.of(state.pairings);
    _answered = state.answered;
  }

  Future<void> _persist() async {
    final state = StoredState(pairings: _pairings, answered: _answered);
    await security.writeSecure(_stateKey, encodeStoredState(state));
  }

  Future<void> _persistSafe() async {
    try {
      await _persist();
    } catch (_) {
      // Se conserva el estado en memoria; se reintentará en la próxima escritura.
    }
  }

  Future<void> _setupPush() async {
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
      // La clave inválida ya no sirve; se regenerará al emparejar.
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

  /// Quita solicitudes vencidas de la lista visible y recuerda los vencimientos.
  void expireLocally() {
    final before = _pending.length;
    final now = nowSeconds();
    _answered.prune(now);
    _pending = _pending
        .where((pending) => now < pending.expiresAt)
        .toList(growable: false);
    if (_pending.length != before) {
      _notify();
    }
  }

  Future<void> refresh() async {
    if (_refreshing) {
      return;
    }
    _refreshing = true;
    try {
      await _refreshSecurity();
      if (_pairings.isEmpty) {
        _pending = <PendingRequest>[];
        _offline = false;
        _syncError = false;
        _notify();
        return;
      }
      final now = nowSeconds();
      _answered.prune(now);
      final found = <String, PendingRequest>{};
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
    } finally {
      _refreshing = false;
      _notify();
    }
  }

  Future<PairingResult> pairWithInvite(PairingInvite invite) async {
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
    if (token.isEmpty) {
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
        // La clave se regenerará al emparejar de nuevo.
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
    WireResponse wire,
  ) async {
    Keys keys;
    try {
      keys = await request.pairing.deriveKeys();
    } on ProtocolException {
      return const SubmitResult(SubmitOutcome.failed);
    }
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
          _notify();
          return const SubmitResult(SubmitOutcome.expired);
      }
    } on WorkerException catch (error) {
      switch (error.kind) {
        case WorkerErrorKind.offline:
          return const SubmitResult(SubmitOutcome.offline);
        case WorkerErrorKind.conflict:
          _markAnswered(request);
          await _persistSafe();
          _notify();
          return const SubmitResult(SubmitOutcome.alreadyAnswered);
        case WorkerErrorKind.gone:
          _removePending(request);
          _notify();
          return const SubmitResult(SubmitOutcome.expired);
        default:
          return const SubmitResult(SubmitOutcome.failed);
      }
    }
  }

  Future<SubmitResult> approve({
    required PendingRequest request,
    required Uint8List? secretBytes,
  }) async {
    try {
      final now = nowSeconds();
      if (now >= request.expiresAt) {
        return const SubmitResult(SubmitOutcome.expired);
      }
      if (_answered.isAnswered(request.mailbox, request.id, now)) {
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
      if (request.payload.kind == kindSecret) {
        if (secretBytes == null) {
          return const SubmitResult(
            SubmitOutcome.invalidInput,
            'Falta el secreto.',
          );
        }
        if (secretBytes.length > maxSecretBytes) {
          return const SubmitResult(
            SubmitOutcome.invalidInput,
            'El secreto es demasiado largo (máximo 16384 bytes).',
          );
        }
      } else if (request.payload.kind == kindApproval) {
        if (secretBytes != null) {
          return const SubmitResult(
            SubmitOutcome.invalidInput,
            'Esta solicitud no lleva secreto.',
          );
        }
      } else {
        return const SubmitResult(SubmitOutcome.failed);
      }
      PreparedApproval prepared;
      try {
        prepared = await prepareApproval(
          mailbox: request.mailbox,
          request: request.request,
          decidedAt: now,
          secret: secretBytes,
        );
      } on ProtocolException {
        return const SubmitResult(SubmitOutcome.failed);
      }
      final signOutcome = await security.signApproval(
        data: prepared.signingMessage,
        summary: buildApprovalSummary(request),
      );
      if (!signOutcome.succeeded) {
        switch (signOutcome.errorCode) {
          case 'changed':
          case 'no_key':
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
      final after = nowSeconds();
      if (after >= request.expiresAt) {
        return const SubmitResult(SubmitOutcome.expired);
      }
      if (_answered.isAnswered(request.mailbox, request.id, after)) {
        return const SubmitResult(SubmitOutcome.alreadyAnswered);
      }
      final wire = completeApproval(prepared, signOutcome.signature!);
      return await _upload(request, wire);
    } finally {
      zeroBytes(secretBytes);
    }
  }

  Future<SubmitResult> deny({required PendingRequest request}) async {
    final now = nowSeconds();
    if (now >= request.expiresAt) {
      return const SubmitResult(SubmitOutcome.expired);
    }
    if (_answered.isAnswered(request.mailbox, request.id, now)) {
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
    return _upload(request, wire);
  }

  @override
  void dispose() {
    _disposed = true;
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    unawaited(push.dispose());
    unawaited(_openTargetController.close());
    super.dispose();
  }
}
