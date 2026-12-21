part of 'protocol.dart';

const String syncSet = 'set';
const String syncDelete = 'delete';
const int maxSyncOps = 32;

/// Las dos direcciones de la sincronización de bóvedas.
const String syncFromPc = 'pc';
const String syncFromPhone = 'phone';

/// Cuántas credenciales puede listar el celular en su catálogo. Con 200 de la
/// forma más larga la caja sigue cabiendo en el límite del Worker.
const int maxCatalog = 200;

/// `auto` de [CatalogEntry]: sin regla que responda ahora.
const int catalogAutoNone = 0;

/// `auto` de [CatalogEntry]: regla sin vencimiento.
const int catalogAutoForever = -1;
const int _maxCatalogAuto = 9007199254740992; // 2^53

/// Límite de una caja, igual que en el Worker (36 KiB, en base64url).
const int _maxSyncBoxChars = 36 * 1024 * 4 ~/ 3 + 4;

/// Lo que el Worker guarda y reenvía: un grupo de cambios en una dirección.
class SyncMessage {
  const SyncMessage({
    required this.seq,
    required this.nonce,
    required this.box,
  });

  final int seq;
  final String nonce;
  final String box;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'seq': seq,
    'nonce': nonce,
    'box': box,
  };

  static SyncMessage fromJson(Object? raw) {
    if (raw is! Map) {
      throw const ProtocolException();
    }
    final seq = raw['seq'];
    final nonce = raw['nonce'];
    final box = raw['box'];
    if (seq is! int ||
        seq <= 0 ||
        nonce is! String ||
        nonce.length != 16 ||
        box is! String ||
        box.length > _maxSyncBoxChars) {
      throw const ProtocolException();
    }
    return SyncMessage(seq: seq, nonce: nonce, box: box);
  }
}

/// Un cambio de la bóveda, sin su valor: nombre y tipo no son secretos para
/// quien ya tiene la caja abierta.
class SyncOp {
  const SyncOp.set(this.name, this.type) : op = syncSet;
  const SyncOp.delete(this.name) : op = syncDelete, type = '';
  const SyncOp._(this.op, this.name, this.type);

  final String op;
  final String name;
  final String type;

  bool get isSet => op == syncSet;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'op': op,
    'name': name,
    'type': type,
  };
}

/// Una credencial del celular en su catálogo: nombre y tipo, nunca el valor, y
/// si una regla automática responde por ella. [auto] es [catalogAutoNone],
/// [catalogAutoForever] o el vencimiento de la regla en milisegundos Unix.
class CatalogEntry {
  const CatalogEntry(this.name, this.type, this.auto);

  final String name;
  final String type;
  final int auto;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'name': name,
    'type': type,
    'auto': auto,
  };

  @override
  bool operator ==(Object other) =>
      other is CatalogEntry &&
      other.name == name &&
      other.type == type &&
      other.auto == auto;

  @override
  int get hashCode => Object.hash(name, type, auto);

  @override
  String toString() => 'CatalogEntry($name, $type, $auto)';
}

/// Las mismas reglas que el PC aplica al leer el catálogo: hasta [maxCatalog],
/// ordenado por nombre sin repetir, nombres guardables, tipo conocido y `auto`
/// válido.
bool validCatalog(List<CatalogEntry> catalog) {
  if (catalog.length > maxCatalog) {
    return false;
  }
  for (var i = 0; i < catalog.length; i++) {
    final entry = catalog[i];
    if (!isValidCredentialName(entry.name) ||
        (i > 0 && catalog[i - 1].name.compareTo(entry.name) >= 0) ||
        (entry.type != inputTypeSecret && entry.type != inputTypeText) ||
        entry.auto < catalogAutoForever ||
        entry.auto > _maxCatalogAuto) {
      return false;
    }
  }
  return true;
}

/// Huella corta del catálogo, para saber si ya se envió.
Future<String> catalogDigest(List<CatalogEntry> catalog) async {
  final bytes = await _sha256Bytes(
    utf8Bytes(jsonEncode(catalog.map((e) => e.toJson()).toList())),
  );
  return b64Encode(bytes);
}

/// Un cambio por enviar. [value] solo existe en los `set`.
class SyncChange {
  const SyncChange.set(this.name, this.type, String this.value);
  const SyncChange.delete(this.name) : type = '', value = null;

  final String name;
  final String type;
  final String? value;

  SyncOp get op => value == null ? SyncOp.delete(name) : SyncOp.set(name, type);
}

class SyncKeyPair {
  const SyncKeyPair({required this.privateKey, required this.publicKey});

  final Uint8List privateKey;
  final Uint8List publicKey;
}

Future<SyncKeyPair> newSyncKeyPair() async {
  final seed = randomBytes(32);
  return SyncKeyPair(privateKey: seed, publicKey: await _x25519Public(seed));
}

Future<Uint8List> _x25519Public(Uint8List privateKey) async {
  final pair = await _x25519.newKeyPairFromSeed(privateKey);
  return Uint8List.fromList((await pair.extractPublicKey()).bytes);
}

/// Mensaje autenticado. Los valores siguen cifrados hasta [openValues].
class SyncBatch {
  const SyncBatch._({
    required this.seq,
    required this.seen,
    required this.key,
    required this.to,
    required this.ops,
    required this.signed,
    required this.catalog,
    required this._mailbox,
    required this._direction,
    required this._eph,
    required this._nonce,
    required this._ct,
  });

  final int seq;

  /// Último mensaje del otro lado que tenía quien envía al armar este.
  final int seen;

  /// Clave X25519 de quien envía: a ella se cifra lo que se le mande.
  final Uint8List key;

  /// Clave del destinatario que conocía quien envía, o vacío si ninguna.
  final Uint8List to;
  final List<SyncOp> ops;

  /// Un mensaje del celular sin firma de huella solo puede borrar.
  final bool signed;

  /// El catálogo del celular, si el mensaje lo trae (solo los del celular).
  final List<CatalogEntry>? catalog;

  final String _mailbox;
  final String _direction;
  final Uint8List _eph;
  final Uint8List _nonce;
  final Uint8List _ct;

  /// Descifra los valores de los `set`, por nombre. Todo o nada.
  Future<Map<String, String>> openValues(Uint8List privateKey) async {
    if (_ct.isEmpty) {
      return const <String, String>{};
    }
    final own = await _x25519Public(privateKey);
    if (!constantTimeEquals(own, to)) {
      throw const ProtocolException();
    }
    final valuesKey = await _syncValuesKey(
      privateKey: privateKey,
      peer: _eph,
      to: own,
      eph: _eph,
    );
    Uint8List? padded;
    Uint8List? raw;
    try {
      padded = await _aeadDecrypt(
        key: valuesKey,
        nonce: _nonce,
        cipherTextAndTag: _ct,
        aad: _syncValuesAad(_mailbox, _direction, seq, key, to, ops),
      );
      raw = unpadSecret(padded);
      final values = decodeJsonStrict(raw);
      final sets = ops.where((op) => op.isSet).toList(growable: false);
      if (values is! List || values.length != sets.length) {
        throw const ProtocolException();
      }
      final out = <String, String>{};
      for (var i = 0; i < sets.length; i++) {
        final value = values[i];
        if (value is! String || value.isEmpty) {
          throw const ProtocolException();
        }
        out[sets[i].name] = value;
      }
      return out;
    } finally {
      zeroBytes(valuesKey);
      zeroBytes(padded);
      zeroBytes(raw);
    }
  }
}

Uint8List _syncAad(String mailbox, String direction, int seq) => lp([
  utf8Bytes('${protocolPrefix}sync-box'),
  utf8Bytes(mailbox),
  utf8Bytes(direction),
  utf8Bytes('$seq'),
]);

/// Lo que firma cada lado: los bytes exactos del cuerpo.
Uint8List syncSigningMessage(
  String mailbox,
  String direction,
  List<int> body,
) => lp([
  utf8Bytes('${protocolPrefix}sync'),
  utf8Bytes(mailbox),
  utf8Bytes(direction),
  body,
]);

/// Ata los valores cifrados a los nombres a los que pertenecen.
Uint8List _syncValuesAad(
  String mailbox,
  String direction,
  int seq,
  List<int> key,
  List<int> to,
  List<SyncOp> ops,
) {
  final out = BytesBuilder(copy: false)
    ..add(
      lp([
        utf8Bytes('${protocolPrefix}sync-values'),
        utf8Bytes(mailbox),
        utf8Bytes(direction),
        utf8Bytes('$seq'),
        key,
        to,
      ]),
    );
  for (final op in ops) {
    out.add(lp([utf8Bytes(op.op), utf8Bytes(op.name), utf8Bytes(op.type)]));
  }
  return out.takeBytes();
}

Future<Uint8List> _syncValuesKey({
  required Uint8List privateKey,
  required Uint8List peer,
  required Uint8List to,
  required Uint8List eph,
}) async {
  Uint8List? shared;
  try {
    final secret = await _x25519.sharedSecretKey(
      keyPair: await _x25519.newKeyPairFromSeed(privateKey),
      remotePublicKey: SimplePublicKey(peer, type: KeyPairType.x25519),
    );
    shared = Uint8List.fromList(await secret.extractBytes());
    if (shared.length != 32 || shared.every((byte) => byte == 0)) {
      throw const ProtocolException();
    }
    return await _hkdfSha256(
      ikm: shared,
      salt: const <int>[],
      info: lp([utf8Bytes('${protocolPrefix}sync-values-key'), to, eph]),
    );
  } on ProtocolException {
    rethrow;
  } catch (_) {
    throw const ProtocolException();
  } finally {
    zeroBytes(shared);
  }
}

bool _validSyncOps(List<SyncOp> ops) {
  if (ops.length > maxSyncOps) {
    return false;
  }
  final seen = <String>{};
  for (final op in ops) {
    if (!isValidCredentialName(op.name) || !seen.add(op.name)) {
      return false;
    }
    final valid = switch (op.op) {
      syncSet => op.type == inputTypeSecret || op.type == inputTypeText,
      syncDelete => op.type.isEmpty,
      _ => false,
    };
    if (!valid) {
      return false;
    }
  }
  return true;
}

/// Bytes que ocupa un valor dentro del mensaje, o null si no se puede enviar.
int? _syncValueSize(String value) {
  if (value.isEmpty || hasLoneSurrogate(value)) {
    return null;
  }
  final bytes = utf8Bytes(_goJsonEncodeStrings([value]));
  final size = bytes.length;
  zeroBytes(bytes);
  return size <= maxValuesBytes ? size : null;
}

/// Si un valor cabe en un mensaje de sincronización.
bool canSyncValue(String value) => _syncValueSize(value) != null;

/// Agrupa los cambios en mensajes que cumplen los límites. Falla si alguno no
/// se puede enviar nunca (ver [canSyncValue]).
List<List<SyncChange>> splitSyncChanges(List<SyncChange> changes) {
  final batches = <List<SyncChange>>[];
  var current = <SyncChange>[];
  var size = 2;
  for (final change in changes) {
    final value = change.value;
    final bytes = value == null ? 0 : _syncValueSize(value);
    if (bytes == null) {
      throw const ProtocolException();
    }
    if (current.length == maxSyncOps ||
        (current.isNotEmpty && size + bytes > maxValuesBytes)) {
      batches.add(current);
      current = <SyncChange>[];
      size = 2;
    }
    current.add(change);
    size += bytes;
  }
  if (current.isNotEmpty) {
    batches.add(current);
  }
  return batches;
}

/// Mensaje del celular ya armado, a falta de la firma.
class PreparedSync {
  const PreparedSync._({
    required this.seq,
    required this.signingMessage,
    required this._hasSets,
    required this._mailbox,
    required this._direction,
    required this._body,
  });

  final int seq;
  final Uint8List signingMessage;
  final bool _hasSets;
  final String _mailbox;
  final String _direction;
  final Uint8List _body;

  /// Cierra el mensaje. Sin firma solo puede llevar borrados.
  Future<SyncMessage> seal(
    Keys keys, {
    Uint8List? signature,
    Uint8List? nonce,
  }) async {
    final sig = signature ?? Uint8List(0);
    if (_hasSets && sig.isEmpty) {
      throw const ProtocolException();
    }
    final boxNonce = nonce ?? randomBytes(12);
    final box = await _aeadEncrypt(
      key: keys.kSync,
      nonce: boxNonce,
      plain: utf8Bytes(
        jsonEncode(<String, String>{
          'p': b64Encode(_body),
          's': b64Encode(sig),
        }),
      ),
      aad: _syncAad(_mailbox, _direction, seq),
    );
    return SyncMessage(
      seq: seq,
      nonce: b64Encode(boxNonce),
      box: b64Encode(box),
    );
  }
}

/// Arma un mensaje para el otro lado. [to] es su clave fijada. La app solo usa
/// otra [direction], y [to] vacío sin cambios (el saludo del PC), en pruebas.
Future<PreparedSync> prepareSync({
  required String mailbox,
  required int seq,
  required int seen,
  required Uint8List key,
  required Uint8List to,
  required List<SyncChange> changes,
  String direction = syncFromPhone,
  List<CatalogEntry>? catalog,
}) async {
  final ops = changes.map((change) => change.op).toList(growable: false);
  if (catalog != null &&
      (direction != syncFromPhone || !validCatalog(catalog))) {
    throw const ProtocolException();
  }
  if (seq <= 0 ||
      seen < 0 ||
      key.length != 32 ||
      (to.length != 32 && (to.isNotEmpty || ops.isNotEmpty)) ||
      !_validSyncOps(ops)) {
    throw const ProtocolException();
  }
  final values = <String>[
    for (final change in changes)
      if (change.value != null) change.value!,
  ];
  if (values.any((value) => value.isEmpty || hasLoneSurrogate(value))) {
    throw const ProtocolException();
  }
  var ephField = '';
  var nonceField = '';
  var ctField = '';
  if (values.isNotEmpty) {
    final eph = await newSyncKeyPair();
    Uint8List? raw;
    Uint8List? padded;
    Uint8List? valuesKey;
    try {
      raw = utf8Bytes(_goJsonEncodeStrings(values));
      padded = padSecret(raw);
      valuesKey = await _syncValuesKey(
        privateKey: eph.privateKey,
        peer: to,
        to: to,
        eph: eph.publicKey,
      );
      final nonce = randomBytes(12);
      final ct = await _aeadEncrypt(
        key: valuesKey,
        nonce: nonce,
        plain: padded,
        aad: _syncValuesAad(mailbox, direction, seq, key, to, ops),
      );
      ephField = b64Encode(eph.publicKey);
      nonceField = b64Encode(nonce);
      ctField = b64Encode(ct);
    } finally {
      zeroBytes(eph.privateKey);
      zeroBytes(raw);
      zeroBytes(padded);
      zeroBytes(valuesKey);
    }
  }
  final body = utf8Bytes(
    jsonEncode(<String, dynamic>{
      'v': protocolVersion,
      'seq': seq,
      'seen': seen,
      'key': b64Encode(key),
      'to': b64Encode(to),
      'ops': ops.map((op) => op.toJson()).toList(growable: false),
      'eph': ephField,
      'nonce': nonceField,
      'ct': ctField,
      if (catalog != null)
        'cat': catalog.map((entry) => entry.toJson()).toList(growable: false),
    }),
  );
  return PreparedSync._(
    seq: seq,
    signingMessage: syncSigningMessage(mailbox, direction, body),
    hasSets: values.isNotEmpty,
    mailbox: mailbox,
    direction: direction,
    body: body,
  );
}

/// Autentica un mensaje del PC: caja con `kSync` y firma Ed25519 del PC.
Future<SyncBatch> openSyncFromPc({
  required Keys keys,
  required Uint8List pcSigPub,
  required String mailbox,
  required SyncMessage message,
}) => _openSync(
  keys: keys,
  direction: syncFromPc,
  mailbox: mailbox,
  message: message,
  verify: (signed, signature, hasSets) async {
    if (pcSigPub.length != 32 || signature.length != 64) {
      throw const ProtocolException();
    }
    final valid = await _ed25519.verify(
      signed,
      signature: Signature(
        signature,
        publicKey: SimplePublicKey(pcSigPub, type: KeyPairType.ed25519),
      ),
    );
    if (!valid) {
      throw const ProtocolException();
    }
    return true;
  },
);

/// El lado del PC; la app solo lo usa en pruebas.
Future<SyncBatch> openSyncFromPhone({
  required Keys keys,
  required Uint8List phoneSpki,
  required String mailbox,
  required SyncMessage message,
}) => _openSync(
  keys: keys,
  direction: syncFromPhone,
  mailbox: mailbox,
  message: message,
  verify: (signed, signature, hasSets) async {
    if (signature.isEmpty) {
      if (hasSets) {
        throw const ProtocolException();
      }
      return false;
    }
    if (!await _verifyP256DerSignature(
      spki: phoneSpki,
      message: signed,
      signatureDer: signature,
    )) {
      throw const ProtocolException();
    }
    return true;
  },
);

Future<SyncBatch> _openSync({
  required Keys keys,
  required String direction,
  required String mailbox,
  required SyncMessage message,
  required Future<bool> Function(
    Uint8List signed,
    Uint8List signature,
    bool hasSets,
  )
  verify,
}) async {
  if (message.seq <= 0) {
    throw const ProtocolException();
  }
  final plain = await _aeadDecrypt(
    key: keys.kSync,
    nonce: b64Decode(message.nonce),
    cipherTextAndTag: b64Decode(message.box),
    aad: _syncAad(mailbox, direction, message.seq),
  );
  final outer = decodeJsonStrict(plain);
  if (outer is! Map<String, dynamic>) {
    throw const ProtocolException();
  }
  final body = b64Decode(_requireString(outer, 'p'));
  final signature = b64Decode(_requireString(outer, 's'));
  final map = decodeJsonStrict(body);
  if (map is! Map<String, dynamic> ||
      _requireInt(map, 'v') != protocolVersion ||
      _requireInt(map, 'seq') != message.seq) {
    throw const ProtocolException();
  }
  final seen = _requireInt(map, 'seen');
  final rawOps = map['ops'];
  if (seen < 0 || rawOps is! List) {
    throw const ProtocolException();
  }
  final ops = <SyncOp>[];
  for (final item in rawOps) {
    if (item is! Map<String, dynamic>) {
      throw const ProtocolException();
    }
    ops.add(
      SyncOp._(
        _requireString(item, 'op'),
        _requireString(item, 'name'),
        _requireString(item, 'type'),
      ),
    );
  }
  if (!_validSyncOps(ops)) {
    throw const ProtocolException();
  }
  final hasSets = ops.any((op) => op.isSet);
  final signed = await verify(
    syncSigningMessage(mailbox, direction, body),
    signature,
    hasSets,
  );
  Uint8List field(String name, {required bool present, int? size}) {
    final raw = b64Decode(_requireString(map, name));
    if (raw.isNotEmpty != present ||
        (present && size != null && raw.length != size)) {
      throw const ProtocolException();
    }
    return raw;
  }

  final catalog = _parseCatalog(map['cat'], direction);
  final key = field('key', present: true, size: 32);
  final to = field('to', present: ops.isNotEmpty || map['to'] != '', size: 32);
  return SyncBatch._(
    seq: message.seq,
    seen: seen,
    key: key,
    to: to,
    ops: List<SyncOp>.unmodifiable(ops),
    signed: signed,
    catalog: catalog,
    mailbox: mailbox,
    direction: direction,
    eph: field('eph', present: hasSets, size: 32),
    nonce: field('nonce', present: hasSets, size: 12),
    ct: field('ct', present: hasSets),
  );
}

/// El campo `cat` de un mensaje del celular. Falta o es null si no lo trae; si
/// viene mal formado, el mensaje entero se rechaza, igual que en el PC.
List<CatalogEntry>? _parseCatalog(Object? raw, String direction) {
  if (raw == null) {
    return null;
  }
  if (direction != syncFromPhone || raw is! List) {
    throw const ProtocolException();
  }
  final catalog = <CatalogEntry>[];
  for (final item in raw) {
    if (item is! Map<String, dynamic>) {
      throw const ProtocolException();
    }
    final name = item['name'];
    final type = item['type'];
    final auto = item['auto'];
    if (name is! String || type is! String || auto is! int) {
      throw const ProtocolException();
    }
    catalog.add(CatalogEntry(name, type, auto));
  }
  if (!validCatalog(catalog)) {
    throw const ProtocolException();
  }
  return List<CatalogEntry>.unmodifiable(catalog);
}
