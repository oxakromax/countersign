import 'dart:async';
import 'dart:typed_data';

import 'package:pointycastle/api.dart'
    show KeyParameter, ParametersWithRandom, PrivateKeyParameter, SecureRandom;
import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/ecc/api.dart';
import 'package:pointycastle/ecc/curves/prime256v1.dart';
import 'package:pointycastle/signers/ecdsa_signer.dart';
import 'package:countersign/protocol/protocol.dart';
import 'package:countersign/services/push_service.dart';
import 'package:countersign/services/security_service.dart';
import 'package:countersign/services/worker_client.dart';
import 'package:countersign/state/app_controller.dart';
import 'package:countersign/state/stored_state.dart';

const String testMailbox = 'EBESExQVFhcYGRobHB0eHw';
const String testPairSecret = 'ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8';
const String testRoot = 'zZs-R3zIIED9_6tYeF5oXX-ZrGRTBdnoXH44owdQ7OI';
const String testPairingCommit = 'hNINdSAhE-sS66KVrQHCZkMXfcv9PnBGQZy-8OMsNgc';
const String testPcName = 'pc de prueba ñ';
const String testPcRevealEph = 'B6N8vBQgk8i3VdwbEOhstCY3StFqqFPtC9_AsrhtHHw';
const String testPairingNonce = 'cHFyc3R1dnd4eXp7fH1-f4CBgoOEhYaHiImKi4yNjo8';
const String testPcSeed = 'QEFCQ0RFRkdISUpLTE1OT1BRUlNUVVZXWFlaW1xdXl8';
const String testPcPub = 'JUO5L_EJVRFHatyDadtt3JM2ZaEZeN2hQE7hBmypVZ0';
const String testPhSpki =
    'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEv5fQ7hhmqsb4CCbrrcQvPYHhtrjymPXT6-dUK3y0g6fejxTd3pqi52Wy5g7OYM-hsJVoOo9vYq-LrO5_TfoY6g';
const String testPcEphPub = 'ST6C_HRGSlkmiBdiPSBTxeuOLMSpiLT-4XnsawENUx0';
const String testWorkerUrl = 'https://vb.example.workers.dev';

class FakeClock {
  FakeClock(this.now);

  DateTime now;

  DateTime call() => now;

  void advance(Duration duration) {
    now = now.add(duration);
  }
}

Future<Keys> testKeys() async {
  return deriveKeys(b64Decode(testRoot), testMailbox);
}

PairReveal testReveal({
  String pcName = testPcName,
  String sigPub = testPcPub,
  String ephPub = testPcRevealEph,
  String nonce = testPairingNonce,
}) {
  return PairReveal(
    pcSigPub: b64Decode(sigPub),
    pcEphPub: b64Decode(ephPub),
    nonce: b64Decode(nonce),
    pcName: pcName,
  );
}

String testPairingQr({
  String workerUrl = testWorkerUrl,
  String mailbox = testMailbox,
  String pairSecret = testPairSecret,
  String commit = testPairingCommit,
}) {
  return buildPairingQrPayload(
    workerUrl: workerUrl,
    mailbox: mailbox,
    pairSecret: b64Decode(pairSecret),
    commit: b64Decode(commit),
  );
}

StoredPairing testStoredPairing({
  String workerUrl = testWorkerUrl,
  String pcName = 'PC de prueba',
  List<StoredCredential> credentials = const <StoredCredential>[],
  String? deliveredAutoKey,
}) {
  return StoredPairing(
    mailbox: testMailbox,
    workerUrl: workerUrl,
    pcName: pcName,
    pcSigPub: testPcPub,
    root: testRoot,
    credentials: credentials,
    deliveredAutoKey: deliveredAutoKey,
  );
}

int _requestCounter = 0;

String nextTestId() {
  final bytes = Uint8List(16);
  var value = ++_requestCounter;
  for (var i = 15; i >= 0; i--) {
    bytes[i] = value & 0xff;
    value >>= 8;
  }
  bytes[0] = 0x42;
  return b64Encode(bytes);
}

RequestInput testInput({
  String name = 'NPM_TOKEN',
  String label = 'Token de npm',
  String type = inputTypeSecret,
  String saved = 'npm-publicar',
}) {
  return RequestInput(name: name, label: label, type: type, saved: saved);
}

Future<RequestPayload> testPayload({
  int v = protocolVersion,
  String? id,
  String reason = 'publicar el paquete',
  List<String> command = const ['npm', 'publish'],
  List<RequestInput>? inputs,
  String cwd = '/tmp/demo',
  String host = 'PC de prueba',
  String requester = 'claude',
  required int createdAt,
  required int expiresAt,
}) async {
  final resolvedInputs = inputs ?? <RequestInput>[testInput()];
  return RequestPayload(
    v: v,
    id: id ?? nextTestId(),
    reason: reason,
    command: command,
    inputs: resolvedInputs,
    cwd: cwd,
    host: host,
    requester: requester,
    createdAt: createdAt,
    expiresAt: expiresAt,
    ephPub: resolvedInputs.isEmpty ? '' : testPcEphPub,
  );
}

Future<RequestEnvelope> testEnvelope({
  Keys? keys,
  RequestPayload? payload,
  Uint8List? nonce,
}) async {
  final resolvedKeys = keys ?? await testKeys();
  final resolvedPayload =
      payload ??
      await testPayload(createdAt: 1800000000, expiresAt: 1800000300);
  return sealRequest(
    keys: resolvedKeys,
    pcSeed: b64Decode(testPcSeed),
    mailbox: testMailbox,
    payload: resolvedPayload,
    nonce: nonce,
  );
}

Future<PendingRequest> testPendingRequest({
  Keys? keys,
  RequestPayload? payload,
  StoredPairing? pairing,
  int nowSeconds = 1800000000,
}) async {
  final resolvedPairing = pairing ?? testStoredPairing();
  final resolvedKeys = keys ?? await resolvedPairing.deriveKeys();
  final resolvedPayload =
      payload ??
      await testPayload(createdAt: nowSeconds, expiresAt: nowSeconds + 300);
  final envelope = await sealRequest(
    keys: resolvedKeys,
    pcSeed: b64Decode(testPcSeed),
    mailbox: resolvedPairing.mailbox,
    payload: resolvedPayload,
  );
  final request = await openRequest(
    keys: resolvedKeys,
    pcSigPub: b64Decode(testPcPub),
    mailbox: resolvedPairing.mailbox,
    envelope: envelope,
    nowSeconds: nowSeconds,
  );
  return PendingRequest(pairing: resolvedPairing, request: request);
}

String fakeEncode(Uint8List value, Uint8List aad) {
  final obfuscated = value.map((byte) => byte ^ 0x5a).toList();
  return '${b64Encode(aad)}:${b64Encode(obfuscated)}';
}

Uint8List fakeDecode(String cipher, Uint8List aad) {
  final parts = cipher.split(':');
  if (parts.length != 2 || parts[0] != b64Encode(aad)) {
    throw const SecurityException('error');
  }
  final data = b64Decode(parts[1]);
  return Uint8List.fromList(data.map((byte) => byte ^ 0x5a).toList());
}

String fakeCipherFor(String mailbox, String name, String value) {
  return fakeEncode(utf8Bytes(value), credentialAad(mailbox, name));
}

FakeP256Key _makeFakeP256Key(List<int> seed) {
  final domain = ECCurve_prime256v1();
  final digest = SHA256Digest().process(Uint8List.fromList(seed));
  var d = _bytesToBigInt(digest) % (domain.n - BigInt.one) + BigInt.one;
  final point = domain.G * d;
  final x = _bigIntTo32(point!.x!.toBigInteger()!);
  final y = _bigIntTo32(point.y!.toBigInteger()!);
  final spki = Uint8List.fromList(<int>[..._p256SpkiHeader, ...x, ...y]);
  return FakeP256Key(
    spki: spki,
    privateKey: ECPrivateKey(d, domain),
    scalar: Uint8List.fromList(digest),
  );
}

Uint8List _signFakeP256(FakeP256Key key, Uint8List data) {
  final signer = ECDSASigner(SHA256Digest());
  final nonceSeed = SHA256Digest().process(
    Uint8List.fromList(<int>[...key.scalar, ...data]),
  );
  final random = SecureRandom('Fortuna')..seed(KeyParameter(nonceSeed));
  signer.init(
    true,
    ParametersWithRandom(
      PrivateKeyParameter<ECPrivateKey>(key.privateKey),
      random,
    ),
  );
  final signature = signer.generateSignature(data) as ECSignature;
  return _encodeDerSignature(signature.r, signature.s);
}

class FakeP256Key {
  const FakeP256Key({
    required this.spki,
    required this.privateKey,
    required this.scalar,
  });

  final Uint8List spki;
  final ECPrivateKey privateKey;
  final Uint8List scalar;
}

class FakeSecurityService implements SecurityService {
  BiometricAvailability biometric = BiometricAvailability.available;
  bool hasKey = true;
  bool hardwareSupported = true;
  SecurityException? ensureKeyError;
  bool throwStatusError = false;
  bool failRead = false;
  String readErrorCode = 'secureStore';
  bool failWrite = false;
  Future<void> Function()? onWrite;
  Future<void> Function()? onCancel;
  bool failDeleteKey = false;
  bool failDeleteAutoKey = false;
  int writeCalls = 0;
  String securityLevel = 'strongbox';
  Uint8List spki = b64Decode(testPhSpki);
  String deviceNameValue = 'POCO de prueba ñ';
  int statusCalls = 0;
  int ensureKeyCalls = 0;
  int authorizeCalls = 0;
  int completeCalls = 0;
  int cancelCalls = 0;
  int confirmCalls = 0;
  final List<String> confirmPrompts = <String>[];
  int encryptCalls = 0;
  final List<bool> encryptCreateFlags = <bool>[];
  int decryptCalls = 0;
  int reencryptCalls = 0;
  int deleteKeyCalls = 0;
  int getAutoKeyCalls = 0;
  int ensureAutoKeyCalls = 0;
  int deleteAutoKeyCalls = 0;
  int signAutoKeyCalls = 0;
  int encryptAutoRuleCalls = 0;
  int decryptAutoRuleCalls = 0;
  int reencryptAutoRuleCalls = 0;
  int _autoKeySerial = 0;
  final Map<String, FakeP256Key> autoKeys = <String, FakeP256Key>{};
  final List<String> deletedAutoKeyMailboxes = <String>[];
  final List<String> callOrder = <String>[];
  final List<String> authorizeSummaries = <String>[];
  final List<ApprovalPromptTexts> authorizePrompts = <ApprovalPromptTexts>[];
  final List<Uint8List> completeInputs = <Uint8List>[];
  final Map<String, String> storage = <String, String>{};

  Future<AuthOutcome> Function(ApprovalPromptTexts prompt)? onAuthorize;
  Future<AuthOutcome> Function(String prompt)? onConfirmBiometric;
  Future<SignOutcome> Function(Uint8List data)? onComplete;
  Future<SignOutcome> Function(String mailbox, Uint8List data)? onSignAutoKey;
  Future<String> Function(Uint8List value, Uint8List aad, String prompt)?
  onEncryptCredential;
  Future<Uint8List> Function(String ciphertext, Uint8List aad, String prompt)?
  onDecryptCredential;
  Future<String> Function(
    String ciphertext,
    Uint8List oldAad,
    Uint8List newAad,
    String prompt,
  )?
  onReencryptCredential;

  @override
  Future<SecurityStatus> status() async {
    statusCalls++;
    if (throwStatusError) {
      throw const SecurityException('unavailable');
    }
    return SecurityStatus(biometric: biometric, hasKey: hasKey);
  }

  @override
  Future<PhoneKey> ensurePhoneKey({required bool createIfMissing}) async {
    ensureKeyCalls++;
    final error = ensureKeyError;
    if (error != null) {
      throw error;
    }
    if (!hardwareSupported) {
      throw const SecurityException('noHardware');
    }
    if (!hasKey && !createIfMissing) {
      throw const SecurityException('unavailable');
    }
    hasKey = true;
    return PhoneKey(
      spki: Uint8List.fromList(spki),
      securityLevel: securityLevel,
    );
  }

  @override
  Future<void> deletePhoneKey() async {
    deleteKeyCalls++;
    if (failDeleteKey) {
      throw const SecurityException('keyDeleteFailed');
    }
    hasKey = false;
    autoKeys.clear();
  }

  @override
  Future<AuthOutcome> authorizeApproval({
    required String title,
    required String subtitle,
    required String description,
  }) async {
    authorizeCalls++;
    callOrder.add('authorize');
    final prompt = ApprovalPromptTexts(
      title: title,
      subtitle: subtitle,
      description: description,
    );
    authorizePrompts.add(prompt);
    authorizeSummaries.add(description);
    final handler = onAuthorize;
    if (handler != null) {
      return handler(prompt);
    }
    if (biometric != BiometricAvailability.available) {
      return AuthOutcome.failure(
        biometric == BiometricAvailability.changed ? 'changed' : 'unavailable',
      );
    }
    return const AuthOutcome.success();
  }

  @override
  Future<SignOutcome> completeApproval({required Uint8List data}) async {
    completeCalls++;
    callOrder.add('complete');
    completeInputs.add(Uint8List.fromList(data));
    final handler = onComplete;
    if (handler != null) {
      return handler(data);
    }
    return SignOutcome.success(
      Uint8List.fromList([0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x01]),
    );
  }

  @override
  Future<void> cancelApproval() async {
    cancelCalls++;
    callOrder.add('cancel');
    await onCancel?.call();
  }

  @override
  Future<AuthOutcome> confirmBiometric({required String prompt}) async {
    confirmCalls++;
    confirmPrompts.add(prompt);
    callOrder.add('confirm');
    final handler = onConfirmBiometric;
    if (handler != null) {
      return handler(prompt);
    }
    if (biometric != BiometricAvailability.available) {
      return AuthOutcome.failure(
        biometric == BiometricAvailability.changed ? 'changed' : 'unavailable',
      );
    }
    return const AuthOutcome.success();
  }

  @override
  Future<Uint8List?> getAutoKeySpki({required String mailbox}) async {
    getAutoKeyCalls++;
    final key = autoKeys[mailbox];
    return key == null ? null : Uint8List.fromList(key.spki);
  }

  @override
  Future<Uint8List> ensureAutoKey({required String mailbox}) async {
    ensureAutoKeyCalls++;
    final existing = autoKeys[mailbox];
    if (existing != null) {
      return Uint8List.fromList(existing.spki);
    }
    if (!hardwareSupported) {
      throw const SecurityException('noHardware');
    }
    _autoKeySerial++;
    final seed = <int>[
      ...utf8Bytes(mailbox),
      _autoKeySerial & 0xff,
      (_autoKeySerial >> 8) & 0xff,
      (_autoKeySerial >> 16) & 0xff,
      (_autoKeySerial >> 24) & 0xff,
    ];
    final key = _makeFakeP256Key(seed);
    autoKeys[mailbox] = key;
    return Uint8List.fromList(key.spki);
  }

  @override
  Future<void> deleteAutoKey({required String mailbox}) async {
    deleteAutoKeyCalls++;
    deletedAutoKeyMailboxes.add(mailbox);
    if (failDeleteAutoKey) {
      throw const SecurityException('keyDeleteFailed');
    }
    autoKeys.remove(mailbox);
  }

  @override
  Future<SignOutcome> signWithAutoKey({
    required String mailbox,
    required Uint8List data,
  }) async {
    signAutoKeyCalls++;
    callOrder.add('signAuto');
    final handler = onSignAutoKey;
    if (handler != null) {
      return handler(mailbox, data);
    }
    final key = autoKeys[mailbox];
    if (key == null) {
      return const SignOutcome.failure('unavailable');
    }
    return SignOutcome.success(_signFakeP256(key, data));
  }

  @override
  Future<String> encryptAutoRule({
    required Uint8List value,
    required Uint8List aad,
  }) async {
    encryptAutoRuleCalls++;
    callOrder.add('encryptAutoRule');
    if (!hardwareSupported) {
      throw const SecurityException('noHardware');
    }
    return fakeEncode(value, aad);
  }

  @override
  Future<Uint8List> decryptAutoRule({
    required String ciphertext,
    required Uint8List aad,
  }) async {
    decryptAutoRuleCalls++;
    callOrder.add('decryptAutoRule');
    // Como el canal real: una vista de solo lectura.
    return fakeDecode(ciphertext, aad).asUnmodifiableView();
  }

  @override
  Future<String> reencryptAutoRule({
    required String ciphertext,
    required Uint8List oldAad,
    required Uint8List newAad,
  }) async {
    reencryptAutoRuleCalls++;
    callOrder.add('reencryptAutoRule');
    final value = fakeDecode(ciphertext, oldAad);
    try {
      return fakeEncode(value, newAad);
    } finally {
      value.fillRange(0, value.length, 0);
    }
  }

  @override
  Future<String> encryptCredential({
    required Uint8List value,
    required Uint8List aad,
    required String prompt,
    required bool createIfMissing,
  }) async {
    encryptCalls++;
    encryptCreateFlags.add(createIfMissing);
    callOrder.add('encrypt');
    final handler = onEncryptCredential;
    if (handler != null) {
      return handler(value, aad, prompt);
    }
    return fakeEncode(value, aad);
  }

  @override
  Future<Uint8List> decryptCredential({
    required String ciphertext,
    required Uint8List aad,
    required String prompt,
  }) async {
    decryptCalls++;
    callOrder.add('decrypt');
    final handler = onDecryptCredential;
    if (handler != null) {
      return handler(ciphertext, aad, prompt);
    }
    // Como el canal real: una vista de solo lectura.
    return fakeDecode(ciphertext, aad).asUnmodifiableView();
  }

  @override
  Future<String> reencryptCredential({
    required String ciphertext,
    required Uint8List oldAad,
    required Uint8List newAad,
    required String prompt,
  }) async {
    reencryptCalls++;
    callOrder.add('reencrypt');
    final handler = onReencryptCredential;
    if (handler != null) {
      return handler(ciphertext, oldAad, newAad, prompt);
    }
    final value = fakeDecode(ciphertext, oldAad);
    try {
      return fakeEncode(value, newAad);
    } finally {
      value.fillRange(0, value.length, 0);
    }
  }

  @override
  Future<String> deviceName() async => deviceNameValue;

  @override
  Future<String?> readSecure(String key) async {
    if (failRead) {
      throw SecurityException(readErrorCode);
    }
    return storage[key];
  }

  @override
  Future<void> writeSecure(String key, String value) async {
    writeCalls++;
    if (failWrite) {
      throw const SecurityException('secureStore');
    }
    await onWrite?.call();
    storage[key] = value;
  }

  @override
  Future<void> deleteSecure(String key) async {
    storage.remove(key);
  }
}

class RecordedPairing {
  RecordedPairing({
    required this.baseUrl,
    required this.mailbox,
    required this.pairToken,
    required this.spki,
    required this.ephPub,
    required this.name,
    required this.mac,
    required this.pushToken,
  });

  final Uri baseUrl;
  final String mailbox;
  final String pairToken;
  final String spki;
  final String ephPub;
  final String name;
  final String mac;
  final String pushToken;
}

class RecordedResponse {
  RecordedResponse({
    required this.mailbox,
    required this.requestId,
    required this.response,
  });

  final String mailbox;
  final String requestId;
  final WireResponse response;
}

class FakeWorkerClient implements WorkerClient {
  final Map<String, List<RequestEnvelope>> envelopesByMailbox =
      <String, List<RequestEnvelope>>{};
  final List<RequestEnvelope> fallbackEnvelopes = <RequestEnvelope>[];
  final List<RecordedPairing> pairingCalls = <RecordedPairing>[];
  final List<RecordedResponse> responseCalls = <RecordedResponse>[];
  final List<String> pushCalls = <String>[];
  final List<String> deletedMailboxes = <String>[];
  final List<String> deletedTokens = <String>[];
  bool offline = false;
  Duration? getRequestsDelay;
  Future<List<RequestEnvelope>> Function(String mailbox)? onGetRequests;
  WorkerException? pairError;
  WorkerException? requestError;
  WorkerException? deleteError;
  WorkerException? revealError;
  PairReveal? reveal;
  Future<PairReveal?> Function(String mailbox, String pairToken)? onReveal;
  int getRevealCalls = 0;
  ResponseUploadResult uploadResult = ResponseUploadResult.sent;
  WorkerException? uploadError;
  Future<ResponseUploadResult> Function(RecordedResponse response)? onUpload;
  int getRequestsCalls = 0;
  int putPairingCalls = 0;
  int deleteCalls = 0;

  @override
  Future<void> putPairing({
    required Uri baseUrl,
    required String mailbox,
    required String pairToken,
    required String spki,
    required String ephPub,
    required String name,
    required String mac,
    required String pushToken,
  }) async {
    putPairingCalls++;
    if (offline) {
      throw const WorkerException(WorkerErrorKind.offline);
    }
    final error = pairError;
    if (error != null) {
      throw error;
    }
    pairingCalls.add(
      RecordedPairing(
        baseUrl: baseUrl,
        mailbox: mailbox,
        pairToken: pairToken,
        spki: spki,
        ephPub: ephPub,
        name: name,
        mac: mac,
        pushToken: pushToken,
      ),
    );
  }

  @override
  Future<PairReveal?> getPairingReveal({
    required Uri baseUrl,
    required String mailbox,
    required String pairToken,
  }) async {
    getRevealCalls++;
    if (offline) {
      throw const WorkerException(WorkerErrorKind.offline);
    }
    final error = revealError;
    if (error != null) {
      throw error;
    }
    final handler = onReveal;
    if (handler != null) {
      return handler(mailbox, pairToken);
    }
    return reveal;
  }

  @override
  Future<RequestsPage> getRequests({
    required Uri baseUrl,
    required String mailbox,
    required String token,
    int? syncAck,
  }) async {
    getRequestsCalls++;
    syncAcks.add(syncAck);
    final delay = getRequestsDelay;
    if (delay != null) {
      await Future<void>.delayed(delay);
    }
    if (offline) {
      throw const WorkerException(WorkerErrorKind.offline);
    }
    final error = requestError;
    if (error != null) {
      throw error;
    }
    final handler = onGetRequests;
    if (handler != null) {
      return RequestsPage(await handler(mailbox));
    }
    return RequestsPage(
      List<RequestEnvelope>.of(
        envelopesByMailbox[mailbox] ?? fallbackEnvelopes,
      ),
      syncAck == null ? const <SyncMessage>[] : _vaultPage(mailbox, syncAck),
    );
  }

  /// Lo que guarda el Worker de la bóveda de cada PC, y lo que recibió.
  final Map<String, List<SyncMessage>> vaultChanges =
      <String, List<SyncMessage>>{};
  final List<SyncMessage> syncSent = <SyncMessage>[];
  final List<int?> syncAcks = <int?>[];
  int syncCalls = 0;

  /// Los mensajes que solo llevan el catálogo del celular (sin cambios ni
  /// huella) van aparte: no cuentan en [syncSent] ni en [syncCalls],
  /// para que las pruebas de lo demás no dependan de ellos. Cada una de esas
  /// llamadas se cuenta en [catalogCalls].
  final List<SyncMessage> catalogSent = <SyncMessage>[];
  int catalogCalls = 0;

  Future<bool> _isCatalogOnly(String mailbox, SyncMessage message) async {
    try {
      final batch = await openSyncFromPhone(
        keys: await testKeys(),
        phoneSpki: b64Decode(testPhSpki),
        mailbox: mailbox,
        message: message,
      );
      return batch.ops.isEmpty && !batch.signed && batch.catalog != null;
    } on ProtocolException {
      return false;
    }
  }

  WorkerException? syncError;

  /// Corre dentro de la consulta de sincronización, antes de responder.
  Future<void> Function()? onSync;

  List<SyncMessage> _vaultPage(String mailbox, int ack) {
    final waiting = vaultChanges[mailbox] ?? <SyncMessage>[];
    waiting.removeWhere((message) => message.seq <= ack);
    return List<SyncMessage>.of(waiting);
  }

  @override
  Future<List<SyncMessage>> sync({
    required Uri baseUrl,
    required String mailbox,
    required String token,
    required int ack,
    SyncMessage? message,
  }) async {
    final catalogOnly =
        message != null && await _isCatalogOnly(mailbox, message);
    if (catalogOnly) {
      catalogCalls++;
    } else {
      syncCalls++;
    }
    if (offline) {
      throw const WorkerException(WorkerErrorKind.offline);
    }
    final error = syncError;
    if (error != null) {
      throw error;
    }
    if (catalogOnly) {
      catalogSent.add(message);
      return _vaultPage(mailbox, ack);
    }
    if (message != null) {
      syncSent.add(message);
    }
    await onSync?.call();
    return _vaultPage(mailbox, ack);
  }

  @override
  Future<ResponseUploadResult> putResponse({
    required Uri baseUrl,
    required String mailbox,
    required String token,
    required String requestId,
    required WireResponse response,
  }) async {
    if (offline) {
      throw const WorkerException(WorkerErrorKind.offline);
    }
    final error = uploadError;
    if (error != null) {
      throw error;
    }
    final recorded = RecordedResponse(
      mailbox: mailbox,
      requestId: requestId,
      response: response,
    );
    responseCalls.add(recorded);
    final handler = onUpload;
    if (handler != null) {
      return handler(recorded);
    }
    return uploadResult;
  }

  @override
  Future<void> putPush({
    required Uri baseUrl,
    required String mailbox,
    required String token,
    required String pushToken,
  }) async {
    if (offline) {
      throw const WorkerException(WorkerErrorKind.offline);
    }
    pushCalls.add(pushToken);
  }

  @override
  Future<void> deleteMailbox({
    required Uri baseUrl,
    required String mailbox,
    required String token,
  }) async {
    deleteCalls++;
    if (offline) {
      throw const WorkerException(WorkerErrorKind.offline);
    }
    final error = deleteError;
    if (error != null) {
      throw error;
    }
    deletedMailboxes.add(mailbox);
    deletedTokens.add(token);
  }
}

class AutoDeliveredNotice {
  const AutoDeliveredNotice({
    required this.credentialNames,
    required this.pcName,
    this.mailbox,
    this.requestId,
  });

  final List<String> credentialNames;
  final String pcName;
  final String? mailbox;
  final String? requestId;
}

class FakePushService implements PushService {
  String? token;
  bool initialized = false;
  bool disposed = false;
  int tokenCalls = 0;
  final StreamController<PushTarget> openedController =
      StreamController<PushTarget>.broadcast();
  final StreamController<PushTarget> messageController =
      StreamController<PushTarget>.broadcast();
  final StreamController<String> tokenController =
      StreamController<String>.broadcast();

  @override
  Future<void> initialize() async {
    initialized = true;
  }

  @override
  Future<String?> getToken() async {
    tokenCalls++;
    return token;
  }

  @override
  Stream<PushTarget> get onNotificationOpened => openedController.stream;

  @override
  Stream<PushTarget> get onMessage => messageController.stream;

  @override
  Stream<String> get onTokenRefresh => tokenController.stream;

  final StreamController<SyncPush> syncController =
      StreamController<SyncPush>.broadcast();
  final StreamController<String> syncOpenedController =
      StreamController<String>.broadcast();
  int clearedSyncNotices = 0;

  @override
  Stream<SyncPush> get onSync => syncController.stream;

  @override
  Stream<String> get onSyncOpened => syncOpenedController.stream;

  @override
  Future<void> clearSyncNotices() async {
    clearedSyncNotices++;
  }

  final List<Set<String>> syncedNotifications = <Set<String>>[];

  @override
  Future<void> syncPendingNotifications(
    Iterable<PushTarget> stillPending,
  ) async {
    syncedNotifications.add(
      stillPending.map((t) => '${t.mailbox}/${t.requestId}').toSet(),
    );
  }

  bool fullScreen = true;
  bool grantOnRequest = true;
  int fullScreenRequests = 0;
  final List<AutoDeliveredNotice> autoDelivered = <AutoDeliveredNotice>[];

  @override
  Future<bool> fullScreenAllowed() async => fullScreen;

  @override
  Future<bool> requestFullScreen() async {
    fullScreenRequests++;
    if (grantOnRequest) {
      fullScreen = true;
    }
    return fullScreen;
  }

  @override
  Future<void> notifyAutoDelivered({
    required List<String> credentialNames,
    required String pcName,
    String? mailbox,
    String? requestId,
  }) async {
    autoDelivered.add(
      AutoDeliveredNotice(
        credentialNames: List<String>.unmodifiable(credentialNames),
        pcName: pcName,
        mailbox: mailbox,
        requestId: requestId,
      ),
    );
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    await openedController.close();
    await messageController.close();
    await tokenController.close();
    await syncController.close();
    await syncOpenedController.close();
  }
}

Future<Uint8List> signWithVectorPhoneKey(Uint8List message) async {
  final domain = ECCurve_prime256v1();
  final d = _bytesToBigInt(
    b64Decode('YGFiY2RlZmdoaWprbG1ub3BxcnN0dXZ3eHl6e3x9fn8'),
  );
  final privateKey = ECPrivateKey(d, domain);
  final signer = ECDSASigner(SHA256Digest());
  final random = SecureRandom('Fortuna')
    ..seed(
      KeyParameter(Uint8List.fromList(List<int>.generate(32, (i) => i + 1))),
    );
  signer.init(
    true,
    ParametersWithRandom(PrivateKeyParameter<ECPrivateKey>(privateKey), random),
  );
  final signature = signer.generateSignature(message) as ECSignature;
  return _encodeDerSignature(signature.r, signature.s);
}

BigInt _bytesToBigInt(List<int> bytes) {
  var value = BigInt.zero;
  for (final byte in bytes) {
    value = (value << 8) | BigInt.from(byte);
  }
  return value;
}

Uint8List _encodeDerInteger(BigInt value) {
  var current = value;
  final bytes = <int>[];
  while (current > BigInt.zero) {
    bytes.insert(0, (current & BigInt.from(0xff)).toInt());
    current = current >> 8;
  }
  if (bytes.isEmpty) {
    bytes.add(0);
  }
  if ((bytes[0] & 0x80) != 0) {
    bytes.insert(0, 0);
  }
  return Uint8List.fromList([0x02, bytes.length, ...bytes]);
}

Uint8List _encodeDerSignature(BigInt r, BigInt s) {
  final body = <int>[..._encodeDerInteger(r), ..._encodeDerInteger(s)];
  return Uint8List.fromList([0x30, body.length, ...body]);
}

Uint8List _bigIntTo32(BigInt value) {
  final hex = value.toRadixString(16).padLeft(64, '0');
  final out = Uint8List(32);
  for (var i = 0; i < 32; i++) {
    out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

const List<int> _p256SpkiHeader = <int>[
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
