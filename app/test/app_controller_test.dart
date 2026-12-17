import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vistobueno/protocol/protocol.dart';
import 'package:vistobueno/services/push_service.dart';
import 'package:vistobueno/services/security_service.dart';
import 'package:vistobueno/services/worker_client.dart';
import 'package:vistobueno/state/app_controller.dart';
import 'package:vistobueno/state/stored_state.dart';

import 'support/fakes.dart';

const int baseNow = 1800000000;
const String vectorPcEphPriv = 'gIGCg4SFhoeIiYqLjI2Oj5CRkpOUlZaXmJmam5ydnp8';

DateTime clockFrom(int seconds) =>
    DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);

class ControllerHarness {
  ControllerHarness({
    required this.security,
    required this.worker,
    required this.push,
    required this.clock,
    required this.controller,
  });

  final FakeSecurityService security;
  final FakeWorkerClient worker;
  final FakePushService push;
  final FakeClock clock;
  final AppController controller;
}

Future<ControllerHarness> makeHarness({
  List<StoredPairing>? pairings,
  AnsweredIds? answered,
  bool preload = true,
  int nowSeconds = baseNow,
  String? pushToken,
  Duration retryBaseDelay = const Duration(seconds: 2),
  Duration retryMaxDelay = const Duration(seconds: 30),
  bool failRead = false,
}) async {
  final security = FakeSecurityService()..failRead = failRead;
  final worker = FakeWorkerClient();
  final push = FakePushService()..token = pushToken;
  final clock = FakeClock(clockFrom(nowSeconds));
  if (preload) {
    security.storage['vb_state_v1'] = encodeStoredState(
      StoredState(
        pairings: pairings ?? <StoredPairing>[testStoredPairing()],
        answered: answered ?? AnsweredIds(),
      ),
    );
  }
  final controller = AppController(
    security: security,
    worker: worker,
    push: push,
    clock: clock.call,
    pollInterval: const Duration(hours: 1),
    allowLocalHttp: true,
    retryBaseDelay: retryBaseDelay,
    retryMaxDelay: retryMaxDelay,
  );
  await controller.initialize();
  return ControllerHarness(
    security: security,
    worker: worker,
    push: push,
    clock: clock,
    controller: controller,
  );
}

Future<PairingInvite> testInvite({
  String workerUrl = testWorkerUrl,
  String pcName = 'POCO de prueba ñ',
}) {
  final qr = buildPairingQrPayload(
    workerUrl: workerUrl,
    mailbox: testMailbox,
    pairSecret: b64Decode(testPairSecret),
    pcSigPub: b64Decode(testPcPub),
    pcName: pcName,
  );
  return parsePairingQr(qr, allowLocalHttp: true);
}

Future<RequestEnvelope> envelopeFor({
  required RequestPayload payload,
  Keys? keys,
}) async {
  return sealRequest(
    keys: keys ?? await testKeys(),
    pcSeed: b64Decode(testPcSeed),
    mailbox: testMailbox,
    payload: payload,
  );
}

void useVectorSigner(FakeSecurityService security) {
  security.onComplete = (data) async =>
      SignOutcome.success(await signWithVectorPhoneKey(data));
}

Uint8List bytesOf(String value) => Uint8List.fromList(utf8.encode(value));

StoredCredential testCredential({
  String name = 'npm-publicar',
  String value = 'valor-guardado-falso',
  int savedAt = baseNow - 500,
  String type = inputTypeSecret,
  int? lastUsedAt,
  String? lastUsedProgram,
  List<CredentialPair> pairs = const <CredentialPair>[],
}) {
  return StoredCredential(
    name: name,
    cipher: fakeCipherFor(testMailbox, name, value),
    savedAt: savedAt,
    type: type,
    lastUsedAt: lastUsedAt,
    lastUsedProgram: lastUsedProgram,
    pairs: pairs,
  );
}

Future<ControllerHarness> preparePending({
  RequestPayload? payload,
  List<StoredPairing>? pairings,
  FakeSecurityService? security,
  FakeWorkerClient? worker,
  FakeClock? clock,
  FakePushService? push,
}) async {
  final h = await makeHarness(
    pairings: pairings ?? <StoredPairing>[testStoredPairing()],
  );
  final envelope = await envelopeFor(
    payload:
        payload ??
        await testPayload(
          createdAt: h.clock.now.millisecondsSinceEpoch ~/ 1000,
          expiresAt: (h.clock.now.millisecondsSinceEpoch ~/ 1000) + 300,
        ),
  );
  h.worker.envelopesByMailbox[testMailbox] = [envelope];
  await h.controller.refresh();
  return h;
}

Future<void> verifySentValues({
  required RecordedResponse uploaded,
  required PendingRequest pending,
  required List<String> expectedValues,
}) async {
  final keys = await testKeys();
  final verified = await verifyResponse(
    keys: keys,
    phoneSpki: b64Decode(testPhSpki),
    mailbox: testMailbox,
    id: pending.id,
    requestHash: pending.request.requestHash,
    expiresAt: pending.expiresAt,
    inputs: pending.payload.inputs,
    response: uploaded.response,
    nowSeconds: baseNow + 1,
    pcEphemeralPrivateKey: b64Decode(vectorPcEphPriv),
  );
  expect(verified.decision, decisionApprove);
  expect(verified.values, expectedValues);
}

void main() {
  test('initialize vacío configura push y estado sin PCs', () async {
    final h = await makeHarness(preload: false);
    expect(h.controller.isInitialized, isTrue);
    expect(h.controller.pairings, isEmpty);
    expect(h.controller.pending, isEmpty);
    expect(h.push.initialized, isTrue);
    expect(h.controller.offline, isFalse);
  });

  test(
    'emparejar guarda datos cifrados por el servicio y valida MAC',
    () async {
      final h = await makeHarness(preload: false, pushToken: 'push-falso');
      final invite = await testInvite();
      final result = await h.controller.pairWithInvite(invite);
      expect(result.pcName, 'POCO de prueba ñ');
      expect(result.sas, '077092');
      expect(h.controller.pairings, hasLength(1));
      expect(h.security.ensureKeyCalls, 1);
      expect(result.pairing.credentials, isEmpty);

      final call = h.worker.pairingCalls.single;
      expect(call.baseUrl.toString(), testWorkerUrl);
      expect(call.mailbox, testMailbox);
      expect(call.phoneToken, '2ScAS_pUnJr9DBruu51FNpTWD1dL78bjWDy5kiQvObI');
      expect(call.spki, testPhSpki);
      expect(call.name, 'POCO de prueba ñ');
      expect(call.pushToken, 'push-falso');
      expect(
        await verifyPairingMac(
          invite.keys.kMac,
          invite.mailbox,
          b64Decode(call.spki),
          call.name,
          b64Decode(call.mac),
        ),
        isTrue,
      );
      final rawState = h.security.storage['vb_state_v1'];
      expect(rawState, isNotNull);
      expect(rawState, contains(testMailbox));

      final security2 = FakeSecurityService()
        ..storage.addAll(h.security.storage);
      final controller2 = AppController(
        security: security2,
        worker: FakeWorkerClient(),
        push: FakePushService(),
        clock: h.clock.call,
        pollInterval: const Duration(hours: 1),
      );
      await controller2.initialize();
      expect(controller2.pairings, hasLength(1));
    },
  );

  test(
    'emparejar rechaza clave no hardware, QR vencido y errores del Worker',
    () async {
      final h = await makeHarness(preload: false);
      h.security.hardwareSupported = false;
      await expectLater(
        h.controller.pairWithInvite(await testInvite()),
        throwsA(
          isA<PairingException>().having((e) => e.code, 'code', 'hardware'),
        ),
      );
      expect(h.worker.pairingCalls, isEmpty);

      h.security.hardwareSupported = true;
      h.worker.pairError = const WorkerException(
        WorkerErrorKind.gone,
        statusCode: 410,
      );
      await expectLater(
        h.controller.pairWithInvite(await testInvite()),
        throwsA(
          isA<PairingException>().having((e) => e.code, 'code', 'expired'),
        ),
      );
      h.worker.pairError = const WorkerException(WorkerErrorKind.conflict);
      await expectLater(
        h.controller.pairWithInvite(await testInvite()),
        throwsA(
          isA<PairingException>().having(
            (e) => e.code,
            'code',
            'alreadyPaired',
          ),
        ),
      );
      h.worker.pairError = null;
      h.worker.offline = true;
      await expectLater(
        h.controller.pairWithInvite(await testInvite()),
        throwsA(
          isA<PairingException>().having((e) => e.code, 'code', 'offline'),
        ),
      );
      expect(h.controller.pairings, isEmpty);
    },
  );

  test('refresh descarta inválidas, vencidas y ya respondidas', () async {
    final keys = await testKeys();
    final validPayload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final validEnvelope = await envelopeFor(payload: validPayload, keys: keys);
    final expiredPayload = await testPayload(
      createdAt: baseNow - 500,
      expiresAt: baseNow - 10,
    );
    final expiredEnvelope = await envelopeFor(
      payload: expiredPayload,
      keys: keys,
    );
    final tampered = RequestEnvelope(
      id: validEnvelope.id,
      expiresAt: validEnvelope.expiresAt,
      nonce: validEnvelope.nonce,
      box: b64Encode(b64Decode(validEnvelope.box)..[0] ^= 1),
    );
    final answeredPayload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final answeredEnvelope = await envelopeFor(
      payload: answeredPayload,
      keys: keys,
    );
    final answered = AnsweredIds()
      ..remember(testMailbox, answeredPayload.id, baseNow + 300);
    final harness = await makeHarness(answered: answered);
    harness.worker.envelopesByMailbox[testMailbox] = [
      validEnvelope,
      expiredEnvelope,
      tampered,
      answeredEnvelope,
    ];
    await harness.controller.refresh();
    expect(harness.controller.pending, hasLength(1));
    expect(harness.controller.pending.single.id, validPayload.id);
    expect(harness.controller.offline, isFalse);
    expect(harness.controller.hasSyncError, isFalse);
  });

  test(
    'refresh marca sin conexión, error de sincronización y última conexión',
    () async {
      final h = await makeHarness();
      h.worker.offline = true;
      await h.controller.refresh();
      expect(h.controller.offline, isTrue);
      expect(h.controller.pending, isEmpty);

      h.worker.offline = false;
      h.worker.requestError = const WorkerException(WorkerErrorKind.server);
      await h.controller.refresh();
      expect(h.controller.offline, isFalse);
      expect(h.controller.hasSyncError, isTrue);

      h.worker.requestError = null;
      await h.controller.refresh();
      expect(h.controller.lastConnectedAt, baseNow);
    },
  );

  test(
    'huella cambiada exige emparejar y borra credenciales y llaves',
    () async {
      final pairing = testStoredPairing(credentials: [testCredential()]);
      final h = await makeHarness(pairings: [pairing]);
      expect(h.controller.credentialsFor(testMailbox), hasLength(1));
      h.security.biometric = BiometricAvailability.changed;
      await h.controller.refresh();
      expect(h.controller.requiresRepair, isFalse);
      await h.controller.checkSecurityStatus();
      expect(h.controller.requiresRepair, isTrue);
      expect(h.controller.pairings, isEmpty);
      expect(h.controller.credentialsFor(testMailbox), isEmpty);
      expect(h.security.deleteKeyCalls, greaterThanOrEqualTo(1));
      final state = StoredState.decode(
        h.security.storage['vb_state_v1']!,
        nowSeconds: baseNow,
      );
      expect(state.pairings, isEmpty);
    },
  );

  test('huella no disponible conserva PCs y credenciales', () async {
    final security = FakeSecurityService()
      ..storage['vb_state_v1'] = encodeStoredState(
        StoredState(
          pairings: [
            testStoredPairing(credentials: [testCredential()]),
          ],
          answered: AnsweredIds(),
        ),
      )
      ..biometric = BiometricAvailability.unavailable;
    final clock = FakeClock(clockFrom(baseNow));
    final controller = AppController(
      security: security,
      worker: FakeWorkerClient(),
      push: FakePushService(),
      clock: clock.call,
      pollInterval: const Duration(hours: 1),
    );
    await controller.initialize();
    expect(controller.requiresRepair, isFalse);
    expect(controller.biometricUnavailable, isTrue);
    expect(controller.pairings, hasLength(1));
    expect(controller.credentialsFor(testMailbox), hasLength(1));
  });

  test(
    'aprobar con campos: orden, biometría, cifrado y buffer limpiado',
    () async {
      final inputs = [
        testInput(
          name: 'NPM_TOKEN',
          label: 'Token de npm',
          saved: 'npm-publicar',
        ),
        testInput(name: 'NPM_USER', label: '', type: inputTypeText, saved: ''),
      ];
      final payload = await testPayload(
        inputs: inputs,
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final keys = await testKeys();
      final h = await makeHarness();
      final envelope = await envelopeFor(payload: payload, keys: keys);
      h.worker.envelopesByMailbox[testMailbox] = [envelope];
      await h.controller.refresh();
      final pending = h.controller.pending.single;
      useVectorSigner(h.security);

      final first = bytesOf('mi-secreto-ñ');
      final second = bytesOf('usuario-falso');
      h.security.onAuthorize = (_) async {
        // El controlador ya copió los valores: alterar los buffers ajenos no cambia la respuesta.
        first.fillRange(0, first.length, 0);
        second.fillRange(0, second.length, 0);
        return const AuthOutcome.success();
      };
      final result = await h.controller.approve(
        request: pending,
        choices: [
          ApprovalInputChoice.typed(first),
          ApprovalInputChoice.typed(second),
        ],
      );
      expect(result.outcome, SubmitOutcome.sent);
      expect(h.security.authorizeCalls, 1);
      expect(h.security.completeCalls, 1);
      expect(h.security.authorizeSummaries.single, contains('2 datos'));
      expect(h.security.authorizeSummaries.single, contains('claude'));
      expect(h.security.authorizeSummaries.single, contains('NPM_TOKEN'));
      final uploaded = h.worker.responseCalls.single;
      await verifySentValues(
        uploaded: uploaded,
        pending: pending,
        expectedValues: ['mi-secreto-ñ', 'usuario-falso'],
      );
      expect(h.controller.isAnswered(testMailbox, payload.id), isTrue);
      await h.controller.refresh();
      expect(h.controller.pending, isEmpty);

      final state = StoredState.decode(
        h.security.storage['vb_state_v1']!,
        nowSeconds: baseNow,
      );
      expect(
        state.answered.isAnswered(testMailbox, payload.id, baseNow),
        isTrue,
      );
      h.clock.advance(const Duration(seconds: 300));
      expect(h.controller.isAnswered(testMailbox, payload.id), isFalse);
    },
  );

  test('aprobar sin campos no lleva caja', () async {
    final payload = await testPayload(
      inputs: const [],
      command: const [],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final keys = await testKeys();
    final h = await makeHarness();
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    final pending = h.controller.pending.single;
    useVectorSigner(h.security);
    final result = await h.controller.approve(request: pending, choices: null);
    expect(result.outcome, SubmitOutcome.sent);
    final uploaded = h.worker.responseCalls.single;
    final body = jsonDecode(
      utf8.decode(b64Decode(uploaded.response.body)),
    ) as Map<String, dynamic>;
    expect(body['ephPub'], '');
    expect(body['nonce'], '');
    expect(body['ct'], '');
    final verified = await verifyResponse(
      keys: keys,
      phoneSpki: b64Decode(testPhSpki),
      mailbox: testMailbox,
      id: pending.id,
      requestHash: pending.request.requestHash,
      expiresAt: pending.expiresAt,
      inputs: const [],
      response: uploaded.response,
      nowSeconds: baseNow + 1,
    );
    expect(verified.decision, decisionApprove);
    expect(verified.values, isNull);
  });

  test(
    'credencial guardada: orden de una huella, valores y metadatos',
    () async {
      final credential = testCredential(
        pairs: const [
          CredentialPair(program: '/usr/bin/npm', field: 'NPM_TOKEN'),
        ],
        lastUsedAt: baseNow - 100,
        lastUsedProgram: '/usr/bin/npm',
      );
      final pairing = testStoredPairing(credentials: [credential]);
      final h = await makeHarness(pairings: [pairing]);
      final payload = await testPayload(
        command: const ['/usr/bin/npm', 'publish'],
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final keys = await testKeys();
      final envelope = await envelopeFor(payload: payload, keys: keys);
      h.worker.envelopesByMailbox[testMailbox] = [envelope];
      await h.controller.refresh();
      final pending = h.controller.pending.single;
      useVectorSigner(h.security);

      final result = await h.controller.approve(
        request: pending,
        choices: const [ApprovalInputChoice.saved('npm-publicar')],
      );
      expect(result.outcome, SubmitOutcome.sent);
      expect(
        h.security.callOrder,
        containsAllInOrder(['authorize', 'decrypt', 'complete']),
      );
      expect(h.security.decryptCalls, 1);
      expect(h.security.encryptCalls, 0);
      await verifySentValues(
        uploaded: h.worker.responseCalls.single,
        pending: pending,
        expectedValues: ['valor-guardado-falso'],
      );
      final updated = h.controller
          .credentialsFor(testMailbox)
          .singleWhere((c) => c.name == 'npm-publicar');
      expect(updated.lastUsedAt, baseNow);
      expect(updated.lastUsedProgram, '/usr/bin/npm');
      expect(updated.hasPair('/usr/bin/npm', 'NPM_TOKEN'), isTrue);
    },
  );

  test('credencial inexistente se rechaza antes de pedir huella', () async {
    final h = await makeHarness();
    final payload = await testPayload(
      inputs: [testInput(saved: 'no-existe')],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final keys = await testKeys();
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    final pending = h.controller.pending.single;
    final result = await h.controller.approve(
      request: pending,
      choices: const [ApprovalInputChoice.saved('no-existe')],
    );
    expect(result.outcome, SubmitOutcome.invalidInput);
    expect(h.security.authorizeCalls, 0);
    expect(h.worker.responseCalls, isEmpty);
  });

  test(
    'par nuevo: usar credencial guardada actualiza pares y último uso',
    () async {
      final credential = testCredential(
        lastUsedProgram: '/usr/bin/npm',
        pairs: const [
          CredentialPair(program: '/usr/bin/npm', field: 'NPM_TOKEN'),
        ],
      );
      final h = await makeHarness(
        pairings: [
          testStoredPairing(credentials: [credential]),
        ],
      );
      final payload = await testPayload(
        command: const ['/usr/bin/curl', 'https://example.test'],
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final keys = await testKeys();
      final envelope = await envelopeFor(payload: payload, keys: keys);
      h.worker.envelopesByMailbox[testMailbox] = [envelope];
      await h.controller.refresh();
      final pending = h.controller.pending.single;
      useVectorSigner(h.security);
      final result = await h.controller.approve(
        request: pending,
        choices: const [ApprovalInputChoice.saved('npm-publicar')],
      );
      expect(result.outcome, SubmitOutcome.sent);
      final updated = h.controller.credentialsFor(testMailbox).single;
      expect(updated.hasPair('/usr/bin/curl', 'NPM_TOKEN'), isTrue);
      expect(updated.lastUsedProgram, '/usr/bin/curl');
      expect(updated.lastUsedAt, baseNow);
    },
  );

  test(
    'guardar en este celular exige cifrado con la clave de credenciales',
    () async {
      final h = await makeHarness();
      final payload = await testPayload(
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final keys = await testKeys();
      final envelope = await envelopeFor(payload: payload, keys: keys);
      h.worker.envelopesByMailbox[testMailbox] = [envelope];
      await h.controller.refresh();
      final pending = h.controller.pending.single;
      useVectorSigner(h.security);
      final bytes = bytesOf('valor-nuevo-falso');
      List<int>? encryptedInput;
      h.security.onEncryptCredential = (value, aad, prompt) async {
        encryptedInput = value.toList();
        return fakeEncode(value, aad);
      };
      h.security.onAuthorize = (_) async {
        bytes.fillRange(0, bytes.length, 0);
        return const AuthOutcome.success();
      };
      final result = await h.controller.approve(
        request: pending,
        choices: [ApprovalInputChoice.typed(bytes, save: true)],
      );
      expect(result.outcome, SubmitOutcome.sent);
      expect(encryptedInput, utf8.encode('valor-nuevo-falso'));
      expect(
        h.security.callOrder,
        containsAllInOrder(['authorize', 'encrypt', 'complete']),
      );
      expect(h.security.encryptCalls, 1);
      final saved = h.controller.credentialsFor(testMailbox).single;
      expect(saved.name, 'npm-publicar');
      expect(saved.savedAt, baseNow);
      expect(saved.lastUsedAt, baseNow);
      expect(saved.hasPair('npm', 'NPM_TOKEN'), isTrue);
      final rawState = h.security.storage['vb_state_v1']!;
      expect(rawState.contains('valor-nuevo-falso'), isFalse);
      expect(
        fakeDecode(saved.cipher, credentialAad(testMailbox, 'npm-publicar')),
        utf8Bytes('valor-nuevo-falso'),
      );
    },
  );

  test('guardar cancelado no envía ni guarda', () async {
    final h = await makeHarness();
    final payload = await testPayload(
      inputs: [testInput(saved: 'npm-publicar')],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final keys = await testKeys();
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    final pending = h.controller.pending.single;
    h.security.onEncryptCredential = (_, _, _) async =>
        throw const SecurityException('cancelled');
    final result = await h.controller.approve(
      request: pending,
      choices: [ApprovalInputChoice.typed(bytesOf('falso'), save: true)],
    );
    expect(result.outcome, SubmitOutcome.cancelled);
    expect(h.security.callOrder, contains('cancel'));
    expect(h.worker.responseCalls, isEmpty);
    expect(h.controller.credentialsFor(testMailbox), isEmpty);
  });

  test('clave de credenciales invalidada exige volver a emparejar', () async {
    final h = await makeHarness(
      pairings: [
        testStoredPairing(credentials: [testCredential()]),
      ],
    );
    final payload = await testPayload(
      inputs: [testInput(saved: 'npm-publicar')],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final keys = await testKeys();
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    final pending = h.controller.pending.single;
    h.security.onDecryptCredential = (_, _, _) async =>
        throw const SecurityException('changed');
    final result = await h.controller.approve(
      request: pending,
      choices: const [ApprovalInputChoice.saved('npm-publicar')],
    );
    expect(result.outcome, SubmitOutcome.requiresRepair);
    expect(h.controller.requiresRepair, isTrue);
    expect(h.controller.pairings, isEmpty);
    expect(h.security.completeCalls, 0);
    expect(h.worker.responseCalls, isEmpty);
    expect(h.security.callOrder, contains('cancel'));
  });

  test('la respuesta no revela si el valor estaba guardado', () async {
    final typedHarness = await makeHarness();
    final typedPayload = await testPayload(
      inputs: [testInput(saved: 'npm-publicar')],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final keys = await testKeys();
    final typedEnvelope = await envelopeFor(payload: typedPayload, keys: keys);
    typedHarness.worker.envelopesByMailbox[testMailbox] = [typedEnvelope];
    await typedHarness.controller.refresh();
    useVectorSigner(typedHarness.security);
    final typedResult = await typedHarness.controller.approve(
      request: typedHarness.controller.pending.single,
      choices: [ApprovalInputChoice.typed(bytesOf('mismo-valor'))],
    );
    expect(typedResult.outcome, SubmitOutcome.sent);

    final savedHarness = await makeHarness(
      pairings: [
        testStoredPairing(credentials: [testCredential(value: 'mismo-valor')]),
      ],
    );
    final savedPayload = await testPayload(
      inputs: [testInput(saved: 'npm-publicar')],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final savedEnvelope = await envelopeFor(payload: savedPayload, keys: keys);
    savedHarness.worker.envelopesByMailbox[testMailbox] = [savedEnvelope];
    await savedHarness.controller.refresh();
    useVectorSigner(savedHarness.security);
    final savedResult = await savedHarness.controller.approve(
      request: savedHarness.controller.pending.single,
      choices: const [ApprovalInputChoice.saved('npm-publicar')],
    );
    expect(savedResult.outcome, SubmitOutcome.sent);

    final typedBody = jsonDecode(
      utf8.decode(
        b64Decode(typedHarness.worker.responseCalls.single.response.body),
      ),
    ) as Map<String, dynamic>;
    final savedBody = jsonDecode(
      utf8.decode(
        b64Decode(savedHarness.worker.responseCalls.single.response.body),
      ),
    ) as Map<String, dynamic>;
    expect(typedBody.keys.toSet(), savedBody.keys.toSet());
    expect(savedBody.keys.toSet(), {
      'v',
      'id',
      'requestHash',
      'decision',
      'ephPub',
      'nonce',
      'ct',
      'decidedAt',
    });
    expect(
      typedHarness.worker.responseCalls.single.response.body.contains(
        'npm-publicar',
      ),
      isFalse,
    );
    expect(
      savedHarness.worker.responseCalls.single.response.body.contains(
        'npm-publicar',
      ),
      isFalse,
    );
    await verifySentValues(
      uploaded: savedHarness.worker.responseCalls.single,
      pending: savedHarness.controller.pending.isEmpty
          ? await _pendingFromEnvelope(savedEnvelope, savedPayload)
          : savedHarness.controller.pending.single,
      expectedValues: ['mismo-valor'],
    );
  });

  test(
    'aprobar: cancelada, vencida durante biometría, sin huella e inválida',
    () async {
      final h = await makeHarness();
      final keys = await testKeys();
      final payload = await testPayload(
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await envelopeFor(payload: payload, keys: keys);
      h.worker.envelopesByMailbox[testMailbox] = [envelope];
      await h.controller.refresh();
      final pending = h.controller.pending.single;

      h.security.onAuthorize = (_) async =>
          const AuthOutcome.failure('cancelled');
      final cancelledBytes = bytesOf('falso');
      final cancelled = await h.controller.approve(
        request: pending,
        choices: [ApprovalInputChoice.typed(cancelledBytes)],
      );
      expect(cancelled.outcome, SubmitOutcome.cancelled);
      expect(h.worker.responseCalls, isEmpty);
      expect(h.security.completeCalls, 0);

      final completer = Completer<AuthOutcome>();
      h.security.onAuthorize = (_) => completer.future;
      final expiringBytes = bytesOf('falso');
      final expiringFuture = h.controller.approve(
        request: pending,
        choices: [ApprovalInputChoice.typed(expiringBytes)],
      );
      await Future<void>.delayed(Duration.zero);
      h.clock.advance(const Duration(seconds: 400));
      completer.complete(const AuthOutcome.success());
      final expired = await expiringFuture;
      expect(expired.outcome, SubmitOutcome.expired);
      expect(h.worker.responseCalls, isEmpty);
      expect(h.security.callOrder, contains('cancel'));

      h.clock.now = clockFrom(baseNow);
      h.security.onAuthorize = null;
      h.security.biometric = BiometricAvailability.unavailable;
      final unavailable = await h.controller.approve(
        request: pending,
        choices: [ApprovalInputChoice.typed(bytesOf('falso'))],
      );
      expect(unavailable.outcome, SubmitOutcome.biometricUnavailable);
      h.security.biometric = BiometricAvailability.available;
      final missing = await h.controller.approve(
        request: pending,
        choices: const [],
      );
      expect(missing.outcome, SubmitOutcome.invalidInput);
    },
  );

  test('aprobar: huella cambiada y 409/410/offline en la subida', () async {
    final keys = await testKeys();
    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await envelopeFor(payload: payload, keys: keys);

    final h = await makeHarness();
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    final pending = h.controller.pending.single;
    h.security.onAuthorize = (_) async => const AuthOutcome.failure('changed');
    final changed = await h.controller.approve(
      request: pending,
      choices: [ApprovalInputChoice.typed(bytesOf('falso'))],
    );
    expect(changed.outcome, SubmitOutcome.requiresRepair);
    expect(h.controller.requiresRepair, isTrue);
    expect(h.controller.pairings, isEmpty);

    final h2 = await makeHarness();
    useVectorSigner(h2.security);
    h2.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h2.controller.refresh();
    final pending2 = h2.controller.pending.single;
    h2.worker.uploadResult = ResponseUploadResult.alreadyAnswered;
    final already = await h2.controller.approve(
      request: pending2,
      choices: [ApprovalInputChoice.typed(bytesOf('falso'))],
    );
    expect(already.outcome, SubmitOutcome.alreadyAnswered);
    expect(h2.controller.isAnswered(testMailbox, payload.id), isTrue);

    final h3 = await makeHarness();
    useVectorSigner(h3.security);
    h3.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h3.controller.refresh();
    final pending3 = h3.controller.pending.single;
    h3.worker.uploadResult = ResponseUploadResult.expired;
    final expired = await h3.controller.approve(
      request: pending3,
      choices: [ApprovalInputChoice.typed(bytesOf('falso'))],
    );
    expect(expired.outcome, SubmitOutcome.expired);
    expect(h3.controller.pending, isEmpty);

    final h4 = await makeHarness(
      retryBaseDelay: const Duration(milliseconds: 5),
    );
    useVectorSigner(h4.security);
    h4.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h4.controller.refresh();
    final pending4 = h4.controller.pending.single;
    h4.worker.uploadError = const WorkerException(WorkerErrorKind.offline);
    final uncertain = await h4.controller.approve(
      request: pending4,
      choices: [ApprovalInputChoice.typed(bytesOf('falso'))],
    );
    expect(uncertain.outcome, SubmitOutcome.uncertain);
    expect(h4.controller.isRetrying(testMailbox, payload.id), isTrue);
    expect(h4.controller.isAnswered(testMailbox, payload.id), isFalse);
    expect(h4.controller.pending, hasLength(1));
    h4.controller.dispose();
  });

  test('rechazar no pide biometría y funciona sin huella disponible', () async {
    final h = await makeHarness();
    final keys = await testKeys();
    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    final pending = h.controller.pending.single;
    h.security.biometric = BiometricAvailability.unavailable;
    final result = await h.controller.deny(request: pending);
    expect(result.outcome, SubmitOutcome.sent);
    expect(h.security.authorizeCalls, 0);
    expect(h.security.completeCalls, 0);
    final uploaded = h.worker.responseCalls.single;
    expect(uploaded.response.alg, algHS256);
    final verified = await verifyResponse(
      keys: keys,
      phoneSpki: b64Decode(testPhSpki),
      mailbox: testMailbox,
      id: payload.id,
      requestHash: pending.request.requestHash,
      expiresAt: pending.expiresAt,
      inputs: pending.payload.inputs,
      response: uploaded.response,
      nowSeconds: baseNow + 1,
    );
    expect(verified.decision, decisionDeny);
    expect(verified.values, isNull);
    expect(h.controller.pending, isEmpty);
    expect(h.controller.isAnswered(testMailbox, payload.id), isTrue);
  });

  test('credenciales: agregar, reemplazar, renombrar y borrar sin mostrar el valor', () async {
    final h = await makeHarness();
    await h.controller.addCredential(
      mailbox: testMailbox,
      name: 'npm-publicar',
      value: 'valor-secreto-falso',
    );
    expect(h.security.callOrder, ['encrypt']);
    var credential = h.controller.credentialsFor(testMailbox).single;
    expect(credential.name, 'npm-publicar');
    expect(credential.savedAt, baseNow);
    expect(credential.lastUsedAt, isNull);
    expect(credential.pairs, isEmpty);
    expect(
      h.security.storage['vb_state_v1']!.contains('valor-secreto-falso'),
      isFalse,
    );
    expect(
      fakeDecode(credential.cipher, credentialAad(testMailbox, 'npm-publicar')),
      utf8Bytes('valor-secreto-falso'),
    );

    await expectLater(
      h.controller.addCredential(
        mailbox: testMailbox,
        name: 'npm-publicar',
        value: 'otro',
      ),
      throwsA(isA<CredentialException>()),
    );
    await expectLater(
      h.controller.addCredential(
        mailbox: testMailbox,
        name: 'MAL_NOMBRE',
        value: 'otro',
      ),
      throwsA(isA<CredentialException>()),
    );
    await expectLater(
      h.controller.addCredential(mailbox: testMailbox, name: 'otra', value: ''),
      throwsA(isA<CredentialException>()),
    );

    // Simular uso previo para comprobar que reemplazar reinicia los pares.
    h.controller.pairings;
    await h.controller.approve(
      request: await _pendingWithSaved(h),
      choices: const [ApprovalInputChoice.saved('npm-publicar')],
    );
    credential = h.controller.credentialsFor(testMailbox).single;
    expect(credential.hasPair('npm', 'NPM_TOKEN'), isTrue);
    h.clock.advance(const Duration(seconds: 10));
    await h.controller.replaceCredential(
      mailbox: testMailbox,
      name: 'npm-publicar',
      value: 'valor-nuevo-falso',
    );
    credential = h.controller.credentialsFor(testMailbox).single;
    expect(credential.pairs, isEmpty);
    expect(credential.lastUsedAt, isNull);
    expect(credential.savedAt, baseNow + 10);
    expect(
      fakeDecode(credential.cipher, credentialAad(testMailbox, 'npm-publicar')),
      utf8Bytes('valor-nuevo-falso'),
    );

    h.clock.advance(const Duration(seconds: 10));
    await h.controller.renameCredential(
      mailbox: testMailbox,
      oldName: 'npm-publicar',
      newName: 'npm-otro',
    );
    expect(h.controller.credentialsFor(testMailbox).map((c) => c.name), [
      'npm-otro',
    ]);
    final renamed = h.controller.credentialsFor(testMailbox).single;
    expect(renamed.savedAt, baseNow + 10);
    expect(
      fakeDecode(renamed.cipher, credentialAad(testMailbox, 'npm-otro')),
      utf8Bytes('valor-nuevo-falso'),
    );
    expect(h.security.reencryptCalls, 1);

    await h.controller.addCredential(
      mailbox: testMailbox,
      name: 'otra',
      value: 'valor-otra',
    );
    await h.controller.deleteCredential(mailbox: testMailbox, name: 'npm-otro');
    expect(h.controller.credentialsFor(testMailbox).map((c) => c.name), [
      'otra',
    ]);
  });

  test('desemparejar borra credenciales y claves del último PC', () async {
    final pairing = testStoredPairing(credentials: [testCredential()]);
    final h = await makeHarness(pairings: [pairing]);
    final ok = await h.controller.unpair(pairing);
    expect(ok, isTrue);
    expect(h.controller.pairings, isEmpty);
    expect(h.controller.credentialsFor(testMailbox), isEmpty);
    final state = StoredState.decode(
      h.security.storage['vb_state_v1']!,
      nowSeconds: baseNow,
    );
    expect(state.pairings, isEmpty);
    expect(h.worker.deletedMailboxes, [testMailbox]);
    expect(h.security.deleteKeyCalls, 1);

    final h2 = await makeHarness();
    h2.worker.offline = true;
    final pairing2 = h2.controller.pairings.single;
    final offline = await h2.controller.unpair(pairing2);
    expect(offline, isFalse);
    expect(h2.controller.pairings, isEmpty);
    expect(h2.security.deleteKeyCalls, 1);
  });

  test(
    'push: token se envía y la notificación resuelve la solicitud',
    () async {
      final h = await makeHarness(preload: false, pushToken: 'tok-inicial');
      await h.controller.pairWithInvite(await testInvite());
      expect(h.worker.pairingCalls.single.pushToken, 'tok-inicial');
      await h.controller.updatePushTokens('tok-nuevo');
      expect(h.worker.pushCalls, contains('tok-nuevo'));

      final keys = await testKeys();
      final payload = await testPayload(
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await envelopeFor(payload: payload, keys: keys);
      h.worker.envelopesByMailbox[testMailbox] = [envelope];
      final emitted = <PushTarget>[];
      final sub = h.controller.openTargets.listen(emitted.add);
      h.push.openedController.add(
        PushTarget(mailbox: testMailbox, requestId: payload.id),
      );
      await Future<void>.delayed(Duration.zero);
      expect(emitted, hasLength(1));
      final resolved = await h.controller.resolvePushTarget(
        PushTarget(mailbox: testMailbox, requestId: payload.id),
      );
      expect(resolved, isNotNull);
      expect(resolved!.id, payload.id);
      await sub.cancel();
    },
  );
  test('rechaza U+0000 en valores escritos y guardados', () async {
    final keys = await testKeys();
    final h = await makeHarness();
    final payload = await testPayload(
      inputs: [testInput(saved: 'npm-publicar')],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    final pending = h.controller.pending.single;
    final nul = Uint8List.fromList([97, 0, 98]);
    final typed = await h.controller.approve(
      request: pending,
      choices: [ApprovalInputChoice.typed(nul)],
    );
    expect(typed.outcome, SubmitOutcome.invalidInput);
    expect(h.security.authorizeCalls, 0);

    final h2 = await makeHarness(
      pairings: [
        testStoredPairing(credentials: [testCredential(value: 'a\u0000b')]),
      ],
    );
    h2.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h2.controller.refresh();
    useVectorSigner(h2.security);
    final saved = await h2.controller.approve(
      request: h2.controller.pending.single,
      choices: const [ApprovalInputChoice.saved('npm-publicar')],
    );
    expect(saved.outcome, SubmitOutcome.invalidInput);
    expect(h2.security.completeCalls, 0);
    expect(h2.worker.responseCalls, isEmpty);
    expect(h2.security.callOrder, contains('cancel'));
  });

  test(
    'credencial secret no se ofrece ni acepta en campo text; text sí en secret',
    () async {
      final secretCred = testCredential(
        name: 'npm-publicar',
        value: 'secreto-falso',
        type: inputTypeSecret,
        pairs: const [
          CredentialPair(program: '/usr/bin/npm', field: 'NPM_TOKEN'),
        ],
      );
      final textCred = testCredential(
        name: 'correo',
        value: 'visible@example.test',
        type: inputTypeText,
      );
      final keys = await testKeys();
      final h = await makeHarness(
        pairings: [
          testStoredPairing(credentials: [secretCred, textCred]),
        ],
      );
      final textPayload = await testPayload(
        inputs: [
          testInput(
            name: 'USUARIO',
            label: 'Usuario',
            type: inputTypeText,
            saved: 'npm-publicar',
          ),
        ],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final textEnvelope = await envelopeFor(payload: textPayload, keys: keys);
      h.worker.envelopesByMailbox[testMailbox] = [textEnvelope];
      await h.controller.refresh();
      useVectorSigner(h.security);
      final rejected = await h.controller.approve(
        request: h.controller.pending.single,
        choices: const [ApprovalInputChoice.saved('npm-publicar')],
      );
      expect(rejected.outcome, SubmitOutcome.invalidInput);
      expect(h.security.authorizeCalls, 0);

      final acceptedText = await h.controller.approve(
        request: h.controller.pending.single,
        choices: const [ApprovalInputChoice.saved('correo')],
      );
      expect(acceptedText.outcome, SubmitOutcome.sent);
      await verifySentValues(
        uploaded: h.worker.responseCalls.single,
        pending: await _pendingFromEnvelope(textEnvelope, textPayload),
        expectedValues: ['visible@example.test'],
      );
    },
  );

  test(
    'reenvía la misma respuesta con espera creciente y 409 cuenta como enviada',
    () async {
      final h = await makeHarness(
        retryBaseDelay: const Duration(milliseconds: 5),
        retryMaxDelay: const Duration(milliseconds: 20),
      );
      final keys = await testKeys();
      final payload = await testPayload(
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await envelopeFor(payload: payload, keys: keys);
      h.worker.envelopesByMailbox[testMailbox] = [envelope];
      await h.controller.refresh();
      final pending = h.controller.pending.single;
      useVectorSigner(h.security);
      final uploads = <RecordedResponse>[];
      var calls = 0;
      h.worker.onUpload = (recorded) async {
        uploads.add(recorded);
        calls++;
        if (calls == 1) {
          throw const WorkerException(WorkerErrorKind.offline);
        }
        return ResponseUploadResult.alreadyAnswered;
      };
      final bytes = bytesOf('abc');
      final result = await h.controller.approve(
        request: pending,
        choices: [ApprovalInputChoice.typed(bytes, save: true)],
      );
      expect(result.outcome, SubmitOutcome.uncertain);
      expect(h.controller.isRetrying(testMailbox, payload.id), isTrue);
      expect(h.controller.finalStateFor(testMailbox, payload.id), isNull);
      expect(h.security.authorizeCalls, 1);
      for (
        var i = 0;
        i < 50 && h.controller.isRetrying(testMailbox, payload.id);
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(h.controller.isRetrying(testMailbox, payload.id), isFalse);
      expect(
        h.controller.finalStateFor(testMailbox, payload.id),
        RequestFinalState.approved,
      );
      expect(h.controller.isAnswered(testMailbox, payload.id), isTrue);
      expect(h.security.authorizeCalls, 1);
      expect(uploads, hasLength(2));
      expect(uploads[1].response.body, uploads[0].response.body);
      expect(uploads[1].response.alg, uploads[0].response.alg);
      expect(uploads[1].response.sig, uploads[0].response.sig);
      final saved = h.controller.credentialsFor(testMailbox).single;
      expect(saved.name, 'npm-publicar');
      expect(
        fakeDecode(saved.cipher, credentialAad(testMailbox, 'npm-publicar')),
        utf8Bytes('abc'),
      );
    },
  );

  test('rechazo incierto reenvía igual y vence si no hay red', () async {
    final h = await makeHarness(
      retryBaseDelay: const Duration(milliseconds: 5),
      retryMaxDelay: const Duration(milliseconds: 20),
    );
    final keys = await testKeys();
    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    final pending = h.controller.pending.single;
    final uploads = <RecordedResponse>[];
    var calls = 0;
    h.worker.onUpload = (recorded) async {
      uploads.add(recorded);
      calls++;
      if (calls == 1) {
        throw const WorkerException(WorkerErrorKind.offline);
      }
      return ResponseUploadResult.sent;
    };
    final result = await h.controller.deny(request: pending);
    expect(result.outcome, SubmitOutcome.uncertain);
    expect(h.security.authorizeCalls, 0);
    for (
      var i = 0;
      i < 50 && h.controller.isRetrying(testMailbox, payload.id);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(
      h.controller.finalStateFor(testMailbox, payload.id),
      RequestFinalState.rejected,
    );
    expect(uploads, hasLength(2));
    expect(uploads[1].response.body, uploads[0].response.body);
    expect(uploads[1].response.sig, uploads[0].response.sig);
    expect(h.security.authorizeCalls, 0);
  });

  test('envío incierto deja de reintentar al vencer', () async {
    final h = await makeHarness(
      retryBaseDelay: const Duration(milliseconds: 5),
      retryMaxDelay: const Duration(milliseconds: 10),
    );
    final keys = await testKeys();
    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    final pending = h.controller.pending.single;
    h.worker.uploadError = const WorkerException(WorkerErrorKind.offline);
    final result = await h.controller.approve(
      request: pending,
      choices: [ApprovalInputChoice.typed(bytesOf('abc'))],
    );
    expect(result.outcome, SubmitOutcome.uncertain);
    h.clock.advance(const Duration(seconds: 400));
    for (
      var i = 0;
      i < 50 && h.controller.isRetrying(testMailbox, payload.id);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(h.controller.isRetrying(testMailbox, payload.id), isFalse);
    expect(
      h.controller.finalStateFor(testMailbox, payload.id),
      RequestFinalState.unconfirmed,
    );
    expect(h.controller.pending, isEmpty);
    h.controller.dispose();
  });

  test(
    '404 al responder y solicitud ausente en refresh significan PC canceló',
    () async {
      final keys = await testKeys();
      final payload = await testPayload(
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await envelopeFor(payload: payload, keys: keys);

      final h = await makeHarness();
      h.worker.envelopesByMailbox[testMailbox] = [envelope];
      await h.controller.refresh();
      final pending = h.controller.pending.single;
      useVectorSigner(h.security);
      h.worker.uploadResult = ResponseUploadResult.cancelledByPc;
      final result = await h.controller.deny(request: pending);
      expect(result.outcome, SubmitOutcome.cancelledByPc);
      expect(
        h.controller.finalStateFor(testMailbox, payload.id),
        RequestFinalState.cancelledByPc,
      );
      expect(h.controller.pending, isEmpty);

      final h2 = await makeHarness();
      h2.worker.envelopesByMailbox[testMailbox] = [envelope];
      await h2.controller.refresh();
      expect(h2.controller.pending, hasLength(1));
      h2.worker.envelopesByMailbox[testMailbox] = [];
      await h2.controller.refresh();
      expect(
        h2.controller.finalStateFor(testMailbox, payload.id),
        RequestFinalState.cancelledByPc,
      );
      expect(h2.controller.pending, isEmpty);

      final h3 = await makeHarness();
      h3.worker.envelopesByMailbox[testMailbox] = [envelope];
      await h3.controller.refresh();
      useVectorSigner(h3.security);
      final sent = await h3.controller.approve(
        request: h3.controller.pending.single,
        choices: [ApprovalInputChoice.typed(bytesOf('abc'))],
      );
      expect(sent.outcome, SubmitOutcome.sent);
      h3.worker.envelopesByMailbox[testMailbox] = [];
      await h3.controller.refresh();
      expect(
        h3.controller.finalStateFor(testMailbox, payload.id),
        RequestFinalState.approved,
      );
    },
  );

  test(
    'el sondeo no consulta la seguridad y no lo hace durante una aprobación',
    () async {
      final h = await makeHarness();
      final keys = await testKeys();
      final payload = await testPayload(
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await envelopeFor(payload: payload, keys: keys);
      h.worker.envelopesByMailbox[testMailbox] = [envelope];
      await h.controller.refresh();
      final pending = h.controller.pending.single;
      final statusAfterInit = h.security.statusCalls;
      await h.controller.refresh();
      await h.controller.refresh();
      expect(h.security.statusCalls, statusAfterInit);

      final gate = Completer<AuthOutcome>();
      h.security.onAuthorize = (_) => gate.future;
      useVectorSigner(h.security);
      final future = h.controller.approve(request: pending, choices: null);
      await Future<void>.delayed(Duration.zero);
      // approve ya comprobó seguridad antes de pedir huella.
      expect(h.security.authorizeCalls, 1);
      final statusDuring = h.security.statusCalls;
      expect(statusDuring, greaterThan(statusAfterInit));
      await h.controller.checkSecurityStatus();
      expect(h.security.statusCalls, statusDuring);
      gate.complete(const AuthOutcome.success());
      final result = await future;
      expect(result.outcome, SubmitOutcome.sent);
    },
  );

  test(
    'fallo de lectura bloquea escritura y emparejamiento; reintentar recupera',
    () async {
      final pairing = testStoredPairing(credentials: [testCredential()]);
      final h = await makeHarness(pairings: [pairing], failRead: true);
      expect(h.controller.stateLoadFailed, isTrue);
      expect(h.controller.storageBlocked, isTrue);
      expect(h.controller.pairings, isEmpty);
      final raw = h.security.storage['vb_state_v1']!;
      final writesBefore = h.security.writeCalls;
      await expectLater(
        h.controller.pairWithInvite(await testInvite()),
        throwsA(
          isA<PairingException>().having(
            (e) => e.code,
            'code',
            'stateUnavailable',
          ),
        ),
      );
      expect(h.worker.pairingCalls, isEmpty);
      await expectLater(
        h.controller.addCredential(
          mailbox: testMailbox,
          name: 'otra',
          value: 'falso',
        ),
        throwsA(
          isA<CredentialException>().having(
            (e) => e.code,
            'code',
            'stateUnavailable',
          ),
        ),
      );
      expect(h.security.storage['vb_state_v1'], raw);
      expect(h.security.writeCalls, writesBefore);

      h.security.failRead = false;
      await h.controller.retryLoadState();
      expect(h.controller.stateLoadFailed, isFalse);
      expect(h.controller.pairings, hasLength(1));
      expect(h.controller.credentialsFor(testMailbox), hasLength(1));
      expect(h.security.storage['vb_state_v1'], raw);
    },
  );

  test(
    'estado corrupto bloquea y se borra con confirmación en el controlador',
    () async {
      final security = FakeSecurityService()..storage['vb_state_v1'] = '{roto';
      final clock = FakeClock(clockFrom(baseNow));
      final controller = AppController(
        security: security,
        worker: FakeWorkerClient(),
        push: FakePushService(),
        clock: clock.call,
        pollInterval: const Duration(hours: 1),
      );
      await controller.initialize();
      expect(controller.stateCorrupt, isTrue);
      expect(controller.storageBlocked, isTrue);
      await expectLater(
        controller.addCredential(
          mailbox: testMailbox,
          name: 'otra',
          value: 'falso',
        ),
        throwsA(
          isA<CredentialException>().having(
            (e) => e.code,
            'code',
            'stateUnavailable',
          ),
        ),
      );
      await controller.resetCorruptState();
      expect(controller.stateCorrupt, isFalse);
      expect(controller.storageBlocked, isFalse);
      expect(security.storage.containsKey('vb_state_v1'), isFalse);
      expect(security.deleteKeyCalls, 1);
    },
  );

  test(
    'credenciales guardan su tipo; reemplazar y renombrar lo conservan',
    () async {
      final h = await makeHarness();
      await h.controller.addCredential(
        mailbox: testMailbox,
        name: 'correo',
        value: 'visible@example.test',
        type: inputTypeText,
      );
      await h.controller.addCredential(
        mailbox: testMailbox,
        name: 'clave',
        value: 'secreto-falso',
      );
      var creds = h.controller.credentialsFor(testMailbox);
      expect(creds[0].type, inputTypeText);
      expect(creds[1].type, inputTypeSecret);
      await h.controller.replaceCredential(
        mailbox: testMailbox,
        name: 'correo',
        value: 'otro@example.test',
      );
      await h.controller.renameCredential(
        mailbox: testMailbox,
        oldName: 'correo',
        newName: 'correo-2',
      );
      creds = h.controller.credentialsFor(testMailbox);
      final textCred = creds.singleWhere((c) => c.name == 'correo-2');
      expect(textCred.type, inputTypeText);
      expect(
        h.security.storage['vb_state_v1']!.contains('"type":"text"'),
        isTrue,
      );
    },
  );

  test('aprobación con guardar activada que termina sin confirmar por 404 guarda la credencial y usa una sola huella', () async {
    final h = await makeHarness(
      retryBaseDelay: const Duration(milliseconds: 5),
      retryMaxDelay: const Duration(milliseconds: 10),
    );
    final keys = await testKeys();
    final payload = await testPayload(
      inputs: [testInput(saved: 'npm-publicar')],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    final pending = h.controller.pending.single;
    useVectorSigner(h.security);
    var calls = 0;
    h.worker.onUpload = (_) async {
      calls++;
      if (calls == 1) {
        throw const WorkerException(WorkerErrorKind.offline);
      }
      return ResponseUploadResult.cancelledByPc;
    };
    final result = await h.controller.approve(
      request: pending,
      choices: [ApprovalInputChoice.typed(bytesOf('secreto-abc'), save: true)],
    );
    expect(result.outcome, SubmitOutcome.uncertain);
    for (
      var i = 0;
      i < 60 && h.controller.isRetrying(testMailbox, payload.id);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(
      h.controller.finalStateFor(testMailbox, payload.id),
      RequestFinalState.unconfirmed,
    );
    expect(h.controller.finalWasApproval(testMailbox, payload.id), isTrue);
    expect(h.security.authorizeCalls, 1);
    expect(h.security.completeCalls, 1);
    expect(h.controller.isAnswered(testMailbox, payload.id), isTrue);
    expect(h.controller.pending, isEmpty);
    final saved = h.controller.credentialsFor(testMailbox).single;
    expect(saved.name, 'npm-publicar');
    expect(saved.type, inputTypeSecret);
    expect(saved.lastUsedAt, baseNow);
    expect(saved.lastUsedProgram, 'npm');
    expect(saved.hasPair('npm', 'NPM_TOKEN'), isTrue);
    expect(
      fakeDecode(saved.cipher, credentialAad(testMailbox, 'npm-publicar')),
      utf8Bytes('secreto-abc'),
    );
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    expect(h.controller.pending, isEmpty);
  });

  test('401 en un reintento no vuelve a reintentar; 401 en el primer envío es definitivo', () async {
    final h = await makeHarness(
      retryBaseDelay: const Duration(milliseconds: 5),
      retryMaxDelay: const Duration(milliseconds: 10),
    );
    final keys = await testKeys();
    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    final pending = h.controller.pending.single;
    var calls = 0;
    h.worker.onUpload = (_) async {
      calls++;
      if (calls == 1) {
        throw const WorkerException(WorkerErrorKind.offline);
      }
      throw const WorkerException(
        WorkerErrorKind.unauthorized,
        statusCode: 401,
      );
    };
    final result = await h.controller.deny(request: pending);
    expect(result.outcome, SubmitOutcome.uncertain);
    for (
      var i = 0;
      i < 60 && h.controller.isRetrying(testMailbox, payload.id);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(calls, 2);
    expect(h.controller.isRetrying(testMailbox, payload.id), isFalse);
    expect(
      h.controller.finalStateFor(testMailbox, payload.id),
      RequestFinalState.unconfirmed,
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(calls, 2);

    final h2 = await makeHarness(
      retryBaseDelay: const Duration(milliseconds: 5),
    );
    final payload2 = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope2 = await envelopeFor(payload: payload2, keys: keys);
    h2.worker.envelopesByMailbox[testMailbox] = [envelope2];
    await h2.controller.refresh();
    var calls2 = 0;
    h2.worker.onUpload = (_) async {
      calls2++;
      throw const WorkerException(
        WorkerErrorKind.unauthorized,
        statusCode: 401,
      );
    };
    final result2 = await h2.controller.deny(
      request: h2.controller.pending.single,
    );
    expect(result2.outcome, SubmitOutcome.failed);
    expect(calls2, 1);
    expect(h2.controller.isRetrying(testMailbox, payload2.id), isFalse);
  });

  test('429 y 5xx en el primer envío se reintentan; 400 no', () async {
    for (final status in <int>[429, 500, 503]) {
      final h = await makeHarness(
        retryBaseDelay: const Duration(milliseconds: 5),
        retryMaxDelay: const Duration(milliseconds: 10),
      );
      final keys = await testKeys();
      final payload = await testPayload(
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await envelopeFor(payload: payload, keys: keys);
      h.worker.envelopesByMailbox[testMailbox] = [envelope];
      await h.controller.refresh();
      var calls = 0;
      h.worker.onUpload = (_) async {
        calls++;
        if (calls == 1) {
          throw WorkerException(WorkerErrorKind.server, statusCode: status);
        }
        return ResponseUploadResult.sent;
      };
      final result = await h.controller.deny(
        request: h.controller.pending.single,
      );
      expect(result.outcome, SubmitOutcome.uncertain);
      for (
        var i = 0;
        i < 60 && h.controller.isRetrying(testMailbox, payload.id);
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(calls, 2);
      expect(
        h.controller.finalStateFor(testMailbox, payload.id),
        RequestFinalState.rejected,
      );
    }

    final h = await makeHarness(
      retryBaseDelay: const Duration(milliseconds: 5),
    );
    final keys = await testKeys();
    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    var calls = 0;
    h.worker.onUpload = (_) async {
      calls++;
      throw const WorkerException(WorkerErrorKind.server, statusCode: 400);
    };
    final result = await h.controller.deny(
      request: h.controller.pending.single,
    );
    expect(result.outcome, SubmitOutcome.failed);
    expect(calls, 1);
    expect(h.controller.isRetrying(testMailbox, payload.id), isFalse);
  });
}

Future<PendingRequest> _pendingFromEnvelope(
  RequestEnvelope envelope,
  RequestPayload payload,
) async {
  final keys = await testKeys();
  final request = await openRequest(
    keys: keys,
    pcSigPub: b64Decode(testPcPub),
    mailbox: testMailbox,
    envelope: envelope,
    nowSeconds: baseNow,
  );
  return PendingRequest(pairing: testStoredPairing(), request: request);
}

Future<PendingRequest> _pendingWithSaved(ControllerHarness h) async {
  final payload = await testPayload(
    inputs: [testInput(saved: 'npm-publicar')],
    createdAt: h.clock.now.millisecondsSinceEpoch ~/ 1000,
    expiresAt: (h.clock.now.millisecondsSinceEpoch ~/ 1000) + 300,
  );
  final keys = await testKeys();
  final envelope = await sealRequest(
    keys: keys,
    pcSeed: b64Decode(testPcSeed),
    mailbox: testMailbox,
    payload: payload,
  );
  h.worker.envelopesByMailbox[testMailbox] = [envelope];
  await h.controller.refresh();
  useVectorSigner(h.security);
  return h.controller.pending.single;
}
