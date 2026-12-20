import 'dart:async';

import 'package:flutter/foundation.dart';

import '../agent/agent_api.dart';
import '../agent/agent_watch.dart';
import '../agent/models.dart';

/// Estado de la app: refleja lo que dice el agente y guarda solo en memoria
/// las solicitudes pendientes y sus resultados recientes.
class CsignController extends ChangeNotifier {
  CsignController({required this.api, this.watch, this.onPendingArrived}) {
    _watchSubscription = watch?.messages.listen(handleWatchMessage);
  }

  final AgentApi api;
  final AgentWatch? watch;
  StreamSubscription<WatchMessage>? _watchSubscription;

  /// Se llama cuando llega una solicitud nueva (para mostrar la ventana).
  void Function(PendingRequest request)? onPendingArrived;

  /// Se llama cuando una solicitud termina sin que se decidiera aquí
  /// (respondida en el celular, cancelada o vencida) y ya no queda ninguna
  /// pendiente. Sirve para esconder la ventana si se abrió solo por ella.
  void Function(String id)? onAllResolvedElsewhere;

  bool _agentOnline = false;
  AgentStatus _status = const AgentStatus.empty();
  final Map<String, PendingRequest> _requests = <String, PendingRequest>{};
  final Map<String, int> _sequence = <String, int>{};
  final Map<String, String> _outcomes = <String, String>{};
  int _nextSequence = 0;
  String? _activeRequestId;
  List<VaultEntry> _entries = const <VaultEntry>[];
  bool _vaultBusy = false;

  bool get agentOnline => _agentOnline;

  AgentStatus get status => _status;

  bool get vaultOpen => _status.vaultOpen;

  int get remembered => _status.remembered;

  List<VaultEntry> get entries => List<VaultEntry>.unmodifiable(_entries);

  bool get vaultBusy => _vaultBusy;

  PendingRequest? get activeRequest {
    final id = _activeRequestId;
    if (id == null) {
      return null;
    }
    return _requests[id];
  }

  String? outcomeFor(String id) => _outcomes[id];

  PendingRequest? requestById(String id) => _requests[id];

  /// Solicitudes sin resolver, la más reciente primero.
  List<PendingRequest> get pendingRequests {
    final list = _requests.values
        .where((request) => !_outcomes.containsKey(request.id))
        .toList(growable: false);
    list.sort((a, b) {
      final seqA = _sequence[a.id] ?? 0;
      final seqB = _sequence[b.id] ?? 0;
      return seqB.compareTo(seqA);
    });
    return list;
  }

  int get pendingCount => pendingRequests.length;

  void start() {
    watch?.start();
  }

  void handleWatchMessage(WatchMessage message) {
    switch (message) {
      case WatchConnectedEvent():
        if (!_agentOnline) {
          _agentOnline = true;
          notifyListeners();
        }
        unawaited(_refreshStatusQuietly());
      case WatchDisconnectedEvent():
        final hadData =
            _agentOnline || _status.vaultOpen || _status.remembered != 0;
        _agentOnline = false;
        // Si el agente se cayó, su memoria se perdió: falla cerrado.
        _status = const AgentStatus.empty();
        _entries = const <VaultEntry>[];
        if (hadData) {
          notifyListeners();
        }
      case WatchStatusEvent(status: final newStatus):
        _applyStatus(newStatus, loadVault: true);
      case WatchPendingEvent(pending: final pending):
        _onPending(pending);
      case WatchResolvedEvent(id: final id, outcome: final outcome):
        resolveRequest(id, outcome);
      case WatchPingEvent():
        if (!_agentOnline) {
          _agentOnline = true;
          notifyListeners();
        }
    }
  }

  void _onPending(PendingRequest pending) {
    if (_outcomes.containsKey(pending.id)) {
      return;
    }
    final isNew = !_requests.containsKey(pending.id);
    _requests[pending.id] = pending;
    if (!isNew) {
      // El agente reenvía las solicitudes en curso tras cada cambio de
      // estado (p. ej. abrir la bóveda) con fromVault recalculado: solo se
      // actualiza, sin cambiar de solicitud ni traer la ventana al frente.
      notifyListeners();
      return;
    }
    _nextSequence += 1;
    _sequence[pending.id] = _nextSequence;
    _activeRequestId = pending.id;
    notifyListeners();
    onPendingArrived?.call(pending);
  }

  /// Marca una solicitud como resuelta. Es idempotente: gana el primer
  /// resultado (del escritorio, del celular o por vencimiento).
  void resolveRequest(String id, String outcome) {
    if (!resolvedOutcomes.contains(outcome)) {
      return;
    }
    if (_outcomes.containsKey(id)) {
      return;
    }
    if (!_requests.containsKey(id)) {
      return;
    }
    _outcomes[id] = outcome;
    notifyListeners();
    if (_resolvedElsewhere.contains(outcome) && pendingRequests.isEmpty) {
      onAllResolvedElsewhere?.call(id);
    }
  }

  static const Set<String> _resolvedElsewhere = {'cancelled', 'expired'};

  /// Marca como vencidas las solicitudes cuya hora ya pasó, por si el agente
  /// no alcanzó a mandar el evento `resolved`.
  void expireLocal([DateTime? now]) {
    final current = now ?? DateTime.now();
    for (final request in _requests.values.toList(growable: false)) {
      if (_outcomes.containsKey(request.id)) {
        continue;
      }
      if (!request.expires.isAfter(current)) {
        resolveRequest(request.id, 'expired');
      }
    }
  }

  void openRequest(String id) {
    if (!_requests.containsKey(id)) {
      return;
    }
    if (_activeRequestId != id) {
      _activeRequestId = id;
      notifyListeners();
    }
  }

  void closeRequest() {
    if (_activeRequestId != null) {
      _activeRequestId = null;
      notifyListeners();
    }
  }

  void _applyStatus(AgentStatus newStatus, {required bool loadVault}) {
    final wasOpen = _status.vaultOpen;
    _status = newStatus;
    if (!newStatus.vaultOpen) {
      _entries = const <VaultEntry>[];
    }
    notifyListeners();
    if (loadVault && newStatus.vaultOpen && !wasOpen) {
      unawaited(_loadVaultQuietly());
    }
  }

  Future<void> _refreshStatusQuietly() async {
    try {
      await refreshStatus();
    } on Object {
      // Se reintenta con la próxima conexión o la próxima orden.
    }
  }

  Future<void> refreshStatus() async {
    final newStatus = await api.status();
    _applyStatus(newStatus, loadVault: true);
    if (newStatus.vaultOpen) {
      try {
        await _loadVault();
      } on Object {
        _entries = const <VaultEntry>[];
        notifyListeners();
      }
    }
  }

  Future<void> unlock(String pin) async {
    await api.unlock(pin);
    _applyStatus(_status.copyWith(vaultOpen: true), loadVault: false);
    try {
      final newStatus = await api.status();
      _applyStatus(newStatus, loadVault: false);
    } on Object {
      // La bóveda sí se abrió; el próximo evento `status` completará el resto.
    }
    if (_status.vaultOpen) {
      try {
        await _loadVault();
      } on Object {
        _entries = const <VaultEntry>[];
        notifyListeners();
      }
    }
  }

  Future<void> lock() async {
    await api.lock();
    _applyStatus(_status.copyWith(vaultOpen: false), loadVault: false);
    try {
      final newStatus = await api.status();
      _applyStatus(newStatus, loadVault: false);
    } on Object {
      // Mantener el estado local cerrado.
    }
  }

  Future<void> forget() async {
    await api.forget();
    _status = _status.copyWith(remembered: 0, saved: const <String>[]);
    notifyListeners();
    try {
      final newStatus = await api.status();
      _applyStatus(newStatus, loadVault: false);
    } on Object {
      // Ya se reflejó localmente.
    }
  }

  Future<void> createVault(String pin) async {
    await api.vaultCreate(pin);
    try {
      final newStatus = await api.status();
      _applyStatus(newStatus, loadVault: false);
    } on Object {
      // Se intenta abrir enseguida.
    }
    if (!_status.vaultOpen) {
      await unlock(pin);
    } else {
      try {
        await _loadVault();
      } on Object {
        _entries = const <VaultEntry>[];
        notifyListeners();
      }
    }
  }

  Future<void> refreshVault() async {
    await _loadVault();
  }

  Future<void> _loadVaultQuietly() async {
    try {
      await _loadVault();
    } on Object {
      _entries = const <VaultEntry>[];
      notifyListeners();
    }
  }

  Future<void> _loadVault() async {
    _vaultBusy = true;
    notifyListeners();
    try {
      final list = await api.vaultList();
      _entries = list;
    } finally {
      _vaultBusy = false;
      notifyListeners();
    }
  }

  Future<void> addEntry({
    required String name,
    required String type,
    required String value,
  }) async {
    await api.vaultAdd(name: name, type: type, value: value);
    await refreshVault();
  }

  Future<void> removeEntry(String name) async {
    await api.vaultRemove(name);
    await refreshVault();
  }

  Future<void> decide({
    required String id,
    required bool approved,
    required List<String> values,
  }) async {
    await api.guiDecide(id: id, approved: approved, values: values);
    resolveRequest(id, approved ? 'approved' : 'denied');
  }

  @override
  void dispose() {
    _watchSubscription?.cancel();
    final watcher = watch;
    if (watcher != null) {
      unawaited(watcher.dispose());
    }
    super.dispose();
  }
}
