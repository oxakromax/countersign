import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:countersign/protocol/protocol.dart';

Uint8List seq(int start, int length) =>
    Uint8List.fromList(List<int>.generate(length, (i) => (start + i) & 0xff));

/// Cruza la app con los vectores v2 que genera la referencia en Go
/// (cli/internal/protocol): mismos bytes de respuesta y mismos rechazos.
void main() {
  final all = jsonDecode(
    File('../protocolo/vectores.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final v2 = all['v2'] as Map<String, dynamic>;
  final now = all['now'] as int;
  final mailbox = all['mailbox'] as String;

  Future<
    ({Keys keys, Uint8List pcPub, DecryptedRequest v1, DecryptedRequest v2})
  >
  setup() async {
    final keys = await deriveKeys(b64Decode(all['root'] as String), mailbox);
    final pcPair = await Ed25519().newKeyPairFromSeed(
      b64Decode(all['pcSigSeed'] as String),
    );
    final pcPub = Uint8List.fromList((await pcPair.extractPublicKey()).bytes);
    Future<DecryptedRequest> open(Map<String, dynamic> env) => openRequest(
      keys: keys,
      pcSigPub: pcPub,
      mailbox: mailbox,
      envelope: RequestEnvelope.fromJson(env),
      nowSeconds: now,
    );
    return (
      keys: keys,
      pcPub: pcPub,
      v1: await open(all['envelope'] as Map<String, dynamic>),
      v2: await open(v2['envelope'] as Map<String, dynamic>),
    );
  }

  Future<VerifiedResponse> verify(
    Keys keys,
    DecryptedRequest req,
    Map<String, dynamic> res, {
    Uint8List? autoKey,
    required Uint8List pcEph,
  }) => verifyResponse(
    keys: keys,
    phoneSpki: b64Decode(all['spki'] as String),
    mailbox: mailbox,
    id: req.id,
    requestHash: req.requestHash,
    expiresAt: req.expiresAt,
    inputs: req.payload.inputs,
    response: WireResponse(
      body: res['body'] as String,
      alg: res['alg'] as String,
      sig: res['sig'] as String,
    ),
    nowSeconds: now + 6,
    pcEphemeralPrivateKey: pcEph,
    requestVersion: req.payload.v,
    autoKeySpki: autoKey,
  );

  test('la app abre la solicitud v2 de referencia', () async {
    final s = await setup();
    expect(s.v2.payload.v, 2);
    expect(b64Encode(s.v2.requestHash), v2['requestHash']);
    expect(s.v2.payload.inputs.map((i) => i.saved), [
      'npm-publicar',
      'npm-usuario',
    ]);
  });

  test('aprobación ES256 v2: mismos bytes que Go y verifica', () async {
    final s = await setup();
    final values = (v2['values'] as List).cast<String>();
    final prepared = await prepareApproval(
      mailbox: mailbox,
      request: s.v2,
      decidedAt: now + 5,
      values: values,
      ephemeralSeed: b64Decode(v2['phoneEphPriv'] as String),
      nonce: seq(0xd4, 12),
      remember: v2['remember'] as int,
      autoKey: v2['autoKey'] as String,
    );
    final approve = v2['approve'] as Map<String, dynamic>;
    expect(prepared.alg, 'ES256');
    expect(b64Encode(prepared.bodyBytes), approve['body']);
    final ok = await verify(
      s.keys,
      s.v2,
      approve,
      pcEph: b64Decode(v2['pcEphPriv'] as String),
    );
    expect(ok.decision, decisionApprove);
    expect(ok.values, values);
  });

  test(
    'aprobación ES256A: mismos bytes que Go y verifica con autoKey',
    () async {
      final s = await setup();
      final values = (v2['values'] as List).cast<String>();
      final prepared = await prepareApproval(
        mailbox: mailbox,
        request: s.v2,
        decidedAt: now + 5,
        values: values,
        ephemeralSeed: seq(0xa8, 32),
        nonce: seq(0xd8, 12),
      );
      final auto = v2['approveAuto'] as Map<String, dynamic>;
      expect(auto['alg'], 'ES256A');
      expect(b64Encode(prepared.bodyBytes), auto['body']);
      final ok = await verify(
        s.keys,
        s.v2,
        auto,
        autoKey: b64Decode(v2['autoKey'] as String),
        pcEph: b64Decode(v2['pcEphPriv'] as String),
      );
      expect(ok.decision, decisionApprove);
      expect(ok.values, values);
    },
  );

  test('los rechazos v2 de referencia también fallan en la app', () async {
    final s = await setup();
    final rejections = (v2['rejections'] as List).cast<Map<String, dynamic>>();
    expect(rejections, isNotEmpty);
    for (final r in rejections) {
      final isV1 = r['request'] == 'v1';
      final saved = (r['savedAutoKey'] as String?) ?? '';
      await expectLater(
        verify(
          s.keys,
          isV1 ? s.v1 : s.v2,
          r['response'] as Map<String, dynamic>,
          autoKey: saved.isEmpty ? null : b64Decode(saved),
          pcEph: b64Decode(
            (isV1 ? all['pcEphPriv'] : v2['pcEphPriv']) as String,
          ),
        ),
        throwsA(isA<ProtocolException>()),
        reason: r['name'] as String,
      );
    }
  });
}
