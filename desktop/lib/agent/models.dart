/// Modelos y validación estricta del protocolo local con `csign agente`.
///
/// Nunca se muestra ni se registra el contenido crudo de una respuesta que no
/// cumpla el formato: se convierte en [AgentException] con el código
/// `malformed`.
library;

const String inputTypeSecret = 'secret';
const String inputTypeText = 'text';

const Set<String> resolvedOutcomes = <String>{
  'approved',
  'denied',
  'cancelled',
  'expired',
};

final RegExp _errorCodePattern = RegExp(r'^[a-z][a-z0-9_]{0,63}$');
final RegExp _inputNamePattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_]{0,63}$');
final RegExp _savedNamePattern = RegExp(r'^[a-z0-9][a-z0-9._-]{0,63}$');

class AgentException implements Exception {
  const AgentException(this.code);

  /// Código corto del agente o uno de `offline` / `malformed`.
  final String code;

  @override
  String toString() => 'AgentException($code)';
}

/// Sincronización de la bóveda con el celular.
class SyncStatus {
  const SyncStatus({required this.state, this.pending = 0});

  /// El celular todavía no acepta la sincronización.
  static const String waiting = 'waiting';
  static const String syncing = 'syncing';
  static const String ok = 'ok';
  static const String error = 'error';

  final String state;

  /// Cambios que al celular aún le faltan.
  final int pending;

  bool get active => state != waiting;

  factory SyncStatus.fromJson(Object? json) {
    final map = _asMap(json);
    final state = map['state'];
    final pending = map['pending'] ?? 0;
    if (!const {waiting, syncing, ok, error}.contains(state)) {
      throw const FormatException('sync.state');
    }
    if (pending is! int || pending < 0) {
      throw const FormatException('sync.pending');
    }
    return SyncStatus(state: state as String, pending: pending);
  }
}

class AgentStatus {
  const AgentStatus({
    required this.vaultOpen,
    required this.remembered,
    required this.saved,
    this.paired,
    this.phone = '',
    this.sync,
  });

  const AgentStatus.empty()
    : vaultOpen = false,
      remembered = 0,
      saved = const <String>[],
      paired = null,
      phone = '',
      sync = null;

  final bool vaultOpen;
  final int remembered;
  final List<String> saved;

  /// `null` mientras no se sabe: agente caído o anterior a este dato.
  final bool? paired;
  final String phone;

  /// `null` con la bóveda cerrada, sin celular o con un agente anterior.
  final SyncStatus? sync;

  AgentStatus copyWith({
    bool? vaultOpen,
    int? remembered,
    List<String>? saved,
  }) {
    return AgentStatus(
      vaultOpen: vaultOpen ?? this.vaultOpen,
      remembered: remembered ?? this.remembered,
      saved: saved ?? this.saved,
      paired: paired,
      phone: phone,
      sync: (vaultOpen ?? this.vaultOpen) ? sync : null,
    );
  }

  factory AgentStatus.fromJson(Object? json) {
    final map = _asMap(json);
    final vaultOpen = map['vaultOpen'];
    final remembered = map['remembered'];
    final saved = map['saved'];
    final paired = map['paired'];
    final phone = map['phone'];
    if (vaultOpen is! bool) {
      throw const FormatException('status.vaultOpen');
    }
    if (remembered is! int || remembered < 0) {
      throw const FormatException('status.remembered');
    }
    if (saved is! List) {
      throw const FormatException('status.saved');
    }
    if (paired is! bool?) {
      throw const FormatException('status.paired');
    }
    if (phone is! String?) {
      throw const FormatException('status.phone');
    }
    final names = <String>[];
    for (final item in saved) {
      if (item is! String) {
        throw const FormatException('status.saved[]');
      }
      names.add(item);
    }
    return AgentStatus(
      vaultOpen: vaultOpen,
      remembered: remembered,
      saved: List<String>.unmodifiable(names),
      paired: paired,
      phone: phone ?? '',
      sync: map['sync'] == null ? null : SyncStatus.fromJson(map['sync']),
    );
  }
}

class VaultEntry {
  const VaultEntry({required this.name, required this.type, this.sync = ''});

  final String name;
  final String type;

  /// `sent` si el celular ya la recibió, `skip` si no se puede enviar (vacía
  /// o muy larga) y vacío si todavía falta.
  final String sync;

  bool get onPhone => sync == 'sent';

  bool get canSend => sync != 'skip';

  bool get isSecret => type == inputTypeSecret;

  factory VaultEntry.fromJson(Object? json) {
    final map = _asMap(json);
    final name = map['name'];
    final type = map['type'];
    if (name is! String || !_savedNamePattern.hasMatch(name)) {
      throw const FormatException('entry.name');
    }
    if (type != inputTypeSecret && type != inputTypeText) {
      throw const FormatException('entry.type');
    }
    final sync = map['sync'] ?? '';
    if (!const {'', 'sent', 'skip'}.contains(sync)) {
      throw const FormatException('entry.sync');
    }
    return VaultEntry(name: name, type: type as String, sync: sync as String);
  }
}

class PendingInput {
  const PendingInput({
    required this.name,
    required this.label,
    required this.type,
    required this.saved,
    required this.fromVault,
  });

  final String name;
  final String label;
  final String type;
  final String saved;
  final bool fromVault;

  bool get isSecret => type == inputTypeSecret;

  /// Nombre visible de la credencial de la bóveda cuando [fromVault] es true.
  String get vaultEntryName => saved.isNotEmpty ? saved : name;

  factory PendingInput.fromJson(Object? json) {
    final map = _asMap(json);
    final name = map['name'];
    final label = map['label'];
    final type = map['type'];
    final saved = map['saved'];
    final fromVault = map['fromVault'];
    if (name is! String || !_inputNamePattern.hasMatch(name)) {
      throw const FormatException('input.name');
    }
    if (label is! String) {
      throw const FormatException('input.label');
    }
    if (type != inputTypeSecret && type != inputTypeText) {
      throw const FormatException('input.type');
    }
    if (saved is! String ||
        (saved.isNotEmpty && !_savedNamePattern.hasMatch(saved))) {
      throw const FormatException('input.saved');
    }
    if (fromVault is! bool) {
      throw const FormatException('input.fromVault');
    }
    return PendingInput(
      name: name,
      label: label,
      type: type as String,
      saved: saved,
      fromVault: fromVault,
    );
  }
}

class PendingRequest {
  const PendingRequest({
    required this.id,
    required this.reason,
    required this.requester,
    required this.command,
    required this.cwd,
    required this.inputs,
    required this.expires,
  });

  final String id;
  final String reason;
  final String requester;
  final List<String> command;
  final String cwd;
  final List<PendingInput> inputs;
  final DateTime expires;

  factory PendingRequest.fromJson(Object? json) {
    final map = _asMap(json);
    final id = map['id'];
    final reason = map['reason'];
    final requester = map['requester'];
    final command = map['command'];
    final cwd = map['cwd'];
    final inputs = map['inputs'];
    final expiresRaw = map['expires'];
    if (id is! String || id.isEmpty) {
      throw const FormatException('pending.id');
    }
    if (reason is! String) {
      throw const FormatException('pending.reason');
    }
    if (requester is! String) {
      throw const FormatException('pending.requester');
    }
    if (command is! List) {
      throw const FormatException('pending.command');
    }
    final args = <String>[];
    for (final arg in command) {
      if (arg is! String) {
        throw const FormatException('pending.command[]');
      }
      args.add(arg);
    }
    if (cwd is! String) {
      throw const FormatException('pending.cwd');
    }
    if (inputs is! List) {
      throw const FormatException('pending.inputs');
    }
    final parsedInputs = <PendingInput>[];
    for (final input in inputs) {
      parsedInputs.add(PendingInput.fromJson(input));
    }
    if (expiresRaw is! String) {
      throw const FormatException('pending.expires');
    }
    final expires = DateTime.tryParse(expiresRaw);
    if (expires == null) {
      throw const FormatException('pending.expires');
    }
    return PendingRequest(
      id: id,
      reason: reason,
      requester: requester,
      command: List<String>.unmodifiable(args),
      cwd: cwd,
      inputs: List<PendingInput>.unmodifiable(parsedInputs),
      expires: expires.toUtc(),
    );
  }
}

sealed class WatchMessage {
  const WatchMessage();
}

final class WatchConnectedEvent extends WatchMessage {
  const WatchConnectedEvent();
}

final class WatchDisconnectedEvent extends WatchMessage {
  const WatchDisconnectedEvent();
}

final class WatchStatusEvent extends WatchMessage {
  const WatchStatusEvent(this.status);

  final AgentStatus status;
}

final class WatchPendingEvent extends WatchMessage {
  const WatchPendingEvent(this.pending);

  final PendingRequest pending;
}

final class WatchResolvedEvent extends WatchMessage {
  const WatchResolvedEvent({required this.id, required this.outcome});

  final String id;
  final String outcome;
}

final class WatchPingEvent extends WatchMessage {
  const WatchPingEvent();
}

/// Devuelve `null` si la línea no es un evento válido. Nunca lanza ni expone
/// el contenido recibido.
WatchMessage? parseWatchEvent(Object? json) {
  try {
    final map = _asMap(json);
    final event = map['event'];
    switch (event) {
      case 'status':
        return WatchStatusEvent(AgentStatus.fromJson(map['status']));
      case 'pending':
        return WatchPendingEvent(PendingRequest.fromJson(map['pending']));
      case 'resolved':
        final id = map['id'];
        final outcome = map['outcome'];
        if (id is! String || id.isEmpty) {
          return null;
        }
        if (outcome is! String || !resolvedOutcomes.contains(outcome)) {
          return null;
        }
        return WatchResolvedEvent(id: id, outcome: outcome);
      case 'ping':
        return const WatchPingEvent();
      default:
        return null;
    }
  } on Object {
    return null;
  }
}

Map<String, dynamic> _asMap(Object? value) {
  if (value is Map<String, dynamic>) {
    return value;
  }
  if (value is Map) {
    final result = <String, dynamic>{};
    for (final entry in value.entries) {
      if (entry.key is! String) {
        throw const FormatException('map.key');
      }
      result[entry.key as String] = entry.value;
    }
    return result;
  }
  throw const FormatException('map');
}

/// Valida el código de error que devuelve el agente. Si no cumple, se trata
/// como respuesta malformada.
String parseErrorCode(Object? raw) {
  if (raw is! String || !_errorCodePattern.hasMatch(raw)) {
    return 'malformed';
  }
  return raw;
}

/// Traduce una respuesta JSON del agente a un mapa cuando `ok` es true.
Map<String, dynamic> parseOkResponse(Object? json) {
  final map = _asMap(json);
  final ok = map['ok'];
  if (ok == true) {
    return map;
  }
  if (ok == false) {
    throw AgentException(parseErrorCode(map['error']));
  }
  throw const AgentException('malformed');
}
