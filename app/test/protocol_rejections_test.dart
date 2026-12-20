import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:countersign/protocol/protocol.dart';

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
        v: 3,
        id: base.id,
        reason: base.reason,
        command: base.command,
        inputs: base.inputs,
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

    test('rechaza inputs inválidos (reglas del protocolo)', () async {
      final keys = await testKeys();
      Future<void> rejectInputs(List<RequestInput> inputs) async {
        final payload = await testPayload(
          inputs: inputs,
          createdAt: 1800000000,
          expiresAt: 1800000300,
        );
        final envelope = await testEnvelope(keys: keys, payload: payload);
        await expectLater(
          openValid(envelope: envelope, keys: keys),
          throwsProtocol(),
        );
      }

      await rejectInputs(<RequestInput>[testInput(name: 'MAL-NOMBRE')]);
      await rejectInputs(<RequestInput>[testInput(name: '1MAL')]);
      await rejectInputs(<RequestInput>[testInput(name: 'A' * 65)]);
      await rejectInputs(<RequestInput>[testInput(type: 'otro', saved: '')]);
      await rejectInputs(<RequestInput>[testInput(label: 'ñ' * 81)]);
      await rejectInputs(<RequestInput>[testInput(saved: 'MAL_MAYUS')]);
      await rejectInputs(<RequestInput>[
        testInput(name: 'A'),
        testInput(name: 'A'),
      ]);
      await rejectInputs(<RequestInput>[
        for (var i = 0; i < 9; i++) testInput(name: 'V$i', saved: ''),
      ]);

      final valid81 = testInput(label: 'ñ' * 80);
      final validPayload = await testPayload(
        inputs: [valid81],
        createdAt: 1800000000,
        expiresAt: 1800000300,
      );
      final validEnvelope = await testEnvelope(
        keys: keys,
        payload: validPayload,
      );
      final ok = await openValid(envelope: validEnvelope, keys: keys);
      expect(ok.payload.inputs.single.label.runes.length, 80);
    });

    test(
      'rechaza inputs null, ephPub incoherente y command no lista',
      () async {
        expect(
          () => RequestPayload.fromBytes(
            utf8Bytes(
              jsonEncode({
                'v': 1,
                'id': nextTestId(),
                'reason': 'x',
                'command': <String>[],
                'inputs': null,
                'cwd': '/',
                'host': 'pc',
                'requester': 'test',
                'createdAt': 1,
                'expiresAt': 2,
                'ephPub': '',
              }),
            ),
          ),
          throwsProtocol(),
        );
        expect(
          () => RequestPayload.fromBytes(
            utf8Bytes(
              jsonEncode({
                'v': 1,
                'id': nextTestId(),
                'reason': 'x',
                'command': 'no-lista',
                'inputs': <dynamic>[],
                'cwd': '/',
                'host': 'pc',
                'requester': 'test',
                'createdAt': 1,
                'expiresAt': 2,
                'ephPub': '',
              }),
            ),
          ),
          throwsProtocol(),
        );

        final keys = await testKeys();
        final approvalWithEph = RequestPayload(
          v: 1,
          id: nextTestId(),
          reason: 'x',
          command: const ['true'],
          inputs: const [],
          cwd: '/',
          host: 'pc',
          requester: 'test',
          createdAt: 1800000000,
          expiresAt: 1800000300,
          ephPub: testPcEphPub,
        );
        final env1 = await testEnvelope(keys: keys, payload: approvalWithEph);
        await expectLater(
          openValid(envelope: env1, keys: keys),
          throwsProtocol(),
        );

        final secretWithoutEph = RequestPayload(
          v: 1,
          id: nextTestId(),
          reason: 'x',
          command: const ['true'],
          inputs: [testInput()],
          cwd: '/',
          host: 'pc',
          requester: 'test',
          createdAt: 1800000000,
          expiresAt: 1800000300,
          ephPub: '',
        );
        final env2 = await testEnvelope(keys: keys, payload: secretWithoutEph);
        await expectLater(
          openValid(envelope: env2, keys: keys),
          throwsProtocol(),
        );
      },
    );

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

    test('rechaza surrogates sueltos en textos de la solicitud', () async {
      Map<String, dynamic> baseJson() => <String, dynamic>{
        'v': 1,
        'id': nextTestId(),
        'reason': 'x',
        'command': <String>['true'],
        'inputs': <dynamic>[],
        'cwd': '/',
        'host': 'pc',
        'requester': 'test',
        'createdAt': 1800000000,
        'expiresAt': 1800000300,
        'ephPub': '',
      };
      for (final mutate in <void Function(Map<String, dynamic>)>[
        (m) => m['reason'] = 'mal\ud800',
        (m) => m['cwd'] = '/tmp/\udc00',
        (m) => m['host'] = 'pc\ud800',
        (m) => m['requester'] = '\udfff',
        (m) => m['command'] = <String>['true', 'a\ud800'],
      ]) {
        final raw = baseJson();
        mutate(raw);
        expect(
          () => RequestPayload.fromBytes(utf8Bytes(jsonEncode(raw))),
          throwsProtocol(),
        );
      }
      final keys = await testKeys();
      final payload = await testPayload(
        inputs: const [],
        command: const [],
        createdAt: 1800000000,
        expiresAt: 1800000300,
      );
      final envelope = await testEnvelope(keys: keys, payload: payload);
      expect((await openValid(envelope: envelope, keys: keys)).id, payload.id);
    });
  });

  group('rechazo al preparar respuestas', () {
    test('lista de valores incorrecta, vacía o demasiado larga', () async {
      final pending = await testPendingRequest(nowSeconds: 1800000000);
      await expectLater(
        prepareApproval(
          mailbox: testMailbox,
          request: pending.request,
          decidedAt: 1800000001,
          values: null,
        ),
        throwsProtocol(),
      );
      await expectLater(
        prepareApproval(
          mailbox: testMailbox,
          request: pending.request,
          decidedAt: 1800000001,
          values: const [],
        ),
        throwsProtocol(),
      );
      await expectLater(
        prepareApproval(
          mailbox: testMailbox,
          request: pending.request,
          decidedAt: 1800000001,
          values: const ['uno', 'dos'],
        ),
        throwsProtocol(),
      );
      await expectLater(
        prepareApproval(
          mailbox: testMailbox,
          request: pending.request,
          decidedAt: 1800000001,
          values: ['a' * (maxValuesBytes + 10)],
        ),
        throwsProtocol(),
      );

      final approvalPayload = await testPayload(
        inputs: const [],
        command: const [],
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
          values: const ['no'],
        ),
        throwsProtocol(),
      );
    });

    test('rechaza Z todo ceros y ephPub inválido', () async {
      final payload = await testPayload(
        createdAt: 1800000000,
        expiresAt: 1800000300,
      );
      final request = await openValid(
        envelope: await testEnvelope(payload: payload),
      );
      final zeroPayload = RequestPayload(
        v: 1,
        id: payload.id,
        reason: payload.reason,
        command: payload.command,
        inputs: payload.inputs,
        cwd: payload.cwd,
        host: payload.host,
        requester: payload.requester,
        createdAt: payload.createdAt,
        expiresAt: payload.expiresAt,
        ephPub: b64Encode(Uint8List(32)),
      );
      final zeroRequest = DecryptedRequest(
        mailbox: testMailbox,
        envelope: request.envelope,
        payload: zeroPayload,
        requestHash: Uint8List(32),
      );
      await expectLater(
        prepareApproval(
          mailbox: testMailbox,
          request: zeroRequest,
          decidedAt: 1800000001,
          values: const ['valor'],
        ),
        throwsProtocol(),
      );
      final badLengthPayload = RequestPayload(
        v: 1,
        id: payload.id,
        reason: payload.reason,
        command: payload.command,
        inputs: payload.inputs,
        cwd: payload.cwd,
        host: payload.host,
        requester: payload.requester,
        createdAt: payload.createdAt,
        expiresAt: payload.expiresAt,
        ephPub: b64Encode(Uint8List(31)),
      );
      final badLengthRequest = DecryptedRequest(
        mailbox: testMailbox,
        envelope: request.envelope,
        payload: badLengthPayload,
        requestHash: Uint8List(32),
      );
      await expectLater(
        prepareApproval(
          mailbox: testMailbox,
          request: badLengthRequest,
          decidedAt: 1800000001,
          values: const ['valor'],
        ),
        throwsProtocol(),
      );
    });

    test('solicitud sin campos: caja vacía y deny sin caja', () async {
      final approvalPayload = await testPayload(
        inputs: const [],
        command: const [],
        createdAt: 1800000000,
        expiresAt: 1800000300,
      );
      final approvalPending = await testPendingRequest(
        payload: approvalPayload,
        nowSeconds: 1800000000,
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
  });

  group('verificación de respuestas', () {
    test('approve con HS256 siempre se rechaza', () async {
      final keys = await testKeys();
      final pending = await testPendingRequest(nowSeconds: 1800000000);
      final prepared = await prepareApproval(
        mailbox: testMailbox,
        request: pending.request,
        decidedAt: 1800000001,
        values: const ['falso'],
      );
      final message = responseMessage(
        testMailbox,
        pending.id,
        pending.request.requestHash,
        prepared.bodyBytes,
      );
      final mac = await HmacHelper.hmacSha256(keys.kMac, message);
      await expectLater(
        verifyResponse(
          keys: keys,
          phoneSpki: b64Decode(testPhSpki),
          mailbox: testMailbox,
          id: pending.id,
          requestHash: pending.request.requestHash,
          expiresAt: pending.expiresAt,
          inputs: pending.payload.inputs,
          response: WireResponse(
            body: prepared.bodyB64,
            alg: algHS256,
            sig: b64Encode(mac),
          ),
          nowSeconds: 1800000002,
          pcEphemeralPrivateKey: b64Decode(
            'gIGCg4SFhoeIiYqLjI2Oj5CRkpOUlZaXmJmam5ydnp8',
          ),
        ),
        throwsProtocol(),
      );
    });

    test('rechaza vencida, firma/body alterados y deny con ES256', () async {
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
      final requestDecrypted = await openValid(
        envelope: RequestEnvelope.fromJson(envelope),
        keys: keys,
        nowSeconds: now,
      );
      expect(requestDecrypted.id, request['id']);
      final inputs = requestDecrypted.payload.inputs;

      await expectLater(
        verifyResponse(
          keys: keys,
          phoneSpki: spki,
          mailbox: vectors['mailbox'] as String,
          id: request['id'] as String,
          requestHash: hash,
          expiresAt: envelope['expiresAt'] as int,
          inputs: inputs,
          response: WireResponse(
            body: approve['body'] as String,
            alg: approve['alg'] as String,
            sig: approve['sig'] as String,
          ),
          nowSeconds: envelope['expiresAt'] as int,
          pcEphemeralPrivateKey: pcEph,
        ),
        throwsProtocol(),
      );

      final tamperedSig = b64Decode(approve['sig'] as String);
      tamperedSig[0] ^= 1;
      await expectLater(
        verifyResponse(
          keys: keys,
          phoneSpki: spki,
          mailbox: vectors['mailbox'] as String,
          id: request['id'] as String,
          requestHash: hash,
          expiresAt: envelope['expiresAt'] as int,
          inputs: inputs,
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
          id: request['id'] as String,
          requestHash: hash,
          expiresAt: envelope['expiresAt'] as int,
          inputs: inputs,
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
          id: request['id'] as String,
          requestHash: hash,
          expiresAt: envelope['expiresAt'] as int,
          inputs: inputs,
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

      // El número de valores descifrados debe coincidir con inputs.
      await expectLater(
        verifyResponse(
          keys: keys,
          phoneSpki: spki,
          mailbox: vectors['mailbox'] as String,
          id: request['id'] as String,
          requestHash: hash,
          expiresAt: envelope['expiresAt'] as int,
          inputs: inputs.sublist(1),
          response: WireResponse(
            body: approve['body'] as String,
            alg: approve['alg'] as String,
            sig: approve['sig'] as String,
          ),
          nowSeconds: now + 6,
          pcEphemeralPrivateKey: pcEph,
        ),
        throwsProtocol(),
      );
    });

    test('approval sin campos se verifica sin caja', () async {
      final keys = await testKeys();
      final payload = await testPayload(
        inputs: const [],
        command: const [],
        createdAt: 1800000000,
        expiresAt: 1800000300,
      );
      final pending = await testPendingRequest(
        payload: payload,
        nowSeconds: 1800000000,
      );
      final prepared = await prepareApproval(
        mailbox: testMailbox,
        request: pending.request,
        decidedAt: 1800000001,
      );
      final signature = await signWithVectorPhoneKey(prepared.signingMessage);
      final wire = completeApproval(prepared, signature);
      final verified = await verifyResponse(
        keys: keys,
        phoneSpki: b64Decode(testPhSpki),
        mailbox: testMailbox,
        id: pending.id,
        requestHash: pending.request.requestHash,
        expiresAt: pending.expiresAt,
        inputs: const [],
        response: wire,
        nowSeconds: 1800000002,
      );
      expect(verified.decision, decisionApprove);
      expect(verified.values, isNull);
    });
  });

  group('emparejamiento y URL', () {
    test('rechaza nombres de dispositivo inválidos y adapta el propio', () {
      expect(isValidDeviceName('POCO de prueba ñ'), isTrue);
      expect(isValidDeviceName('😀 PC'), isTrue);
      expect(isValidDeviceName(''), isFalse);
      expect(isValidDeviceName('a' * 65), isFalse);
      expect(isValidDeviceName('a' * 64), isTrue);
      expect(isValidDeviceName('x\ny'), isFalse);
      expect(isValidDeviceName('x\u0000y'), isFalse);
      expect(isValidDeviceName('pc\u202Eevil'), isFalse);
      expect(isValidDeviceName('pc\u00a0x'), isFalse);
      expect(isValidDeviceName('pc\ud800'), isFalse);
      expect(adaptDeviceName('  PC\n\u202E   de   prueba  '), 'PC de prueba');
      expect(adaptDeviceName('\u0000\n'), 'Celular Android');
      final long = adaptDeviceName('ñ' * 80);
      expect(long.runes.length, 64);
      expect(isValidDeviceName(long), isTrue);
    });

    test(
      'revelación con compromiso distinto o campos malos se rechaza',
      () async {
        final vectors = jsonDecode(
          File('../protocolo/vectores.json').readAsStringSync(),
        ) as Map<String, dynamic>;
        final pairing = vectors['pairing'] as Map<String, dynamic>;
        final mailbox = vectors['mailbox'] as String;
        final secret = b64Decode(pairing['secret'] as String);
        final revealMap = pairing['reveal'] as Map<String, dynamic>;
        final reveal = PairReveal.fromJson(revealMap);
        final commit = b64Decode(pairing['commit'] as String);
        final phoneSeed = b64Decode(pairing['phoneEphPriv'] as String);
        final offerMap = pairing['offer'] as Map<String, dynamic>;
        final keys = await derivePairKeys(secret, mailbox);
        final offer = await createPairingOffer(
          keys: keys,
          mailbox: mailbox,
          commit: commit,
          spki: b64Decode(offerMap['spki'] as String),
          phoneName: offerMap['name'] as String,
          ephemeralSeed: phoneSeed,
        );
        final otherSig = Uint8List.fromList(reveal.pcSigPub)..[0] ^= 1;
        final otherEph = Uint8List.fromList(reveal.pcEphPub)..[0] ^= 1;
        final otherNonce = Uint8List.fromList(reveal.nonce)..[0] ^= 1;
        for (final bad in <PairReveal>[
          PairReveal(
            pcSigPub: otherSig,
            pcEphPub: reveal.pcEphPub,
            nonce: reveal.nonce,
            pcName: reveal.pcName,
          ),
          PairReveal(
            pcSigPub: reveal.pcSigPub,
            pcEphPub: otherEph,
            nonce: reveal.nonce,
            pcName: reveal.pcName,
          ),
          PairReveal(
            pcSigPub: reveal.pcSigPub,
            pcEphPub: reveal.pcEphPub,
            nonce: otherNonce,
            pcName: reveal.pcName,
          ),
          PairReveal(
            pcSigPub: reveal.pcSigPub,
            pcEphPub: reveal.pcEphPub,
            nonce: reveal.nonce,
            pcName: 'otro nombre',
          ),
        ]) {
          await expectLater(
            finishPairing(
              mailbox: mailbox,
              pairSecret: secret,
              commit: commit,
              phoneEphPrivateSeed: phoneSeed,
              transcript: offer.transcript,
              reveal: bad,
            ),
            throwsProtocol(),
          );
        }
        final zeroEph = Uint8List(32);
        final zeroCommit = await pairCommit(
          pcSigPub: reveal.pcSigPub,
          ephPub: zeroEph,
          nonce: reveal.nonce,
          name: reveal.pcName,
        );
        await expectLater(
          finishPairing(
            mailbox: mailbox,
            pairSecret: secret,
            commit: zeroCommit,
            phoneEphPrivateSeed: phoneSeed,
            transcript: offer.transcript,
            reveal: PairReveal(
              pcSigPub: reveal.pcSigPub,
              pcEphPub: zeroEph,
              nonce: reveal.nonce,
              pcName: reveal.pcName,
            ),
          ),
          throwsProtocol(),
        );
        expect(
          () => PairReveal.fromJson(<String, dynamic>{
            ...revealMap,
            'name': 'mal\n',
          }),
          throwsProtocol(),
        );
        expect(
          () => PairReveal.fromJson(<String, dynamic>{
            ...revealMap,
            'extra': 'no',
          }),
          throwsProtocol(),
        );
      },
    );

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

    test('QR inválido o con campos viejos se rechaza', () async {
      final commit = b64Decode(testRoot);
      final valid = buildPairingQrPayload(
        workerUrl: testWorkerUrl,
        mailbox: testMailbox,
        pairSecret: b64Decode(testPairSecret),
        commit: commit,
      );
      await expectLater(
        parsePairingQr(
          valid.replaceFirst('countersign://', 'https://'),
          allowLocalHttp: false,
        ),
        throwsProtocol(),
      );
      final invalidData =
          'countersign://pair?d=${b64Encode(utf8Bytes('no es json'))}';
      await expectLater(
        parsePairingQr(invalidData, allowLocalHttp: false),
        throwsProtocol(),
      );
      final oldFormat = <String, dynamic>{
        'v': 1,
        'u': testWorkerUrl,
        'm': testMailbox,
        'k': testPairSecret,
        'p': testPcPub,
        'n': 'PC',
      };
      await expectLater(
        parsePairingQr(
          'countersign://pair?d=${b64Encode(utf8Bytes(jsonEncode(oldFormat)))}',
          allowLocalHttp: false,
        ),
        throwsProtocol(),
      );
      final localPayload = buildPairingQrPayload(
        workerUrl: 'http://127.0.0.1:8787',
        mailbox: testMailbox,
        pairSecret: b64Decode(testPairSecret),
        commit: commit,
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

class HmacHelper {
  static Future<Uint8List> hmacSha256(List<int> key, List<int> message) async {
    final hmac = await Hmac.sha256().calculateMac(
      message,
      secretKey: SecretKey(key),
    );
    return Uint8List.fromList(hmac.bytes);
  }
}
