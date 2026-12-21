import '../protocol/protocol.dart';

Map<String, dynamic> _stringMap(Object? raw) {
  if (raw is! Map<String, dynamic>) {
    throw const ProtocolException();
  }
  return raw;
}

List<Object?> _list(Object? raw) {
  if (raw == null) {
    return const <Object?>[];
  }
  if (raw is! List) {
    throw const ProtocolException();
  }
  return raw;
}

/// Relación de una credencial con la bóveda del PC.
enum CredentialShare {
  /// Solo está en este celular.
  none,

  /// El PC la tiene igual.
  shared,

  /// El PC la tiene, pero aquí se guardó un valor más nuevo.
  outdated;

  static CredentialShare fromJson(Object? raw) => switch (raw) {
    null => none,
    'shared' => shared,
    'outdated' => outdated,
    _ => throw const ProtocolException(),
  };
}

/// Credencial que se borró desde el PC y todavía se puede recuperar.
class DeletedCredential {
  const DeletedCredential({
    required this.name,
    required this.cipher,
    required this.type,
    required this.deletedAt,
    this.seen = false,
    this.sealedSeq,
  });

  final String name;

  /// El mismo cifrado con huella que tenía al borrarse. Vacío si todavía
  /// estaba sellada: entonces el valor sigue en el mensaje [sealedSeq].
  final String cipher;
  final String type;
  final int deletedAt;

  /// La persona ya vio que se borró.
  final bool seen;

  /// Mensaje del PC (`PairingSync.sealed`) que guarda el valor aún sellado.
  final int? sealedSeq;

  bool get isSealed => sealedSeq != null;

  DeletedCredential asSeen() => DeletedCredential(
    name: name,
    cipher: cipher,
    type: type,
    deletedAt: deletedAt,
    seen: true,
    sealedSeq: sealedSeq,
  );

  /// El valor ya cifrado con la llave de huella, sin el mensaje sellado.
  DeletedCredential unsealed(String newCipher) => DeletedCredential(
    name: name,
    cipher: newCipher,
    type: type,
    deletedAt: deletedAt,
    seen: seen,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'name': name,
    'cipher': cipher,
    'type': type,
    'deletedAt': deletedAt,
    'seen': seen,
    if (isSealed) 'sealed': sealedSeq,
  };

  static DeletedCredential fromJson(Object? raw) {
    final map = _stringMap(raw);
    final name = map['name'];
    final cipher = map['cipher'];
    final type = map['type'];
    final deletedAt = map['deletedAt'];
    final seen = map['seen'];
    final sealed = map['sealed'];
    if (name is! String ||
        !isValidCredentialName(name) ||
        cipher is! String ||
        (sealed == null ? cipher.isEmpty : cipher.isNotEmpty) ||
        (sealed != null && (sealed is! int || sealed <= 0)) ||
        (type != inputTypeSecret && type != inputTypeText) ||
        deletedAt is! int ||
        seen is! bool) {
      throw const ProtocolException();
    }
    return DeletedCredential(
      name: name,
      cipher: cipher,
      type: type as String,
      deletedAt: deletedAt,
      seen: seen,
      sealedSeq: sealed as int?,
    );
  }
}

/// Formato de 1.3.0: mensaje del PC cuyos valores esperaban la huella. Solo se
/// lee, para pasarlo a credenciales selladas al cargar (ya no se guarda).
class IncomingSync {
  const IncomingSync({required this.message, required this.pending});

  final SyncMessage message;
  final List<SyncOp> pending;

  static IncomingSync fromJson(Object? raw) {
    final map = _stringMap(raw);
    final pending = <SyncOp>[];
    for (final item in _list(map['pending'])) {
      final entry = _stringMap(item).entries.single;
      final type = entry.value;
      if (!isValidCredentialName(entry.key) ||
          (type != inputTypeSecret && type != inputTypeText)) {
        throw const ProtocolException();
      }
      pending.add(SyncOp.set(entry.key, type as String));
    }
    if (pending.isEmpty) {
      throw const ProtocolException();
    }
    return IncomingSync(
      message: SyncMessage.fromJson(map['message']),
      pending: List<SyncOp>.unmodifiable(pending),
    );
  }
}

/// Estado de la sincronización con la bóveda de un PC.
class PairingSync {
  const PairingSync({
    this.pcKey = '',
    this.phoneKey = '',
    this.phoneKeyCipher = '',
    this.offeredKey = '',
    this.offerDismissed = false,
    this.seq = 0,
    this.ack = 0,
    this.outbox = const <SyncMessage>[],
    this.sealed = const <SyncMessage>[],
    this.catalogSent = '',
    this.legacyIncoming = const <IncomingSync>[],
  });

  /// Clave de la bóveda del PC que la persona aceptó con su huella.
  final String pcKey;

  /// Clave propia. La privada solo se puede leer con la huella.
  final String phoneKey;
  final String phoneKeyCipher;

  /// Clave que ofrece el PC y todavía nadie aceptó.
  final String offeredKey;
  final bool offerDismissed;

  /// Último mensaje enviado y último recibido.
  final int seq;
  final int ack;

  /// Mensajes que el Worker todavía no confirma.
  final List<SyncMessage> outbox;

  /// Mensajes del PC ya verificados cuyos valores siguen sellados: están
  /// cifrados a la clave pública del celular, así que se abren con la clave
  /// privada (que exige huella) y no antes. Cada uno se guarda mientras alguna
  /// credencial lo cite por su `seq`.
  final List<SyncMessage> sealed;

  /// Huella del catálogo que ya va en un mensaje enviado o en cola (calculada
  /// como si ninguna regla hubiera vencido por el paso del tiempo). Vacía si
  /// todavía no se mandó ninguno. Sirve para no repetir un envío igual.
  final String catalogSent;

  /// Solo al leer un estado de 1.3.0; [StoredState.decode] lo convierte.
  final List<IncomingSync> legacyIncoming;

  bool get active => pcKey.isNotEmpty;
  bool get hasOffer => offeredKey.isNotEmpty;

  SyncMessage? sealedMessage(int seq) {
    for (final message in sealed) {
      if (message.seq == seq) {
        return message;
      }
    }
    return null;
  }

  PairingSync copyWith({
    String? pcKey,
    String? phoneKey,
    String? phoneKeyCipher,
    String? offeredKey,
    bool? offerDismissed,
    int? seq,
    int? ack,
    List<SyncMessage>? outbox,
    List<SyncMessage>? sealed,
    String? catalogSent,
  }) => PairingSync(
    pcKey: pcKey ?? this.pcKey,
    phoneKey: phoneKey ?? this.phoneKey,
    phoneKeyCipher: phoneKeyCipher ?? this.phoneKeyCipher,
    offeredKey: offeredKey ?? this.offeredKey,
    offerDismissed: offerDismissed ?? this.offerDismissed,
    seq: seq ?? this.seq,
    ack: ack ?? this.ack,
    outbox: outbox ?? this.outbox,
    sealed: sealed ?? this.sealed,
    catalogSent: catalogSent ?? this.catalogSent,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'pcKey': pcKey,
    'phoneKey': phoneKey,
    'phoneKeyCipher': phoneKeyCipher,
    'offeredKey': offeredKey,
    'offerDismissed': offerDismissed,
    'seq': seq,
    'ack': ack,
    'outbox': outbox.map((message) => message.toJson()).toList(),
    if (sealed.isNotEmpty)
      'sealed': sealed.map((message) => message.toJson()).toList(),
    if (catalogSent.isNotEmpty) 'catalogSent': catalogSent,
  };

  static PairingSync fromJson(Object? raw) {
    if (raw == null) {
      return const PairingSync();
    }
    final map = _stringMap(raw);
    String key(String name) {
      final value = map[name];
      if (value is! String ||
          (value.isNotEmpty && b64Decode(value).length != 32)) {
        throw const ProtocolException();
      }
      return value;
    }

    final cipher = map['phoneKeyCipher'];
    final catalogSent = map['catalogSent'] ?? '';
    final dismissed = map['offerDismissed'];
    final seq = map['seq'];
    final ack = map['ack'];
    final pcKey = key('pcKey');
    final phoneKey = key('phoneKey');
    if (cipher is! String ||
        catalogSent is! String ||
        catalogSent.length > 64 ||
        dismissed is! bool ||
        seq is! int ||
        seq < 0 ||
        ack is! int ||
        ack < 0 ||
        pcKey.isEmpty != phoneKey.isEmpty ||
        pcKey.isEmpty != cipher.isEmpty) {
      throw const ProtocolException();
    }
    return PairingSync(
      pcKey: pcKey,
      phoneKey: phoneKey,
      phoneKeyCipher: cipher,
      offeredKey: key('offeredKey'),
      offerDismissed: dismissed,
      seq: seq,
      ack: ack,
      outbox: List<SyncMessage>.unmodifiable(
        _list(map['outbox']).map(SyncMessage.fromJson),
      ),
      sealed: List<SyncMessage>.unmodifiable(
        _list(map['sealed']).map(SyncMessage.fromJson),
      ),
      catalogSent: catalogSent,
      legacyIncoming: List<IncomingSync>.unmodifiable(
        _list(map['incoming']).map(IncomingSync.fromJson),
      ),
    );
  }
}

List<DeletedCredential> deletedCredentialsFromJson(Object? raw) =>
    List<DeletedCredential>.unmodifiable(
      _list(raw).map(DeletedCredential.fromJson),
    );
