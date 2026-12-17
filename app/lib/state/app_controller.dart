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
  failed,
}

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
  int? _lastConnectedAt;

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
      if (!hadOffline && !hadError) {
        _lastConnectedAt = now;
      }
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
    WireResponse wire, {
    void Function()? applyOnSent,
  }) async {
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
          applyOnSent?.call();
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
  }) async {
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
    required List<ApprovalInputChoice> choices,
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
    final inputs = request.payload.inputs;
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
      if (inputs.isEmpty) {
        if (choices != null && choices.isNotEmpty) {
          return const SubmitResult(SubmitOutcome.invalidInput);
        }
      } else {
        if (choices == null || choices.length != inputs.length) {
          return const SubmitResult(
            SubmitOutcome.invalidInput,
            'Completa todos los campos.',
          );
        }
        for (var i = 0; i < inputs.length; i++) {
          final choice = choices[i];
          final hasSaved =
              choice.credentialName != null &&
              choice.credentialName!.isNotEmpty;
          final hasTyped = choice.typedValue != null;
          if (hasSaved == hasTyped) {
            return const SubmitResult(
              SubmitOutcome.invalidInput,
              'Completa todos los campos.',
            );
          }
          if (hasSaved) {
            final pairingForCheck = pairingForMailbox(request.mailbox);
            if (pairingForCheck == null ||
                pairingForCheck.credentialByName(choice.credentialName!) ==
                    null) {
              return const SubmitResult(
                SubmitOutcome.invalidInput,
                'La credencial ya no está guardada.',
              );
            }
          }
          if (hasTyped) {
            if (choice.typedValue!.isEmpty) {
              return const SubmitResult(
                SubmitOutcome.invalidInput,
                'Completa todos los campos.',
              );
            }
            if (choice.save) {
              final saveName = inputs[i].saved;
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
        final list = choices!;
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
            try {
              final plain = await security.decryptCredential(
                ciphertext: credential.cipher,
                aad: credentialAad(request.mailbox, credential.name),
                prompt: 'Usar ${credential.name}',
              );
              decrypted.add(plain);
              final value = _decodeUtf8(plain);
              if (value == null || value.isEmpty) {
                return const SubmitResult(SubmitOutcome.failed);
              }
              values.add(value);
            } on SecurityException catch (error) {
              return await _handleCredentialSecurityFailure(error);
            }
          } else {
            final bytes = choice.typedValue!;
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
        return await _upload(
          request,
          wire,
          applyOnSent: () => _applyCredentialUsage(
            mailbox: request.mailbox,
            payload: request.payload,
            choices: choices ?? const <ApprovalInputChoice>[],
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
      if (choices != null) {
        for (final choice in choices) {
          final bytes = choice.typedValue;
          if (bytes != null) {
            bytes.fillRange(0, bytes.length, 0);
          }
        }
      }
      if (authorized && !finished) {
        try {
          await security.cancelApproval();
        } catch (_) {
          // No hay firma pendiente.
        }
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
