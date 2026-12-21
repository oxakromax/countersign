import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../l10n/l10n.dart';
import '../protocol/protocol.dart';
import '../services/push_service.dart';
import '../services/security_service.dart';
import '../services/worker_client.dart';
import '../text/untrusted.dart';
import 'stored_state.dart';

part 'vault_sync.dart';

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

enum PairingCheckOutcome { confirmed, pending, offline, gone, expired, failed }

enum PushResolveStatus { found, gone, unavailable }

class PushResolveResult {
  const PushResolveResult.found(PendingRequest this.request)
    : status = PushResolveStatus.found;
  const PushResolveResult.gone()
    : request = null,
      status = PushResolveStatus.gone;
  const PushResolveResult.unavailable()
    : request = null,
      status = PushResolveStatus.unavailable;

  final PendingRequest? request;
  final PushResolveStatus status;
}

enum RepairReason { changedBiometrics, missingKey }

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

enum StateLoadProblem { none, failed, permanent, corrupt }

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

/// AAD local para la copia sin biometría de una credencial con regla activa.
Uint8List autoRuleAad(String mailbox, String credentialName) => lp([
  utf8Bytes('${protocolPrefix}auto-rule'),
  utf8Bytes(mailbox),
  utf8Bytes(credentialName),
]);

/// Duraciones permitidas para «Entregar sin preguntar».
const List<int> autoRuleDurationOptions = <int>[3600, 28800, 86400, 604800];

class AutoDeliveryNotice {
  const AutoDeliveryNotice({
    required this.mailbox,
    required this.requestId,
    required this.pcName,
    required this.credentialNames,
  });

  final String mailbox;
  final String requestId;
  final String pcName;
  final List<String> credentialNames;
}

class ApprovalPromptTexts {
  const ApprovalPromptTexts({
    required this.title,
    required this.subtitle,
    required this.description,
  });

  final String title;
  final String subtitle;
  final String description;
}

ApprovalPromptTexts buildApprovalPrompt(PendingRequest pending) {
  final payload = pending.payload;
  final pcName = escapeUntrusted(pending.pairing.pcName);
  final requester = escapeUntrusted(payload.requester);
  final command = payload.command.map(escapeUntrusted).join(' ');
  final l10n = deviceL10n;
  final names = payload.inputs
      .map(
        (input) => escapeUntrusted(
          input.label.isEmpty ? input.name : '${input.label} (${input.name})',
        ),
      )
      .join(', ');
  return ApprovalPromptTexts(
    title: l10n.promptTitle(pcName),
    subtitle: command.isEmpty ? l10n.promptNoCommand : command,
    description: payload.inputs.isEmpty
        ? l10n.promptApprove(requester)
        : l10n.promptDeliver(payload.inputs.length, names, requester),
  );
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
    required this.finalOnSent,
    this.autoKeySent,
    this.autoNotice,
  });

  final PendingRequest request;
  final WireResponse wire;
  final RequestFinalState finalOnSent;
  final String? autoKeySent;
  final AutoDeliveryNotice? autoNotice;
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
    this.fallbackPollInterval = const Duration(seconds: 60),
    bool? fcmConfigured,
    bool? allowLocalHttp,
    this.retryBaseDelay = const Duration(seconds: 2),
    this.retryMaxDelay = const Duration(seconds: 30),
    this.pairingPollInterval = const Duration(seconds: 2),
    this.pairingTimeout = const Duration(minutes: 5),
    this.pairingRandom,
    this.syncVaults = true,
  }) : _clock = clock ?? DateTime.now,
       _fcmConfigured = fcmConfigured ?? FcmConfig.isConfigured,
       _allowLocalHttp = allowLocalHttp ?? kDebugMode;

  static const String _stateKey = 'csign_state_v1';

  final SecurityService security;
  final WorkerClient worker;
  final PushService push;
  final DateTime Function() _clock;

  /// Reintento rápido sin conexión y respaldo cuando no hay avisos push.
  final Duration pollInterval;

  /// Respaldo lento cuando FCM y el token de push están disponibles.
  final Duration fallbackPollInterval;
  final bool _fcmConfigured;
  final bool _allowLocalHttp;
  final Duration retryBaseDelay;
  final Duration retryMaxDelay;
  final Duration pairingPollInterval;
  final Duration pairingTimeout;

  /// Fuente del efímero de emparejamiento; solo se inyecta en pruebas golden.
  final Uint8List Function(int length)? pairingRandom;

  /// El proceso de fondo de los avisos lo apaga: si guardara cambios de la
  /// bóveda mientras la app sigue viva, esta los pisaría con su copia vieja.
  final bool syncVaults;

  final StreamController<String> _openVaultController =
      StreamController<String>.broadcast();
  final Map<String, Future<void>> _syncRuns = <String, Future<void>>{};
  final Set<String> _syncPulls = <String>{};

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
  Future<void>? _activeRefresh;
  bool _offline = false;
  bool _syncError = false;
  bool _requiresRepair = false;
  RepairReason? _repairReason;
  bool _disposed = false;
  SecurityStatus? _securityStatus;
  Future<void>? _initializeFuture;
  int? _lastConnectedAt;
  StateLoadProblem _stateLoadProblem = StateLoadProblem.none;
  bool _approvalInProgress = false;

  /// Lo leído traía valores de 1.3.0 que esperaban la huella: ya pasaron a
  /// credenciales selladas en memoria y falta guardarlas así.
  bool _stateMigrated = false;
  bool _pushSetupDone = false;
  Future<void>? _storing;
  final Map<String, ({DateTime at, Duration wait})> _syncRetries =
      <String, ({DateTime at, Duration wait})>{};
  bool _hasPushToken = false;
  final Map<String, _PendingUpload> _pendingUploads =
      <String, _PendingUpload>{};
  final Map<String, StoredPendingResponse> _pendingResponses =
      <String, StoredPendingResponse>{};
  final Set<String> _fetchedMailboxes = <String>{};
  final Map<String, RequestFinalState> _requestFinals =
      <String, RequestFinalState>{};
  final Map<String, int> _requestFinalExpiry = <String, int>{};
  final Map<String, bool> _requestFinalApproving = <String, bool>{};
  final Set<String> _inFlightKeys = <String>{};
  final Set<String> _activeResponses = <String>{};
  final Map<String, Set<String>> _signedDecisions = <String, Set<String>>{};
  final Set<String> _autoApprovedKeys = <String>{};
  Future<void>? _autoRulePruneFuture;

  /// Revisión del catálogo que el celular manda al PC (ver `vault_sync.dart`).
  bool _catalogRunning = false;
  bool _catalogAgain = false;

  /// Quien arma un mensaje del celular para el PC toma el siguiente número de
  /// `sync.seq` y lo deja en la cola: de a uno, para que dos no usen el mismo.
  Future<void> _syncSeqTail = Future<void>.value();

  Future<T> _withSyncSeq<T>(Future<T> Function() action) {
    final previous = _syncSeqTail;
    final done = Completer<void>();
    _syncSeqTail = done.future;
    return previous.then((_) => action()).whenComplete(done.complete);
  }

  int _pairingGeneration = 0;

  bool get isInitialized => _initialized;
  bool get isLoading => _loading;
  bool get offline => _offline;
  bool get hasSyncError => _syncError;
  bool get requiresRepair => _requiresRepair;
  RepairReason? get repairReason => _repairReason;
  SecurityStatus? get securityStatus => _securityStatus;
  int? get lastConnectedAt => _lastConnectedAt;
  bool get debugAllowsLocalHttp => _allowLocalHttp;

  /// Hay FCM configurado y el celular tiene un token de push válido.
  bool get pushAvailable => _fcmConfigured && _hasPushToken;

  /// Intervalo que corresponde ahora a la pantalla principal.
  Duration get effectivePollInterval =>
      pushAvailable ? fallbackPollInterval : pollInterval;
  List<StoredPairing> get pairings =>
      List<StoredPairing>.unmodifiable(_pairings);
  List<PendingPairing> get pendingPairings =>
      List<PendingPairing>.unmodifiable(_pendingPairings);
  List<PendingRequest> get pending =>
      List<PendingRequest>.unmodifiable(_pending);

  /// Solicitudes que la persona todavía puede abrir: sin vencer y sin
  /// responder (o con la respuesta sin confirmar). Es lo que muestran la lista
  /// de inicio y la insignia de la barra inferior.
  List<PendingRequest> get visiblePending {
    final now = nowSeconds();
    return _pending
        .where((pending) {
          if (now >= pending.expiresAt) {
            return false;
          }
          final finalState = finalStateFor(pending.mailbox, pending.id);
          if (finalState != null) {
            return finalState == RequestFinalState.unconfirmed;
          }
          return !isAnswered(pending.mailbox, pending.id);
        })
        .toList(growable: false);
  }

  Stream<PushTarget> get openTargets => _openTargetController.stream;

  bool get biometricUnavailable =>
      _securityStatus?.biometric == BiometricAvailability.unavailable;
  bool get stateLoadFailed =>
      _stateLoadProblem == StateLoadProblem.failed ||
      _stateLoadProblem == StateLoadProblem.permanent;
  bool get stateLoadPermanent =>
      _stateLoadProblem == StateLoadProblem.permanent;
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

  bool wasAutoApproved(String mailbox, String id) =>
      _autoApprovedKeys.contains('$mailbox/$id');

  int nowSeconds() => _clock().millisecondsSinceEpoch ~/ 1000;

  void _notify() {
    if (!_disposed) {
      notifyListeners();
      _syncNotifications();
      _scheduleCatalogSync();
    }
  }

  String? _syncedNotificationKeys;

  /// Quita del celular los avisos de solicitudes que ya no esperan respuesta
  /// (respondidas, vencidas o canceladas por el PC). Solo llama al sistema
  /// cuando cambia el conjunto de pendientes.
  void _syncNotifications() {
    if (!_initialized) {
      return;
    }
    final now = nowSeconds();
    final open = _pending
        .where(
          (p) =>
              now < p.expiresAt &&
              !_requestFinals.containsKey(p.key) &&
              !_answered.isAnswered(p.mailbox, p.id, now),
        )
        .toList(growable: false);
    final keys = (open.map((p) => p.key).toList()..sort()).join(',');
    if (keys == _syncedNotificationKeys) {
      return;
    }
    _syncedNotificationKeys = keys;
    unawaited(
      push
          .syncPendingNotifications(
            open.map((p) => PushTarget(mailbox: p.mailbox, requestId: p.id)),
          )
          .catchError((Object _) {}),
    );
  }

  /// Vuelve a revisar los avisos del sistema aunque la lista de solicitudes
  /// abiertas no haya cambiado: un aviso pudo publicarse en segundo plano para
  /// una solicitud que luego se resolvió sola, venció o canceló el PC.
  void resyncNotifications() {
    _syncedNotificationKeys = null;
    _syncNotifications();
    unawaited(push.clearSyncNotices().catchError((Object _) {}));
  }

  /// Llega un aviso con la app a la vista: se consulta el buzón y, si la
  /// solicitud sigue esperando respuesta (no se entregó sola), se abre.
  Future<void> _handleForegroundMessage(PushTarget target) async {
    await refresh();
    if (_disposed) {
      return;
    }
    resyncNotifications();
    final isOpen = _pending.any(
      (p) =>
          p.mailbox == target.mailbox &&
          p.id == target.requestId &&
          !_requestFinals.containsKey(p.key),
    );
    if (isOpen && !_openTargetController.isClosed) {
      _openTargetController.add(target);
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
      if (_stateMigrated && syncVaults) {
        try {
          await _exclusive(_persist);
        } catch (_) {
          // Se guarda con el próximo cambio; la lectura repite la conversión.
        }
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
    if (!storageBlocked) {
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
      throw const CredentialException('keyDeleteFailed');
    }
    _pairings = <StoredPairing>[];
    _pendingPairings = <PendingPairing>[];
    _pending = <PendingRequest>[];
    _pendingResponses.clear();
    _answered = AnsweredIds();
    _requiresRepair = false;
    _repairReason = null;
    _stateLoadProblem = StateLoadProblem.none;
    _notify();
  }

  Future<bool> _loadState() async {
    String? raw;
    try {
      raw = await security.readSecure(_stateKey);
    } on SecurityException catch (error) {
      _stateLoadProblem = error.code == 'secureStorePermanent'
          ? StateLoadProblem.permanent
          : StateLoadProblem.failed;
      return false;
    } catch (_) {
      _stateLoadProblem = StateLoadProblem.failed;
      return false;
    }
    if (raw == null) {
      _pairings = <StoredPairing>[];
      _pendingPairings = <PendingPairing>[];
      _pendingResponses.clear();
      _answered = AnsweredIds();
      _stateLoadProblem = StateLoadProblem.none;
      return true;
    }
    try {
      final state = StoredState.decode(raw, nowSeconds: nowSeconds());
      _stateMigrated = state.migrated;
      _pairings = List<StoredPairing>.of(state.pairings);
      _pendingPairings = List<PendingPairing>.of(state.pendingPairings);
      _pendingResponses
        ..clear()
        ..addEntries(
          state.pendingResponses.map(
            (response) =>
                MapEntry('${response.mailbox}/${response.id}', response),
          ),
        );
      _answered = state.answered;
      for (final response in _pendingResponses.values) {
        _answered.remember(response.mailbox, response.id, response.expiresAt);
        final key = '${response.mailbox}/${response.id}';
        _requestFinals[key] = RequestFinalState.unconfirmed;
        _requestFinalExpiry[key] = response.expiresAt;
        _requestFinalApproving[key] = response.decision == decisionApprove;
      }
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

  /// Un cambio guardado a la vez. Si la escritura falla, deshacerlo no puede
  /// arrastrar otro que sí se guardó, como un mensaje ya confirmado al Worker.
  Future<T> _exclusive<T>(Future<T> Function() action) async {
    await _settled();
    final done = Completer<void>();
    _storing = done.future;
    try {
      if (syncVaults) {
        await _adoptBackgroundSync();
      }
      return await action();
    } finally {
      _storing = null;
      done.complete();
    }
  }

  /// Espera a que lo que está en memoria también esté guardado.
  Future<void> _settled() async {
    while (_storing != null) {
      await _storing;
    }
  }

  /// El último mensaje del PC guardado en disco: lo que confirma al Worker.
  /// Pasa por [_exclusive] para tomar antes lo que recibió el proceso de los
  /// avisos, y nunca confirma más de lo que de verdad quedó guardado.
  Future<int?> _savedSyncAck(String mailbox) =>
      _exclusive(() async => pairingForMailbox(mailbox)?.sync.ack);

  /// El proceso de fondo no toca las credenciales ni la sincronización, y la
  /// app pudo guardarlas mientras él trabajaba: solo agrega el uso.
  Future<StoredState> _mergeWithSaved(StoredState own) async {
    final raw = await security.readSecure(_stateKey);
    if (raw == null) {
      throw const SecurityException('stateUnavailable');
    }
    final now = nowSeconds();
    final StoredState saved;
    try {
      saved = StoredState.decode(raw, nowSeconds: now);
    } on StoredStateCorruptException {
      throw const SecurityException('stateUnavailable');
    }
    StoredCredential credential(StoredPairing? mine, StoredCredential item) {
      final used = mine?.credentialByName(item.name);
      final rule = item.autoRule;
      return item.copyWith(
        lastUsedAt: used?.hasSameValue(item) == true ? used?.lastUsedAt : null,
        lastUsedProgram: used?.hasSameValue(item) == true
            ? used?.lastUsedProgram
            : null,
        pairs: used?.hasSameValue(item) == true ? used?.pairs : null,
        clearAutoRule: rule != null && !rule.isActiveAt(now),
      );
    }

    return StoredState(
      pairings: [
        for (final pairing in saved.pairings)
          (own.pairings
                      .where((item) => item.mailbox == pairing.mailbox)
                      .firstOrNull ??
                  pairing)
              .copyWith(
                credentials: [
                  for (final item in pairing.credentials)
                    credential(
                      own.pairings
                          .where((mine) => mine.mailbox == pairing.mailbox)
                          .firstOrNull,
                      item,
                    ),
                ],
                deleted: pairing.deleted,
                sync: pairing.sync,
              ),
      ],
      pendingPairings: saved.pendingPairings,
      pendingResponses: own.pendingResponses,
      answered: own.answered,
    );
  }

  Future<void> _persist() async {
    if (storageBlocked) {
      throw const SecurityException('stateUnavailable');
    }
    // Vencida la solicitud, ya no hace falta recordar su respuesta.
    final now = nowSeconds();
    _pendingResponses.removeWhere((_, response) => now >= response.expiresAt);
    final state = StoredState(
      pairings: _pairings,
      pendingPairings: _pendingPairings,
      pendingResponses: _pendingResponses.values.toList(growable: false),
      answered: _answered,
    );
    await security.writeSecure(
      _stateKey,
      encodeStoredState(syncVaults ? state : await _mergeWithSaved(state)),
    );
  }

  Future<void> _setupPushOnce() async {
    if (_pushSetupDone) {
      return;
    }
    _pushSetupDone = true;
    _subscriptions.add(
      push.onMessage.listen((target) {
        unawaited(_handleForegroundMessage(target));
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
      push.onSync.listen((sync) {
        unawaited(_handleSyncPush(sync));
      }),
    );
    _subscriptions.add(
      push.onSyncOpened.listen((mailbox) {
        if (!_disposed && !_openVaultController.isClosed) {
          _openVaultController.add(mailbox);
        }
      }),
    );
    _subscriptions.add(
      push.onTokenRefresh.listen((token) {
        _setHasPushToken(token.isNotEmpty);
        unawaited(updatePushTokens(token));
      }),
    );
    try {
      await push.initialize();
      if (syncVaults) {
        await push.clearSyncNotices();
      }
    } catch (_) {
      // El push es opcional; la app sigue funcionando.
    }
    try {
      final token = await push.getToken();
      final hasToken = token != null && token.isNotEmpty;
      _setHasPushToken(hasToken);
      if (hasToken && _pairings.isNotEmpty) {
        await updatePushTokens(token);
      }
    } catch (_) {
      // Sin token de push.
      _setHasPushToken(false);
    }
  }

  void _setHasPushToken(bool hasToken) {
    if (_hasPushToken == hasToken) {
      return;
    }
    final before = effectivePollInterval;
    _hasPushToken = hasToken;
    if (effectivePollInterval != before) {
      _notify();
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
    final hasPairings = _pairings.isNotEmpty || _pendingPairings.isNotEmpty;
    if (hasPairings && status.biometric == BiometricAvailability.changed) {
      _flagRepair(RepairReason.changedBiometrics);
    } else if (hasPairings &&
        !status.hasKey &&
        status.biometric == BiometricAvailability.available) {
      _flagRepair(RepairReason.missingKey);
    } else {
      _notify();
    }
    return status;
  }

  Future<void> _refreshSecurity() => checkSecurityStatus();

  /// Marca que hay que volver a emparejar, sin borrar nada hasta que la
  /// persona lo confirme en la pantalla de reparación.
  void _flagRepair([RepairReason reason = RepairReason.changedBiometrics]) {
    if (_requiresRepair && _repairReason == reason) {
      _notify();
      return;
    }
    _requiresRepair = true;
    _repairReason = reason;
    _notify();
  }

  Future<void> confirmRepair() async {
    if (!_requiresRepair || storageBlocked) {
      return;
    }
    await _exclusive(() async {
      final previousPairings = _pairings;
      final previousPendingPairings = _pendingPairings;
      final previousPending = _pending;
      final previousAnswered = AnsweredIds.fromJson(_answered.toJson());
      final previousResponses = Map<String, StoredPendingResponse>.of(
        _pendingResponses,
      );
      _pairings = <StoredPairing>[];
      _pendingPairings = <PendingPairing>[];
      _pending = <PendingRequest>[];
      _pendingResponses.clear();
      _answered = AnsweredIds();
      try {
        await _persist();
      } catch (_) {
        _pairings = previousPairings;
        _pendingPairings = previousPendingPairings;
        _pending = previousPending;
        _pendingResponses
          ..clear()
          ..addAll(previousResponses);
        _answered = previousAnswered;
        throw const CredentialException('secureStore');
      }
    });
    try {
      await security.deletePhoneKey();
    } catch (_) {
      throw const CredentialException('keyDeleteFailed');
    }
    _clearRuntimeState();
    _requiresRepair = false;
    _repairReason = null;
    _notify();
  }

  void _clearRuntimeState() {
    for (final pending in _pendingUploads.values) {
      pending.timer?.cancel();
    }
    _pendingUploads.clear();
    _pendingResponses.clear();
    _fetchedMailboxes.clear();
    _inFlightKeys.clear();
    _activeResponses.clear();
    _signedDecisions.clear();
    _autoApprovedKeys.clear();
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
    if (_hasExpiredAutoRules(now)) {
      unawaited(pruneExpiredAutoRules());
    }
    settleExpiredUploads();
    _pending = _pending
        .where((pending) => now < pending.expiresAt)
        .toList(growable: false);
    if (_pending.length != before) {
      _notify();
    }
  }

  Future<void> refresh() {
    if (storageBlocked) {
      return Future<void>.value();
    }
    final current = _activeRefresh;
    if (current != null) {
      return current;
    }
    late Future<void> future;
    future = _doRefresh().whenComplete(() {
      if (identical(_activeRefresh, future)) {
        _activeRefresh = null;
      }
    });
    _activeRefresh = future;
    return future;
  }

  Future<void> _doRefresh() async {
    try {
      _fetchedMailboxes.clear();
      if (_pairings.isEmpty) {
        _pending = <PendingRequest>[];
        _offline = false;
        _syncError = false;
        _notify();
        return;
      }
      await pruneExpiredAutoRules();
      if (syncVaults) {
        await _pruneDeleted();
      }
      final now = nowSeconds();
      _answered.prune(now);
      _pruneSignals(now);
      final found = <String, PendingRequest>{};
      final fetchedMailboxes = <String>{};
      var hadOffline = false;
      var hadError = false;
      final snapshotPairings = List<StoredPairing>.of(_pairings);
      for (final pairing in snapshotPairings) {
        if (!_isPairingActive(pairing.mailbox)) {
          continue;
        }
        try {
          final keys = await pairing.deriveKeys();
          if (!_isPairingActive(pairing.mailbox)) {
            continue;
          }
          final page = await worker.getRequests(
            baseUrl: pairing.baseUrl,
            mailbox: pairing.mailbox,
            token: keys.phoneToken,
            syncAck: syncVaults ? await _savedSyncAck(pairing.mailbox) : null,
          );
          if (!_isPairingActive(pairing.mailbox)) {
            continue;
          }
          fetchedMailboxes.add(pairing.mailbox);
          if (syncVaults) {
            // Antes que las solicitudes: un borrado también quita su regla.
            await _syncAfterRequests(pairing.mailbox, keys, page.sync);
          }
          for (final envelope in page.requests) {
            if (!_isPairingActive(pairing.mailbox)) {
              break;
            }
            final key = '${pairing.mailbox}/${envelope.id}';
            try {
              final recall = _pendingResponses.containsKey(key);
              final request = await openRequest(
                keys: keys,
                pcSigPub: pairing.pcSigPubBytes,
                mailbox: pairing.mailbox,
                envelope: envelope,
                nowSeconds: now,
                answered: recall ? null : _answered,
              );
              if (!_isPairingActive(pairing.mailbox)) {
                continue;
              }
              if (now < request.expiresAt) {
                final pending = PendingRequest(
                  pairing: pairing,
                  request: request,
                );
                final finalState = _requestFinals[pending.key];
                if (finalState == null ||
                    finalState == RequestFinalState.unconfirmed) {
                  final autoHandled = await _tryAutoApprove(pending);
                  if (!autoHandled) {
                    found[pending.key] = pending;
                  }
                }
              }
            } on ProtocolException {
              // Cualquier fallo de verificación se descarta sin mostrar nada.
            }
          }
        } on WorkerException catch (error) {
          if (!_isPairingActive(pairing.mailbox)) {
            continue;
          }
          if (error.kind == WorkerErrorKind.offline) {
            hadOffline = true;
          } else {
            hadError = true;
          }
        } on ProtocolException {
          if (_isPairingActive(pairing.mailbox)) {
            hadError = true;
          }
        } on SecurityException {
          if (_isPairingActive(pairing.mailbox)) {
            hadError = true;
          }
        }
      }
      final activeMailboxes = _pairings.map((p) => p.mailbox).toSet();
      _fetchedMailboxes.addAll(
        fetchedMailboxes.where(activeMailboxes.contains),
      );
      final merged = <String, PendingRequest>{};
      for (final entry in found.values) {
        if (!activeMailboxes.contains(entry.mailbox)) {
          continue;
        }
        merged[entry.key] = entry;
      }
      for (final old in List<PendingRequest>.of(_pending)) {
        if (!activeMailboxes.contains(old.mailbox)) {
          continue;
        }
        if (now >= old.expiresAt) {
          continue;
        }
        final finalState = _requestFinals[old.key];
        if (finalState != null) {
          if (finalState == RequestFinalState.unconfirmed &&
              !fetchedMailboxes.contains(old.mailbox) &&
              !merged.containsKey(old.key)) {
            merged[old.key] = old;
          }
          continue;
        }
        if (_answered.isAnswered(old.mailbox, old.id, now)) {
          continue;
        }
        if (fetchedMailboxes.contains(old.mailbox)) {
          if (merged.containsKey(old.key)) {
            continue;
          }
          if (_pendingUploads.containsKey(old.key) ||
              _inFlightKeys.contains(old.key) ||
              _signedDecisions.containsKey(old.key)) {
            // Una vez firmada la respuesta, manda el resultado del envío. Si
            // la firma no llega a salir, la próxima consulta lo resuelve.
            merged[old.key] = old;
            continue;
          }
          // Se marca antes de esperar nada: así una aprobación en curso ve la
          // cancelación y no alcanza a firmar.
          _requestFinals[old.key] = RequestFinalState.cancelledByPc;
          _requestFinalExpiry[old.key] = old.expiresAt;
          if (_activeResponses.contains(old.key)) {
            try {
              await security.cancelApproval();
            } catch (_) {
              // El diálogo ya no estaba abierto.
            }
          }
          continue;
        }
        // El buzón no respondió: se conservan las solicitudes ya vistas.
        merged[old.key] = old;
      }
      final list = merged.values.toList()
        ..sort((a, b) {
          final byExpiry = a.expiresAt.compareTo(b.expiresAt);
          if (byExpiry != 0) {
            return byExpiry;
          }
          return a.payload.createdAt.compareTo(b.payload.createdAt);
        });
      _pending = list;
      _offline = _pairings.isEmpty ? false : hadOffline;
      _syncError = _pairings.isEmpty ? false : hadError;
      if (_pairings.isNotEmpty && !hadOffline && !hadError) {
        _lastConnectedAt = now;
      }
    } finally {
      _notify();
    }
  }

  bool _isPairingActive(String mailbox) {
    return _pairings.any((pairing) => pairing.mailbox == mailbox);
  }

  void cancelPairingAttempt() {
    _pairingGeneration++;
  }

  void _ensurePairingGeneration(int generation) {
    if (_pairingGeneration != generation) {
      throw const PairingException('cancelled');
    }
  }

  void _removePendingPairing(PendingPairing pending) {
    _pendingPairings = _pendingPairings
        .where((item) => !identical(item, pending))
        .toList();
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
    final startedAt = nowSeconds();
    final PhoneKey phoneKey;
    try {
      phoneKey = await security.ensurePhoneKey(
        createIfMissing: _pairings.isEmpty && _pendingPairings.isEmpty,
      );
      _ensurePairingGeneration(generation);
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
      _ensurePairingGeneration(generation);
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
    _ensurePairingGeneration(generation);
    PairingOffer? offer;
    Uint8List? explicitSeed;
    var offered = false;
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
        _ensurePairingGeneration(generation);
        throw const PairingException('invalidQr');
      }
      _ensurePairingGeneration(generation);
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
        _ensurePairingGeneration(generation);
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
      offered = true;
      _ensurePairingGeneration(generation);
      zeroBytes(invite.keys.kPair);

      final deadline = _clock().add(pairingTimeout);
      PairReveal? reveal;
      while (reveal == null) {
        _ensurePairingGeneration(generation);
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
          _ensurePairingGeneration(generation);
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
            _ensurePairingGeneration(generation);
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
        _ensurePairingGeneration(generation);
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
      _ensurePairingGeneration(generation);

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
        _ensurePairingGeneration(generation);
        await _deletePairingMailbox(
          invite.workerUrl,
          invite.mailbox,
          invite.keys.pairToken,
        );
        _ensurePairingGeneration(generation);
        if (_pairings.isEmpty && _pendingPairings.isEmpty) {
          try {
            await security.deletePhoneKey();
          } catch (_) {
            // No hay emparejamientos que dependan de la llave.
          }
        }
        throw const PairingException('commitMismatch');
      }
      _ensurePairingGeneration(generation);

      final pending = PendingPairing(
        mailbox: invite.mailbox,
        workerUrl: invite.workerUrl.toString(),
        pcName: paired.pcName,
        pcSigPub: b64Encode(paired.pcSigPub),
        root: b64Encode(paired.root),
        pairToken: invite.keys.pairToken,
        createdAt: startedAt,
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
      _ensurePairingGeneration(generation);
      _pendingPairings = <PendingPairing>[..._pendingPairings, pending];
      try {
        await _persist();
      } catch (_) {
        _removePendingPairing(pending);
        _ensurePairingGeneration(generation);
        await _deletePairingMailbox(
          invite.workerUrl,
          invite.mailbox,
          invite.keys.pairToken,
        );
        throw const PairingException('secureStore');
      }
      if (_pairingGeneration != generation) {
        // Se canceló mientras se guardaba: no puede quedar nada del intento.
        _removePendingPairing(pending);
        await _persistResolution();
        throw const PairingException('cancelled');
      }
      _notify();
      return PairingResult(pending: pending, sas: paired.sas);
    } on PairingException catch (error) {
      if (error.code == 'cancelled' && offered) {
        // Avisa al PC; solo se toca el buzón que creó este intento.
        await _deletePairingMailbox(
          invite.workerUrl,
          invite.mailbox,
          invite.keys.pairToken,
        );
      }
      rethrow;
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
        WorkerErrorKind.unauthorized =>
          nowSeconds() - pending.createdAt >= pairingTimeout.inSeconds
              ? PairingCheckOutcome.expired
              : PairingCheckOutcome.pending,
        WorkerErrorKind.offline => PairingCheckOutcome.offline,
        WorkerErrorKind.notFound ||
        WorkerErrorKind.gone => PairingCheckOutcome.gone,
        WorkerErrorKind.conflict ||
        WorkerErrorKind.badResponse ||
        WorkerErrorKind.server => PairingCheckOutcome.failed,
      };
    }
    final stored = pending.confirm();
    await _exclusive(() async {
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
    });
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
    _pendingResponses.removeWhere((key, _) => key.startsWith(prefix));
    _requestFinals.removeWhere((key, _) => key.startsWith(prefix));
    _requestFinalExpiry.removeWhere((key, _) => key.startsWith(prefix));
    _requestFinalApproving.removeWhere((key, _) => key.startsWith(prefix));
    _autoApprovedKeys.removeWhere((key) => key.startsWith(prefix));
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
    if (_pairings.isEmpty && _pendingPairings.isEmpty) {
      try {
        await security.deletePhoneKey();
      } catch (_) {
        _pendingPairings = previousPending;
        try {
          await _persist();
        } catch (_) {
          // Se conserva en memoria el estado restaurado.
        }
        _notify();
        throw const CredentialException('keyDeleteFailed');
      }
    }
    _forgetMailboxRuntime(pending.mailbox);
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
    await _exclusive(() async {
      final previousPairings = _pairings;
      final previousPending = _pending;
      final previousAnswered = AnsweredIds.fromJson(_answered.toJson());
      final previousResponses = Map<String, StoredPendingResponse>.of(
        _pendingResponses,
      );
      _pairings = _pairings
          .where((item) => item.mailbox != pairing.mailbox)
          .toList();
      _pending = _pending
          .where((pending) => pending.mailbox != pairing.mailbox)
          .toList();
      _answered.forgetMailbox(pairing.mailbox);
      _pendingResponses.removeWhere(
        (key, _) => key.startsWith('${pairing.mailbox}/'),
      );
      try {
        await _persist();
      } catch (_) {
        _pairings = previousPairings;
        _pending = previousPending;
        _answered = previousAnswered;
        _pendingResponses
          ..clear()
          ..addAll(previousResponses);
        throw const CredentialException('secureStore');
      }
      try {
        await security.deleteAutoKey(mailbox: pairing.mailbox);
        if (_pairings.isEmpty && _pendingPairings.isEmpty) {
          await security.deletePhoneKey();
        }
      } catch (_) {
        _pairings = previousPairings;
        _pending = previousPending;
        _answered = previousAnswered;
        _pendingResponses
          ..clear()
          ..addAll(previousResponses);
        try {
          await _persist();
        } catch (_) {
          // Se conserva en memoria el estado restaurado.
        }
        _notify();
        throw const CredentialException('keyDeleteFailed');
      }
    });
    _forgetMailboxRuntime(pairing.mailbox);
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
    final key = '$mailbox/$id';
    final finalState = _requestFinals[key];
    if (finalState != null && finalState != RequestFinalState.unconfirmed) {
      return null;
    }
    if (finalState == null && _answered.isAnswered(mailbox, id, now)) {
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

  Future<PushResolveResult> resolvePushTargetResult(PushTarget target) async {
    await initialize();
    if (storageBlocked) {
      return const PushResolveResult.unavailable();
    }
    var found = findPending(target.mailbox, target.requestId);
    if (found != null) {
      return PushResolveResult.found(found);
    }
    final joinedExisting = _activeRefresh != null;
    await refresh();
    found = findPending(target.mailbox, target.requestId);
    if (found != null) {
      return PushResolveResult.found(found);
    }
    if (joinedExisting) {
      await refresh();
      found = findPending(target.mailbox, target.requestId);
      if (found != null) {
        return PushResolveResult.found(found);
      }
    }
    if (!_isPairingActive(target.mailbox)) {
      return const PushResolveResult.gone();
    }
    if (_fetchedMailboxes.contains(target.mailbox)) {
      return const PushResolveResult.gone();
    }
    return const PushResolveResult.unavailable();
  }

  Future<PendingRequest?> resolvePushTarget(PushTarget target) async {
    final result = await resolvePushTargetResult(target);
    return result.request;
  }

  void _pruneSignals(int now) {
    _requestFinalExpiry.removeWhere((key, expiry) {
      // Se conservan un rato después de vencer para que una pantalla abierta
      // alcance a mostrar el resultado real y no solo «venció».
      if (now >= expiry + _finalRetentionSeconds) {
        _requestFinals.remove(key);
        _requestFinalApproving.remove(key);
        _signedDecisions.remove(key);
        _autoApprovedKeys.remove(key);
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

  bool _isCancelledByPc(PendingRequest request) =>
      _requestFinals[request.key] == RequestFinalState.cancelledByPc;

  bool _hasOppositeSignedDecision(
    PendingRequest request,
    RequestFinalState finalState,
  ) {
    final signed = _signedDecisions[request.key];
    if (signed == null || signed.isEmpty) {
      return false;
    }
    final desired = _decisionForFinal(finalState);
    return signed.any((decision) => decision != desired);
  }

  Future<bool> _persistResponseBeforeSend(
    PendingRequest request,
    RequestFinalState finalOnSent, {
    void Function()? applyBeforePersist,
  }) => _exclusive(() async {
    final key = request.key;
    final previousPairings = _pairings;
    final previousPending = _pending;
    final previousAnswered = AnsweredIds.fromJson(_answered.toJson());
    final previousResponses = Map<String, StoredPendingResponse>.of(
      _pendingResponses,
    );
    try {
      applyBeforePersist?.call();
      _pendingResponses[key] = StoredPendingResponse(
        mailbox: request.mailbox,
        id: request.id,
        expiresAt: request.expiresAt,
        decision: _decisionForFinal(finalOnSent),
      );
      _answered.remember(request.mailbox, request.id, request.expiresAt);
      _pending = _pending
          .where((item) => item.key != key)
          .toList(growable: false);
      await _persist();
      return true;
    } catch (_) {
      _pairings = previousPairings;
      _pending = previousPending;
      _answered = previousAnswered;
      _pendingResponses
        ..clear()
        ..addAll(previousResponses);
      return false;
    }
  });

  Future<void> _persistResolution() async {
    if (storageBlocked) {
      return;
    }
    try {
      await _persist();
    } catch (_) {
      // Lo que la persona pidió guardar ya se escribió antes de enviar; solo
      // queda actualizar si la respuesta se confirmó.
    }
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

  Future<void> _applyConfirmedDelivery(
    String mailbox,
    String? autoKeySent,
  ) async {
    if (autoKeySent == null) {
      return;
    }
    String? delivered;
    if (autoKeySent.isNotEmpty) {
      try {
        final current = await security.getAutoKeySpki(mailbox: mailbox);
        if (current != null &&
            constantTimeEquals(
              utf8Bytes(b64Encode(current)),
              utf8Bytes(autoKeySent),
            )) {
          delivered = autoKeySent;
        }
      } catch (_) {
        delivered = null;
      }
    }
    final index = _pairings.indexWhere((pairing) => pairing.mailbox == mailbox);
    if (index < 0) {
      return;
    }
    final pairing = _pairings[index];
    if (pairing.activeDeliveredAutoKey == delivered) {
      return;
    }
    final updated = List<StoredPairing>.of(_pairings);
    updated[index] = pairing.copyWith(
      deliveredAutoKey: delivered,
      clearDeliveredAutoKey: delivered == null,
    );
    _pairings = updated;
  }

  Future<void> _notifyAutoDelivered(AutoDeliveryNotice notice) async {
    try {
      await push.notifyAutoDelivered(
        credentialNames: notice.credentialNames,
        pcName: notice.pcName,
        mailbox: notice.mailbox,
        requestId: notice.requestId,
      );
    } catch (_) {
      // El aviso es posterior; un fallo no cambia la respuesta ya enviada.
    }
  }

  Future<SubmitResult> _finishConfirmedResponse(
    PendingRequest request,
    RequestFinalState finalOnSent, {
    String? autoKeySent,
    AutoDeliveryNotice? notice,
  }) async {
    final key = request.key;
    _markAnswered(request);
    _pendingResponses.remove(key);
    if (finalOnSent == RequestFinalState.approved) {
      await _applyConfirmedDelivery(request.mailbox, autoKeySent);
    }
    _setFinal(key, finalOnSent, request.expiresAt);
    await _persistResolution();
    if (notice != null) {
      await _notifyAutoDelivered(notice);
    }
    _notify();
    return const SubmitResult(SubmitOutcome.sent);
  }

  Future<SubmitResult> _finishFirstSendUnconfirmed(
    PendingRequest request,
    RequestFinalState finalOnSent,
  ) async {
    final key = request.key;
    _markAnswered(request);
    _requestFinalApproving[key] = finalOnSent == RequestFinalState.approved;
    _setFinal(key, RequestFinalState.unconfirmed, request.expiresAt);
    _notify();
    return const SubmitResult(SubmitOutcome.uncertain);
  }

  Future<SubmitResult> _handleFirstSendAlreadyAnswered(
    PendingRequest request,
    RequestFinalState finalOnSent,
  ) async {
    final key = request.key;
    _markAnswered(request);
    _pendingResponses.remove(key);
    if (_onlySignedDecision(key, finalOnSent)) {
      _setFinal(key, finalOnSent, request.expiresAt);
      await _persistResolution();
      _notify();
      return const SubmitResult(SubmitOutcome.sent);
    }
    await _persistResolution();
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
      _requestFinalApproving[key] =
          pending.finalOnSent == RequestFinalState.approved;
    } else if (state == RequestFinalState.expired ||
        state == RequestFinalState.cancelledByPc) {
      _removePending(pending.request);
    }
    _setFinal(key, state, pending.request.expiresAt);
    _notify();
  }

  Future<void> _confirmPendingUpload(
    _PendingUpload pending,
    RequestFinalState finalState, {
    required bool confirmedDecision,
    bool confirmedDelivery = false,
  }) async {
    final key = pending.request.key;
    _pendingUploads.remove(key);
    pending.timer?.cancel();
    _markAnswered(pending.request);
    _pendingResponses.remove(key);
    if (confirmedDecision) {
      _setFinal(key, finalState, pending.request.expiresAt);
    }
    if (confirmedDelivery && finalState == RequestFinalState.approved) {
      await _applyConfirmedDelivery(
        pending.request.mailbox,
        pending.autoKeySent,
      );
    }
    await _persistResolution();
    if (confirmedDelivery && pending.autoNotice != null) {
      await _notifyAutoDelivered(pending.autoNotice!);
    }
    _notify();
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
    required RequestFinalState finalOnSent,
    String? autoKeySent,
    AutoDeliveryNotice? autoNotice,
  }) {
    final key = request.key;
    _requestFinals.remove(key);
    _requestFinalExpiry.remove(key);
    _requestFinalApproving.remove(key);
    final pending = _PendingUpload(
      request: request,
      wire: wire,
      finalOnSent: finalOnSent,
      autoKeySent: autoKeySent,
      autoNotice: autoNotice,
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
          await _confirmPendingUpload(
            pending,
            pending.finalOnSent,
            confirmedDecision: true,
            confirmedDelivery: true,
          );
        case ResponseUploadResult.alreadyAnswered:
          await _confirmPendingUpload(
            pending,
            pending.finalOnSent,
            confirmedDecision: _onlySignedDecision(key, pending.finalOnSent),
          );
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
        await _confirmPendingUpload(
          pending,
          pending.finalOnSent,
          confirmedDecision: _onlySignedDecision(key, pending.finalOnSent),
        );
        return;
      }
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
    required RequestFinalState finalOnSent,
    String? autoKeySent,
    AutoDeliveryNotice? autoNotice,
  }) async {
    Keys keys;
    try {
      keys = await request.pairing.deriveKeys();
    } on ProtocolException {
      return await _finishFirstSendUnconfirmed(request, finalOnSent);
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
          return await _finishConfirmedResponse(
            request,
            finalOnSent,
            autoKeySent: autoKeySent,
            notice: autoNotice,
          );
        case ResponseUploadResult.alreadyAnswered:
          return await _handleFirstSendAlreadyAnswered(request, finalOnSent);
        case ResponseUploadResult.expired:
        case ResponseUploadResult.cancelledByPc:
          return await _finishFirstSendUnconfirmed(request, finalOnSent);
      }
    } on WorkerException catch (error) {
      if (_isUncertainWorkerError(error)) {
        _queuePendingUpload(
          request,
          wire,
          finalOnSent: finalOnSent,
          autoKeySent: autoKeySent,
          autoNotice: autoNotice,
        );
        return const SubmitResult(SubmitOutcome.uncertain);
      }
      if (error.kind == WorkerErrorKind.conflict) {
        return await _handleFirstSendAlreadyAnswered(request, finalOnSent);
      }
      // Cualquier error definitivo después de enviar deja la duda de si llegó.
      return await _finishFirstSendUnconfirmed(request, finalOnSent);
    } catch (_) {
      return await _finishFirstSendUnconfirmed(request, finalOnSent);
    } finally {
      _inFlightKeys.remove(key);
    }
  }

  // ------------------------------------------------------------------
  // Credenciales guardadas (por emparejamiento)
  // ------------------------------------------------------------------

  /// La llave de credenciales solo se crea si todavía no hay ninguna guardada:
  /// crearla con credenciales existentes las dejaría ilegibles para siempre.
  bool get _canCreateCredentialKey => _pairings.every(
    (pairing) =>
        pairing.credentials.isEmpty &&
        pairing.deleted.isEmpty &&
        !pairing.sync.active,
  );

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
      zeroBytes(bytes);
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
  ) => _exclusive(() async {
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
  });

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
        prompt: deviceL10n.promptSaveCredential,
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
      zeroBytes(bytes);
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
    await pruneExpiredAutoRules();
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
    final now = nowSeconds();
    final deleteAutoKey =
        existing.autoRule != null &&
        !pairingBefore.credentials.any(
          (credential) =>
              credential.name != name && _isRuleActive(credential, now),
        );
    final bytes = _validateCredentialValue(value);
    Future<String> encrypt() => security.encryptCredential(
      value: bytes,
      aad: credentialAad(mailbox, name),
      prompt: deviceL10n.promptReplaceCredential,
      createIfMissing: _canCreateCredentialKey,
    );
    List<StoredCredential> replaced(StoredPairing pairing, String cipher) =>
        _mapCredentials(
          pairing,
          {name},
          (credential) => credential.copyWith(
            cipher: cipher,
            savedAt: nowSeconds(),
            type: newType,
            clearLastUsed: true,
            pairs: const <CredentialPair>[],
            clearAutoRule: true,
            share: existing.isShared ? CredentialShare.shared : null,
          ),
        );
    try {
      if (existing.isShared) {
        var cipher = '';
        await _signedSync(
          mailbox: mailbox,
          title: deviceL10n.promptReplaceCredential,
          names: {name},
          prepare: (pairing) async {
            final change = _setChange(name, newType, value);
            cipher = await encrypt();
            return _draft(pairing, [change]);
          },
          apply: (pairing) =>
              pairing.copyWith(credentials: replaced(pairing, cipher)),
        );
        return;
      }
      final cipher = await encrypt();
      await _updatePairing(
        mailbox,
        deleteAutoKey: deleteAutoKey,
        update: (pairing) => pairing.copyWith(
          credentials: replaced(pairing, cipher),
          clearDeliveredAutoKey: deleteAutoKey,
        ),
      );
    } on SecurityException catch (error) {
      if (error.code == 'changed') {
        _flagRepair();
      }
      throw CredentialException(_mappedSecurityError(error));
    } finally {
      zeroBytes(bytes);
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
    StoredPairing retyped(StoredPairing current, CredentialShare share) =>
        current.copyWith(
          credentials: _mapCredentials(current, {
            name,
          }, (item) => item.copyWith(type: type, share: share)),
        );
    if (credential.isShared) {
      await _signedSync(
        mailbox: mailbox,
        title: deviceL10n.promptSyncSend,
        names: {name},
        prepare: (pairing) async => _draft(pairing, [
          await _changeFor(mailbox, credential.copyWith(type: type)),
        ]),
        apply: (current) => retyped(current, CredentialShare.shared),
      );
      return;
    }
    await _storeCredentialUpdate(
      mailbox,
      (current) => retyped(current, CredentialShare.none),
    );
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
    await pruneExpiredAutoRules();
    final pairing = pairingForMailbox(mailbox);
    final credential = pairing?.credentialByName(oldName);
    if (pairing == null || credential == null) {
      throw const CredentialException('missing');
    }
    Future<(String, AutoRule?)> reencrypt() async {
      // Una credencial que llegó del PC se abre antes, con la misma huella.
      await _unseal(mailbox, deviceL10n.promptRenameCredential);
      final current = pairingForMailbox(mailbox)?.credentialByName(oldName);
      if (current == null || current.isSealed) {
        throw const CredentialException('missing');
      }
      final cipher = await security.reencryptCredential(
        ciphertext: current.cipher,
        oldAad: credentialAad(mailbox, oldName),
        newAad: credentialAad(mailbox, newName),
        prompt: deviceL10n.promptRenameCredential,
      );
      final rule = current.autoRule;
      if (rule == null) {
        return (cipher, null);
      }
      final ruleCipher = await security.reencryptAutoRule(
        ciphertext: rule.cipher,
        oldAad: autoRuleAad(mailbox, oldName),
        newAad: autoRuleAad(mailbox, newName),
      );
      return (cipher, AutoRule(expiresAt: rule.expiresAt, cipher: ruleCipher));
    }

    StoredPairing renamed(
      StoredPairing current,
      (String, AutoRule?) result,
      CredentialShare share,
    ) => current.copyWith(
      credentials: _mapCredentials(
        current,
        {oldName},
        (item) => item.copyWith(
          name: newName,
          cipher: result.$1,
          autoRule: result.$2,
          share: share,
        ),
      ),
    );
    try {
      if (credential.isShared) {
        late (String, AutoRule?) result;
        await _signedSync(
          mailbox: mailbox,
          title: deviceL10n.promptRenameCredential,
          names: {oldName, newName},
          prepare: (pairing) async {
            result = await reencrypt();
            return _draft(pairing, [
              SyncChange.delete(oldName),
              await _changeFor(
                mailbox,
                credential.copyWith(name: newName, cipher: result.$1),
              ),
            ]);
          },
          apply: (current) => renamed(current, result, CredentialShare.shared),
        );
        return;
      }
      final result = await reencrypt();
      await _storeCredentialUpdate(
        mailbox,
        (current) => renamed(current, result, CredentialShare.none),
      );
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
  }) => deleteCredentials(mailbox: mailbox, names: {name});

  bool _isRuleActive(StoredCredential credential, int nowSeconds) {
    final rule = credential.autoRule;
    return rule != null && rule.isActiveAt(nowSeconds);
  }

  bool _hasExpiredAutoRules(int nowSeconds) {
    for (final pairing in _pairings) {
      for (final credential in pairing.credentials) {
        final rule = credential.autoRule;
        if (rule != null && !rule.isActiveAt(nowSeconds)) {
          return true;
        }
      }
    }
    return false;
  }

  /// Quita reglas vencidas, sus copias cifradas y `phAuto` si ya no queda
  /// ninguna regla vigente en el emparejamiento.
  Future<void> pruneExpiredAutoRules() {
    final current = _autoRulePruneFuture;
    if (current != null) {
      return current;
    }
    late final Future<void> future;
    future = _doPruneExpiredAutoRules().whenComplete(() {
      if (identical(_autoRulePruneFuture, future)) {
        _autoRulePruneFuture = null;
      }
    });
    _autoRulePruneFuture = future;
    return future;
  }

  Future<void> _doPruneExpiredAutoRules() => _exclusive(() async {
    if (storageBlocked) {
      return;
    }
    final now = nowSeconds();
    if (!_hasExpiredAutoRules(now)) {
      return;
    }
    final previous = _pairings;
    final next = <StoredPairing>[];
    final mailboxesToDeleteKey = <String>{};
    for (final pairing in _pairings) {
      final credentials = <StoredCredential>[];
      var expiring = false;
      var stillActive = false;
      for (final credential in pairing.credentials) {
        final rule = credential.autoRule;
        if (rule != null && !rule.isActiveAt(now)) {
          credentials.add(credential.copyWith(clearAutoRule: true));
          expiring = true;
        } else {
          if (rule != null) {
            stillActive = true;
          }
          credentials.add(credential);
        }
      }
      if (!expiring) {
        next.add(pairing);
        continue;
      }
      var updated = pairing.copyWith(
        credentials: List<StoredCredential>.unmodifiable(credentials),
      );
      if (!stillActive) {
        updated = updated.copyWith(clearDeliveredAutoKey: true);
        mailboxesToDeleteKey.add(pairing.mailbox);
      }
      next.add(updated);
    }
    _pairings = next;
    try {
      await _persist();
    } catch (_) {
      _pairings = previous;
      return;
    }
    for (final mailbox in mailboxesToDeleteKey) {
      try {
        await security.deleteAutoKey(mailbox: mailbox);
      } catch (_) {
        // Sin reglas vigentes no hay respuesta automática posible.
      }
    }
    _notify();
  });

  Future<void> _updatePairing(
    String mailbox, {
    required StoredPairing Function(StoredPairing current) update,
    required bool deleteAutoKey,
  }) => _exclusive(() async {
    final index = _pairings.indexWhere((pairing) => pairing.mailbox == mailbox);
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
    if (deleteAutoKey) {
      try {
        await security.deleteAutoKey(mailbox: mailbox);
      } catch (_) {
        _pairings = previous;
        try {
          await _persist();
        } catch (_) {
          // Se conserva en memoria el estado restaurado.
        }
        _notify();
        throw const CredentialException('keyDeleteFailed');
      }
    }
    _notify();
  });

  AutoRule? autoRuleFor(String mailbox, String name) {
    return pairingForMailbox(mailbox)?.credentialByName(name)?.autoRule;
  }

  bool isAutoRuleActive(String mailbox, String name) {
    final pairing = pairingForMailbox(mailbox);
    if (pairing == null) {
      return false;
    }
    final credential = pairing.credentialByName(name);
    return credential != null && _isRuleActive(credential, nowSeconds());
  }

  Future<void> enableAutoRule({
    required String mailbox,
    required String name,
    int? durationSeconds,
  }) async {
    if (storageBlocked) {
      throw const CredentialException('stateUnavailable');
    }
    if (durationSeconds != null &&
        !autoRuleDurationOptions.contains(durationSeconds)) {
      throw const CredentialException('invalidDuration');
    }
    await pruneExpiredAutoRules();
    final pairing = pairingForMailbox(mailbox);
    final credential = pairing?.credentialByName(name);
    if (pairing == null || credential == null) {
      throw const CredentialException('missing');
    }
    final prompt = deviceL10n.promptAutoDeliver(credential.name);
    final auth = await security.confirmBiometric(prompt: prompt);
    if (!auth.succeeded) {
      final code = auth.errorCode ?? 'error';
      if (code == 'changed') {
        _flagRepair();
      }
      throw CredentialException(_mappedSecurityError(SecurityException(code)));
    }
    // Con la misma huella, lo que llegó del PC sin abrir se abre y se guarda.
    await _unseal(mailbox, prompt);
    final opened = pairingForMailbox(mailbox)?.credentialByName(name);
    if (opened == null || opened.isSealed) {
      throw const CredentialException('missing');
    }
    Uint8List? plain;
    final String autoCipher;
    try {
      try {
        plain = await security.decryptCredential(
          ciphertext: opened.cipher,
          aad: credentialAad(mailbox, name),
          prompt: prompt,
        );
        if (plain.isEmpty) {
          throw const CredentialException('empty');
        }
        autoCipher = await security.encryptAutoRule(
          value: plain,
          aad: autoRuleAad(mailbox, name),
        );
      } on SecurityException catch (error) {
        if (error.code == 'changed') {
          _flagRepair();
        }
        throw CredentialException(_mappedSecurityError(error));
      }
    } finally {
      zeroBytes(plain);
    }
    final now = nowSeconds();
    final expiresAt = durationSeconds == null ? null : now + durationSeconds;
    Uint8List? spki;
    var createdNewKey = false;
    try {
      spki = await security.getAutoKeySpki(mailbox: mailbox);
      if (spki == null) {
        spki = await security.ensureAutoKey(mailbox: mailbox);
        createdNewKey = true;
      }
    } on SecurityException catch (error) {
      if (error.code == 'changed') {
        _flagRepair();
      }
      throw CredentialException(_mappedSecurityError(error));
    }
    if (!isValidP256Spki(spki)) {
      if (createdNewKey) {
        try {
          await security.deleteAutoKey(mailbox: mailbox);
        } catch (_) {
          // Nada que liberar.
        }
      }
      throw const CredentialException('error');
    }
    final spkiB64 = b64Encode(spki);
    final current = pairingForMailbox(mailbox);
    if (current == null) {
      if (createdNewKey) {
        try {
          await security.deleteAutoKey(mailbox: mailbox);
        } catch (_) {
          // Nada que liberar.
        }
      }
      throw const CredentialException('missingPairing');
    }
    final invalidateDelivered =
        createdNewKey ||
        (current.activeDeliveredAutoKey != null &&
            current.activeDeliveredAutoKey != spkiB64);
    try {
      await _updatePairing(
        mailbox,
        deleteAutoKey: false,
        update: (pairing) {
          final credentials = <StoredCredential>[];
          for (final item in pairing.credentials) {
            if (item.name == name) {
              credentials.add(
                item.copyWith(
                  autoRule: AutoRule(expiresAt: expiresAt, cipher: autoCipher),
                ),
              );
            } else {
              credentials.add(item);
            }
          }
          return pairing.copyWith(
            credentials: List<StoredCredential>.unmodifiable(credentials),
            clearDeliveredAutoKey: invalidateDelivered,
          );
        },
      );
    } on CredentialException {
      if (createdNewKey) {
        try {
          await security.deleteAutoKey(mailbox: mailbox);
        } catch (_) {
          // La regla no quedó guardada.
        }
      }
      rethrow;
    }
  }

  Future<void> removeAutoRule({
    required String mailbox,
    required String name,
  }) async {
    if (storageBlocked) {
      throw const CredentialException('stateUnavailable');
    }
    await pruneExpiredAutoRules();
    final pairing = pairingForMailbox(mailbox);
    final credential = pairing?.credentialByName(name);
    if (pairing == null || credential == null) {
      throw const CredentialException('missing');
    }
    if (credential.autoRule == null) {
      return;
    }
    final now = nowSeconds();
    final remainingActive = pairing.credentials.any(
      (item) => item.name != name && _isRuleActive(item, now),
    );
    await _updatePairing(
      mailbox,
      deleteAutoKey: !remainingActive,
      update: (current) {
        final credentials = <StoredCredential>[];
        for (final item in current.credentials) {
          if (item.name == name) {
            credentials.add(item.copyWith(clearAutoRule: true));
          } else {
            credentials.add(item);
          }
        }
        return current.copyWith(
          credentials: List<StoredCredential>.unmodifiable(credentials),
          clearDeliveredAutoKey: !remainingActive,
        );
      },
    );
  }

  Future<void> _invalidateDeliveredAutoKey(String mailbox) =>
      _exclusive(() async {
        final index = _pairings.indexWhere(
          (pairing) => pairing.mailbox == mailbox,
        );
        if (index < 0) {
          return;
        }
        final pairing = _pairings[index];
        if (pairing.activeDeliveredAutoKey == null) {
          return;
        }
        final next = List<StoredPairing>.of(_pairings);
        next[index] = pairing.copyWith(clearDeliveredAutoKey: true);
        _pairings = next;
        try {
          await _persist();
        } catch (_) {
          // En memoria ya quedó invalidada; sin reglas no se responde solo.
        }
        _notify();
      });

  /// Deja en el registro del sistema solo un código corto de por qué no se
  /// entregó sola una solicitud; nunca nombres, valores ni identificadores.
  bool _autoSkip(String reason) {
    if (kDebugMode) {
      debugPrint('countersign auto: $reason');
    }
    return false;
  }

  Future<bool> _tryAutoApprove(PendingRequest pending) async {
    final payload = pending.payload;
    if (payload.v != requestVersionV2) {
      return _autoSkip('r1');
    }
    if (payload.inputs.isEmpty) {
      return _autoSkip('r2');
    }
    if (!payload.inputs.every((input) => input.saved.isNotEmpty)) {
      return _autoSkip('r3');
    }
    if (storageBlocked || _requiresRepair) {
      return _autoSkip('r4');
    }
    final key = pending.key;
    if (_requestFinals.containsKey(key) ||
        isResponsePending(pending.mailbox, pending.id)) {
      return _autoSkip('r5');
    }
    final now = nowSeconds();
    if (now >= pending.expiresAt) {
      return _autoSkip('r6');
    }
    if (_answered.isAnswered(pending.mailbox, pending.id, now)) {
      return _autoSkip('r7');
    }
    if (_hasOppositeSignedDecision(pending, RequestFinalState.approved)) {
      return _autoSkip('r8');
    }
    final pairing = pairingForMailbox(pending.mailbox);
    if (pairing == null) {
      return _autoSkip('r9');
    }
    for (final input in payload.inputs) {
      final credential = pairing.credentialByName(input.saved);
      if (credential == null || !_isRuleActive(credential, now)) {
        return _autoSkip('r10');
      }
      if (input.type == inputTypeText && credential.type != inputTypeText) {
        return _autoSkip('r11');
      }
    }
    final delivered = pairing.activeDeliveredAutoKey;
    if (delivered == null) {
      return _autoSkip('r12');
    }
    Uint8List? currentSpki;
    try {
      currentSpki = await security.getAutoKeySpki(mailbox: pending.mailbox);
    } on SecurityException {
      currentSpki = null;
    }
    if (currentSpki == null) {
      await _invalidateDeliveredAutoKey(pending.mailbox);
      return _autoSkip('r13');
    }
    final currentSpkiB64 = b64Encode(currentSpki);
    if (!constantTimeEquals(utf8Bytes(currentSpkiB64), utf8Bytes(delivered))) {
      await _invalidateDeliveredAutoKey(pending.mailbox);
      return _autoSkip('r14');
    }
    if (!_activeResponses.add(key)) {
      return _autoSkip('r15');
    }
    try {
      final decidedAt = nowSeconds();
      if (decidedAt >= pending.expiresAt) {
        return _autoSkip('r16');
      }
      final currentPairing = pairingForMailbox(pending.mailbox);
      if (currentPairing == null) {
        return _autoSkip('r17');
      }
      final values = <String>[];
      for (final input in payload.inputs) {
        final credential = currentPairing.credentialByName(input.saved);
        if (credential == null) {
          return _autoSkip('r18');
        }
        final rule = credential.autoRule;
        if (rule == null || !rule.isActiveAt(decidedAt)) {
          return _autoSkip('r19');
        }
        if (input.type == inputTypeText && credential.type != inputTypeText) {
          return _autoSkip('r20');
        }
        final Uint8List plain;
        try {
          plain = await security.decryptAutoRule(
            ciphertext: rule.cipher,
            aad: autoRuleAad(pending.mailbox, credential.name),
          );
        } on SecurityException {
          return _autoSkip('r21');
        }
        try {
          if (plain.contains(0)) {
            return _autoSkip('r22');
          }
          final value = _decodeUtf8(plain);
          if (value == null || value.isEmpty) {
            return _autoSkip('r23');
          }
          values.add(value);
        } finally {
          zeroBytes(plain);
        }
      }
      if (_isCancelledByPc(pending)) {
        return _autoSkip('r24');
      }
      if (utf8.encode(jsonEncode(values)).length > maxValuesBytes) {
        return _autoSkip('r25');
      }
      PreparedApproval prepared;
      try {
        prepared = await prepareApproval(
          mailbox: pending.mailbox,
          request: pending.request,
          decidedAt: decidedAt,
          values: values,
          remember: 0,
          autoKey: '',
        );
      } on ProtocolException {
        return _autoSkip('r26');
      }
      if (_isCancelledByPc(pending)) {
        return _autoSkip('r27');
      }
      if (nowSeconds() >= pending.expiresAt) {
        return _autoSkip('r28');
      }
      final signOutcome = await security.signWithAutoKey(
        mailbox: pending.mailbox,
        data: prepared.signingMessage,
      );
      if (!signOutcome.succeeded) {
        return _autoSkip('r29');
      }
      final WireResponse wire;
      try {
        wire = completeApproval(
          prepared,
          signOutcome.signature!,
          alg: algES256A,
        );
      } on ProtocolException {
        return _autoSkip('r30');
      }
      final choices = <_OwnedChoice>[
        for (final input in payload.inputs)
          _OwnedChoice(credentialName: input.saved, typed: null, save: false),
      ];
      final credentialNames = <String>[];
      final seenNames = <String>{};
      for (final input in payload.inputs) {
        if (seenNames.add(input.saved)) {
          credentialNames.add(input.saved);
        }
      }
      final notice = AutoDeliveryNotice(
        mailbox: pending.mailbox,
        requestId: pending.id,
        pcName: pending.pairing.pcName,
        credentialNames: List<String>.unmodifiable(credentialNames),
      );
      _recordSignedDecision(key, RequestFinalState.approved);
      var signedUnsent = true;
      try {
        final persisted = await _persistResponseBeforeSend(
          pending,
          RequestFinalState.approved,
          applyBeforePersist: () => _applyCredentialUsage(
            mailbox: pending.mailbox,
            payload: payload,
            choices: choices,
            pendingSaves: const <_PendingCredentialSave>[],
            decidedAt: decidedAt,
          ),
        );
        if (!persisted) {
          _signedDecisions.remove(key);
          return _autoSkip('r31');
        }
        signedUnsent = false;
        await _upload(
          pending,
          wire,
          finalOnSent: RequestFinalState.approved,
          autoNotice: notice,
        );
        _autoApprovedKeys.add(key);
        return true;
      } finally {
        if (signedUnsent) {
          _signedDecisions.remove(key);
        }
      }
    } finally {
      _activeResponses.remove(key);
    }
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

  void _clearStaleDeliveredBeforeApproval(
    String mailbox,
    String autoKeyField,
    bool hasActiveRules,
  ) {
    if (!hasActiveRules || autoKeyField.isEmpty) {
      return;
    }
    final index = _pairings.indexWhere((pairing) => pairing.mailbox == mailbox);
    if (index < 0) {
      return;
    }
    final pairing = _pairings[index];
    if (pairing.activeDeliveredAutoKey == null ||
        pairing.activeDeliveredAutoKey == autoKeyField) {
      return;
    }
    final updated = List<StoredPairing>.of(_pairings);
    updated[index] = pairing.copyWith(clearDeliveredAutoKey: true);
    _pairings = updated;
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
          // La única firma de esta huella es la de la respuesta: el valor nuevo
          // no se puede mandar a la bóveda del PC hasta la próxima.
          credentials[existingIndex] = record.copyWith(
            share: credentials[existingIndex].isShared
                ? CredentialShare.outdated
                : CredentialShare.none,
          );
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
    int remember = 0,
  }) async {
    var authorized = false;
    var finished = false;
    var signedUnsent = false;
    var reserved = false;
    var autoKeyField = '';
    var hasActiveRulesForApproval = false;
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
        return SubmitResult(
          SubmitOutcome.failed,
          deviceL10n.submitStateUnreadable,
        );
      }
      if (remember < 0 || remember > maxRememberSeconds) {
        return SubmitResult(
          SubmitOutcome.invalidInput,
          deviceL10n.submitRememberInvalid,
        );
      }
      if (remember != 0 &&
          (request.payload.v != requestVersionV2 ||
              request.payload.inputs.every((input) => input.saved.isEmpty))) {
        return SubmitResult(
          SubmitOutcome.invalidInput,
          deviceL10n.submitRememberUnsupported,
        );
      }
      final now = nowSeconds();
      if (now >= request.expiresAt) {
        return const SubmitResult(SubmitOutcome.expired);
      }
      if (isResponsePending(request.mailbox, request.id)) {
        return const SubmitResult(SubmitOutcome.pendingResponse);
      }
      if (_requestFinals.containsKey(request.key)) {
        return const SubmitResult(SubmitOutcome.alreadyAnswered);
      }
      if (_answered.isAnswered(request.mailbox, request.id, now)) {
        return const SubmitResult(SubmitOutcome.alreadyAnswered);
      }
      if (_hasOppositeSignedDecision(request, RequestFinalState.approved)) {
        return SubmitResult(
          SubmitOutcome.failed,
          deviceL10n.submitAlreadySigned,
        );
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
          return SubmitResult(
            SubmitOutcome.invalidInput,
            deviceL10n.submitIncomplete,
          );
        }
        final saveNames = <String, String>{};
        for (var i = 0; i < inputs.length; i++) {
          final input = inputs[i];
          final choice = ownedChoices[i];
          final hasSaved =
              choice.credentialName != null &&
              choice.credentialName!.isNotEmpty;
          final hasTyped = choice.typed != null;
          if (hasSaved == hasTyped) {
            return SubmitResult(
              SubmitOutcome.invalidInput,
              deviceL10n.submitIncomplete,
            );
          }
          if (hasSaved) {
            final pairingForCheck = pairingForMailbox(request.mailbox);
            final credential = pairingForCheck?.credentialByName(
              choice.credentialName!,
            );
            if (credential == null) {
              return SubmitResult(
                SubmitOutcome.invalidInput,
                deviceL10n.submitCredentialMissing,
              );
            }
            if (input.type == inputTypeText &&
                credential.type != inputTypeText) {
              return SubmitResult(
                SubmitOutcome.invalidInput,
                deviceL10n.submitCredentialSecret,
              );
            }
          }
          if (hasTyped) {
            if (choice.typed!.isEmpty) {
              return SubmitResult(
                SubmitOutcome.invalidInput,
                deviceL10n.submitIncomplete,
              );
            }
            if (choice.typed!.contains(0)) {
              return SubmitResult(
                SubmitOutcome.invalidInput,
                deviceL10n.submitInvalidCharacter,
              );
            }
            if (choice.save) {
              final saveName = input.saved;
              if (!isValidCredentialName(saveName)) {
                return SubmitResult(
                  SubmitOutcome.invalidInput,
                  deviceL10n.submitNoSaveName,
                );
              }
              if (saveNames.containsKey(saveName)) {
                return SubmitResult(
                  SubmitOutcome.invalidInput,
                  deviceL10n.submitDuplicateSaveName(saveName),
                );
              }
              saveNames[saveName] = input.name;
            }
          }
        }
      }

      _approvalInProgress = true;
      final prompt = buildApprovalPrompt(request);
      final auth = await security.authorizeApproval(
        title: prompt.title,
        subtitle: prompt.subtitle,
        description: prompt.description,
      );
      if (_isCancelledByPc(request)) {
        return const SubmitResult(SubmitOutcome.cancelledByPc);
      }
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

      var pairing = pairingForMailbox(request.mailbox);
      if (pairing == null) {
        return const SubmitResult(SubmitOutcome.requiresRepair);
      }
      final values = <String>[];
      final pendingSaves = <_PendingCredentialSave>[];
      if (inputs.isNotEmpty) {
        final list = ownedChoices!;
        var anySealed = false;
        for (final choice in list) {
          if (choice.credentialName != null &&
              pairing.credentialByName(choice.credentialName!)?.isSealed ==
                  true) {
            anySealed = true;
          }
        }
        if (anySealed) {
          // Con esta misma huella se abren las que llegaron del PC.
          try {
            await _unsealRaw(request.mailbox, deviceL10n.promptSyncReceive);
          } on SecurityException catch (error) {
            return await _handleCredentialSecurityFailure(error);
          } on ProtocolException {
            return const SubmitResult(SubmitOutcome.failed);
          } on CredentialException {
            return SubmitResult(
              SubmitOutcome.failed,
              deviceL10n.submitStoreFailed,
            );
          }
          pairing = pairingForMailbox(request.mailbox);
          if (pairing == null) {
            return const SubmitResult(SubmitOutcome.requiresRepair);
          }
        }
        for (var i = 0; i < inputs.length; i++) {
          final input = inputs[i];
          final choice = list[i];
          if (choice.credentialName != null) {
            final credential = pairing.credentialByName(choice.credentialName!);
            if (credential == null) {
              return SubmitResult(
                SubmitOutcome.invalidInput,
                deviceL10n.submitCredentialMissing,
              );
            }
            if (input.type == inputTypeText &&
                credential.type != inputTypeText) {
              return SubmitResult(
                SubmitOutcome.invalidInput,
                deviceL10n.submitCredentialSecret,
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
                return SubmitResult(
                  SubmitOutcome.invalidInput,
                  deviceL10n.submitInvalidCharacter,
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
              return SubmitResult(
                SubmitOutcome.invalidInput,
                deviceL10n.submitInvalidCharacter,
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
                  prompt: deviceL10n.promptSaveCredential,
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

      if (_isCancelledByPc(request)) {
        return const SubmitResult(SubmitOutcome.cancelledByPc);
      }
      if (request.payload.v == requestVersionV2) {
        final pairingForAuto = pairingForMailbox(request.mailbox);
        if (pairingForAuto == null) {
          return const SubmitResult(SubmitOutcome.requiresRepair);
        }
        hasActiveRulesForApproval = pairingForAuto.credentials.any(
          (credential) => _isRuleActive(credential, nowSeconds()),
        );
        if (hasActiveRulesForApproval) {
          try {
            final spki = await security.ensureAutoKey(mailbox: request.mailbox);
            if (!isValidP256Spki(spki)) {
              return const SubmitResult(SubmitOutcome.failed);
            }
            autoKeyField = b64Encode(spki);
          } on SecurityException catch (error) {
            return await _handleCredentialSecurityFailure(error);
          }
        }
      }
      PreparedApproval prepared;
      try {
        if (inputs.isNotEmpty) {
          final valuesLength = utf8.encode(jsonEncode(values)).length;
          if (valuesLength > maxValuesBytes) {
            return SubmitResult(
              SubmitOutcome.invalidInput,
              deviceL10n.submitTooLong,
            );
          }
        }
        final decidedAt = nowSeconds();
        prepared = await prepareApproval(
          mailbox: request.mailbox,
          request: request.request,
          decidedAt: decidedAt,
          values: inputs.isEmpty ? null : values,
          remember: request.payload.v == requestVersionV2 ? remember : 0,
          autoKey: request.payload.v == requestVersionV2 ? autoKeyField : '',
        );
        if (_isCancelledByPc(request)) {
          return const SubmitResult(SubmitOutcome.cancelledByPc);
        }
        if (nowSeconds() >= request.expiresAt) {
          return const SubmitResult(SubmitOutcome.expired);
        }
        // Última comprobación antes de firmar: si el PC canceló mientras se
        // abría la huella o se preparaba la respuesta, no se firma nada.
        if (_isCancelledByPc(request)) {
          return const SubmitResult(SubmitOutcome.cancelledByPc);
        }
        _recordSignedDecision(request.key, RequestFinalState.approved);
        signedUnsent = true;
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
        final persisted = await _persistResponseBeforeSend(
          request,
          RequestFinalState.approved,
          applyBeforePersist: () {
            _applyCredentialUsage(
              mailbox: request.mailbox,
              payload: request.payload,
              choices: usageChoices,
              pendingSaves: pendingSaves,
              decidedAt: decidedAt,
            );
            _clearStaleDeliveredBeforeApproval(
              request.mailbox,
              autoKeyField,
              hasActiveRulesForApproval,
            );
          },
        );
        if (!persisted) {
          return SubmitResult(
            SubmitOutcome.failed,
            deviceL10n.submitStoreFailed,
          );
        }
        signedUnsent = false;
        return await _upload(
          request,
          wire,
          finalOnSent: RequestFinalState.approved,
          autoKeySent: request.payload.v == requestVersionV2
              ? autoKeyField
              : null,
        );
      } on ProtocolException {
        return const SubmitResult(SubmitOutcome.failed);
      }
    } finally {
      for (final bytes in decrypted) {
        zeroBytes(bytes);
      }
      for (final bytes in ownedCopies) {
        zeroBytes(bytes);
      }
      if (authorized && !finished) {
        try {
          await security.cancelApproval();
        } catch (_) {
          // No hay firma pendiente.
        }
      }
      if (signedUnsent) {
        // La firma no llegó a salir del teléfono: no cuenta como respuesta.
        _signedDecisions.remove(request.key);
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
      return SubmitResult(
        SubmitOutcome.failed,
        deviceL10n.submitStateUnreadable,
      );
    }
    final now = nowSeconds();
    if (now >= request.expiresAt) {
      return const SubmitResult(SubmitOutcome.expired);
    }
    if (isResponsePending(request.mailbox, request.id)) {
      return const SubmitResult(SubmitOutcome.pendingResponse);
    }
    if (_requestFinals.containsKey(request.key)) {
      return const SubmitResult(SubmitOutcome.alreadyAnswered);
    }
    if (_answered.isAnswered(request.mailbox, request.id, now)) {
      return const SubmitResult(SubmitOutcome.alreadyAnswered);
    }
    if (_hasOppositeSignedDecision(request, RequestFinalState.rejected)) {
      return SubmitResult(SubmitOutcome.failed, deviceL10n.submitAlreadySigned);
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
      if (_isCancelledByPc(request)) {
        return const SubmitResult(SubmitOutcome.cancelledByPc);
      }
      _recordSignedDecision(request.key, RequestFinalState.rejected);
      final persisted = await _persistResponseBeforeSend(
        request,
        RequestFinalState.rejected,
      );
      if (!persisted) {
        _signedDecisions.remove(request.key);
        return SubmitResult(SubmitOutcome.failed, deviceL10n.submitStoreFailed);
      }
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
    unawaited(_openVaultController.close());
    super.dispose();
  }
}
