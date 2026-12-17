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
}) async {
  final security = FakeSecurityService();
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
  security.onSign = (data, summary) async {
    return SignOutcome.success(await signWithVectorPhoneKey(data));
  };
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

      // El estado se guarda a través del almacén seguro, no en claro en disco.
      final rawState = h.security.storage['vb_state_v1'];
      expect(rawState, isNotNull);
      expect(rawState, contains(testMailbox));

      // Un controlador nuevo recupera el emparejamiento del almacén.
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
      expect(controller2.pairings.single.mailbox, testMailbox);
    },
  );

  test(
    'emparejar rechaza si la clave no es hardware o el Worker falla',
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
      expect(h.controller.pairings, isEmpty);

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

  test('refresh marca sin conexión y error de sincronización', () async {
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
  });

  test('huella cambiada exige emparejar y borra los datos', () async {
    final h = await makeHarness();
    expect(h.controller.pairings, hasLength(1));
    h.security.biometric = BiometricAvailability.changed;
    await h.controller.refresh();
    expect(h.controller.requiresRepair, isTrue);
    expect(h.controller.pairings, isEmpty);
    expect(h.security.deleteKeyCalls, greaterThanOrEqualTo(1));
    final state = StoredState.decode(
      h.security.storage['vb_state_v1'],
      nowSeconds: baseNow,
    );
    expect(state.pairings, isEmpty);
  });

  test('huella no disponible conserva PCs y deshabilita aprobar', () async {
    final security = FakeSecurityService()
      ..storage['vb_state_v1'] = encodeStoredState(
        StoredState(pairings: [testStoredPairing()], answered: AnsweredIds()),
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
  });

  test('aprobar secreto pide biometría, cifra y recuerda el id', () async {
    final h = await makeHarness();
    useVectorSigner(h.security);
    final keys = await testKeys();
    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    final pending = h.controller.pending.single;

    final secretBytes = Uint8List.fromList(utf8.encode('mi-secreto-ñ'));
    final result = await h.controller.approve(
      request: pending,
      secretBytes: secretBytes,
    );
    expect(result.outcome, SubmitOutcome.sent);
    expect(secretBytes.every((byte) => byte == 0), isTrue);
    expect(h.security.signCalls, 1);
    final signCall = h.security.signHistory.single;
    expect(signCall.summary, contains('claude'));
    expect(signCall.summary, contains('pc'));
    expect(signCall.summary, contains('NPM_TOKEN'));
    expect(signCall.summary, contains('publicar el paquete'));

    final uploaded = h.worker.responseCalls.single;
    expect(uploaded.requestId, payload.id);
    expect(uploaded.response.alg, algES256);
    expect(
      signCall.data,
      responseMessage(
        testMailbox,
        payload.id,
        pending.request.requestHash,
        b64Decode(uploaded.response.body),
      ),
    );
    final verified = await verifyResponse(
      keys: keys,
      phoneSpki: b64Decode(testPhSpki),
      mailbox: testMailbox,
      kind: kindSecret,
      id: payload.id,
      requestHash: pending.request.requestHash,
      expiresAt: pending.expiresAt,
      response: uploaded.response,
      nowSeconds: baseNow + 1,
      pcEphemeralPrivateKey: b64Decode(vectorPcEphPriv),
    );
    expect(verified.decision, decisionApprove);
    expect(utf8.decode(verified.secret!), 'mi-secreto-ñ');
    expect(h.controller.pending, isEmpty);
    expect(h.controller.isAnswered(testMailbox, payload.id), isTrue);

    // Reintento del Worker con la misma solicitud no reaparece.
    await h.controller.refresh();
    expect(h.controller.pending, isEmpty);

    // El id respondido persiste hasta vencer.
    final state = StoredState.decode(
      h.security.storage['vb_state_v1'],
      nowSeconds: baseNow,
    );
    expect(state.answered.isAnswered(testMailbox, payload.id, baseNow), isTrue);
    final security2 = FakeSecurityService()..storage.addAll(h.security.storage);
    final controller2 = AppController(
      security: security2,
      worker: h.worker,
      push: FakePushService(),
      clock: h.clock.call,
      pollInterval: const Duration(hours: 1),
    );
    await controller2.initialize();
    expect(controller2.isAnswered(testMailbox, payload.id), isTrue);
    await controller2.refresh();
    expect(controller2.pending, isEmpty);

    h.clock.advance(const Duration(seconds: 300));
    expect(controller2.isAnswered(testMailbox, payload.id), isFalse);
    final security3 = FakeSecurityService()..storage.addAll(h.security.storage);
    final controller3 = AppController(
      security: security3,
      worker: h.worker,
      push: FakePushService(),
      clock: h.clock.call,
      pollInterval: const Duration(hours: 1),
    );
    await controller3.initialize();
    expect(controller3.isAnswered(testMailbox, payload.id), isFalse);
  });

  test('aprobar solicitud de tipo approval no lleva caja', () async {
    final h = await makeHarness();
    useVectorSigner(h.security);
    final keys = await testKeys();
    final payload = await testPayload(
      kind: kindApproval,
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    final pending = h.controller.pending.single;
    final result = await h.controller.approve(
      request: pending,
      secretBytes: null,
    );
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
      kind: kindApproval,
      id: payload.id,
      requestHash: pending.request.requestHash,
      expiresAt: pending.expiresAt,
      response: uploaded.response,
      nowSeconds: baseNow + 1,
    );
    expect(verified.decision, decisionApprove);
    expect(verified.secret, isNull);
  });

  test(
    'aprobar: cancelada, vencida durante biometría, sin huella y sin secreto',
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

      // Cancelar la biometría: no sube nada y limpia el buffer.
      h.security.onSign = (_, _) async =>
          const SignOutcome.failure('cancelled');
      final cancelledBytes = Uint8List.fromList(utf8.encode('falso'));
      final cancelled = await h.controller.approve(
        request: pending,
        secretBytes: cancelledBytes,
      );
      expect(cancelled.outcome, SubmitOutcome.cancelled);
      expect(cancelledBytes.every((byte) => byte == 0), isTrue);
      expect(h.worker.responseCalls, isEmpty);
      expect(h.controller.pending, hasLength(1));
      expect(h.controller.isAnswered(testMailbox, payload.id), isFalse);

      // Vence mientras el diálogo biométrico está abierto.
      final completer = Completer<SignOutcome>();
      h.security.onSign = (_, _) => completer.future;
      final expiringBytes = Uint8List.fromList(utf8.encode('falso'));
      final expiringFuture = h.controller.approve(
        request: pending,
        secretBytes: expiringBytes,
      );
      await Future<void>.delayed(Duration.zero);
      h.clock.advance(const Duration(seconds: 400));
      completer.complete(
        SignOutcome.success(await signWithVectorPhoneKey(Uint8List(4))),
      );
      final expired = await expiringFuture;
      expect(expired.outcome, SubmitOutcome.expired);
      expect(expiringBytes.every((byte) => byte == 0), isTrue);
      expect(h.worker.responseCalls, isEmpty);

      // Restaura el reloj y prueba huella no disponible y secreto faltante.
      h.clock.now = clockFrom(baseNow);
      h.security.biometric = BiometricAvailability.unavailable;
      final unavailable = await h.controller.approve(
        request: pending,
        secretBytes: Uint8List.fromList(utf8.encode('falso')),
      );
      expect(unavailable.outcome, SubmitOutcome.biometricUnavailable);
      expect(h.security.signCalls, 2);
      h.security.biometric = BiometricAvailability.available;
      final missing = await h.controller.approve(
        request: pending,
        secretBytes: null,
      );
      expect(missing.outcome, SubmitOutcome.invalidInput);
      expect(h.worker.responseCalls, isEmpty);
    },
  );

  test('aprobar: huella cambiada y 409/410/offline en la subida', () async {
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

    h.security.onSign = (_, _) async => const SignOutcome.failure('changed');
    final changed = await h.controller.approve(
      request: pending,
      secretBytes: Uint8List.fromList(utf8.encode('falso')),
    );
    expect(changed.outcome, SubmitOutcome.requiresRepair);
    expect(h.controller.requiresRepair, isTrue);
    expect(h.controller.pairings, isEmpty);
    expect(h.worker.responseCalls, isEmpty);

    // Rehace el entorno para probar respuestas HTTP.
    final h2 = await makeHarness();
    useVectorSigner(h2.security);
    h2.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h2.controller.refresh();
    final pending2 = h2.controller.pending.single;
    h2.worker.uploadResult = ResponseUploadResult.alreadyAnswered;
    final already = await h2.controller.approve(
      request: pending2,
      secretBytes: Uint8List.fromList(utf8.encode('falso')),
    );
    expect(already.outcome, SubmitOutcome.alreadyAnswered);
    expect(h2.controller.isAnswered(testMailbox, payload.id), isTrue);
    expect(h2.controller.pending, isEmpty);

    final h3 = await makeHarness();
    useVectorSigner(h3.security);
    h3.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h3.controller.refresh();
    final pending3 = h3.controller.pending.single;
    h3.worker.uploadResult = ResponseUploadResult.expired;
    final expired = await h3.controller.approve(
      request: pending3,
      secretBytes: Uint8List.fromList(utf8.encode('falso')),
    );
    expect(expired.outcome, SubmitOutcome.expired);
    expect(h3.controller.isAnswered(testMailbox, payload.id), isFalse);
    expect(h3.controller.pending, isEmpty);

    final h4 = await makeHarness();
    useVectorSigner(h4.security);
    h4.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h4.controller.refresh();
    final pending4 = h4.controller.pending.single;
    h4.worker.uploadError = const WorkerException(WorkerErrorKind.offline);
    final offline = await h4.controller.approve(
      request: pending4,
      secretBytes: Uint8List.fromList(utf8.encode('falso')),
    );
    expect(offline.outcome, SubmitOutcome.offline);
    expect(h4.controller.isAnswered(testMailbox, payload.id), isFalse);
    expect(h4.controller.pending, hasLength(1));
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
    expect(h.security.signCalls, 0);
    final uploaded = h.worker.responseCalls.single;
    expect(uploaded.response.alg, algHS256);
    final verified = await verifyResponse(
      keys: keys,
      phoneSpki: b64Decode(testPhSpki),
      mailbox: testMailbox,
      kind: kindSecret,
      id: payload.id,
      requestHash: pending.request.requestHash,
      expiresAt: pending.expiresAt,
      response: uploaded.response,
      nowSeconds: baseNow + 1,
    );
    expect(verified.decision, decisionDeny);
    expect(verified.secret, isNull);
    expect(h.controller.pending, isEmpty);
    expect(h.controller.isAnswered(testMailbox, payload.id), isTrue);
  });

  test('desemparejar borra local, avisa al Worker y borra la clave si era el último', () async {
    final pairing = testStoredPairing();
    final h = await makeHarness(pairings: [pairing]);
    final ok = await h.controller.unpair(pairing);
    expect(ok, isTrue);
    expect(h.controller.pairings, isEmpty);
    expect(h.worker.deletedMailboxes, [testMailbox]);
    expect(h.worker.deletedTokens, isNotEmpty);
    expect(h.security.deleteKeyCalls, 1);

    final h2 = await makeHarness();
    h2.worker.offline = true;
    final pairing2 = h2.controller.pairings.single;
    final offline = await h2.controller.unpair(pairing2);
    expect(offline, isFalse);
    expect(h2.controller.pairings, isEmpty);
    expect(h2.security.deleteKeyCalls, 1);
  });

  test('desemparejar un PC conserva la clave si queda otro', () async {
    final other = StoredPairing(
      mailbox: b64Encode(
        Uint8List.fromList(List<int>.generate(16, (i) => i + 1)),
      ),
      workerUrl: testWorkerUrl,
      pcName: 'Otro PC',
      pcSigPub: testPcPub,
      pairSecret: testPairSecret,
    );
    final first = testStoredPairing();
    final h = await makeHarness(pairings: [first, other]);
    await h.controller.unpair(first);
    expect(h.controller.pairings, hasLength(1));
    expect(h.security.deleteKeyCalls, 0);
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
}
