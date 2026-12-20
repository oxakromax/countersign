import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:countersign/protocol/protocol.dart';

import 'support/fakes.dart';

Future<Uint8List> hmacSha256(List<int> key, List<int> message) async {
  final mac = await Hmac.sha256().calculateMac(
    message,
    secretKey: SecretKey(key),
  );
  return Uint8List.fromList(mac.bytes);
}

const int v2Now = 1800000000;
const String vectorPcEphPriv = 'gIGCg4SFhoeIiYqLjI2Oj5CRkpOUlZaXmJmam5ydnp8';

Matcher throwsProtocol() => throwsA(isA<ProtocolException>());

Map<String, dynamic> decodeBody(Uint8List bytes) {
  return jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
}

Future<DecryptedRequest> openV2({
  List<RequestInput>? inputs,
  int version = requestVersionV2,
  int nowSeconds = v2Now,
}) async {
  final payload = await testPayload(
    v: version,
    inputs: inputs ?? <RequestInput>[testInput(saved: 'npm-publicar')],
    createdAt: nowSeconds,
    expiresAt: nowSeconds + 300,
  );
  final pending = await testPendingRequest(
    payload: payload,
    nowSeconds: nowSeconds,
  );
  return pending.request;
}

Future<WireResponse> signedBody({
  required Map<String, dynamic> body,
  required DecryptedRequest request,
  required int requestVersion,
  required Future<Uint8List> Function(Uint8List message) sign,
  String alg = algES256,
}) async {
  final bodyBytes = utf8Bytes(jsonEncode(body));
  final message = responseMessage(
    testMailbox,
    request.id,
    request.requestHash,
    bodyBytes,
  );
  final signature = await sign(message);
  return WireResponse(
    body: b64Encode(bodyBytes),
    alg: alg,
    sig: b64Encode(signature),
  );
}

void main() {
  test('abre P v1 y v2, y rechaza otras versiones', () async {
    final v1 = await openV2(version: requestVersionV1);
    final v2 = await openV2(version: requestVersionV2);
    expect(v1.payload.v, 1);
    expect(v2.payload.v, 2);

    for (final badVersion in <int>[0, 3, -1]) {
      final payload = await testPayload(
        v: badVersion,
        createdAt: v2Now,
        expiresAt: v2Now + 300,
      );
      await expectLater(
        testPendingRequest(payload: payload, nowSeconds: v2Now),
        throwsProtocol(),
      );
    }
  });

  test('v1 no lleva remember ni autoKey y los rechaza si aparecen', () async {
    final request = await openV2(version: requestVersionV1);
    final prepared = await prepareApproval(
      mailbox: testMailbox,
      request: request,
      decidedAt: v2Now + 1,
      values: const ['secreto'],
      ephemeralSeed: Uint8List.fromList(List<int>.generate(32, (i) => i + 1)),
      nonce: Uint8List(12),
    );
    final body = decodeBody(prepared.bodyBytes);
    expect(body['v'], 1);
    expect(body.containsKey('remember'), isFalse);
    expect(body.containsKey('autoKey'), isFalse);
    expect(prepared.alg, algES256);

    final keys = await testKeys();
    await expectLater(
      prepareApproval(
        mailbox: testMailbox,
        request: request,
        decidedAt: v2Now + 1,
        values: const ['secreto'],
        remember: 3600,
      ),
      throwsProtocol(),
    );
    await expectLater(
      prepareApproval(
        mailbox: testMailbox,
        request: request,
        decidedAt: v2Now + 1,
        values: const ['secreto'],
        autoKey: testPhSpki,
      ),
      throwsProtocol(),
    );

    final withExtra = Map<String, dynamic>.of(body)
      ..['remember'] = 0
      ..['autoKey'] = '';
    final wire = await signedBody(
      body: withExtra,
      request: request,
      requestVersion: 1,
      sign: signWithVectorPhoneKey,
    );
    await expectLater(
      verifyResponse(
        keys: keys,
        phoneSpki: b64Decode(testPhSpki),
        mailbox: testMailbox,
        id: request.id,
        requestHash: request.requestHash,
        expiresAt: request.expiresAt,
        inputs: request.payload.inputs,
        response: wire,
        nowSeconds: v2Now + 2,
        pcEphemeralPrivateKey: b64Decode(vectorPcEphPriv),
        requestVersion: requestVersionV1,
      ),
      throwsProtocol(),
    );
  });

  test('v2 approve siempre lleva remember y autoKey con sus reglas', () async {
    final keys = await testKeys();
    final request = await openV2();
    final auto = FakeSecurityService();
    final autoSpki = await auto.ensureAutoKey(mailbox: testMailbox);
    final autoSpkiB64 = b64Encode(autoSpki);

    final prepared = await prepareApproval(
      mailbox: testMailbox,
      request: request,
      decidedAt: v2Now + 1,
      values: const ['secreto'],
      ephemeralSeed: Uint8List.fromList(List<int>.generate(32, (i) => i + 1)),
      nonce: Uint8List(12),
      remember: 3600,
      autoKey: autoSpkiB64,
    );
    final body = decodeBody(prepared.bodyBytes);
    expect(body['v'], 2);
    expect(body['remember'], 3600);
    expect(body['autoKey'], autoSpkiB64);
    expect(prepared.alg, algES256);

    final signature = await signWithVectorPhoneKey(prepared.signingMessage);
    final wire = completeApproval(prepared, signature);
    final verified = await verifyResponse(
      keys: keys,
      phoneSpki: b64Decode(testPhSpki),
      mailbox: testMailbox,
      id: request.id,
      requestHash: request.requestHash,
      expiresAt: request.expiresAt,
      inputs: request.payload.inputs,
      response: wire,
      nowSeconds: v2Now + 2,
      pcEphemeralPrivateKey: b64Decode(vectorPcEphPriv),
      requestVersion: requestVersionV2,
    );
    expect(verified.decision, decisionApprove);
    expect(verified.values, const ['secreto']);
    expect(verified.remember, 3600);
    expect(verified.autoKey, autoSpkiB64);

    // También vale sin reglas (remember 0, autoKey "").
    final plain = await prepareApproval(
      mailbox: testMailbox,
      request: request,
      decidedAt: v2Now + 1,
      values: const ['secreto'],
      ephemeralSeed: Uint8List.fromList(List<int>.generate(32, (i) => i + 1)),
      nonce: Uint8List(12),
    );
    final plainBody = decodeBody(plain.bodyBytes);
    expect(plainBody['remember'], 0);
    expect(plainBody['autoKey'], '');
    final plainVerified = await verifyResponse(
      keys: keys,
      phoneSpki: b64Decode(testPhSpki),
      mailbox: testMailbox,
      id: request.id,
      requestHash: request.requestHash,
      expiresAt: request.expiresAt,
      inputs: request.payload.inputs,
      response: completeApproval(
        plain,
        await signWithVectorPhoneKey(plain.signingMessage),
      ),
      nowSeconds: v2Now + 2,
      pcEphemeralPrivateKey: b64Decode(vectorPcEphPriv),
      requestVersion: requestVersionV2,
    );
    expect(plainVerified.remember, 0);
    expect(plainVerified.autoKey, '');

    // Rechazos de prepareApproval v2.
    for (final badRemember in <int>[-1, maxRememberSeconds + 1]) {
      await expectLater(
        prepareApproval(
          mailbox: testMailbox,
          request: request,
          decidedAt: v2Now + 1,
          values: const ['secreto'],
          remember: badRemember,
        ),
        throwsProtocol(),
      );
    }
    await expectLater(
      prepareApproval(
        mailbox: testMailbox,
        request: request,
        decidedAt: v2Now + 1,
        values: const ['secreto'],
        autoKey: 'AAAA',
      ),
      throwsProtocol(),
    );
    await expectLater(
      prepareApproval(
        mailbox: testMailbox,
        request: request,
        decidedAt: v2Now + 1,
        values: const ['secreto'],
        autoKey: b64Encode(Uint8List(91)),
      ),
      throwsProtocol(),
    );

    final noSavedRequest = await openV2(
      inputs: <RequestInput>[testInput(saved: '')],
    );
    await expectLater(
      prepareApproval(
        mailbox: testMailbox,
        request: noSavedRequest,
        decidedAt: v2Now + 1,
        values: const ['secreto'],
        remember: 3600,
      ),
      throwsProtocol(),
    );

    // Rechazos de verifyResponse v2.
    final tamperedRemember = await signedBody(
      body: {...body, 'remember': maxRememberSeconds + 1},
      request: request,
      requestVersion: 2,
      sign: signWithVectorPhoneKey,
    );
    await expectLater(
      verifyResponse(
        keys: keys,
        phoneSpki: b64Decode(testPhSpki),
        mailbox: testMailbox,
        id: request.id,
        requestHash: request.requestHash,
        expiresAt: request.expiresAt,
        inputs: request.payload.inputs,
        response: tamperedRemember,
        nowSeconds: v2Now + 2,
        pcEphemeralPrivateKey: b64Decode(vectorPcEphPriv),
        requestVersion: requestVersionV2,
      ),
      throwsProtocol(),
    );

    final missingFields = Map<String, dynamic>.of(body)
      ..remove('remember')
      ..remove('autoKey');
    final missingWire = await signedBody(
      body: missingFields,
      request: request,
      requestVersion: 2,
      sign: signWithVectorPhoneKey,
    );
    await expectLater(
      verifyResponse(
        keys: keys,
        phoneSpki: b64Decode(testPhSpki),
        mailbox: testMailbox,
        id: request.id,
        requestHash: request.requestHash,
        expiresAt: request.expiresAt,
        inputs: request.payload.inputs,
        response: missingWire,
        nowSeconds: v2Now + 2,
        pcEphemeralPrivateKey: b64Decode(vectorPcEphPriv),
        requestVersion: requestVersionV2,
      ),
      throwsProtocol(),
    );

    final withNoSaved = await openV2(
      inputs: <RequestInput>[testInput(saved: '')],
    );
    final badRememberNoSaved = Map<String, dynamic>.of(body)
      ..['remember'] = 3600;
    // El cuerpo cifrado no abre con otra solicitud; primero se rechaza por
    // regla de remember sin campos saved.
    final badNoSavedWire = await signedBody(
      body: badRememberNoSaved,
      request: withNoSaved,
      requestVersion: 2,
      sign: signWithVectorPhoneKey,
      alg: algES256,
    );
    await expectLater(
      verifyResponse(
        keys: keys,
        phoneSpki: b64Decode(testPhSpki),
        mailbox: testMailbox,
        id: withNoSaved.id,
        requestHash: withNoSaved.requestHash,
        expiresAt: withNoSaved.expiresAt,
        inputs: withNoSaved.payload.inputs,
        response: badNoSavedWire,
        nowSeconds: v2Now + 2,
        pcEphemeralPrivateKey: b64Decode(vectorPcEphPriv),
        requestVersion: requestVersionV2,
      ),
      throwsProtocol(),
    );
  });

  test('v2 deny lleva remember 0 y autoKey vacío y los exige', () async {
    final keys = await testKeys();
    final request = await openV2();
    final deny = await buildDeny(
      keys: keys,
      mailbox: testMailbox,
      request: request,
      decidedAt: v2Now + 1,
    );
    final body = decodeBody(b64Decode(deny.body));
    expect(body['v'], 2);
    expect(body['remember'], 0);
    expect(body['autoKey'], '');
    final verified = await verifyResponse(
      keys: keys,
      phoneSpki: b64Decode(testPhSpki),
      mailbox: testMailbox,
      id: request.id,
      requestHash: request.requestHash,
      expiresAt: request.expiresAt,
      inputs: request.payload.inputs,
      response: deny,
      nowSeconds: v2Now + 2,
      requestVersion: requestVersionV2,
    );
    expect(verified.decision, decisionDeny);
    expect(verified.remember, 0);
    expect(verified.autoKey, '');

    // HS256 solo puede ser deny con remember 0 y autoKey "".
    final auto = FakeSecurityService();
    final autoSpki = await auto.ensureAutoKey(mailbox: testMailbox);
    for (final change in <Map<String, dynamic>>[
      {'remember': 60},
      {'autoKey': b64Encode(autoSpki)},
    ]) {
      final badBody = Map<String, dynamic>.of(body)..addAll(change);
      final badBytes = utf8Bytes(jsonEncode(badBody));
      final message = responseMessage(
        testMailbox,
        request.id,
        request.requestHash,
        badBytes,
      );
      final mac = await hmacSha256(keys.kMac, message);
      await expectLater(
        verifyResponse(
          keys: keys,
          phoneSpki: b64Decode(testPhSpki),
          mailbox: testMailbox,
          id: request.id,
          requestHash: request.requestHash,
          expiresAt: request.expiresAt,
          inputs: request.payload.inputs,
          response: WireResponse(
            body: b64Encode(badBytes),
            alg: algHS256,
            sig: b64Encode(mac),
          ),
          nowSeconds: v2Now + 2,
          requestVersion: requestVersionV2,
        ),
        throwsProtocol(),
      );
    }
  });

  test('ES256A firmado con phAuto: válido y rechazos cerrados', () async {
    final keys = await testKeys();
    final request = await openV2();
    final auto = FakeSecurityService();
    final autoSpki = await auto.ensureAutoKey(mailbox: testMailbox);
    final otherSpki = await auto.ensureAutoKey(mailbox: 'otro-buzon');
    final prepared = await prepareApproval(
      mailbox: testMailbox,
      request: request,
      decidedAt: v2Now + 1,
      values: const ['secreto-auto'],
      ephemeralSeed: Uint8List.fromList(List<int>.generate(32, (i) => i + 1)),
      nonce: Uint8List(12),
      remember: 0,
      autoKey: '',
    );
    final signature = (await auto.signWithAutoKey(
      mailbox: testMailbox,
      data: prepared.signingMessage,
    )).signature!;
    final wire = completeApproval(prepared, signature, alg: algES256A);
    final body = decodeBody(prepared.bodyBytes);
    expect(wire.alg, algES256A);
    expect(body['v'], 2);
    expect(body['remember'], 0);
    expect(body['autoKey'], '');

    final verified = await verifyResponse(
      keys: keys,
      phoneSpki: b64Decode(testPhSpki),
      mailbox: testMailbox,
      id: request.id,
      requestHash: request.requestHash,
      expiresAt: request.expiresAt,
      inputs: request.payload.inputs,
      response: wire,
      nowSeconds: v2Now + 2,
      pcEphemeralPrivateKey: b64Decode(vectorPcEphPriv),
      requestVersion: requestVersionV2,
      autoKeySpki: autoSpki,
    );
    expect(verified.decision, decisionApprove);
    expect(verified.values, const ['secreto-auto']);
    expect(verified.remember, 0);
    expect(verified.autoKey, '');

    Future<void> expectVerifyRejected({
      WireResponse? response,
      Uint8List? autoKeySpki,
      int requestVersion = requestVersionV2,
      List<RequestInput>? inputs,
      DecryptedRequest? forRequest,
    }) {
      final target = forRequest ?? request;
      return expectLater(
        verifyResponse(
          keys: keys,
          phoneSpki: b64Decode(testPhSpki),
          mailbox: testMailbox,
          id: target.id,
          requestHash: target.requestHash,
          expiresAt: target.expiresAt,
          inputs: inputs ?? target.payload.inputs,
          response: response ?? wire,
          nowSeconds: v2Now + 2,
          pcEphemeralPrivateKey: b64Decode(vectorPcEphPriv),
          requestVersion: requestVersion,
          autoKeySpki: autoKeySpki ?? autoSpki,
        ),
        throwsProtocol(),
      );
    }

    // Sin autoKey guardada, con otra clave o firmada por phSig.
    await expectLater(
      verifyResponse(
        keys: keys,
        phoneSpki: b64Decode(testPhSpki),
        mailbox: testMailbox,
        id: request.id,
        requestHash: request.requestHash,
        expiresAt: request.expiresAt,
        inputs: request.payload.inputs,
        response: wire,
        nowSeconds: v2Now + 2,
        pcEphemeralPrivateKey: b64Decode(vectorPcEphPriv),
        requestVersion: requestVersionV2,
      ),
      throwsProtocol(),
    );
    await expectVerifyRejected(autoKeySpki: otherSpki);
    final phoneSigned = WireResponse(
      body: prepared.bodyB64,
      alg: algES256A,
      sig: b64Encode(await signWithVectorPhoneKey(prepared.signingMessage)),
    );
    await expectVerifyRejected(response: phoneSigned);
    await expectVerifyRejected(requestVersion: requestVersionV1);

    // remember != 0 o autoKey != "" no se aceptan con ES256A.
    for (final change in <Map<String, dynamic>>[
      {'remember': 3600},
      {'autoKey': b64Encode(autoSpki)},
    ]) {
      final badBody = Map<String, dynamic>.of(body)..addAll(change);
      final badWire = await signedBody(
        body: badBody,
        request: request,
        requestVersion: 2,
        alg: algES256A,
        sign: (message) async => (await auto.signWithAutoKey(
          mailbox: testMailbox,
          data: message,
        )).signature!,
      );
      await expectVerifyRejected(response: badWire);
    }

    // La solicitud debe tener campos y todos con saved.
    final noInputs = await openV2(inputs: const <RequestInput>[]);
    final noInputsPrepared = await prepareApproval(
      mailbox: testMailbox,
      request: noInputs,
      decidedAt: v2Now + 1,
    );
    await expectLater(
      Future<void>.sync(
        () => completeApproval(
          noInputsPrepared,
          Uint8List.fromList([0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x01]),
          alg: algES256A,
        ),
      ),
      throwsProtocol(),
    );

    final noSaved = await openV2(inputs: <RequestInput>[testInput(saved: '')]);
    final noSavedPrepared = await prepareApproval(
      mailbox: testMailbox,
      request: noSaved,
      decidedAt: v2Now + 1,
      values: const ['valor'],
    );
    await expectLater(
      Future<void>.sync(
        () => completeApproval(
          noSavedPrepared,
          Uint8List.fromList([0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x01]),
          alg: algES256A,
        ),
      ),
      throwsProtocol(),
    );

    // ES256A sobre v1 también se rechaza.
    final v1Request = await openV2(version: requestVersionV1);
    final v1Prepared = await prepareApproval(
      mailbox: testMailbox,
      request: v1Request,
      decidedAt: v2Now + 1,
      values: const ['valor'],
    );
    await expectLater(
      Future<void>.sync(
        () => completeApproval(
          v1Prepared,
          Uint8List.fromList([0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x01]),
          alg: algES256A,
        ),
      ),
      throwsProtocol(),
    );

    // Un deny nunca puede firmarse con ES256A.
    final deny = await buildDeny(
      keys: keys,
      mailbox: testMailbox,
      request: request,
      decidedAt: v2Now + 1,
    );
    final denyBody = b64Decode(deny.body);
    final denyMessage = responseMessage(
      testMailbox,
      request.id,
      request.requestHash,
      denyBody,
    );
    final autoDeny = WireResponse(
      body: deny.body,
      alg: algES256A,
      sig: b64Encode(
        (await auto.signWithAutoKey(
          mailbox: testMailbox,
          data: denyMessage,
        )).signature!,
      ),
    );
    await expectVerifyRejected(response: autoDeny);

    // Un approve no puede usar ES256A si tiene campos sin saved en la caja.
    final mixedInputs = await openV2(
      inputs: <RequestInput>[
        testInput(name: 'UNO', saved: 'npm-publicar'),
        testInput(name: 'DOS', saved: ''),
      ],
    );
    final mixedPrepared = await prepareApproval(
      mailbox: testMailbox,
      request: mixedInputs,
      decidedAt: v2Now + 1,
      values: const ['uno', 'dos'],
    );
    final mixedSig = (await auto.signWithAutoKey(
      mailbox: testMailbox,
      data: mixedPrepared.signingMessage,
    )).signature!;
    await expectLater(
      verifyResponse(
        keys: keys,
        phoneSpki: b64Decode(testPhSpki),
        mailbox: testMailbox,
        id: mixedInputs.id,
        requestHash: mixedInputs.requestHash,
        expiresAt: mixedInputs.expiresAt,
        inputs: mixedInputs.payload.inputs,
        response: WireResponse(
          body: mixedPrepared.bodyB64,
          alg: algES256A,
          sig: b64Encode(mixedSig),
        ),
        nowSeconds: v2Now + 2,
        pcEphemeralPrivateKey: b64Decode(vectorPcEphPriv),
        requestVersion: requestVersionV2,
        autoKeySpki: autoSpki,
      ),
      throwsProtocol(),
    );
  });

  test('completeApproval ES256A exige remember 0 y autoKey vacío', () async {
    final request = await openV2();
    final remembered = await prepareApproval(
      mailbox: testMailbox,
      request: request,
      decidedAt: v2Now + 1,
      values: const ['secreto'],
      remember: 3600,
    );
    final auto = FakeSecurityService();
    await auto.ensureAutoKey(mailbox: testMailbox);
    await expectLater(
      Future<void>.sync(
        () => completeApproval(
          remembered,
          Uint8List.fromList([0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x01]),
          alg: algES256A,
        ),
      ),
      throwsProtocol(),
    );
    final withAutoKey = await prepareApproval(
      mailbox: testMailbox,
      request: request,
      decidedAt: v2Now + 1,
      values: const ['secreto'],
      autoKey: testPhSpki,
    );
    await expectLater(
      Future<void>.sync(
        () => completeApproval(
          withAutoKey,
          Uint8List.fromList([0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x01]),
          alg: algES256A,
        ),
      ),
      throwsProtocol(),
    );
  });
}
