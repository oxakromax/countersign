import 'dart:async';

import 'package:countersign_desktop/agent/agent_api.dart';
import 'package:countersign_desktop/agent/models.dart';
import 'package:countersign_desktop/agent/pairing.dart';

class FakePairing implements PairingConnection {
  final StreamController<PairingProgress> events =
      StreamController<PairingProgress>();
  final List<String> codes = <String>[];
  bool closed = false;

  @override
  Stream<PairingProgress> get progress => events.stream;

  @override
  void sendCode(String code) => codes.add(code);

  @override
  Future<void> close() async {
    closed = true;
  }
}

class FakeAgentApi implements AgentApi {
  AgentStatus statusValue = const AgentStatus.empty();
  List<VaultEntry> entries = <VaultEntry>[];

  Object? statusError;
  Object? unlockError;
  Object? lockError;
  Object? forgetError;
  Object? vaultCreateError;
  Object? vaultListError;
  Object? vaultAddError;
  Object? vaultRemoveError;
  Object? decideError;
  Object? pairError;
  final List<FakePairing> pairings = <FakePairing>[];

  final List<String> calls = <String>[];
  String? lastPin;
  String? lastName;
  String? lastType;
  String? lastValue;
  List<String>? lastRemoved;
  List<String>? lastSent;
  Object? syncError;
  String? lastDecideId;
  bool? lastApproved;
  List<String>? lastValues;

  @override
  Future<AgentStatus> status() async {
    calls.add('status');
    final error = statusError;
    if (error != null) {
      throw error;
    }
    return statusValue;
  }

  @override
  Future<void> unlock(String pin) async {
    calls.add('unlock');
    lastPin = pin;
    final error = unlockError;
    if (error != null) {
      throw error;
    }
    statusValue = statusValue.copyWith(vaultOpen: true);
  }

  @override
  Future<void> lock() async {
    calls.add('lock');
    final error = lockError;
    if (error != null) {
      throw error;
    }
    statusValue = statusValue.copyWith(vaultOpen: false);
  }

  @override
  Future<void> forget() async {
    calls.add('forget');
    final error = forgetError;
    if (error != null) {
      throw error;
    }
    statusValue = statusValue.copyWith(remembered: 0, saved: const <String>[]);
  }

  @override
  Future<void> vaultCreate(String pin) async {
    calls.add('vault_create');
    lastPin = pin;
    final error = vaultCreateError;
    if (error != null) {
      throw error;
    }
  }

  @override
  Future<List<VaultEntry>> vaultList() async {
    calls.add('vault_list');
    final error = vaultListError;
    if (error != null) {
      throw error;
    }
    return List<VaultEntry>.of(entries);
  }

  @override
  Future<void> vaultAdd({
    required String name,
    required String type,
    required String value,
  }) async {
    calls.add('vault_add');
    lastName = name;
    lastType = type;
    lastValue = value;
    final error = vaultAddError;
    if (error != null) {
      throw error;
    }
    entries = <VaultEntry>[...entries, VaultEntry(name: name, type: type)];
  }

  @override
  Future<void> vaultSend(List<String> names) async {
    calls.add('vault_send');
    lastSent = names;
  }

  @override
  Future<void> sync({bool auto = false}) async {
    calls.add(auto ? 'sync_auto' : 'sync');
    final error = syncError;
    if (error != null) {
      throw error;
    }
  }

  @override
  Future<void> vaultRemove(List<String> names) async {
    calls.add('vault_remove');
    lastRemoved = names;
    final error = vaultRemoveError;
    if (error != null) {
      throw error;
    }
    entries = entries.where((entry) => !names.contains(entry.name)).toList();
  }

  @override
  Future<void> guiDecide({
    required String id,
    required bool approved,
    required List<String> values,
  }) async {
    calls.add('gui_decide');
    lastDecideId = id;
    lastApproved = approved;
    lastValues = List<String>.of(values);
    final error = decideError;
    if (error != null) {
      throw error;
    }
  }

  @override
  Future<PairingConnection> pair() async {
    calls.add('pair');
    final error = pairError;
    if (error != null) {
      throw error;
    }
    final pairing = FakePairing();
    pairings.add(pairing);
    return pairing;
  }
}
