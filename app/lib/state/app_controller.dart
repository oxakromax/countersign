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
  const PairingResult({required this.pending, required this.sas});

  final PendingPairing pending;
  final String sas;
}

enum PairingCheckOutcome { confirmed, pending, offline, gone, failed }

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
  pendingResponse,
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
  final pcName = escapeUntrusted(pending.pairing.pcName);
  final requester = escapeUntrusted(payload.requester);
  final command = payload.command.map(escapeUntrusted).join(' ');
  final action = payload.inputs.isEmpty
      ? 'Aprobar la solicitud'
      : 'Entregar ${payload.inputs.length} '
            '${payload.inputs.length == 1 ? 'dato' : 'datos'}: '
            '${payload.inputs.map((input) {
              final title = input.label.isEmpty ? input.name : '${input.label} (${input.name})';
              return escapeUntrusted(title);
            }).join(', ')}';
  // PC y comando primero; el motivo no se muestra en el diálogo de huella.
  return '$pcName · dice ser $requester\n'
      'Comando: ${command.isEmpty ? '(sin comando)' : command}\n'
      'Acción: $action';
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
    this.pairingPollInterval = const Duration(seconds: 2),
    this.pairingTimeout = const Duration(minutes: 5),
    this.pairingRandom,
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
  final Duration pairingPollInterval;
  final Duration pairingTimeout;

  /// Fuente del efímero de emparejamiento; solo se inyecta en pruebas golden.
  final Uint8List Function(int length)? pairingRandom;

  final StreamController<PushTarget> _openTargetController =
      StreamController<PushTarget>.broadcast();
  final List<StreamSubscription<dynamic>> _subscriptions =
      <StreamSubscription<dynamic>>[];

  List<StoredPairing> _pairings = <StoredPairing>[];
  List<PendingPairing> _pendingPairings = <PendingPairing>[];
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
  final Set<String> _activeResponses = <String>{};
  final Map<String, Set<String>> _signedDecisions = <String, Set<String>>{};
  int _pairingGeneration = 0;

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
  List<PendingPairing> get pendingPairings =>
      List<PendingPairing>.unmodifiable(_pendingPairings);
  List<PendingRequest> get pending =>
      List<PendingRequest>.unmodifiable(_pending);
  Stream<PushTarget> get openTargets => _openTargetController.stream;

  bool get biometricUnavailable =>
      _securityStatus?.biometric == BiometricAvailability.unavailable ||
      ((_pairings.isNotEmpty || _pendingPairings.isNotEmpty) &&
          _securityStatus?.hasKey == false);
  bool get stateLoadFailed => _stateLoadProblem == StateLoadProblem.failed;
  bool get stateCorrupt => _stateLoadProblem == StateLoadProblem.corrupt;
  bool get storageBlocked => _stateLoadProblem != StateLoadProblem.none;

  bool isRetrying(String mailbox, String id) =>
      _pendingUploads.containsKey('$mailbox/$id');

  /// Hay una respuesta firmada en camino o esperando reintento: aunque el plazo
  /// venza, todavía no se puede afirmar que no se envió nada.
  bool isResponsePending(String mailbox, String id) =>
      _pendingUploads.containsKey('$mailbox/$id') ||
      _inFlightKeys.contains('$mailbox/$id') ||
      _activeResponses.contains('$mailbox/$id');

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
    _pendingPairings = <PendingPairing>[];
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
      _pendingPairings = <PendingPairing>[];
      _answered = AnsweredIds();
      _stateLoadProblem = StateLoadProblem.none;
      return true;
    }
    try {
      final state = StoredState.decode(raw, nowSeconds: nowSeconds());
      _pairings = List<StoredPairing>.of(state.pairings);
      _pendingPairings = List<PendingPairing>.of(state.pendingPairings);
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
    final state = StoredState(
      pairings: _pairings,
      pendingPairings: _pendingPairings,
      answered: _answered,
    );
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
    if ((_pairings.isNotEmpty || _pendingPairings.isNotEmpty) &&
        status.biometric == BiometricAvailability.changed) {
      _flagRepair();
    } else {
      _notify();
    }
    return status;
  }

  Future<void> _refreshSecurity() => checkSecurityStatus();

  /// Marca que hay que volver a emparejar, sin borrar nada hasta que la
  /// persona lo confirme en la pantalla de reparación.
  void _flagRepair() {
    if (_requiresRepair) {
      _notify();
      return;
    }
    _requiresRepair = true;
    _notify();
  }

  Future<void> confirmRepair() async {
    if (!_requiresRepair || storageBlocked) {
      return;
    }
    final previousPairings = _pairings;
    final previousPendingPairings = _pendingPairings;
    final previousPending = _pending;
    final previousAnswered = AnsweredIds.fromJson(_answered.toJson());
    _pairings = <StoredPairing>[];
    _pendingPairings = <PendingPairing>[];
    _pending = <PendingRequest>[];
    _answered = AnsweredIds();
    try {
      await _persist();
    } catch (_) {
      _pairings = previousPairings;
      _pendingPairings = previousPendingPairings;
      _pending = previousPending;
      _answered = previousAnswered;
      throw const CredentialException('secureStore');
    }
    try {
      await security.deletePhoneKey();
    } catch (_) {
      throw const CredentialException('keyDeleteFailed');
    }
    _clearRuntimeState();
    _requiresRepair = false;
    _notify();
  }

  void _clearRuntimeState() {
    for (final pending in _pendingUploads.values) {
      pending.timer?.cancel();
    }
    _pendingUploads.clear();
    _inFlightKeys.clear();
    _activeResponses.clear();
    _signedDecisions.clear();
    _requestFinals.clear();
    _requestFinalExpiry.clear();
    _requestFinalApproving.clear();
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
            token: keys.phoneToken,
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

  void cancelPairingAttempt() {
    _pairingGeneration++;
  }

  Future<void> _deletePairingMailbox(
    Uri baseUrl,
    String mailbox,
    String pairToken,
  ) async {
    try {
      await worker.deleteMailbox(
        baseUrl: baseUrl,
        mailbox: mailbox,
        token: pairToken,
      );
    } catch (_) {
      // Borrado remoto best effort; el buzón vence solo.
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
    final generation = ++_pairingGeneration;
    final PhoneKey phoneKey;
    try {
      phoneKey = await security.ensurePhoneKey(
        createIfMissing: _pairings.isEmpty && _pendingPairings.isEmpty,
      );
      if (!phoneKey.isHardwareBacked) {
        throw const SecurityException('noHardware');
      }
    } on SecurityException catch (error) {
      if (error.code == 'changed') {
        _flagRepair();
        throw const PairingException('changed');
      }
      throw PairingException(
        error.code == 'noHardware' ? 'hardware' : 'unavailable',
      );
    }
    String rawName = 'Celular Android';
    try {
      final value = await security.deviceName();
      if (value.trim().isNotEmpty) {
        rawName = value;
      }
    } catch (_) {
      // Nombre genérico.
    }
    final phoneName = adaptDeviceName(rawName);
    String pushToken = '';
    try {
      pushToken = (await push.getToken()) ?? '';
    } catch (_) {
      pushToken = '';
    }
    PairingOffer? offer;
    Uint8List? explicitSeed;
    try {
      try {
        if (pairingRandom != null) {
          explicitSeed = pairingRandom!(32);
        }
        offer = await createPairingOffer(
          keys: invite.keys,
          mailbox: invite.mailbox,
          commit: invite.commit,
          spki: phoneKey.spki,
          phoneName: phoneName,
          ephemeralSeed: explicitSeed,
        );
      } on ProtocolException {
        throw const PairingException('invalidQr');
      }
      try {
        await worker.putPairing(
          baseUrl: invite.workerUrl,
          mailbox: invite.mailbox,
          pairToken: invite.keys.pairToken,
          spki: b64Encode(phoneKey.spki),
          ephPub: b64Encode(offer.ephPub),
          name: phoneName,
          mac: b64Encode(offer.mac),
          pushToken: pushToken,
        );
      } on WorkerException catch (error) {
        throw PairingException(switch (error.kind) {
          WorkerErrorKind.offline => 'offline',
          WorkerErrorKind.conflict => 'alreadyPaired',
          WorkerErrorKind.gone => 'expired',
          WorkerErrorKind.unauthorized => 'expired',
          WorkerErrorKind.notFound => 'expired',
          WorkerErrorKind.badResponse => 'unknown',
          WorkerErrorKind.server => 'unknown',
        });
      }
      zeroBytes(invite.keys.kPair);

      final deadline = _clock().add(pairingTimeout);
      PairReveal? reveal;
      while (reveal == null) {
        if (_pairingGeneration != generation) {
          await _deletePairingMailbox(
            invite.workerUrl,
            invite.mailbox,
            invite.keys.pairToken,
          );
          throw const PairingException('cancelled');
        }
        final now = _clock();
        if (!now.isBefore(deadline)) {
          throw const PairingException('expired');
        }
        try {
          reveal = await worker.getPairingReveal(
            baseUrl: invite.workerUrl,
            mailbox: invite.mailbox,
            pairToken: invite.keys.pairToken,
          );
        } on WorkerException catch (error) {
          if (error.kind == WorkerErrorKind.unauthorized ||
              error.kind == WorkerErrorKind.gone ||
              error.kind == WorkerErrorKind.notFound) {
            throw const PairingException('expired');
          }
          if (error.kind == WorkerErrorKind.badResponse) {
            await _deletePairingMailbox(
              invite.workerUrl,
              invite.mailbox,
              invite.keys.pairToken,
            );
            if (_pairings.isEmpty && _pendingPairings.isEmpty) {
              try {
                await security.deletePhoneKey();
              } catch (_) {
                // No hay emparejamientos que dependan de la llave.
              }
            }
            throw const PairingException('invalidReveal');
          }
          final status = error.statusCode;
          final transient =
              error.kind == WorkerErrorKind.offline ||
              (error.kind == WorkerErrorKind.server &&
                  (status == null ||
                      status == 429 ||
                      (status >= 500 && status <= 599)));
          if (transient) {
            final remaining = deadline.difference(_clock());
            if (remaining <= Duration.zero) {
              throw const PairingException('expired');
            }
            final wait = pairingPollInterval < remaining
                ? pairingPollInterval
                : remaining;
            await Future<void>.delayed(wait);
            continue;
          }
          throw const PairingException('unknown');
        }
        if (reveal != null) {
          break;
        }
        final remaining = deadline.difference(_clock());
        if (remaining <= Duration.zero) {
          throw const PairingException('expired');
        }
        final wait = pairingPollInterval < remaining
            ? pairingPollInterval
            : remaining;
        await Future<void>.delayed(wait);
      }
      if (_pairingGeneration != generation) {
        await _deletePairingMailbox(
          invite.workerUrl,
          invite.mailbox,
          invite.keys.pairToken,
        );
        throw const PairingException('cancelled');
      }

      final PairedResult paired;
      try {
        paired = await finishPairing(
          mailbox: invite.mailbox,
          pairSecret: invite.pairSecret,
          commit: invite.commit,
          phoneEphPrivateSeed: offer.ephemeralSeed,
          transcript: offer.transcript,
          reveal: reveal,
        );
      } on ProtocolException {
        await _deletePairingMailbox(
          invite.workerUrl,
          invite.mailbox,
          invite.keys.pairToken,
        );
        if (_pairings.isEmpty && _pendingPairings.isEmpty) {
          try {
            await security.deletePhoneKey();
          } catch (_) {
            // No hay emparejamientos que dependan de la llave.
          }
        }
        throw const PairingException('commitMismatch');
      }

      final pending = PendingPairing(
        mailbox: invite.mailbox,
        workerUrl: invite.workerUrl.toString(),
        pcName: paired.pcName,
        pcSigPub: b64Encode(paired.pcSigPub),
        root: b64Encode(paired.root),
        pairToken: invite.keys.pairToken,
      );
      if (_pairings.any((pairing) => pairing.mailbox == pending.mailbox) ||
          _pendingPairings.any(
            (pairing) => pairing.mailbox == pending.mailbox,
          )) {
        await _deletePairingMailbox(
          invite.workerUrl,
          invite.mailbox,
          invite.keys.pairToken,
        );
        throw const PairingException('alreadyPaired');
      }
      final previousPending = List<PendingPairing>.of(_pendingPairings);
      _pendingPairings = <PendingPairing>[..._pendingPairings, pending];
      try {
        await _persist();
      } catch (_) {
        _pendingPairings = previousPending;
        await _deletePairingMailbox(
          invite.workerUrl,
          invite.mailbox,
          invite.keys.pairToken,
        );
        throw const PairingException('secureStore');
      }
      _notify();
      return PairingResult(pending: pending, sas: paired.sas);
    } finally {
      zeroBytes(invite.pairSecret);
      zeroBytes(invite.keys.kPair);
      zeroBytes(offer?.ephemeralSeed);
      zeroBytes(explicitSeed);
    }
  }

  Future<PairingCheckOutcome> checkPendingPairing(
    PendingPairing pending,
  ) async {
    if (storageBlocked) {
      throw const PairingException('stateUnavailable');
    }
    final current = _pendingPairings
        .where((item) => item.mailbox == pending.mailbox)
        .toList();
    if (current.isEmpty) {
      return PairingCheckOutcome.gone;
    }
    final Keys keys;
    try {
      keys = await pending.deriveKeys();
    } on ProtocolException {
      throw const PairingException('unknown');
    }
    try {
      await worker.getRequests(
        baseUrl: pending.baseUrl,
        mailbox: pending.mailbox,
        token: keys.phoneToken,
      );
    } on WorkerException catch (error) {
      return switch (error.kind) {
        WorkerErrorKind.unauthorized => PairingCheckOutcome.pending,
        WorkerErrorKind.offline => PairingCheckOutcome.offline,
        WorkerErrorKind.notFound ||
        WorkerErrorKind.gone => PairingCheckOutcome.gone,
        WorkerErrorKind.conflict ||
        WorkerErrorKind.badResponse ||
        WorkerErrorKind.server => PairingCheckOutcome.failed,
      };
    }
    final stored = pending.confirm();
    final previousPairings = _pairings;
    final previousPending = _pendingPairings;
    _pairings = <StoredPairing>[
      ..._pairings.where((pairing) => pairing.mailbox != stored.mailbox),
      stored,
    ];
    _pendingPairings = _pendingPairings
        .where((pairing) => pairing.mailbox != pending.mailbox)
        .toList();
    try {
      await _persist();
    } catch (_) {
      _pairings = previousPairings;
      _pendingPairings = previousPending;
      throw const PairingException('secureStore');
    }
    _notify();
    unawaited(refresh());
    return PairingCheckOutcome.confirmed;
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
          token: keys.phoneToken,
          pushToken: token,
        );
      } catch (_) {
        // Un fallo de push no rompe nada.
      }
    }
  }

  void _forgetMailboxRuntime(String mailbox) {
    final prefix = '$mailbox/';
    for (final key
        in _pendingUploads.keys
            .where((key) => key.startsWith(prefix))
            .toList()) {
      _pendingUploads.remove(key)?.timer?.cancel();
    }
    _inFlightKeys.removeWhere((key) => key.startsWith(prefix));
    _activeResponses.removeWhere((key) => key.startsWith(prefix));
    _signedDecisions.removeWhere((key, _) => key.startsWith(prefix));
    _requestFinals.removeWhere((key, _) => key.startsWith(prefix));
    _requestFinalExpiry.removeWhere((key, _) => key.startsWith(prefix));
    _requestFinalApproving.removeWhere((key, _) => key.startsWith(prefix));
  }

  Future<bool> unpairPending(PendingPairing pending) async {
    if (storageBlocked) {
      throw const CredentialException('stateUnavailable');
    }
    final previousPending = _pendingPairings;
    final remaining = _pendingPairings
        .where((item) => item.mailbox != pending.mailbox)
        .toList();
    _pendingPairings = remaining;
    try {
      await _persist();
    } catch (_) {
      _pendingPairings = previousPending;
      throw const CredentialException('secureStore');
    }
    _forgetMailboxRuntime(pending.mailbox);
    if (_pairings.isEmpty && _pendingPairings.isEmpty) {
      try {
        await security.deletePhoneKey();
      } catch (_) {
        // Las claves se regenerarán al emparejar de nuevo.
      }
    }
    _notify();
    try {
      await worker.deleteMailbox(
        baseUrl: pending.baseUrl,
        mailbox: pending.mailbox,
        token: pending.pairToken,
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

  Future<bool> unpair(StoredPairing pairing) async {
    if (storageBlocked) {
      throw const CredentialException('stateUnavailable');
    }
    final previousPairings = _pairings;
    final previousPending = _pending;
    final previousAnswered = AnsweredIds.fromJson(_answered.toJson());
    _pairings = _pairings
        .where((item) => item.mailbox != pairing.mailbox)
        .toList();
    _pending = _pending
        .where((pending) => pending.mailbox != pairing.mailbox)
        .toList();
    _answered.forgetMailbox(pairing.mailbox);
    try {
      await _persist();
    } catch (_) {
      _pairings = previousPairings;
      _pending = previousPending;
      _answered = previousAnswered;
      throw const CredentialException('secureStore');
    }
    _forgetMailboxRuntime(pairing.mailbox);
    if (_pairings.isEmpty && _pendingPairings.isEmpty) {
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
        token: keys.phoneToken,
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
        _signedDecisions.remove(key);
        return true;
      }
      return false;
    });
  }

  void _setFinal(String key, RequestFinalState state, int expiresAt) {
    _requestFinals[key] = state;
    _requestFinalExpiry[key] = expiresAt;
    if (state == RequestFinalState.approved) {
      _requestFinalApproving[key] = true;
    } else if (state == RequestFinalState.rejected) {
      _requestFinalApproving[key] = false;
    }
  }

  void _removePendingUpload(String key) {
    final pending = _pendingUploads.remove(key);
    pending?.timer?.cancel();
  }

  String _decisionForFinal(RequestFinalState state) {
    return state == RequestFinalState.approved ? decisionApprove : decisionDeny;
  }

  void _recordSignedDecision(String key, RequestFinalState finalState) {
    final set = _signedDecisions.putIfAbsent(key, () => <String>{});
    set.add(_decisionForFinal(finalState));
  }

  bool _onlySignedDecision(String key, RequestFinalState finalState) {
    final signed = _signedDecisions[key];
    if (signed == null || signed.length != 1) {
      return false;
    }
    return signed.single == _decisionForFinal(finalState);
  }

  Future<SubmitResult> _finishFirstSendUnconfirmed(
    PendingRequest request,
    RequestFinalState finalOnSent,
    void Function()? applyOnSent,
  ) async {
    final key = request.key;
    _markAnswered(request);
    applyOnSent?.call();
    _requestFinalApproving[key] = finalOnSent == RequestFinalState.approved;
    _setFinal(key, RequestFinalState.unconfirmed, request.expiresAt);
    await _persistSafe();
    _notify();
    return const SubmitResult(SubmitOutcome.uncertain);
  }

  Future<SubmitResult> _handleFirstSendAlreadyAnswered(
    PendingRequest request,
    RequestFinalState finalOnSent,
    void Function()? applyOnSent,
  ) async {
    final key = request.key;
    _markAnswered(request);
    if (_onlySignedDecision(key, finalOnSent)) {
      applyOnSent?.call();
      _setFinal(key, finalOnSent, request.expiresAt);
      await _persistSafe();
      _notify();
      return const SubmitResult(SubmitOutcome.sent);
    }
    await _persistSafe();
    _notify();
    return const SubmitResult(SubmitOutcome.alreadyAnswered);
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
        token: keys.phoneToken,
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
          _markAnswered(pending.request);
          pending.applyOnSent?.call();
          await _persistSafe();
          _removePendingUpload(key);
          _setFinal(key, pending.finalOnSent, pending.request.expiresAt);
          _notify();
        case ResponseUploadResult.alreadyAnswered:
          _removePendingUpload(key);
          _requestFinalApproving.remove(key);
          if (_onlySignedDecision(key, pending.finalOnSent)) {
            _markAnswered(pending.request);
            pending.applyOnSent?.call();
            _setFinal(key, pending.finalOnSent, pending.request.expiresAt);
            await _persistSafe();
            _notify();
          } else {
            await _markAnsweredOnly(pending.request);
          }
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
        if (_onlySignedDecision(key, pending.finalOnSent)) {
          _pendingUploads.remove(key);
          _requestFinalApproving.remove(key);
          _markAnswered(pending.request);
          pending.applyOnSent?.call();
          _setFinal(key, pending.finalOnSent, pending.request.expiresAt);
          await _persistSafe();
          _notify();
        } else {
          _pendingUploads.remove(key);
          _requestFinalApproving.remove(key);
          await _markAnsweredOnly(pending.request);
        }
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

  Future<void> _markAnsweredOnly(PendingRequest request) async {
    _markAnswered(request);
    await _persistSafe();
    _notify();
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
        token: keys.phoneToken,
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
          return await _handleFirstSendAlreadyAnswered(
            request,
            finalOnSent,
            applyOnSent,
          );
        case ResponseUploadResult.expired:
        case ResponseUploadResult.cancelledByPc:
          return await _finishFirstSendUnconfirmed(
            request,
            finalOnSent,
            applyOnSent,
          );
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
          return await _handleFirstSendAlreadyAnswered(
            request,
            finalOnSent,
            applyOnSent,
          );
        case WorkerErrorKind.gone:
        case WorkerErrorKind.notFound:
          return await _finishFirstSendUnconfirmed(
            request,
            finalOnSent,
            applyOnSent,
          );
        default:
          _signedDecisions.remove(key);
          return const SubmitResult(SubmitOutcome.failed);
      }
    } finally {
      _inFlightKeys.remove(key);
    }
  }

  // ------------------------------------------------------------------
  // Credenciales guardadas (por emparejamiento)
  // ------------------------------------------------------------------

  /// La llave de credenciales solo se crea si todavía no hay ninguna guardada:
  /// crearla con credenciales existentes las dejaría ilegibles para siempre.
  bool get _canCreateCredentialKey =>
      _pairings.every((pairing) => pairing.credentials.isEmpty);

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
      'unavailable' => 'unavailable',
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
        createIfMissing: _canCreateCredentialKey,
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
        _flagRepair();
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
    String? type,
  }) async {
    if (storageBlocked) {
      throw const CredentialException('stateUnavailable');
    }
    if (!isValidCredentialName(name)) {
      throw const CredentialException('invalidName');
    }
    if (type != null && type != inputTypeSecret && type != inputTypeText) {
      throw const CredentialException('invalidType');
    }
    final pairingBefore = pairingForMailbox(mailbox);
    final existing = pairingBefore?.credentialByName(name);
    if (pairingBefore == null || existing == null) {
      throw const CredentialException('missing');
    }
    final newType = type ?? existing.type;
    if (newType == inputTypeText &&
        existing.type != inputTypeText &&
        value.isEmpty) {
      // Pasar a visible exige un valor nuevo; no se expone el secreto guardado.
      throw const CredentialException('newValueRequired');
    }
    final bytes = _validateCredentialValue(value);
    try {
      final cipher = await security.encryptCredential(
        value: bytes,
        aad: credentialAad(mailbox, name),
        prompt: 'Reemplazar credencial',
        createIfMissing: _canCreateCredentialKey,
      );
      await _storeCredentialUpdate(mailbox, (pairing) {
        final credentials = <StoredCredential>[];
        for (final credential in pairing.credentials) {
          if (credential.name == name) {
            credentials.add(
              credential.copyWith(
                cipher: cipher,
                savedAt: nowSeconds(),
                type: newType,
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
        _flagRepair();
      }
      throw CredentialException(_mappedSecurityError(error));
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  Future<void> setCredentialType({
    required String mailbox,
    required String name,
    required String type,
  }) async {
    if (storageBlocked) {
      throw const CredentialException('stateUnavailable');
    }
    if (type != inputTypeSecret && type != inputTypeText) {
      throw const CredentialException('invalidType');
    }
    final pairing = pairingForMailbox(mailbox);
    final credential = pairing?.credentialByName(name);
    if (pairing == null || credential == null) {
      throw const CredentialException('missing');
    }
    if (credential.type == type) {
      return;
    }
    if (type == inputTypeText) {
      throw const CredentialException('newValueRequired');
    }
    try {
      await _storeCredentialUpdate(mailbox, (current) {
        final credentials = <StoredCredential>[];
        for (final item in current.credentials) {
          if (item.name == name) {
            credentials.add(item.copyWith(type: type));
          } else {
            credentials.add(item);
          }
        }
        return current.copyWith(
          credentials: List<StoredCredential>.unmodifiable(credentials),
        );
      });
    } on CredentialException {
      rethrow;
    } catch (_) {
      throw const CredentialException('secureStore');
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
        _flagRepair();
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
      'changed' => const SubmitResult(SubmitOutcome.requiresRepair),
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
        _flagRepair();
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
    var reserved = false;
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
      if (_answered.isAnswered(request.mailbox, request.id, now)) {
        return const SubmitResult(SubmitOutcome.alreadyAnswered);
      }
      if (isResponsePending(request.mailbox, request.id)) {
        return const SubmitResult(SubmitOutcome.pendingResponse);
      }
      if (!_activeResponses.add(request.key)) {
        return const SubmitResult(SubmitOutcome.pendingResponse);
      }
      reserved = true;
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
          _flagRepair();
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
                  createIfMissing: _canCreateCredentialKey,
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
            _flagRepair();
          } else if (mapped.outcome == SubmitOutcome.biometricUnavailable) {
            await checkSecurityStatus();
          }
          return mapped;
        }
        finished = true;
        final wire = completeApproval(prepared, signOutcome.signature!);
        final usageChoices = ownedChoices ?? const <_OwnedChoice>[];
        _recordSignedDecision(request.key, RequestFinalState.approved);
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
      if (reserved) {
        _activeResponses.remove(request.key);
      }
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
    if (_answered.isAnswered(request.mailbox, request.id, now)) {
      return const SubmitResult(SubmitOutcome.alreadyAnswered);
    }
    if (isResponsePending(request.mailbox, request.id)) {
      return const SubmitResult(SubmitOutcome.pendingResponse);
    }
    if (!_activeResponses.add(request.key)) {
      return const SubmitResult(SubmitOutcome.pendingResponse);
    }
    try {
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
      _recordSignedDecision(request.key, RequestFinalState.rejected);
      return await _upload(
        request,
        wire,
        finalOnSent: RequestFinalState.rejected,
      );
    } finally {
      _activeResponses.remove(request.key);
    }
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
