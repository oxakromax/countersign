import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:pointycastle/api.dart' show PublicKeyParameter;
import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/ecc/api.dart';
import 'package:pointycastle/ecc/curves/prime256v1.dart';
import 'package:pointycastle/signers/ecdsa_signer.dart';

import 'encoding.dart';
import 'url.dart';

export 'encoding.dart';
export 'url.dart' show validateWorkerUrl;

part 'sync.dart';

final Sha256 _sha256 = Sha256();
final Hmac _hmac = Hmac.sha256();
final AesGcm _aesGcm = AesGcm.with256bits();
final X25519 _x25519 = X25519();
final Ed25519 _ed25519 = Ed25519();
final Hkdf _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);

/// Claves definitivas derivadas de R y del buzón.
class Keys {
  const Keys({
    required this.kMeta,
    required this.kMac,
    required this.kSync,
    required this.phoneToken,
  });

  final Uint8List kMeta;
  final Uint8List kMac;
  final Uint8List kSync;
  final String phoneToken;
}

/// Claves válidas solo mientras dura el emparejamiento.
class PairKeys {
  const PairKeys({required this.kPair, required this.pairToken});

  final Uint8List kPair;
  final String pairToken;
}

Future<Uint8List> _sha256Bytes(List<int> data) async {
  final hash = await _sha256.hash(data);
  return Uint8List.fromList(hash.bytes);
}

Future<Uint8List> _hmacSha256(List<int> key, List<int> message) async {
  final mac = await _hmac.calculateMac(message, secretKey: SecretKey(key));
  return Uint8List.fromList(mac.bytes);
}

Future<Uint8List> _hkdfSha256({
  required List<int> ikm,
  required List<int> salt,
  required List<int> info,
}) async {
  final derived = await _hkdf.deriveKey(
    secretKey: SecretKey(ikm),
    nonce: salt,
    info: info,
  );
  final bytes = await derived.extractBytes();
  if (bytes.length != 32) {
    throw const ProtocolException();
  }
  return Uint8List.fromList(bytes);
}

Future<PairKeys> derivePairKeys(Uint8List secret, String mailbox) async {
  if (secret.length != 32) {
    throw const ProtocolException();
  }
  final salt = utf8Bytes(mailbox);
  Future<Uint8List> derive(String name) => _hkdfSha256(
    ikm: secret,
    salt: salt,
    info: utf8Bytes('$protocolPrefix$name'),
  );
  final kPair = await derive('pair-mac');
  final token = await derive('pair-token');
  try {
    return PairKeys(kPair: kPair, pairToken: b64Encode(token));
  } finally {
    zeroBytes(token);
  }
}

/// Deriva las claves definitivas a partir de R (la raíz guardada).
Future<Keys> deriveKeys(Uint8List root, String mailbox) async {
  if (root.length != 32) {
    throw const ProtocolException();
  }
  final salt = utf8Bytes(mailbox);
  Future<Uint8List> derive(String name) => _hkdfSha256(
    ikm: root,
    salt: salt,
    info: utf8Bytes('$protocolPrefix$name'),
  );
  final meta = await derive('meta');
  final mac = await derive('mac');
  final sync = await derive('sync');
  final token = await derive('phone-token');
  try {
    return Keys(
      kMeta: meta,
      kMac: mac,
      kSync: sync,
      phoneToken: b64Encode(token),
    );
  } finally {
    zeroBytes(token);
  }
}

Future<String> tokenHash(String token) async {
  return b64Encode(await _sha256Bytes(utf8Bytes(token)));
}

final RegExp _printableRunePattern = RegExp(
  r'^[\p{L}\p{M}\p{N}\p{P}\p{S} ]$',
  unicode: true,
);

bool _isPrintableDeviceRune(int rune) {
  if (rune == 0x20) {
    return true;
  }
  if (rune <= 0x1f || (rune >= 0x7f && rune <= 0x9f)) {
    return false;
  }
  return _printableRunePattern.hasMatch(String.fromCharCode(rune));
}

/// Nombre de dispositivo válido: 1 a 64 caracteres imprimibles, sin controles,
/// saltos de línea ni marcas de dirección.
bool isValidDeviceName(String name) {
  if (name.isEmpty || hasLoneSurrogate(name)) {
    return false;
  }
  final runes = name.runes.toList(growable: false);
  if (runes.length > 64) {
    return false;
  }
  for (final rune in runes) {
    if (!_isPrintableDeviceRune(rune)) {
      return false;
    }
  }
  return true;
}

/// Adapta el nombre del teléfono al contrato antes de enviarlo.
String adaptDeviceName(String raw) {
  if (hasLoneSurrogate(raw)) {
    return 'Celular Android';
  }
  final out = StringBuffer();
  var count = 0;
  var lastWasSpace = true;
  for (final rune in raw.runes) {
    if (!_isPrintableDeviceRune(rune)) {
      continue;
    }
    if (rune == 0x20) {
      if (lastWasSpace) {
        continue;
      }
      lastWasSpace = true;
    } else {
      lastWasSpace = false;
    }
    if (count >= 64) {
      break;
    }
    out.writeCharCode(rune);
    count++;
  }
  final adapted = out.toString().trim();
  return adapted.isEmpty ? 'Celular Android' : adapted;
}

const List<int> _p256SpkiPrefix = <int>[
  0x30,
  0x59,
  0x30,
  0x13,
  0x06,
  0x07,
  0x2a,
  0x86,
  0x48,
  0xce,
  0x3d,
  0x02,
  0x01,
  0x06,
  0x08,
  0x2a,
  0x86,
  0x48,
  0xce,
  0x3d,
  0x03,
  0x01,
  0x07,
  0x03,
  0x42,
  0x00,
  0x04,
];

bool _hasP256Prefix(List<int> spki) {
  if (spki.length != 91) {
    return false;
  }
  for (var i = 0; i < _p256SpkiPrefix.length; i++) {
    if (spki[i] != _p256SpkiPrefix[i]) {
      return false;
    }
  }
  return true;
}

/// SPKI DER de una clave pública ECDSA P-256 válida (punto en la curva).
bool isValidP256Spki(List<int> spki) {
  if (!_hasP256Prefix(spki)) {
    return false;
  }
  try {
    final domain = ECCurve_prime256v1();
    final x = _bytesToBigInt(spki.sublist(27, 59));
    final y = _bytesToBigInt(spki.sublist(59, 91));
    final point = domain.curve.createPoint(x, y, false);
    if (point.isInfinity || point.x == null || point.y == null) {
      return false;
    }
    return _isOnCurve(domain, point);
  } catch (_) {
    return false;
  }
}

bool isValidP256SpkiB64(String raw) {
  if (raw.isEmpty) {
    return false;
  }
  try {
    return isValidP256Spki(b64Decode(raw));
  } on ProtocolException {
    return false;
  }
}

bool isValidRequestVersion(int version) =>
    version == requestVersionV1 || version == requestVersionV2;

bool _validateAutoKey(String autoKey) {
  if (autoKey.isEmpty) {
    return true;
  }
  return isValidP256SpkiB64(autoKey);
}

/// Compromiso del PC que viaja en el QR.
Future<Uint8List> pairCommit({
  required Uint8List pcSigPub,
  required Uint8List ephPub,
  required Uint8List nonce,
  required String name,
}) async {
  if (pcSigPub.length != 32 ||
      ephPub.length != 32 ||
      nonce.length != 32 ||
      !isValidDeviceName(name)) {
    throw const ProtocolException();
  }
  return _sha256Bytes(
    lp([
      utf8Bytes('${protocolPrefix}pair-commit'),
      pcSigPub,
      ephPub,
      nonce,
      utf8Bytes(name),
    ]),
  );
}

/// Transcripción T del emparejamiento.
Future<Uint8List> pairTranscript({
  required String mailbox,
  required List<int> commit,
  required List<int> spki,
  required List<int> phoneEphPub,
  required String phoneName,
}) async {
  if (b64Decode(mailbox).length != 16 ||
      commit.length != 32 ||
      !_hasP256Prefix(spki) ||
      phoneEphPub.length != 32 ||
      !isValidDeviceName(phoneName)) {
    throw const ProtocolException();
  }
  return _sha256Bytes(
    lp([
      utf8Bytes('${protocolPrefix}pair'),
      utf8Bytes(mailbox),
      commit,
      spki,
      phoneEphPub,
      utf8Bytes(phoneName),
    ]),
  );
}

Future<Uint8List> pairOfferMac({
  required List<int> kPair,
  required List<int> transcript,
}) {
  if (kPair.length != 32 || transcript.length != 32) {
    return Future<Uint8List>.error(const ProtocolException());
  }
  return _hmacSha256(kPair, transcript);
}

class PairingOffer {
  const PairingOffer({
    required this.ephemeralSeed,
    required this.ephPub,
    required this.transcript,
    required this.mac,
  });

  final Uint8List ephemeralSeed;
  final Uint8List ephPub;
  final Uint8List transcript;
  final Uint8List mac;
}

Future<PairingOffer> createPairingOffer({
  required PairKeys keys,
  required String mailbox,
  required Uint8List commit,
  required Uint8List spki,
  required String phoneName,
  Uint8List? ephemeralSeed,
}) async {
  if (keys.kPair.length != 32) {
    throw const ProtocolException();
  }
  final generatedSeed = ephemeralSeed == null;
  final seed = ephemeralSeed ?? randomBytes(32);
  if (seed.length != 32) {
    if (generatedSeed) {
      zeroBytes(seed);
    }
    throw const ProtocolException();
  }
  try {
    final keyPair = await _x25519.newKeyPairFromSeed(seed);
    final publicKey = await keyPair.extractPublicKey();
    final ephPub = Uint8List.fromList(publicKey.bytes);
    if (ephPub.length != 32) {
      throw const ProtocolException();
    }
    final transcript = await pairTranscript(
      mailbox: mailbox,
      commit: commit,
      spki: spki,
      phoneEphPub: ephPub,
      phoneName: phoneName,
    );
    final mac = await pairOfferMac(kPair: keys.kPair, transcript: transcript);
    return PairingOffer(
      ephemeralSeed: generatedSeed ? seed : Uint8List.fromList(seed),
      ephPub: ephPub,
      transcript: transcript,
      mac: mac,
    );
  } catch (error) {
    if (generatedSeed) {
      zeroBytes(seed);
    }
    if (error is ProtocolException) {
      rethrow;
    }
    throw const ProtocolException();
  }
}

class PairReveal {
  const PairReveal({
    required this.pcSigPub,
    required this.pcEphPub,
    required this.nonce,
    required this.pcName,
  });

  final Uint8List pcSigPub;
  final Uint8List pcEphPub;
  final Uint8List nonce;
  final String pcName;

  factory PairReveal.fromJson(Map<String, dynamic> map) {
    if (map.length != 4 ||
        !map.containsKey('sigPub') ||
        !map.containsKey('ephPub') ||
        !map.containsKey('nonce') ||
        !map.containsKey('name')) {
      throw const ProtocolException();
    }
    final sigPubRaw = _requireString(map, 'sigPub');
    final ephPubRaw = _requireString(map, 'ephPub');
    final nonceRaw = _requireString(map, 'nonce');
    final name = _requireString(map, 'name');
    final sigPub = b64Decode(sigPubRaw);
    final ephPub = b64Decode(ephPubRaw);
    final nonce = b64Decode(nonceRaw);
    if (sigPub.length != 32 ||
        ephPub.length != 32 ||
        nonce.length != 32 ||
        !isValidDeviceName(name)) {
      throw const ProtocolException();
    }
    return PairReveal(
      pcSigPub: sigPub,
      pcEphPub: ephPub,
      nonce: nonce,
      pcName: name,
    );
  }
}

class PairedResult {
  const PairedResult({
    required this.root,
    required this.sas,
    required this.pcSigPub,
    required this.pcName,
  });

  final Uint8List root;
  final String sas;
  final Uint8List pcSigPub;
  final String pcName;
}

/// Verifica la revelación contra el compromiso del QR y deriva R y el código.
Future<PairedResult> finishPairing({
  required String mailbox,
  required Uint8List pairSecret,
  required Uint8List commit,
  required Uint8List phoneEphPrivateSeed,
  required Uint8List transcript,
  required PairReveal reveal,
}) async {
  if (b64Decode(mailbox).length != 16 ||
      pairSecret.length != 32 ||
      commit.length != 32 ||
      phoneEphPrivateSeed.length != 32 ||
      transcript.length != 32 ||
      reveal.pcSigPub.length != 32 ||
      reveal.pcEphPub.length != 32 ||
      reveal.nonce.length != 32 ||
      !isValidDeviceName(reveal.pcName)) {
    throw const ProtocolException();
  }
  final expectedCommit = await pairCommit(
    pcSigPub: reveal.pcSigPub,
    ephPub: reveal.pcEphPub,
    nonce: reveal.nonce,
    name: reveal.pcName,
  );
  if (!constantTimeEquals(expectedCommit, commit)) {
    throw const ProtocolException();
  }
  Uint8List? shared;
  Uint8List? ikm;
  try {
    final keyPair = await _x25519.newKeyPairFromSeed(phoneEphPrivateSeed);
    final sharedKey = await _x25519.sharedSecretKey(
      keyPair: keyPair,
      remotePublicKey: SimplePublicKey(
        reveal.pcEphPub,
        type: KeyPairType.x25519,
      ),
    );
    shared = Uint8List.fromList(await sharedKey.extractBytes());
    if (shared.length != 32 || shared.every((byte) => byte == 0)) {
      throw const ProtocolException();
    }
    ikm = Uint8List(64)
      ..setAll(0, pairSecret)
      ..setAll(32, shared);
    final root = await _hkdfSha256(
      ikm: ikm,
      salt: transcript,
      info: utf8Bytes('${protocolPrefix}root'),
    );
    final digest = await _sha256Bytes(
      lp([utf8Bytes('${protocolPrefix}sas'), transcript, reveal.nonce]),
    );
    final value =
        ByteData.sublistView(digest).getUint32(0, Endian.big) % 1000000;
    return PairedResult(
      root: root,
      sas: value.toString().padLeft(6, '0'),
      pcSigPub: Uint8List.fromList(reveal.pcSigPub),
      pcName: reveal.pcName,
    );
  } catch (error) {
    if (error is ProtocolException) {
      rethrow;
    }
    throw const ProtocolException();
  } finally {
    zeroBytes(shared);
    zeroBytes(ikm);
  }
}

/// Datos del QR de emparejamiento.
class PairingInvite {
  const PairingInvite({
    required this.workerUrl,
    required this.mailbox,
    required this.pairSecret,
    required this.commit,
    required this.keys,
  });

  final Uri workerUrl;
  final String mailbox;
  final Uint8List pairSecret;
  final Uint8List commit;
  final PairKeys keys;
}

String buildPairingQrPayload({
  required String workerUrl,
  required String mailbox,
  required Uint8List pairSecret,
  required Uint8List commit,
}) {
  final data = <String, dynamic>{
    'v': protocolVersion,
    'u': workerUrl,
    'm': mailbox,
    'k': b64Encode(pairSecret),
    'c': b64Encode(commit),
  };
  return 'countersign://pair?d=${b64Encode(utf8Bytes(jsonEncode(data)))}';
}

Future<PairingInvite> parsePairingQr(
  String raw, {
  required bool allowLocalHttp,
}) async {
  if (raw.isEmpty || raw.length > 16384) {
    throw const ProtocolException();
  }
  final uri = Uri.tryParse(raw);
  if (uri == null ||
      uri.scheme != 'countersign' ||
      uri.host != 'pair' ||
      uri.userInfo.isNotEmpty ||
      uri.hasPort ||
      uri.hasFragment ||
      (uri.path.isNotEmpty && uri.path != '/')) {
    throw const ProtocolException();
  }
  final params = uri.queryParametersAll;
  if (params.keys.length != 1 || params['d']?.length != 1) {
    throw const ProtocolException();
  }
  final encoded = params['d']!.single;
  final decoded = decodeJsonStrict(b64Decode(encoded));
  final map = _asStringMap(decoded);
  if (map.length != 5 ||
      !map.containsKey('v') ||
      !map.containsKey('u') ||
      !map.containsKey('m') ||
      !map.containsKey('k') ||
      !map.containsKey('c')) {
    throw const ProtocolException();
  }
  final version = map['v'];
  final rawUrl = map['u'];
  final mailbox = map['m'];
  final secretRaw = map['k'];
  final commitRaw = map['c'];
  if (version is! int ||
      version != protocolVersion ||
      rawUrl is! String ||
      mailbox is! String ||
      secretRaw is! String ||
      commitRaw is! String) {
    throw const ProtocolException();
  }
  final mailboxBytes = b64Decode(mailbox);
  final pairSecret = b64Decode(secretRaw);
  final commit = b64Decode(commitRaw);
  if (mailboxBytes.length != 16 ||
      pairSecret.length != 32 ||
      commit.length != 32) {
    throw const ProtocolException();
  }
  final workerUrl = validateWorkerUrl(rawUrl, allowLocalHttp: allowLocalHttp);
  final keys = await derivePairKeys(pairSecret, mailbox);
  return PairingInvite(
    workerUrl: workerUrl,
    mailbox: mailbox,
    pairSecret: pairSecret,
    commit: commit,
    keys: keys,
  );
}

Map<String, dynamic> _asStringMap(dynamic value) {
  if (value is! Map) {
    throw const ProtocolException();
  }
  final out = <String, dynamic>{};
  for (final entry in value.entries) {
    if (entry.key is! String) {
      throw const ProtocolException();
    }
    out[entry.key as String] = entry.value;
  }
  return out;
}

String _requireString(Map<String, dynamic> map, String key) {
  final value = map[key];
  if (value is! String) {
    throw const ProtocolException();
  }
  return value;
}

int _requireInt(Map<String, dynamic> map, String key) {
  final value = map[key];
  if (value is! int) {
    throw const ProtocolException();
  }
  return value;
}

List<String> _requireStringList(Map<String, dynamic> map, String key) {
  final value = map[key];
  if (value is! List) {
    throw const ProtocolException();
  }
  final out = <String>[];
  for (final item in value) {
    if (item is! String) {
      throw const ProtocolException();
    }
    out.add(item);
  }
  return List<String>.unmodifiable(out);
}

final RegExp _inputNamePattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_]{0,63}$');
final RegExp _credentialNamePattern = RegExp(r'^[a-z0-9][a-z0-9._-]{0,63}$');

bool isValidCredentialName(String name) =>
    _credentialNamePattern.hasMatch(name);

class RequestInput {
  const RequestInput({
    required this.name,
    required this.label,
    required this.type,
    required this.saved,
  });

  final String name;
  final String label;
  final String type;
  final String saved;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'name': name,
    'label': label,
    'type': type,
    'saved': saved,
  };

  factory RequestInput.fromMap(Map<String, dynamic> map) {
    return RequestInput(
      name: _requireString(map, 'name'),
      label: _requireString(map, 'label'),
      type: _requireString(map, 'type'),
      saved: _requireString(map, 'saved'),
    );
  }

  bool isValid() {
    if (!_inputNamePattern.hasMatch(name)) {
      return false;
    }
    if (type != inputTypeSecret && type != inputTypeText) {
      return false;
    }
    if (label.runes.length > 80) {
      return false;
    }
    if (saved.isNotEmpty && !_credentialNamePattern.hasMatch(saved)) {
      return false;
    }
    return true;
  }
}

List<RequestInput>? parseValidInputs(List<RequestInput> inputs) {
  if (inputs.length > maxInputs) {
    return null;
  }
  final seen = <String>{};
  for (final input in inputs) {
    if (!input.isValid() || !seen.add(input.name)) {
      return null;
    }
  }
  return inputs;
}

List<RequestInput> _requireInputList(Map<String, dynamic> map, String key) {
  final value = map[key];
  if (value is! List) {
    throw const ProtocolException();
  }
  final out = <RequestInput>[];
  for (final item in value) {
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
    out.add(RequestInput.fromMap(itemMap));
  }
  return out;
}

/// Contenido firmado de una solicitud (P).
class RequestPayload {
  const RequestPayload({
    required this.v,
    required this.id,
    required this.reason,
    required this.command,
    required this.inputs,
    required this.cwd,
    required this.host,
    required this.requester,
    required this.createdAt,
    required this.expiresAt,
    required this.ephPub,
  });

  final int v;
  final String id;
  final String reason;
  final List<String> command;
  final List<RequestInput> inputs;
  final String cwd;
  final String host;
  final String requester;
  final int createdAt;
  final int expiresAt;
  final String ephPub;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'v': v,
    'id': id,
    'reason': reason,
    'command': command,
    'inputs': inputs.map((input) => input.toJson()).toList(),
    'cwd': cwd,
    'host': host,
    'requester': requester,
    'createdAt': createdAt,
    'expiresAt': expiresAt,
    'ephPub': ephPub,
  };

  static RequestPayload fromBytes(Uint8List bytes) {
    final map = _asStringMap(decodeJsonStrict(bytes));
    final v = _requireInt(map, 'v');
    final id = _requireString(map, 'id');
    final reason = _requireString(map, 'reason');
    final command = _requireStringList(map, 'command');
    final inputs = _requireInputList(map, 'inputs');
    final cwd = _requireString(map, 'cwd');
    final host = _requireString(map, 'host');
    final requester = _requireString(map, 'requester');
    final createdAt = _requireInt(map, 'createdAt');
    final expiresAt = _requireInt(map, 'expiresAt');
    final ephPub = _requireString(map, 'ephPub');
    if (!isValidRequestVersion(v) || parseValidInputs(inputs) == null) {
      throw const ProtocolException();
    }
    if (inputs.isEmpty) {
      if (ephPub.isNotEmpty) {
        throw const ProtocolException();
      }
    } else {
      if (ephPub.isEmpty || b64Decode(ephPub).length != 32) {
        throw const ProtocolException();
      }
    }
    return RequestPayload(
      v: v,
      id: id,
      reason: reason,
      command: command,
      inputs: List<RequestInput>.unmodifiable(inputs),
      cwd: cwd,
      host: host,
      requester: requester,
      createdAt: createdAt,
      expiresAt: expiresAt,
      ephPub: ephPub,
    );
  }
}

class RequestEnvelope {
  const RequestEnvelope({
    required this.id,
    required this.expiresAt,
    required this.nonce,
    required this.box,
  });

  final String id;
  final int expiresAt;
  final String nonce;
  final String box;

  factory RequestEnvelope.fromJson(Map<String, dynamic> map) {
    return RequestEnvelope(
      id: _requireString(map, 'id'),
      expiresAt: _requireInt(map, 'expiresAt'),
      nonce: _requireString(map, 'nonce'),
      box: _requireString(map, 'box'),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'expiresAt': expiresAt,
    'nonce': nonce,
    'box': box,
  };
}

class DecryptedRequest {
  const DecryptedRequest({
    required this.mailbox,
    required this.envelope,
    required this.payload,
    required this.requestHash,
  });

  final String mailbox;
  final RequestEnvelope envelope;
  final RequestPayload payload;
  final Uint8List requestHash;

  int get expiresAt => envelope.expiresAt;
  String get id => envelope.id;
}

Uint8List requestMessage(String mailbox, String id, List<int> p) => lp([
  utf8Bytes('${protocolPrefix}request'),
  utf8Bytes(mailbox),
  utf8Bytes(id),
  p,
]);

Uint8List requestAad(String mailbox, String id, int expiresAt) => lp([
  utf8Bytes('${protocolPrefix}request-box'),
  utf8Bytes(mailbox),
  utf8Bytes(id),
  utf8Bytes(expiresAt.toString()),
]);

Uint8List secretAad(String mailbox, String id) => lp([
  utf8Bytes('${protocolPrefix}secret-box'),
  utf8Bytes(mailbox),
  utf8Bytes(id),
]);

Uint8List responseMessage(
  String mailbox,
  String id,
  List<int> requestHash,
  List<int> body,
) => lp([
  utf8Bytes('${protocolPrefix}response'),
  utf8Bytes(mailbox),
  utf8Bytes(id),
  requestHash,
  body,
]);

Future<Uint8List> _aeadEncrypt({
  required List<int> key,
  required List<int> nonce,
  required List<int> plain,
  required List<int> aad,
}) async {
  if (key.length != 32 || nonce.length != 12) {
    throw const ProtocolException();
  }
  try {
    final box = await _aesGcm.encrypt(
      plain,
      secretKey: SecretKey(key),
      nonce: nonce,
      aad: aad,
    );
    final mac = box.mac.bytes;
    final out = Uint8List(box.cipherText.length + mac.length);
    out.setAll(0, box.cipherText);
    out.setAll(box.cipherText.length, mac);
    return out;
  } catch (_) {
    throw const ProtocolException();
  }
}

Future<Uint8List> _aeadDecrypt({
  required List<int> key,
  required List<int> nonce,
  required List<int> cipherTextAndTag,
  required List<int> aad,
}) async {
  if (key.length != 32 || nonce.length != 12 || cipherTextAndTag.length < 16) {
    throw const ProtocolException();
  }
  final split = cipherTextAndTag.length - 16;
  final box = SecretBox(
    cipherTextAndTag.sublist(0, split),
    nonce: nonce,
    mac: Mac(cipherTextAndTag.sublist(split)),
  );
  try {
    final clear = await _aesGcm.decrypt(
      box,
      secretKey: SecretKey(key),
      aad: aad,
    );
    return Uint8List.fromList(clear);
  } catch (_) {
    throw const ProtocolException();
  }
}

/// Recuerda los id ya respondidos hasta que vencen.
class AnsweredIds {
  final Map<String, int> _entries = <String, int>{};

  static String _key(String mailbox, String id) => '$mailbox/$id';

  bool isAnswered(String mailbox, String id, int nowSeconds) {
    final key = _key(mailbox, id);
    final expiresAt = _entries[key];
    if (expiresAt == null) {
      return false;
    }
    if (nowSeconds >= expiresAt) {
      _entries.remove(key);
      return false;
    }
    return true;
  }

  void remember(String mailbox, String id, int expiresAt) {
    final key = _key(mailbox, id);
    final previous = _entries[key];
    if (previous == null || expiresAt > previous) {
      _entries[key] = expiresAt;
    }
  }

  void prune(int nowSeconds) {
    _entries.removeWhere((_, expiresAt) => nowSeconds >= expiresAt);
  }

  void forgetMailbox(String mailbox) {
    _entries.removeWhere((key, _) => key.startsWith('$mailbox/'));
  }

  Map<String, int> toJson() => <String, int>{
    for (final entry in _entries.entries) entry.key: entry.value,
  };

  static AnsweredIds fromJson(Map<String, dynamic> json) {
    final out = AnsweredIds();
    for (final entry in json.entries) {
      final value = entry.value;
      final parts = entry.key.split('/');
      if (parts.length != 2 || value is! int) {
        throw const ProtocolException();
      }
      final mailbox = parts[0];
      final id = parts[1];
      if (b64Decode(mailbox).length != 16 || b64Decode(id).length != 16) {
        throw const ProtocolException();
      }
      out.remember(mailbox, id, value);
    }
    return out;
  }
}

/// Abre y valida una solicitud recibida del Worker.
Future<DecryptedRequest> openRequest({
  required Keys keys,
  required Uint8List pcSigPub,
  required String mailbox,
  required RequestEnvelope envelope,
  required int nowSeconds,
  AnsweredIds? answered,
}) async {
  if (pcSigPub.length != 32 || b64Decode(envelope.id).length != 16) {
    throw const ProtocolException();
  }
  final nonce = b64Decode(envelope.nonce);
  final box = b64Decode(envelope.box);
  if (nonce.length != 12) {
    throw const ProtocolException();
  }
  final plain = await _aeadDecrypt(
    key: keys.kMeta,
    nonce: nonce,
    cipherTextAndTag: box,
    aad: requestAad(mailbox, envelope.id, envelope.expiresAt),
  );
  try {
    final signed = _asStringMap(decodeJsonStrict(plain));
    final pRaw = signed['p'];
    final sRaw = signed['s'];
    if (pRaw is! String || sRaw is! String) {
      throw const ProtocolException();
    }
    final pBytes = b64Decode(pRaw);
    final signatureBytes = b64Decode(sRaw);
    if (signatureBytes.length != 64) {
      throw const ProtocolException();
    }
    final signedMessage = requestMessage(mailbox, envelope.id, pBytes);
    var validSignature = false;
    try {
      validSignature = await _ed25519.verify(
        signedMessage,
        signature: Signature(
          signatureBytes,
          publicKey: SimplePublicKey(pcSigPub, type: KeyPairType.ed25519),
        ),
      );
    } catch (_) {
      validSignature = false;
    }
    if (!validSignature) {
      throw const ProtocolException();
    }
    final payload = RequestPayload.fromBytes(pBytes);
    if (!isValidRequestVersion(payload.v) ||
        payload.id != envelope.id ||
        payload.expiresAt != envelope.expiresAt) {
      throw const ProtocolException();
    }
    if (nowSeconds >= payload.expiresAt ||
        payload.createdAt > nowSeconds + 120) {
      throw const ProtocolException();
    }
    if (answered != null &&
        answered.isAnswered(mailbox, envelope.id, nowSeconds)) {
      throw const ProtocolException();
    }
    final hash = await _sha256Bytes(signedMessage);
    return DecryptedRequest(
      mailbox: mailbox,
      envelope: envelope,
      payload: payload,
      requestHash: hash,
    );
  } finally {
    zeroBytes(plain);
  }
}

/// Sella una solicitud como lo haría el PC. Se usa en pruebas y vectores.
Future<RequestEnvelope> sealRequest({
  required Keys keys,
  required Uint8List pcSeed,
  required String mailbox,
  required RequestPayload payload,
  Uint8List? nonce,
  String? envelopeIdOverride,
  int? envelopeExpiresAtOverride,
}) async {
  final envelopeId = envelopeIdOverride ?? payload.id;
  final envelopeExpiresAt = envelopeExpiresAtOverride ?? payload.expiresAt;
  final pcKeyPair = await _ed25519.newKeyPairFromSeed(pcSeed);
  final pBytes = utf8Bytes(jsonEncode(payload.toJson()));
  final message = requestMessage(mailbox, envelopeId, pBytes);
  final signature = await _ed25519.sign(message, keyPair: pcKeyPair);
  final plain = utf8Bytes(
    jsonEncode(<String, dynamic>{
      'p': b64Encode(pBytes),
      's': b64Encode(signature.bytes),
    }),
  );
  final nonceBytes = nonce ?? randomBytes(12);
  if (nonceBytes.length != 12) {
    throw const ProtocolException();
  }
  final box = await _aeadEncrypt(
    key: keys.kMeta,
    nonce: nonceBytes,
    plain: plain,
    aad: requestAad(mailbox, envelopeId, envelopeExpiresAt),
  );
  return RequestEnvelope(
    id: envelopeId,
    expiresAt: envelopeExpiresAt,
    nonce: b64Encode(nonceBytes),
    box: b64Encode(box),
  );
}

class PreparedApproval {
  const PreparedApproval({
    required this.bodyBytes,
    required this.bodyB64,
    required this.signingMessage,
    required this.alg,
    this.requestVersion = requestVersionV1,
    this.remember = 0,
    this.autoKey = '',
    this.hasInputs = false,
    this.allInputsSaved = false,
    this.decision = decisionApprove,
  });

  final Uint8List bodyBytes;
  final String bodyB64;
  final Uint8List signingMessage;
  final String alg;
  final int requestVersion;
  final int remember;
  final String autoKey;
  final bool hasInputs;
  final bool allInputsSaved;
  final String decision;
}

class WireResponse {
  const WireResponse({
    required this.body,
    required this.alg,
    required this.sig,
  });

  final String body;
  final String alg;
  final String sig;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'body': body,
    'alg': alg,
    'sig': sig,
  };
}

String _goJsonEncodeStrings(List<String> values) {
  // Go encoding/json escapa HTML y separadores U+2028/U+2029 por defecto.
  return jsonEncode(values)
      .replaceAll('<', '\\u003c')
      .replaceAll('>', '\\u003e')
      .replaceAll('&', '\\u0026')
      .replaceAll('\u2028', '\\u2028')
      .replaceAll('\u2029', '\\u2029');
}

/// Prepara el cuerpo de una aprobación. La firma ES256 se pide después a la
/// biometría; aquí nunca se firma.
Future<PreparedApproval> prepareApproval({
  required String mailbox,
  required DecryptedRequest request,
  required int decidedAt,
  List<String>? values,
  Uint8List? ephemeralSeed,
  Uint8List? nonce,
  int remember = 0,
  String autoKey = '',
}) async {
  final payload = request.payload;
  final version = payload.v;
  if (!isValidRequestVersion(version)) {
    throw const ProtocolException();
  }
  if (version == requestVersionV1) {
    if (remember != 0 || autoKey.isNotEmpty) {
      throw const ProtocolException();
    }
  } else {
    if (remember < 0 || remember > maxRememberSeconds) {
      throw const ProtocolException();
    }
    if (remember != 0 && payload.inputs.every((input) => input.saved.isEmpty)) {
      throw const ProtocolException();
    }
    if (!_validateAutoKey(autoKey)) {
      throw const ProtocolException();
    }
  }
  final String ephPubField;
  final String nonceField;
  final String ctField;
  if (payload.inputs.isEmpty) {
    if (values != null && values.isNotEmpty) {
      throw const ProtocolException();
    }
    ephPubField = '';
    nonceField = '';
    ctField = '';
  } else {
    if (values == null || values.length != payload.inputs.length) {
      throw const ProtocolException();
    }
    final pcEph = b64Decode(payload.ephPub);
    if (pcEph.length != 32) {
      throw const ProtocolException();
    }
    final SimpleKeyPair phoneEph;
    if (ephemeralSeed != null) {
      if (ephemeralSeed.length != 32) {
        throw const ProtocolException();
      }
      phoneEph = await _x25519.newKeyPairFromSeed(ephemeralSeed);
    } else {
      phoneEph = await _x25519.newKeyPair();
    }
    final phoneEphPub = (await phoneEph.extractPublicKey()).bytes;
    Uint8List? shared;
    Uint8List? keyMaterial;
    Uint8List? padded;
    try {
      final sharedKey = await _x25519.sharedSecretKey(
        keyPair: phoneEph,
        remotePublicKey: SimplePublicKey(pcEph, type: KeyPairType.x25519),
      );
      shared = Uint8List.fromList(await sharedKey.extractBytes());
      if (shared.length != 32 || shared.every((byte) => byte == 0)) {
        throw const ProtocolException();
      }
      keyMaterial = await _hkdfSha256(
        ikm: shared,
        salt: request.requestHash,
        info: lp([utf8Bytes('${protocolPrefix}secret'), pcEph, phoneEphPub]),
      );
      final valuesBytes = utf8Bytes(_goJsonEncodeStrings(values));
      if (valuesBytes.length > maxValuesBytes) {
        throw const ProtocolException();
      }
      padded = padSecret(valuesBytes);
      zeroBytes(valuesBytes);
      final nonceBytes = nonce ?? randomBytes(12);
      if (nonceBytes.length != 12) {
        throw const ProtocolException();
      }
      final ct = await _aeadEncrypt(
        key: keyMaterial,
        nonce: nonceBytes,
        plain: padded,
        aad: secretAad(mailbox, payload.id),
      );
      ephPubField = b64Encode(phoneEphPub);
      nonceField = b64Encode(nonceBytes);
      ctField = b64Encode(ct);
    } catch (error) {
      if (error is ProtocolException) {
        rethrow;
      }
      throw const ProtocolException();
    } finally {
      zeroBytes(shared);
      zeroBytes(keyMaterial);
      zeroBytes(padded);
    }
  }
  final body = <String, dynamic>{
    'v': version,
    'id': payload.id,
    'requestHash': b64Encode(request.requestHash),
    'decision': decisionApprove,
    'ephPub': ephPubField,
    'nonce': nonceField,
    'ct': ctField,
    'decidedAt': decidedAt,
    if (version == requestVersionV2) ...<String, dynamic>{
      'remember': remember,
      'autoKey': autoKey,
    },
  };
  final bodyBytes = utf8Bytes(jsonEncode(body));
  return PreparedApproval(
    bodyBytes: bodyBytes,
    bodyB64: b64Encode(bodyBytes),
    signingMessage: responseMessage(
      mailbox,
      payload.id,
      request.requestHash,
      bodyBytes,
    ),
    alg: algES256,
    requestVersion: version,
    remember: remember,
    autoKey: autoKey,
    hasInputs: payload.inputs.isNotEmpty,
    allInputsSaved:
        payload.inputs.isNotEmpty &&
        payload.inputs.every((input) => input.saved.isNotEmpty),
    decision: decisionApprove,
  );
}

WireResponse completeApproval(
  PreparedApproval prepared,
  Uint8List signatureBytes, {
  String alg = algES256,
}) {
  if (signatureBytes.isEmpty) {
    throw const ProtocolException();
  }
  if (alg != algES256 && alg != algES256A) {
    throw const ProtocolException();
  }
  if (alg == algES256A) {
    if (prepared.decision != decisionApprove ||
        prepared.requestVersion != requestVersionV2 ||
        prepared.remember != 0 ||
        prepared.autoKey.isNotEmpty ||
        !prepared.hasInputs ||
        !prepared.allInputsSaved) {
      throw const ProtocolException();
    }
  }
  return WireResponse(
    body: prepared.bodyB64,
    alg: alg,
    sig: b64Encode(signatureBytes),
  );
}

/// Construye un rechazo autenticado con HMAC. No usa la clave del teléfono.
Future<WireResponse> buildDeny({
  required Keys keys,
  required String mailbox,
  required DecryptedRequest request,
  required int decidedAt,
}) async {
  final payload = request.payload;
  final version = payload.v;
  if (!isValidRequestVersion(version)) {
    throw const ProtocolException();
  }
  final bodyBytes = utf8Bytes(
    jsonEncode(<String, dynamic>{
      'v': version,
      'id': payload.id,
      'requestHash': b64Encode(request.requestHash),
      'decision': decisionDeny,
      'ephPub': '',
      'nonce': '',
      'ct': '',
      'decidedAt': decidedAt,
      if (version == requestVersionV2) ...<String, dynamic>{
        'remember': 0,
        'autoKey': '',
      },
    }),
  );
  final message = responseMessage(
    mailbox,
    payload.id,
    request.requestHash,
    bodyBytes,
  );
  final signature = await _hmacSha256(keys.kMac, message);
  return WireResponse(
    body: b64Encode(bodyBytes),
    alg: algHS256,
    sig: b64Encode(signature),
  );
}

class VerifiedResponse {
  const VerifiedResponse({
    required this.decision,
    required this.values,
    this.remember = 0,
    this.autoKey = '',
  });

  final String decision;
  final List<String>? values;
  final int remember;
  final String autoKey;
}

Future<bool> _verifyP256DerSignature({
  required Uint8List spki,
  required List<int> message,
  required List<int> signatureDer,
}) async {
  try {
    const prefix = <int>[
      0x30,
      0x59,
      0x30,
      0x13,
      0x06,
      0x07,
      0x2a,
      0x86,
      0x48,
      0xce,
      0x3d,
      0x02,
      0x01,
      0x06,
      0x08,
      0x2a,
      0x86,
      0x48,
      0xce,
      0x3d,
      0x03,
      0x01,
      0x07,
      0x03,
      0x42,
      0x00,
    ];
    if (spki.length != 91 || spki[26] != 0x04) {
      return false;
    }
    for (var i = 0; i < prefix.length; i++) {
      if (spki[i] != prefix[i]) {
        return false;
      }
    }
    final domain = ECCurve_prime256v1();
    final x = _bytesToBigInt(spki.sublist(27, 59));
    final y = _bytesToBigInt(spki.sublist(59, 91));
    final point = domain.curve.createPoint(x, y, false);
    if (point.isInfinity ||
        point.x == null ||
        point.y == null ||
        !_isOnCurve(domain, point)) {
      return false;
    }
    final publicKey = ECPublicKey(point, domain);
    final parsed = _parseDerEcdsaSignature(signatureDer);
    if (parsed == null) {
      return false;
    }
    final signer = ECDSASigner(SHA256Digest());
    signer.init(false, PublicKeyParameter<ECPublicKey>(publicKey));
    return signer.verifySignature(
      Uint8List.fromList(message),
      ECSignature(parsed.$1, parsed.$2),
    );
  } catch (_) {
    return false;
  }
}

bool _isOnCurve(ECCurve_prime256v1 domain, ECPoint point) {
  final x = point.x!;
  final y = point.y!;
  final left = y.square();
  final right = x.square() * x + domain.curve.a! * x + domain.curve.b!;
  return left.toBigInteger() == right.toBigInteger();
}

BigInt _bytesToBigInt(List<int> bytes) {
  var value = BigInt.zero;
  for (final byte in bytes) {
    value = (value << 8) | BigInt.from(byte);
  }
  return value;
}

(int length, int offset)? _readDerLength(List<int> data, int offset) {
  if (offset >= data.length) {
    return null;
  }
  final first = data[offset];
  if (first < 0x80) {
    return (first, offset + 1);
  }
  final count = first & 0x7f;
  if (count == 0 || count > 2 || offset + 1 + count > data.length) {
    return null;
  }
  var length = 0;
  for (var i = 0; i < count; i++) {
    length = (length << 8) | data[offset + 1 + i];
  }
  if (length < 0x80) {
    return null;
  }
  return (length, offset + 1 + count);
}

(BigInt, BigInt)? _parseDerEcdsaSignature(List<int> der) {
  if (der.length < 8 || der[0] != 0x30) {
    return null;
  }
  final seqLen = _readDerLength(der, 1);
  if (seqLen == null || seqLen.$2 + seqLen.$1 != der.length) {
    return null;
  }
  var offset = seqLen.$2;
  BigInt? readInteger() {
    if (offset >= der.length || der[offset] != 0x02) {
      return null;
    }
    final len = _readDerLength(der, offset + 1);
    if (len == null || len.$1 == 0) {
      return null;
    }
    offset = len.$2;
    if (offset + len.$1 > der.length) {
      return null;
    }
    final bytes = der.sublist(offset, offset + len.$1);
    offset += len.$1;
    if ((bytes[0] & 0x80) != 0) {
      return null;
    }
    if (bytes.length > 1 && bytes[0] == 0 && (bytes[1] & 0x80) == 0) {
      return null;
    }
    return _bytesToBigInt(bytes);
  }

  final r = readInteger();
  final s = readInteger();
  if (r == null || s == null || offset != der.length) {
    return null;
  }
  return (r, s);
}

/// Verifica una respuesta como lo haría el PC. Un approve con HS256 se rechaza
/// siempre porque HS256 solo admite deny.
Future<VerifiedResponse> verifyResponse({
  required Keys keys,
  required Uint8List phoneSpki,
  required String mailbox,
  required String id,
  required Uint8List requestHash,
  required int expiresAt,
  required List<RequestInput> inputs,
  required WireResponse response,
  required int nowSeconds,
  Uint8List? pcEphemeralPrivateKey,
  int requestVersion = requestVersionV1,
  Uint8List? autoKeySpki,
}) async {
  if (!isValidRequestVersion(requestVersion) ||
      parseValidInputs(inputs) == null ||
      nowSeconds >= expiresAt) {
    throw const ProtocolException();
  }
  final bodyBytes = b64Decode(response.body);
  final signatureBytes = b64Decode(response.sig);
  final message = responseMessage(mailbox, id, requestHash, bodyBytes);
  final String allowedDecision;
  switch (response.alg) {
    case algES256:
      if (!await _verifyP256DerSignature(
        spki: phoneSpki,
        message: message,
        signatureDer: signatureBytes,
      )) {
        throw const ProtocolException();
      }
      allowedDecision = decisionApprove;
    case algES256A:
      if (requestVersion != requestVersionV2 ||
          autoKeySpki == null ||
          !isValidP256Spki(autoKeySpki)) {
        throw const ProtocolException();
      }
      if (!await _verifyP256DerSignature(
        spki: autoKeySpki,
        message: message,
        signatureDer: signatureBytes,
      )) {
        throw const ProtocolException();
      }
      allowedDecision = decisionApprove;
    case algHS256:
      final expected = await _hmacSha256(keys.kMac, message);
      if (!constantTimeEquals(expected, signatureBytes)) {
        throw const ProtocolException();
      }
      allowedDecision = decisionDeny;
    default:
      throw const ProtocolException();
  }
  final bodyMap = _asStringMap(decodeJsonStrict(bodyBytes));
  final v = _requireInt(bodyMap, 'v');
  final bodyId = _requireString(bodyMap, 'id');
  final bodyHash = _requireString(bodyMap, 'requestHash');
  final decision = _requireString(bodyMap, 'decision');
  final ephPub = _requireString(bodyMap, 'ephPub');
  final nonce = _requireString(bodyMap, 'nonce');
  final ct = _requireString(bodyMap, 'ct');
  _requireInt(bodyMap, 'decidedAt');
  final int remember;
  final String autoKey;
  if (requestVersion == requestVersionV2) {
    remember = _requireInt(bodyMap, 'remember');
    autoKey = _requireString(bodyMap, 'autoKey');
  } else {
    if (bodyMap.containsKey('remember') || bodyMap.containsKey('autoKey')) {
      throw const ProtocolException();
    }
    remember = 0;
    autoKey = '';
  }
  if (v != requestVersion ||
      bodyId != id ||
      bodyHash != b64Encode(requestHash) ||
      decision != allowedDecision) {
    throw const ProtocolException();
  }
  if (remember < 0 || remember > maxRememberSeconds) {
    throw const ProtocolException();
  }
  if (remember != 0) {
    if (decision != decisionApprove ||
        response.alg != algES256 ||
        inputs.every((input) => input.saved.isEmpty)) {
      throw const ProtocolException();
    }
  }
  if (!_validateAutoKey(autoKey)) {
    throw const ProtocolException();
  }
  if (autoKey.isNotEmpty &&
      (decision != decisionApprove || response.alg != algES256)) {
    throw const ProtocolException();
  }
  if (response.alg == algES256A) {
    if (decision != decisionApprove ||
        inputs.isEmpty ||
        inputs.any((input) => input.saved.isEmpty) ||
        remember != 0 ||
        autoKey.isNotEmpty) {
      throw const ProtocolException();
    }
  }
  if (decision == decisionDeny || inputs.isEmpty) {
    if (ephPub.isNotEmpty || nonce.isNotEmpty || ct.isNotEmpty) {
      throw const ProtocolException();
    }
    return VerifiedResponse(
      decision: decision,
      values: null,
      remember: remember,
      autoKey: autoKey,
    );
  }
  final phoneEph = b64Decode(ephPub);
  final nonceBytes = b64Decode(nonce);
  final ctBytes = b64Decode(ct);
  if (phoneEph.length != 32 ||
      nonceBytes.length != 12 ||
      ctBytes.length < 16 ||
      pcEphemeralPrivateKey == null ||
      pcEphemeralPrivateKey.length != 32) {
    throw const ProtocolException();
  }
  final pcEphKeyPair = await _x25519.newKeyPairFromSeed(pcEphemeralPrivateKey);
  final pcEphPub = (await pcEphKeyPair.extractPublicKey()).bytes;
  Uint8List? shared;
  Uint8List? keyMaterial;
  Uint8List? plain;
  try {
    final sharedKey = await _x25519.sharedSecretKey(
      keyPair: pcEphKeyPair,
      remotePublicKey: SimplePublicKey(phoneEph, type: KeyPairType.x25519),
    );
    shared = Uint8List.fromList(await sharedKey.extractBytes());
    if (shared.length != 32 || shared.every((byte) => byte == 0)) {
      throw const ProtocolException();
    }
    keyMaterial = await _hkdfSha256(
      ikm: shared,
      salt: requestHash,
      info: lp([utf8Bytes('${protocolPrefix}secret'), pcEphPub, phoneEph]),
    );
    plain = await _aeadDecrypt(
      key: keyMaterial,
      nonce: nonceBytes,
      cipherTextAndTag: ctBytes,
      aad: secretAad(mailbox, id),
    );
    final raw = unpadSecret(plain);
    try {
      final decoded = decodeJsonStrict(raw);
      if (decoded is! List || decoded.length != inputs.length) {
        throw const ProtocolException();
      }
      final values = <String>[];
      for (final item in decoded) {
        if (item is! String) {
          throw const ProtocolException();
        }
        values.add(item);
      }
      return VerifiedResponse(
        decision: decision,
        values: List<String>.unmodifiable(values),
        remember: remember,
        autoKey: autoKey,
      );
    } finally {
      zeroBytes(raw);
    }
  } catch (error) {
    if (error is ProtocolException) {
      rethrow;
    }
    throw const ProtocolException();
  } finally {
    zeroBytes(shared);
    zeroBytes(keyMaterial);
    zeroBytes(plain);
  }
}
