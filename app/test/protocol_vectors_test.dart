import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/ecc/curves/prime256v1.dart';
import 'package:countersign/protocol/protocol.dart';

Uint8List seq(int start, int length) {
  return Uint8List.fromList(
    List<int>.generate(length, (index) => (start + index) & 0xff),
  );
}

Map<String, dynamic> loadVectors() {
  final file = File('../protocolo/vectores.json');
  return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
}

String spkiFromRawPrivate(Uint8List scalar) {
  final domain = ECCurve_prime256v1();
  final point = domain.G * _bytesToBigInt(scalar);
  final x = _bigIntTo32(point!.x!.toBigInteger()!);
  final y = _bigIntTo32(point.y!.toBigInteger()!);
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
    0x04,
  ];
  return b64Encode(<int>[...prefix, ...x, ...y]);
}

BigInt _bytesToBigInt(List<int> bytes) {
  var value = BigInt.zero;
  for (final byte in bytes) {
    value = (value << 8) | BigInt.from(byte);
  }
  return value;
}

Uint8List _bigIntTo32(BigInt value) {
  final hex = value.toRadixString(16).padLeft(64, '0');
  final out = Uint8List(32);
  for (var i = 0; i < 32; i++) {
    out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

void main() {
  test('vectores completos del protocolo', () async {
    final vectors = loadVectors();
    final now = vectors['now'] as int;
    final mailbox = vectors['mailbox'] as String;
    final root = b64Decode(vectors['root'] as String);
    final keys = await deriveKeys(root, mailbox);
    expect(b64Encode(keys.kMeta), vectors['kMeta']);
    expect(b64Encode(keys.kMac), vectors['kMac']);
    expect(keys.phoneToken, vectors['phoneToken']);
    expect(await tokenHash(keys.phoneToken), vectors['phoneTokenHash']);

    final pcSeed = b64Decode(vectors['pcSigSeed'] as String);
    final pcKeyPair = await Ed25519().newKeyPairFromSeed(pcSeed);
    final pcPub = (await pcKeyPair.extractPublicKey()).bytes;
    expect(b64Encode(pcPub), vectors['pcSigPub']);

    final phonePrivate = b64Decode(vectors['phoneSigD'] as String);
    expect(spkiFromRawPrivate(phonePrivate), vectors['spki']);
    final spki = b64Decode(vectors['spki'] as String);

    final envelopeMap = vectors['envelope'] as Map<String, dynamic>;
    final envelope = RequestEnvelope.fromJson(envelopeMap);
    final request = await openRequest(
      keys: keys,
      pcSigPub: Uint8List.fromList(pcPub),
      mailbox: mailbox,
      envelope: envelope,
      nowSeconds: now,
    );
    expect(b64Encode(request.requestHash), vectors['requestHash']);
    final expectedRequest = vectors['request'] as Map<String, dynamic>;
    expect(request.payload.v, expectedRequest['v']);
    expect(request.payload.id, expectedRequest['id']);
    expect(request.payload.reason, expectedRequest['reason']);
    expect(request.payload.command, expectedRequest['command']);
    expect(request.payload.cwd, expectedRequest['cwd']);
    expect(request.payload.host, expectedRequest['host']);
    expect(request.payload.requester, expectedRequest['requester']);
    expect(request.payload.createdAt, expectedRequest['createdAt']);
    expect(request.payload.expiresAt, expectedRequest['expiresAt']);
    expect(request.payload.ephPub, expectedRequest['ephPub']);
    final expectedInputs = expectedRequest['inputs'] as List<dynamic>;
    expect(request.payload.inputs, hasLength(expectedInputs.length));
    for (var i = 0; i < expectedInputs.length; i++) {
      final expected = expectedInputs[i] as Map<String, dynamic>;
      final input = request.payload.inputs[i];
      expect(input.name, expected['name']);
      expect(input.label, expected['label']);
      expect(input.type, expected['type']);
      expect(input.saved, expected['saved']);
    }

    final values = (vectors['values'] as List<dynamic>).cast<String>();
    final prepared = await prepareApproval(
      mailbox: mailbox,
      request: request,
      decidedAt: now + 5,
      values: values,
      ephemeralSeed: b64Decode(vectors['phoneEphPriv'] as String),
      nonce: seq(0xd0, 12),
    );
    final approve = vectors['approve'] as Map<String, dynamic>;
    final approveBody = b64Decode(approve['body'] as String);
    expect(prepared.alg, approve['alg']);
    expect(prepared.bodyBytes, approveBody);
    expect(b64Encode(prepared.bodyBytes), approve['body']);

    final deny = vectors['deny'] as Map<String, dynamic>;
    final builtDeny = await buildDeny(
      keys: keys,
      mailbox: mailbox,
      request: request,
      decidedAt: now + 5,
    );
    expect(builtDeny.alg, deny['alg']);
    expect(builtDeny.body, deny['body']);
    expect(builtDeny.sig, deny['sig']);

    final verifiedApprove = await verifyResponse(
      keys: keys,
      phoneSpki: spki,
      mailbox: mailbox,
      id: request.id,
      requestHash: request.requestHash,
      expiresAt: request.expiresAt,
      inputs: request.payload.inputs,
      response: WireResponse(
        body: approve['body'] as String,
        alg: approve['alg'] as String,
        sig: approve['sig'] as String,
      ),
      nowSeconds: now + 6,
      pcEphemeralPrivateKey: b64Decode(vectors['pcEphPriv'] as String),
    );
    expect(verifiedApprove.decision, decisionApprove);
    expect(verifiedApprove.values, values);

    final verifiedDeny = await verifyResponse(
      keys: keys,
      phoneSpki: spki,
      mailbox: mailbox,
      id: request.id,
      requestHash: request.requestHash,
      expiresAt: request.expiresAt,
      inputs: request.payload.inputs,
      response: WireResponse(
        body: deny['body'] as String,
        alg: deny['alg'] as String,
        sig: deny['sig'] as String,
      ),
      nowSeconds: now + 6,
    );
    expect(verifiedDeny.decision, decisionDeny);
    expect(verifiedDeny.values, isNull);
  });

  test(
    'vectores de emparejamiento: QR, oferta, revelación, R y código',
    () async {
      final vectors = loadVectors();
      final pairing = vectors['pairing'] as Map<String, dynamic>;
      final mailbox = vectors['mailbox'] as String;
      final secret = b64Decode(pairing['secret'] as String);
      final pairKeys = await derivePairKeys(secret, mailbox);
      expect(b64Encode(pairKeys.kPair), pairing['kPair']);
      expect(pairKeys.pairToken, pairing['pairToken']);
      expect(await tokenHash(pairKeys.pairToken), pairing['pairTokenHash']);

      final revealMap = pairing['reveal'] as Map<String, dynamic>;
      final reveal = PairReveal.fromJson(revealMap);
      final commit = await pairCommit(
        pcSigPub: reveal.pcSigPub,
        ephPub: reveal.pcEphPub,
        nonce: reveal.nonce,
        name: reveal.pcName,
      );
      expect(b64Encode(commit), pairing['commit']);

      final offerMap = pairing['offer'] as Map<String, dynamic>;
      final spki = b64Decode(offerMap['spki'] as String);
      final phoneName = offerMap['name'] as String;
      final phoneSeed = b64Decode(pairing['phoneEphPriv'] as String);
      final offer = await createPairingOffer(
        keys: pairKeys,
        mailbox: mailbox,
        commit: commit,
        spki: spki,
        phoneName: phoneName,
        ephemeralSeed: phoneSeed,
      );
      expect(b64Encode(offer.ephPub), offerMap['ephPub']);
      expect(b64Encode(offer.mac), offerMap['mac']);
      expect(offer.ephemeralSeed, phoneSeed);

      final paired = await finishPairing(
        mailbox: mailbox,
        pairSecret: secret,
        commit: commit,
        phoneEphPrivateSeed: phoneSeed,
        transcript: offer.transcript,
        reveal: reveal,
      );
      expect(b64Encode(paired.root), vectors['root']);
      expect(paired.sas, pairing['sas']);
      expect(paired.pcName, revealMap['name']);
      expect(b64Encode(paired.pcSigPub), revealMap['sigPub']);

      final payload = buildPairingQrPayload(
        workerUrl: 'https://vb.example.workers.dev',
        mailbox: mailbox,
        pairSecret: secret,
        commit: commit,
      );
      final invite = await parsePairingQr(payload, allowLocalHttp: false);
      expect(invite.mailbox, mailbox);
      expect(b64Encode(invite.commit), pairing['commit']);
      expect(b64Encode(invite.pairSecret), pairing['secret']);
      expect(invite.keys.pairToken, pairing['pairToken']);
      expect(invite.workerUrl.toString(), 'https://vb.example.workers.dev');
    },
  );
}
