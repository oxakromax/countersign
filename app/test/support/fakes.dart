import 'dart:async';
import 'dart:typed_data';

import 'package:pointycastle/api.dart'
    show KeyParameter, ParametersWithRandom, PrivateKeyParameter, SecureRandom;
import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/ecc/api.dart';
import 'package:pointycastle/ecc/curves/prime256v1.dart';
import 'package:pointycastle/signers/ecdsa_signer.dart';
import 'package:vistobueno/protocol/protocol.dart';
import 'package:vistobueno/services/push_service.dart';
import 'package:vistobueno/services/security_service.dart';
import 'package:vistobueno/services/worker_client.dart';
import 'package:vistobueno/state/app_controller.dart';
import 'package:vistobueno/state/stored_state.dart';

const String testMailbox = 'EBESExQVFhcYGRobHB0eHw';
const String testPairSecret = 'ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8';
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
  return deriveKeys(b64Decode(testPairSecret), testMailbox);
}

StoredPairing testStoredPairing({
  String workerUrl = testWorkerUrl,
  String pcName = 'PC de prueba',
}) {
  return StoredPairing(
    mailbox: testMailbox,
    workerUrl: workerUrl,
    pcName: pcName,
    pcSigPub: testPcPub,
    pairSecret: testPairSecret,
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

Future<RequestPayload> testPayload({
  String? id,
  String kind = kindSecret,
  String label = 'NPM_TOKEN',
  String reason = 'publicar el paquete',
  List<String> command = const ['npm', 'publish'],
  String cwd = '/tmp/demo',
  String host = 'pc',
  String requester = 'claude',
  required int createdAt,
  required int expiresAt,
}) async {
  return RequestPayload(
    v: protocolVersion,
    id: id ?? nextTestId(),
    kind: kind,
    label: kind == kindSecret ? label : '',
    reason: reason,
    command: command,
    cwd: cwd,
    host: host,
    requester: requester,
    createdAt: createdAt,
    expiresAt: expiresAt,
    ephPub: kind == kindSecret ? testPcEphPub : '',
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

class SignCall {
  SignCall(this.data, this.summary);

  final Uint8List data;
  final String summary;
}

class FakeSecurityService implements SecurityService {
  BiometricAvailability biometric = BiometricAvailability.available;
  bool hasKey = true;
  bool hardwareSupported = true;
  bool throwStatusError = false;
  String securityLevel = 'strongbox';
  Uint8List spki = b64Decode(testPhSpki);
  String deviceNameValue = 'POCO de prueba ñ';
  int statusCalls = 0;
  int ensureKeyCalls = 0;
  int signCalls = 0;
  int deleteKeyCalls = 0;
  final List<SignCall> signHistory = <SignCall>[];
  final Map<String, String> storage = <String, String>{};
  Future<SignOutcome> Function(Uint8List data, String summary)? onSign;

  @override
  Future<SecurityStatus> status() async {
    statusCalls++;
    if (throwStatusError) {
      throw const SecurityException('unavailable');
    }
    return SecurityStatus(biometric: biometric, hasKey: hasKey);
  }

  @override
  Future<PhoneKey> ensurePhoneKey() async {
    ensureKeyCalls++;
    if (!hardwareSupported) {
      throw const SecurityException('noHardware');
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
    hasKey = false;
  }

  @override
  Future<SignOutcome> signApproval({
    required Uint8List data,
    required String summary,
  }) async {
    signCalls++;
    signHistory.add(SignCall(Uint8List.fromList(data), summary));
    final handler = onSign;
    if (handler != null) {
      return handler(data, summary);
    }
    return SignOutcome.success(
      Uint8List.fromList([0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x01]),
    );
  }

  @override
  Future<String> deviceName() async => deviceNameValue;

  @override
  Future<String?> readSecure(String key) async => storage[key];

  @override
  Future<void> writeSecure(String key, String value) async {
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
    required this.phoneToken,
    required this.spki,
    required this.name,
    required this.mac,
    required this.pushToken,
  });

  final Uri baseUrl;
  final String mailbox;
  final String phoneToken;
  final String spki;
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
  WorkerException? pairError;
  WorkerException? requestError;
  WorkerException? deleteError;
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
    required String phoneToken,
    required String spki,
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
        phoneToken: phoneToken,
        spki: spki,
        name: name,
        mac: mac,
        pushToken: pushToken,
      ),
    );
  }

  @override
  Future<List<RequestEnvelope>> getRequests({
    required Uri baseUrl,
    required String mailbox,
    required String phoneToken,
  }) async {
    getRequestsCalls++;
    if (offline) {
      throw const WorkerException(WorkerErrorKind.offline);
    }
    final error = requestError;
    if (error != null) {
      throw error;
    }
    return List<RequestEnvelope>.of(
      envelopesByMailbox[mailbox] ?? fallbackEnvelopes,
    );
  }

  @override
  Future<ResponseUploadResult> putResponse({
    required Uri baseUrl,
    required String mailbox,
    required String phoneToken,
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
    required String phoneToken,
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
    required String phoneToken,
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
    deletedTokens.add(phoneToken);
  }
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

  @override
  Future<void> dispose() async {
    disposed = true;
    await openedController.close();
    await messageController.close();
    await tokenController.close();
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
