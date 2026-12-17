import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vistobueno/protocol/protocol.dart';

import 'support/fakes.dart';

Future<DecryptedRequest> openValid({
  RequestEnvelope? envelope,
  Keys? keys,
  int nowSeconds = 1800000000,
  AnsweredIds? answered,
}) async {
  final resolvedKeys = keys ?? await testKeys();
  final resolvedEnvelope =
      envelope ??
      await testEnvelope(
        keys: resolvedKeys,
        payload: await testPayload(
          createdAt: nowSeconds,
          expiresAt: nowSeconds + 300,
        ),
      );
  return openRequest(
    keys: resolvedKeys,
    pcSigPub: b64Decode(testPcPub),
    mailbox: testMailbox,
    envelope: resolvedEnvelope,
    nowSeconds: nowSeconds,
    answered: answered,
  );
}

Matcher throwsProtocol() => throwsA(isA<ProtocolException>());

void main() {
  group('rechazo de solicitudes', () {
    test('falla GCM al alterar caja o nonce', () async {
      final keys = await testKeys();
      final payload = await testPayload(
        createdAt: 1800000000,
        expiresAt: 1800000300,
      );
      final envelope = await testEnvelope(keys: keys, payload: payload);
      final boxBytes = b64Decode(envelope.box);
      boxBytes[boxBytes.length - 1] ^= 1;
      final tamperedBox = RequestEnvelope(
        id: envelope.id,
        expiresAt: envelope.expiresAt,
        nonce: envelope.nonce,
        box: b64Encode(boxBytes),
      );
      await expectLater(
        openValid(envelope: tamperedBox, keys: keys),
        throwsProtocol(),
      );

      final nonceBytes = b64Decode(envelope.nonce);
      nonceBytes[0] ^= 1;
      final tamperedNonce = RequestEnvelope(
        id: envelope.id,
        expiresAt: envelope.expiresAt,
        nonce: b64Encode(nonceBytes),
        box: envelope.box,
      );
      await expectLater(
        openValid(envelope: tamperedNonce, keys: keys),
        throwsProtocol(),
      );
    });

    test('falla la firma Ed25519 del PC', () async {
      final keys = await testKeys();
      final payload = await testPayload(
        createdAt: 1800000000,
        expiresAt: 1800000300,
      );
      final otherSeed = Uint8List.fromList(
        List<int>.generate(32, (index) => index + 1),
      );
      final envelope = await sealRequest(
        keys: keys,
        pcSeed: otherSeed,
        mailbox: testMailbox,
        payload: payload,
      );
      await expectLater(
        openValid(envelope: envelope, keys: keys),
        throwsProtocol(),
      );
    });

    test('falla si v no coincide', () async {
      final keys = await testKeys();
      final base = await testPayload(
        createdAt: 1800000000,
        expiresAt: 1800000300,
      );
      final payload = RequestPayload(
        v: 2,
        id: base.id,
        kind: base.kind,
        label: base.label,
        reason: base.reason,
        command: base.command,
        cwd: base.cwd,
        host: base.host,
        requester: base.requester,
        createdAt: base.createdAt,
        expiresAt: base.expiresAt,
        ephPub: base.ephPub,
      );
      final envelope = await testEnvelope(keys: keys, payload: payload);
      await expectLater(
        openValid(envelope: envelope, keys: keys),
        throwsProtocol(),
      );
    });

    test('falla si id del sobre y de P no coinciden', () async {
      final keys = await testKeys();
      final payload = await testPayload(
        createdAt: 1800000000,
        expiresAt: 1800000300,
      );
      final envelope = await sealRequest(
        keys: keys,
        pcSeed: b64Decode(testPcSeed),
        mailbox: testMailbox,
        payload: payload,
        envelopeIdOverride: nextTestId(),
      );
      await expectLater(
        openValid(envelope: envelope, keys: keys),
        throwsProtocol(),
      );
    });

    test('falla si expiresAt del sobre y de P no coinciden', () async {
      final keys = await testKeys();
      final payload = await testPayload(
        createdAt: 1800000000,
        expiresAt: 1800000300,
      );
      final envelope = await sealRequest(
        keys: keys,
        pcSeed: b64Decode(testPcSeed),
        mailbox: testMailbox,
        payload: payload,
        envelopeExpiresAtOverride: payload.expiresAt + 10,
      );
      await expectLater(
        openValid(envelope: envelope, keys: keys),
        throwsProtocol(),
      );
    });

    test('rechaza vencida y acepta justo antes de vencer', () async {
      final keys = await testKeys();
      final payload = await testPayload(
        createdAt: 1800000000,
        expiresAt: 1800000300,
      );
      final envelope = await testEnvelope(keys: keys, payload: payload);
      await expectLater(
        openValid(envelope: envelope, keys: keys, nowSeconds: 1800000300),
        throwsProtocol(),
      );
      await expectLater(
        openValid(envelope: envelope, keys: keys, nowSeconds: 1800000301),
        throwsProtocol(),
      );
      final ok = await openValid(
        envelope: envelope,
        keys: keys,
        nowSeconds: 1800000299,
      );
      expect(ok.id, payload.id);
    });

    test('rechaza createdAt más de 120 s en el futuro', () async {
      final keys = await testKeys();
      final payload = await testPayload(
        createdAt: 1800000121,
        expiresAt: 1800000421,
      );
      final envelope = await testEnvelope(keys: keys, payload: payload);
      await expectLater(
        openValid(envelope: envelope, keys: keys, nowSeconds: 1800000000),
        throwsProtocol(),
      );
      final boundaryPayload = await testPayload(
        createdAt: 1800000120,
        expiresAt: 1800000420,
      );
      final boundaryEnvelope = await testEnvelope(
        keys: keys,
        payload: boundaryPayload,
      );
      final ok = await openValid(
        envelope: boundaryEnvelope,
        keys: keys,
        nowSeconds: 1800000000,
      );
      expect(ok.id, boundaryPayload.id);
    });

    test('rechaza un id ya respondido hasta que vence', () async {
      final keys = await testKeys();
      final payload = await testPayload(
        createdAt: 1800000000,
        expiresAt: 1800000300,
      );
      final envelope = await testEnvelope(keys: keys, payload: payload);
      final answered = AnsweredIds();
      final first = await openValid(
        envelope: envelope,
        keys: keys,
        answered: answered,
      );
      expect(answered.isAnswered(testMailbox, first.id, 1800000000), isFalse);
      answered.remember(testMailbox, first.id, envelope.expiresAt);
      expect(answered.isAnswered(testMailbox, first.id, 1800000299), isTrue);
      await expectLater(
        openValid(
          envelope: envelope,
          keys: keys,
          nowSeconds: 1800000001,
          answered: answered,
        ),
        throwsProtocol(),
      );
      answered.forgetMailbox(testMailbox);
      expect(answered.isAnswered(testMailbox, first.id, 1800000001), isFalse);
      answered.remember(testMailbox, first.id, 1800000300);
      expect(answered.isAnswered(testMailbox, first.id, 1800000300), isFalse);
    });

    test('rechaza kind desconocido y approval con campos de secreto', () async {
      final keys = await testKeys();
      final badKind = RequestPayload(
        v: 1,
        id: nextTestId(),
        kind: 'otro',
        label: '',
        reason: 'x',
        command: const ['true'],
        cwd: '/',
        host: 'pc',
        requester: 'test',
        createdAt: 1800000000,
        expiresAt: 1800000300,
        ephPub: '',
      );
      final badKindEnvelope = await testEnvelope(keys: keys, payload: badKind);
      await expectLater(
        openValid(envelope: badKindEnvelope, keys: keys),
        throwsProtocol(),
      );

      final approvalWithLabel = await testPayload(
        kind: kindApproval,
        label: 'no debería',
        createdAt: 1800000000,
        expiresAt: 1800000300,
      );
      final approvalLabelPayload = RequestPayload(
        v: 1,
        id: approvalWithLabel.id,
        kind: kindApproval,
        label: 'no debería',
        reason: approvalWithLabel.reason,
        command: approvalWithLabel.command,
        cwd: approvalWithLabel.cwd,
        host: approvalWithLabel.host,
        requester: approvalWithLabel.requester,
        createdAt: approvalWithLabel.createdAt,
        expiresAt: approvalWithLabel.expiresAt,
        ephPub: '',
      );
      final approvalLabelEnvelope = await testEnvelope(
        keys: keys,
        payload: approvalLabelPayload,
      );
      await expectLater(
        openValid(envelope: approvalLabelEnvelope, keys: keys),
        throwsProtocol(),
      );

      final approvalWithEph = RequestPayload(
        v: 1,
        id: nextTestId(),
        kind: kindApproval,
        label: '',
        reason: 'x',
        command: const ['true'],
        cwd: '/',
        host: 'pc',
        requester: 'test',
        createdAt: 1800000000,
        expiresAt: 1800000300,
        ephPub: testPcEphPub,
      );
      final approvalEphEnvelope = await testEnvelope(
        keys: keys,
        payload: approvalWithEph,
      );
      await expectLater(
        openValid(envelope: approvalEphEnvelope, keys: keys),
        throwsProtocol(),
      );
    });

    test(
      'rechaza base64 no estricto, nonce inválido y sobre truncado',
      () async {
        expect(() => b64Decode('abc='), throwsProtocol());
        expect(() => b64Decode('a'), throwsProtocol());
        expect(() => b64Decode('ab'), throwsProtocol());
        expect(b64Decode(''), isEmpty);
        final keys = await testKeys();
        final payload = await testPayload(
          createdAt: 1800000000,
          expiresAt: 1800000300,
        );
        final envelope = await testEnvelope(keys: keys, payload: payload);
        await expectLater(
          openValid(
            envelope: RequestEnvelope(
              id: envelope.id,
              expiresAt: envelope.expiresAt,
              nonce: b64Encode(Uint8List(11)),
              box: envelope.box,
            ),
            keys: keys,
          ),
          throwsProtocol(),
        );
        await expectLater(
          openValid(
            envelope: RequestEnvelope(
              id: envelope.id,
              expiresAt: envelope.expiresAt,
              nonce: envelope.nonce,
              box: b64Encode(Uint8List(15)),
            ),
            keys: keys,
          ),
          throwsProtocol(),
        );
      },
    );

    test('rechaza otro buzón u otras claves', () async {
      final keys = await testKeys();
      final payload = await testPayload(
        createdAt: 1800000000,
        expiresAt: 1800000300,
      );
      final envelope = await testEnvelope(keys: keys, payload: payload);
      await expectLater(
        openRequest(
          keys: keys,
          pcSigPub: b64Decode(testPcPub),
          mailbox: 'ECESExQVFhcYGRobHB0eHw',
          envelope: envelope,
          nowSeconds: 1800000000,
        ),
        throwsProtocol(),
      );
      final otherKeys = await deriveKeys(
        Uint8List.fromList(List<int>.generate(32, (index) => 0x60 + index)),
        testMailbox,
      );
      await expectLater(
        openValid(envelope: envelope, keys: otherKeys),
        throwsProtocol(),
      );
    });
  });

  group('rechazo al preparar respuestas', () {
    test('secreto demasiado largo y falta de secreto', () async {
      final pending = await testPendingRequest(nowSeconds: 1800000000);
      await expectLater(
        prepareApproval(
          mailbox: testMailbox,
          request: pending.request,
          decidedAt: 1800000001,
          secret: Uint8List(maxSecretBytes + 1),
        ),
        throwsProtocol(),
      );
      await expectLater(
        prepareApproval(
          mailbox: testMailbox,
          request: pending.request,
          decidedAt: 1800000001,
          secret: null,
        ),
        throwsProtocol(),
      );
    });

    test('rechaza Z todo ceros y ephPub inválido', () async {
      final payload = await testPayload(
        createdAt: 1800000000,
        expiresAt: 1800000300,
      );
      final fakeEnvelope = RequestEnvelope(
        id: payload.id,
        expiresAt: payload.expiresAt,
        nonce: b64Encode(Uint8List(12)),
        box: '',
      );
      final fakeRequest = DecryptedRequest(
        mailbox: testMailbox,
        envelope: fakeEnvelope,
        payload: payload,
        requestHash: Uint8List(32),
      );
      // Se sustituye ephPub por la clave pública todo ceros.
      final zeroPayload = RequestPayload(
        v: 1,
        id: payload.id,
        kind: kindSecret,
        label: payload.label,
        reason: payload.reason,
        command: payload.command,
        cwd: payload.cwd,
        host: payload.host,
        requester: payload.requester,
        createdAt: payload.createdAt,
        expiresAt: payload.expiresAt,
        ephPub: b64Encode(Uint8List(32)),
      );
      final zeroRequest = DecryptedRequest(
        mailbox: testMailbox,
        envelope: fakeRequest.envelope,
        payload: zeroPayload,
        requestHash: Uint8List(32),
      );
      await expectLater(
        prepareApproval(
          mailbox: testMailbox,
          request: zeroRequest,
          decidedAt: 1800000001,
          secret: Uint8List.fromList([1, 2, 3]),
        ),
        throwsProtocol(),
      );
      final badLengthPayload = RequestPayload(
        v: 1,
        id: payload.id,
        kind: kindSecret,
        label: payload.label,
        reason: payload.reason,
        command: payload.command,
        cwd: payload.cwd,
        host: payload.host,
        requester: payload.requester,
        createdAt: payload.createdAt,
        expiresAt: payload.expiresAt,
        ephPub: b64Encode(Uint8List(31)),
      );
      final badLengthRequest = DecryptedRequest(
        mailbox: testMailbox,
        envelope: fakeRequest.envelope,
        payload: badLengthPayload,
        requestHash: Uint8List(32),
      );
      await expectLater(
        prepareApproval(
          mailbox: testMailbox,
          request: badLengthRequest,
          decidedAt: 1800000001,
          secret: Uint8List.fromList([1, 2, 3]),
        ),
        throwsProtocol(),
      );
    });

    test('approval no acepta secreto y deny no usa biometría', () async {
      final approvalPayload = await testPayload(
        kind: kindApproval,
        createdAt: 1800000000,
        expiresAt: 1800000300,
      );
      final approvalPending = await testPendingRequest(
        payload: approvalPayload,
        nowSeconds: 1800000000,
      );
      await expectLater(
        prepareApproval(
          mailbox: testMailbox,
          request: approvalPending.request,
          decidedAt: 1800000001,
          secret: Uint8List.fromList([1]),
        ),
        throwsProtocol(),
      );
      final prepared = await prepareApproval(
        mailbox: testMailbox,
        request: approvalPending.request,
        decidedAt: 1800000001,
      );
      final body =
          jsonDecode(utf8.decode(prepared.bodyBytes)) as Map<String, dynamic>;
      expect(body['ephPub'], '');
      expect(body['nonce'], '');
      expect(body['ct'], '');
      expect(body['decision'], decisionApprove);

      final keys = await testKeys();
      final deny = await buildDeny(
        keys: keys,
        mailbox: testMailbox,
        request: approvalPending.request,
        decidedAt: 1800000001,
      );
      expect(deny.alg, algHS256);
      final denyBody =
          jsonDecode(utf8.decode(b64Decode(deny.body))) as Map<String, dynamic>;
      expect(denyBody['decision'], decisionDeny);
      expect(denyBody['ephPub'], '');
    });

    test('verifyResponse rechaza approve con HS256', () async {
      final keys = await testKeys();
      final pending = await testPendingRequest(nowSeconds: 1800000000);
      final prepared = await prepareApproval(
        mailbox: testMailbox,
        request: pending.request,
        decidedAt: 1800000001,
        secret: Uint8List.fromList(utf8.encode('falso')),
      );
      final message = responseMessage(
        testMailbox,
        pending.id,
        pending.request.requestHash,
        prepared.bodyBytes,
      );
      final mac = await Hmac.sha256().calculateMac(
        message,
        secretKey: SecretKey(keys.kMac),
      );
      await expectLater(
        verifyResponse(
          keys: keys,
          phoneSpki: b64Decode(testPhSpki),
          mailbox: testMailbox,
          kind: kindSecret,
          id: pending.id,
          requestHash: pending.request.requestHash,
          expiresAt: pending.expiresAt,
          response: WireResponse(
            body: prepared.bodyB64,
            alg: algHS256,
            sig: b64Encode(mac.bytes),
          ),
          nowSeconds: 1800000002,
          pcEphemeralPrivateKey: b64Decode(
            'gIGCg4SFhoeIiYqLjI2Oj5CRkpOUlZaXmJmam5ydnp8',
          ),
        ),
        throwsProtocol(),
      );
    });

    test(
      'verifyResponse rechaza vencida, firma alterada y deny con ES256',
      () async {
        final vectors = jsonDecode(
          File('../protocolo/vectores.json').readAsStringSync(),
        ) as Map<String, dynamic>;
        final keys = await testKeys();
        final approve = vectors['approve'] as Map<String, dynamic>;
        final deny = vectors['deny'] as Map<String, dynamic>;
        final request = vectors['request'] as Map<String, dynamic>;
        final envelope = vectors['envelope'] as Map<String, dynamic>;
        final now = vectors['now'] as int;
        final hash = b64Decode(vectors['requestHash'] as String);
        final spki = b64Decode(vectors['spki'] as String);
        final pcEph = b64Decode(vectors['pcEphPriv'] as String);
        final expired = await () async {
          try {
            await verifyResponse(
              keys: keys,
              phoneSpki: spki,
              mailbox: vectors['mailbox'] as String,
              kind: request['kind'] as String,
              id: request['id'] as String,
              requestHash: hash,
              expiresAt: envelope['expiresAt'] as int,
              response: WireResponse(
                body: approve['body'] as String,
                alg: approve['alg'] as String,
                sig: approve['sig'] as String,
              ),
              nowSeconds: envelope['expiresAt'] as int,
              pcEphemeralPrivateKey: pcEph,
            );
            return false;
          } on ProtocolException {
            return true;
          }
        }();
        expect(expired, isTrue);

        final tamperedSig = b64Decode(approve['sig'] as String);
        tamperedSig[0] ^= 1;
        await expectLater(
          verifyResponse(
            keys: keys,
            phoneSpki: spki,
            mailbox: vectors['mailbox'] as String,
            kind: request['kind'] as String,
            id: request['id'] as String,
            requestHash: hash,
            expiresAt: envelope['expiresAt'] as int,
            response: WireResponse(
              body: approve['body'] as String,
              alg: algES256,
              sig: b64Encode(tamperedSig),
            ),
            nowSeconds: now + 6,
            pcEphemeralPrivateKey: pcEph,
          ),
          throwsProtocol(),
        );

        final tamperedBody = b64Decode(approve['body'] as String);
        tamperedBody[tamperedBody.length - 1] ^= 1;
        await expectLater(
          verifyResponse(
            keys: keys,
            phoneSpki: spki,
            mailbox: vectors['mailbox'] as String,
            kind: request['kind'] as String,
            id: request['id'] as String,
            requestHash: hash,
            expiresAt: envelope['expiresAt'] as int,
            response: WireResponse(
              body: b64Encode(tamperedBody),
              alg: algES256,
              sig: approve['sig'] as String,
            ),
            nowSeconds: now + 6,
            pcEphemeralPrivateKey: pcEph,
          ),
          throwsProtocol(),
        );

        await expectLater(
          verifyResponse(
            keys: keys,
            phoneSpki: spki,
            mailbox: vectors['mailbox'] as String,
            kind: request['kind'] as String,
            id: request['id'] as String,
            requestHash: hash,
            expiresAt: envelope['expiresAt'] as int,
            response: WireResponse(
              body: deny['body'] as String,
              alg: algES256,
              sig: approve['sig'] as String,
            ),
            nowSeconds: now + 6,
            pcEphemeralPrivateKey: pcEph,
          ),
          throwsProtocol(),
        );
      },
    );
  });

  group('emparejamiento y URL', () {
    test('MAC de emparejamiento distinto se rechaza', () async {
      final keys = await testKeys();
      final spki = b64Decode(testPhSpki);
      final good = await pairMac(keys.kMac, testMailbox, spki, 'POCO');
      expect(
        await verifyPairingMac(keys.kMac, testMailbox, spki, 'POCO', good),
        isTrue,
      );
      expect(
        await verifyPairingMac(keys.kMac, testMailbox, spki, 'OTRO', good),
        isFalse,
      );
      final other = Uint8List(91);
      expect(
        await verifyPairingMac(keys.kMac, testMailbox, other, 'POCO', good),
        isFalse,
      );
    });

    test('política de URL: solo HTTPS, y HTTP local en debug', () {
      final https = validateWorkerUrl(
        'https://worker.example/api/',
        allowLocalHttp: false,
      );
      expect(https.toString(), 'https://worker.example/api');
      expect(
        validateWorkerUrl(
          'http://localhost:8787/',
          allowLocalHttp: true,
        ).toString(),
        'http://localhost:8787',
      );
      expect(
        validateWorkerUrl(
          'http://127.0.0.1:8787',
          allowLocalHttp: true,
        ).toString(),
        'http://127.0.0.1:8787',
      );
      expect(
        () => validateWorkerUrl('http://localhost:8787', allowLocalHttp: false),
        throwsProtocol(),
      );
      expect(
        () => validateWorkerUrl('http://worker.example', allowLocalHttp: true),
        throwsProtocol(),
      );
      expect(
        () => validateWorkerUrl(
          'https://user:pw@worker.example',
          allowLocalHttp: true,
        ),
        throwsProtocol(),
      );
      expect(
        () => validateWorkerUrl(
          'https://worker.example?x=1',
          allowLocalHttp: true,
        ),
        throwsProtocol(),
      );
      expect(
        () =>
            validateWorkerUrl('https://worker.example#x', allowLocalHttp: true),
        throwsProtocol(),
      );
      expect(
        () => validateWorkerUrl('javascript:alert(1)', allowLocalHttp: true),
        throwsProtocol(),
      );
    });

    test('QR inválido se rechaza', () async {
      final valid = buildPairingQrPayload(
        workerUrl: testWorkerUrl,
        mailbox: testMailbox,
        pairSecret: b64Decode(testPairSecret),
        pcSigPub: b64Decode(testPcPub),
        pcName: 'PC',
      );
      await expectLater(
        parsePairingQr(
          valid.replaceFirst('vistobueno://', 'https://'),
          allowLocalHttp: false,
        ),
        throwsProtocol(),
      );
      final invalidData =
          'vistobueno://pair?d=${b64Encode(utf8Bytes('no es json'))}';
      await expectLater(
        parsePairingQr(invalidData, allowLocalHttp: false),
        throwsProtocol(),
      );
      final localPayload = buildPairingQrPayload(
        workerUrl: 'http://127.0.0.1:8787',
        mailbox: testMailbox,
        pairSecret: b64Decode(testPairSecret),
        pcSigPub: b64Decode(testPcPub),
        pcName: 'PC',
      );
      await expectLater(
        parsePairingQr(localPayload, allowLocalHttp: false),
        throwsProtocol(),
      );
      final invite = await parsePairingQr(localPayload, allowLocalHttp: true);
      expect(invite.workerUrl.toString(), 'http://127.0.0.1:8787');
    });
  });

  test('AnsweredIds conserva y olvida según vencimiento', () async {
    final now = 1800000000;
    final id = nextTestId();
    final answered = AnsweredIds()..remember(testMailbox, id, now + 60);
    expect(answered.isAnswered(testMailbox, id, now), isTrue);
    final restored = AnsweredIds.fromJson(answered.toJson());
    expect(restored.isAnswered(testMailbox, id, now + 59), isTrue);
    expect(restored.isAnswered(testMailbox, id, now + 60), isFalse);
    restored.prune(now + 60);
    expect(restored.toJson(), isEmpty);
  });
}
