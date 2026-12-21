import 'dart:convert';
import 'dart:typed_data';

import '../protocol/protocol.dart';
import 'vault_sync_state.dart';

export 'vault_sync_state.dart';

class CredentialPair {
  const CredentialPair({required this.program, required this.field});

  final String program;
  final String field;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'program': program,
    'field': field,
  };

  static CredentialPair fromJson(Map<String, dynamic> map) {
    final program = map['program'];
    final field = map['field'];
    if (program is! String || field is! String) {
      throw const ProtocolException();
    }
    return CredentialPair(program: program, field: field);
  }
}

class AutoRule {
  const AutoRule({required this.expiresAt, required this.cipher});

  /// Vencimiento en segundos Unix. `null` significa «hasta que la quite».
  final int? expiresAt;

  /// Copia del valor cifrada con la clave de reglas sin biometría.
  final String cipher;

  bool isActiveAt(int nowSeconds) =>
      expiresAt == null || nowSeconds < expiresAt!;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'expiresAt': expiresAt,
    'cipher': cipher,
  };

  static AutoRule fromJson(Map<String, dynamic> map) {
    final expiresAt = map['expiresAt'];
    final cipher = map['cipher'];
    if ((expiresAt != null && expiresAt is! int) ||
        (expiresAt is int && expiresAt <= 0) ||
        cipher is! String ||
        cipher.isEmpty) {
      throw const ProtocolException();
    }
    return AutoRule(expiresAt: expiresAt as int?, cipher: cipher);
  }
}

class StoredCredential {
  const StoredCredential({
    required this.name,
    required this.cipher,
    required this.savedAt,
    this.type = inputTypeSecret,
    this.lastUsedAt,
    this.lastUsedProgram,
    this.pairs = const <CredentialPair>[],
    this.autoRule,
    this.share = CredentialShare.none,
    this.sealedSeq,
    this.localSeq,
  });

  final String name;

  /// Valor cifrado con la llave de credenciales (que exige huella). Vacío en
  /// una credencial sellada.
  final String cipher;
  final int savedAt;
  final String type;
  final int? lastUsedAt;
  final String? lastUsedProgram;
  final List<CredentialPair> pairs;
  final AutoRule? autoRule;
  final CredentialShare share;

  /// Credencial que llegó del PC y todavía no se abrió con la huella: su valor
  /// sigue en el mensaje `seq` de `PairingSync.sealed`, cifrado a la clave del
  /// celular, y no hay [cipher].
  final int? sealedSeq;

  /// `seq` del último mensaje del celular que firmó un `set` de este nombre.
  /// Sirve para saber si el PC ya lo había visto cuando mandó el suyo. Un valor
  /// del PC lo borra.
  final int? localSeq;

  bool get isSealed => sealedSeq != null;

  /// La bóveda del PC también la tiene: los borrados se propagan.
  bool get isShared => share != CredentialShare.none;

  /// Guarda el mismo valor que [other], sea cifrado o sellado.
  bool hasSameValue(StoredCredential other) =>
      cipher == other.cipher && sealedSeq == other.sealedSeq;

  bool hasPair(String program, String field) {
    return pairs.any((pair) => pair.program == program && pair.field == field);
  }

  StoredCredential copyWith({
    String? name,
    String? cipher,
    int? savedAt,
    String? type,
    int? lastUsedAt,
    bool clearLastUsed = false,
    String? lastUsedProgram,
    List<CredentialPair>? pairs,
    AutoRule? autoRule,
    bool clearAutoRule = false,
    CredentialShare? share,
    int? localSeq,
  }) {
    return StoredCredential(
      name: name ?? this.name,
      cipher: cipher ?? this.cipher,
      // Un valor cifrado nuevo reemplaza al sellado.
      sealedSeq: cipher != null ? null : sealedSeq,
      savedAt: savedAt ?? this.savedAt,
      type: type ?? this.type,
      lastUsedAt: clearLastUsed ? null : (lastUsedAt ?? this.lastUsedAt),
      lastUsedProgram: clearLastUsed
          ? null
          : (lastUsedProgram ?? this.lastUsedProgram),
      pairs: pairs ?? this.pairs,
      autoRule: clearAutoRule ? null : (autoRule ?? this.autoRule),
      share: share ?? this.share,
      localSeq: localSeq ?? this.localSeq,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'name': name,
    'cipher': cipher,
    if (isSealed) 'sealed': sealedSeq,
    'savedAt': savedAt,
    'type': type,
    'lastUsedAt': lastUsedAt,
    'lastUsedProgram': lastUsedProgram,
    'pairs': pairs.map((pair) => pair.toJson()).toList(),
    if (autoRule != null) 'autoRule': autoRule!.toJson(),
    if (isShared) 'share': share.name,
    if (localSeq != null) 'localSeq': localSeq,
  };

  static StoredCredential fromJson(Map<String, dynamic> map) {
    final name = map['name'];
    final cipher = map['cipher'];
    final savedAt = map['savedAt'];
    final rawType = map['type'];
    final type = rawType ?? inputTypeSecret;
    final lastUsedAt = map['lastUsedAt'];
    final lastUsedProgram = map['lastUsedProgram'];
    final rawPairs = map['pairs'];
    final rawAutoRule = map['autoRule'];
    final sealed = map['sealed'];
    final localSeq = map['localSeq'];
    if (name is! String ||
        !isValidCredentialName(name) ||
        cipher is! String ||
        (localSeq != null && (localSeq is! int || localSeq <= 0)) ||
        (localSeq != null && sealed != null) ||
        (sealed == null ? cipher.isEmpty : cipher.isNotEmpty) ||
        (sealed != null && (sealed is! int || sealed <= 0)) ||
        (sealed != null && map['autoRule'] != null) ||
        savedAt is! int ||
        (type != inputTypeSecret && type != inputTypeText) ||
        (lastUsedAt != null && lastUsedAt is! int) ||
        (lastUsedProgram != null && lastUsedProgram is! String) ||
        rawPairs is! List) {
      throw const ProtocolException();
    }
    final pairs = <CredentialPair>[];
    final seen = <String>{};
    for (final item in rawPairs) {
      if (item is! Map) {
        throw const ProtocolException();
      }
      final itemMap = <String, dynamic>{};
      for (final entry in item.entries) {
        if (entry.key is! String) {
          throw const ProtocolException();
        }
        itemMap[entry.key as String] = entry.value;
      }
      final pair = CredentialPair.fromJson(itemMap);
      if (seen.add('${pair.program}\u0000${pair.field}')) {
        pairs.add(pair);
      }
    }
    AutoRule? autoRule;
    if (rawAutoRule != null) {
      if (rawAutoRule is! Map) {
        throw const ProtocolException();
      }
      final ruleMap = <String, dynamic>{};
      for (final entry in rawAutoRule.entries) {
        if (entry.key is! String) {
          throw const ProtocolException();
        }
        ruleMap[entry.key as String] = entry.value;
      }
      autoRule = AutoRule.fromJson(ruleMap);
    }
    return StoredCredential(
      name: name,
      cipher: cipher,
      savedAt: savedAt,
      type: type as String,
      lastUsedAt: lastUsedAt as int?,
      lastUsedProgram: lastUsedProgram as String?,
      pairs: List<CredentialPair>.unmodifiable(pairs),
      autoRule: autoRule,
      share: CredentialShare.fromJson(map['share']),
      sealedSeq: sealed as int?,
      localSeq: localSeq as int?,
    );
  }
}

class StoredPairing {
  const StoredPairing({
    required this.mailbox,
    required this.workerUrl,
    required this.pcName,
    required this.pcSigPub,
    required this.root,
    this.credentials = const <StoredCredential>[],
    this.deliveredAutoKey,
    this.sync = const PairingSync(),
    this.deleted = const <DeletedCredential>[],
  });

  final String mailbox;
  final String workerUrl;
  final String pcName;
  final String pcSigPub;
  final String root;
  final List<StoredCredential> credentials;

  /// SPKI b64 de `phAuto` que el Worker confirmó con 204. `null` si no hay.
  final String? deliveredAutoKey;

  /// Sincronización con la bóveda de este PC.
  final PairingSync sync;

  /// Credenciales borradas desde el PC que todavía se pueden recuperar.
  final List<DeletedCredential> deleted;

  String? get activeDeliveredAutoKey {
    final value = deliveredAutoKey;
    return (value == null || value.isEmpty) ? null : value;
  }

  Uri get baseUrl => Uri.parse(workerUrl);

  Uint8List get pcSigPubBytes => b64Decode(pcSigPub);

  Future<Keys> deriveKeys() {
    return deriveKeysFromRoot(b64Decode(root), mailbox);
  }

  StoredCredential? credentialByName(String name) {
    for (final credential in credentials) {
      if (credential.name == name) {
        return credential;
      }
    }
    return null;
  }

  StoredPairing copyWith({
    List<StoredCredential>? credentials,
    String? deliveredAutoKey,
    bool clearDeliveredAutoKey = false,
    PairingSync? sync,
    List<DeletedCredential>? deleted,
  }) {
    final nextCredentials = credentials ?? this.credentials;
    final nextDeleted = deleted ?? this.deleted;
    var nextSync = sync ?? this.sync;
    // Un mensaje sellado solo se guarda mientras algo lo cite.
    final used = <int>{
      for (final item in nextCredentials) ?item.sealedSeq,
      for (final item in nextDeleted) ?item.sealedSeq,
    };
    if (nextSync.sealed.any((message) => !used.contains(message.seq))) {
      nextSync = nextSync.copyWith(
        sealed: List<SyncMessage>.unmodifiable(
          nextSync.sealed.where((message) => used.contains(message.seq)),
        ),
      );
    }
    return StoredPairing(
      mailbox: mailbox,
      workerUrl: workerUrl,
      pcName: pcName,
      pcSigPub: pcSigPub,
      root: root,
      credentials: nextCredentials,
      deliveredAutoKey: clearDeliveredAutoKey
          ? null
          : (deliveredAutoKey ?? this.deliveredAutoKey),
      sync: nextSync,
      deleted: nextDeleted,
    );
  }

  /// Aplica los `set` de un mensaje del PC ya verificado: cada uno queda como
  /// credencial compartida y sellada, sin huella ni elección. Gana el cambio del
  /// PC; si pisa un valor del celular que el PC no tenía (uno propio con ese
  /// nombre o uno compartido que se cambió aquí), el valor anterior pasa a la
  /// papelera de [deleted] por 30 días y no se pierde.
  StoredPairing withSealed(
    SyncMessage message,
    Iterable<SyncOp> sets,
    int now, {
    int seen = 0,
  }) {
    final nextCredentials = List<StoredCredential>.of(credentials);
    var nextDeleted = List<DeletedCredential>.of(deleted);
    var any = false;
    for (final op in sets) {
      final index = nextCredentials.indexWhere((item) => item.name == op.name);
      if (index >= 0) {
        final old = nextCredentials[index];
        // Un valor compartido que se cambió aquí y el PC aún no había visto
        // (`localSeq > seen`) tampoco se pierde: el PC no lo aceptó.
        final unseenHere =
            old.share == CredentialShare.shared &&
            old.localSeq != null &&
            old.localSeq! > seen;
        if (!old.isSealed &&
            (old.share != CredentialShare.shared || unseenHere)) {
          nextDeleted = [
            ...nextDeleted.where((item) => item.name != op.name),
            DeletedCredential(
              name: old.name,
              cipher: old.cipher,
              type: old.type,
              deletedAt: now,
            ),
          ];
        }
      }
      final record = StoredCredential(
        name: op.name,
        cipher: '',
        savedAt: now,
        type: op.type,
        share: CredentialShare.shared,
        sealedSeq: message.seq,
      );
      if (index < 0) {
        nextCredentials.add(record);
      } else {
        nextCredentials[index] = record;
      }
      any = true;
    }
    if (!any) {
      return this;
    }
    return copyWith(
      credentials: List<StoredCredential>.unmodifiable(nextCredentials),
      deleted: List<DeletedCredential>.unmodifiable(nextDeleted),
      sync: sync.copyWith(
        sealed: List<SyncMessage>.unmodifiable([
          ...sync.sealed.where((item) => item.seq != message.seq),
          message,
        ]),
      ),
    );
  }

  /// Pasa a credenciales selladas lo que 1.3.0 dejaba esperando la huella.
  StoredPairing withLegacyIncomingSealed(int now) {
    if (sync.legacyIncoming.isEmpty) {
      return this;
    }
    final items = List<IncomingSync>.of(sync.legacyIncoming)
      ..sort((a, b) => a.message.seq.compareTo(b.message.seq));
    var next = copyWith(sync: sync.copyWith());
    for (final item in items) {
      next = next.withSealed(item.message, item.pending, now);
    }
    return next;
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'mailbox': mailbox,
    'workerUrl': workerUrl,
    'pcName': pcName,
    'pcSigPub': pcSigPub,
    'root': root,
    'credentials': credentials
        .map((credential) => credential.toJson())
        .toList(),
    if (activeDeliveredAutoKey != null)
      'deliveredAutoKey': activeDeliveredAutoKey,
    'sync': sync.toJson(),
    if (deleted.isNotEmpty)
      'deleted': deleted.map((item) => item.toJson()).toList(),
  };

  static StoredPairing fromJson(Map<String, dynamic> map) {
    final mailbox = map['mailbox'];
    final workerUrl = map['workerUrl'];
    final pcName = map['pcName'];
    final pcSigPub = map['pcSigPub'];
    final root = map['root'];
    final rawCredentials = map['credentials'] ?? <dynamic>[];
    final rawDeliveredAutoKey = map['deliveredAutoKey'];
    if (mailbox is! String ||
        workerUrl is! String ||
        pcName is! String ||
        !isValidDeviceName(pcName) ||
        pcSigPub is! String ||
        root is! String ||
        rawCredentials is! List ||
        (rawDeliveredAutoKey != null && rawDeliveredAutoKey is! String)) {
      throw const ProtocolException();
    }
    String? deliveredAutoKey;
    if (rawDeliveredAutoKey is String && rawDeliveredAutoKey.isNotEmpty) {
      if (!isValidP256SpkiB64(rawDeliveredAutoKey)) {
        throw const ProtocolException();
      }
      deliveredAutoKey = rawDeliveredAutoKey;
    }
    if (b64Decode(mailbox).length != 16 ||
        b64Decode(pcSigPub).length != 32 ||
        b64Decode(root).length != 32) {
      throw const ProtocolException();
    }
    final uri = Uri.tryParse(workerUrl);
    if (uri == null || uri.host.isEmpty) {
      throw const ProtocolException();
    }
    final credentials = <StoredCredential>[];
    final names = <String>{};
    for (final item in rawCredentials) {
      if (item is! Map) {
        throw const ProtocolException();
      }
      final itemMap = <String, dynamic>{};
      for (final entry in item.entries) {
        if (entry.key is! String) {
          throw const ProtocolException();
        }
        itemMap[entry.key as String] = entry.value;
      }
      final credential = StoredCredential.fromJson(itemMap);
      if (!names.add(credential.name)) {
        throw const ProtocolException();
      }
      credentials.add(credential);
    }
    final sync = PairingSync.fromJson(map['sync']);
    final deleted = deletedCredentialsFromJson(map['deleted']);
    final sealedSeqs = <int>{};
    for (final message in sync.sealed) {
      if (!sealedSeqs.add(message.seq)) {
        throw const ProtocolException();
      }
    }
    // Una credencial sellada sin su mensaje no se podría abrir nunca.
    for (final seq in <int?>[
      for (final item in credentials) item.sealedSeq,
      for (final item in deleted) item.sealedSeq,
    ]) {
      if (seq != null && !sealedSeqs.contains(seq)) {
        throw const ProtocolException();
      }
    }
    return StoredPairing(
      mailbox: mailbox,
      workerUrl: workerUrl,
      pcName: pcName,
      pcSigPub: pcSigPub,
      root: root,
      credentials: List<StoredCredential>.unmodifiable(credentials),
      deliveredAutoKey: deliveredAutoKey,
      sync: sync,
      deleted: deleted,
    );
  }
}

/// Emparejamiento ya derivado (R y código verificados) pero aún sin confirmar
/// por el PC. Conserva pairToken solo para comprobar o borrar antes de confirmar.
class PendingPairing {
  const PendingPairing({
    required this.mailbox,
    required this.workerUrl,
    required this.pcName,
    required this.pcSigPub,
    required this.root,
    required this.pairToken,
    required this.createdAt,
  });

  final String mailbox;
  final String workerUrl;
  final String pcName;
  final String pcSigPub;
  final String root;
  final String pairToken;

  /// Hora en segundos en que se inició el intento; a los 5 minutos venció.
  final int createdAt;

  Uri get baseUrl => Uri.parse(workerUrl);

  Future<Keys> deriveKeys() {
    return deriveKeysFromRoot(b64Decode(root), mailbox);
  }

  StoredPairing confirm() {
    return StoredPairing(
      mailbox: mailbox,
      workerUrl: workerUrl,
      pcName: pcName,
      pcSigPub: pcSigPub,
      root: root,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'mailbox': mailbox,
    'workerUrl': workerUrl,
    'pcName': pcName,
    'pcSigPub': pcSigPub,
    'root': root,
    'pairToken': pairToken,
    'createdAt': createdAt,
  };

  static PendingPairing fromJson(Map<String, dynamic> map) {
    final mailbox = map['mailbox'];
    final workerUrl = map['workerUrl'];
    final pcName = map['pcName'];
    final pcSigPub = map['pcSigPub'];
    final root = map['root'];
    final pairToken = map['pairToken'];
    final createdAt = map['createdAt'];
    if (mailbox is! String ||
        workerUrl is! String ||
        pcName is! String ||
        !isValidDeviceName(pcName) ||
        pcSigPub is! String ||
        root is! String ||
        pairToken is! String ||
        createdAt is! int ||
        createdAt < 0) {
      throw const ProtocolException();
    }
    if (b64Decode(mailbox).length != 16 ||
        b64Decode(pcSigPub).length != 32 ||
        b64Decode(root).length != 32 ||
        b64Decode(pairToken).length != 32) {
      throw const ProtocolException();
    }
    final uri = Uri.tryParse(workerUrl);
    if (uri == null || uri.host.isEmpty) {
      throw const ProtocolException();
    }
    return PendingPairing(
      mailbox: mailbox,
      workerUrl: workerUrl,
      pcName: pcName,
      pcSigPub: pcSigPub,
      root: root,
      pairToken: pairToken,
      createdAt: createdAt,
    );
  }
}

/// Respuesta firmada que se guardó antes de enviarla y aún no tuvo un 204.
class StoredPendingResponse {
  const StoredPendingResponse({
    required this.mailbox,
    required this.id,
    required this.expiresAt,
    required this.decision,
  });

  final String mailbox;
  final String id;
  final int expiresAt;
  final String decision;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'mailbox': mailbox,
    'id': id,
    'expiresAt': expiresAt,
    'decision': decision,
  };

  static StoredPendingResponse fromJson(Map<String, dynamic> map) {
    final mailbox = map['mailbox'];
    final id = map['id'];
    final expiresAt = map['expiresAt'];
    final decision = map['decision'];
    if (mailbox is! String ||
        id is! String ||
        expiresAt is! int ||
        decision is! String ||
        (decision != decisionApprove && decision != decisionDeny)) {
      throw const ProtocolException();
    }
    if (b64Decode(mailbox).length != 16 || b64Decode(id).length != 16) {
      throw const ProtocolException();
    }
    return StoredPendingResponse(
      mailbox: mailbox,
      id: id,
      expiresAt: expiresAt,
      decision: decision,
    );
  }
}

/// Alias con nombre explícito para no chocar con el método de instancia.
Future<Keys> deriveKeysFromRoot(Uint8List root, String mailbox) {
  return deriveKeys(root, mailbox);
}

class StoredStateCorruptException implements Exception {
  const StoredStateCorruptException();
}

class StoredState {
  StoredState({
    required this.pairings,
    List<PendingPairing>? pendingPairings,
    List<StoredPendingResponse>? pendingResponses,
    required this.answered,
    this.migrated = false,
  }) : pendingPairings = pendingPairings ?? const <PendingPairing>[],
       pendingResponses = pendingResponses ?? const <StoredPendingResponse>[];

  final List<StoredPairing> pairings;
  final List<PendingPairing> pendingPairings;
  final List<StoredPendingResponse> pendingResponses;
  final AnsweredIds answered;

  /// Al leerlo se pasó lo que esperaba la huella (1.3.0) a credenciales
  /// selladas: conviene guardarlo ya en el formato nuevo.
  final bool migrated;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'v': 1,
    'pairings': pairings.map((pairing) => pairing.toJson()).toList(),
    'pendingPairings': pendingPairings
        .map((pairing) => pairing.toJson())
        .toList(),
    'pendingResponses': pendingResponses
        .map((response) => response.toJson())
        .toList(),
    'answered': answered.toJson(),
  };

  static StoredState empty() => StoredState(
    pairings: <StoredPairing>[],
    pendingPairings: <PendingPairing>[],
    pendingResponses: <StoredPendingResponse>[],
    answered: AnsweredIds(),
  );

  static StoredState decode(String raw, {required int nowSeconds}) {
    if (raw.isEmpty) {
      throw const StoredStateCorruptException();
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        throw const StoredStateCorruptException();
      }
      final map = <String, dynamic>{};
      for (final entry in decoded.entries) {
        if (entry.key is! String) {
          throw const StoredStateCorruptException();
        }
        map[entry.key as String] = entry.value;
      }
      if (map['v'] != 1) {
        throw const StoredStateCorruptException();
      }
      final rawPairings = map['pairings'];
      final rawPendingPairings = map['pendingPairings'];
      final rawPendingResponses = map['pendingResponses'];
      final rawAnswered = map['answered'];
      if (rawPairings is! List ||
          rawPendingPairings is! List ||
          rawPendingResponses is! List ||
          rawAnswered is! Map) {
        throw const StoredStateCorruptException();
      }
      final pairings = <StoredPairing>[];
      var migrated = false;
      final seen = <String>{};
      for (final item in rawPairings) {
        if (item is! Map) {
          throw const StoredStateCorruptException();
        }
        final itemMap = <String, dynamic>{};
        for (final entry in item.entries) {
          if (entry.key is! String) {
            throw const StoredStateCorruptException();
          }
          itemMap[entry.key as String] = entry.value;
        }
        final pairing = StoredPairing.fromJson(itemMap);
        if (!seen.add(pairing.mailbox)) {
          throw const StoredStateCorruptException();
        }
        if (pairing.sync.legacyIncoming.isNotEmpty) {
          migrated = true;
        }
        pairings.add(pairing.withLegacyIncomingSealed(nowSeconds));
      }
      final pendingPairings = <PendingPairing>[];
      for (final item in rawPendingPairings) {
        if (item is! Map) {
          throw const StoredStateCorruptException();
        }
        final itemMap = <String, dynamic>{};
        for (final entry in item.entries) {
          if (entry.key is! String) {
            throw const StoredStateCorruptException();
          }
          itemMap[entry.key as String] = entry.value;
        }
        final pending = PendingPairing.fromJson(itemMap);
        if (!seen.add(pending.mailbox)) {
          throw const StoredStateCorruptException();
        }
        pendingPairings.add(pending);
      }
      final pendingResponses = <StoredPendingResponse>[];
      final responseKeys = <String>{};
      for (final item in rawPendingResponses) {
        if (item is! Map) {
          throw const StoredStateCorruptException();
        }
        final itemMap = <String, dynamic>{};
        for (final entry in item.entries) {
          if (entry.key is! String) {
            throw const StoredStateCorruptException();
          }
          itemMap[entry.key as String] = entry.value;
        }
        final response = StoredPendingResponse.fromJson(itemMap);
        if (!responseKeys.add('${response.mailbox}/${response.id}')) {
          throw const StoredStateCorruptException();
        }
        pendingResponses.add(response);
      }
      final answeredMap = <String, dynamic>{};
      for (final entry in rawAnswered.entries) {
        if (entry.key is! String) {
          throw const StoredStateCorruptException();
        }
        answeredMap[entry.key as String] = entry.value;
      }
      final answered = AnsweredIds.fromJson(answeredMap)..prune(nowSeconds);
      return StoredState(
        pairings: pairings,
        pendingPairings: pendingPairings,
        pendingResponses: pendingResponses,
        answered: answered,
        migrated: migrated,
      );
    } catch (_) {
      throw const StoredStateCorruptException();
    }
  }
}

String encodeStoredState(StoredState state) => jsonEncode(state.toJson());
