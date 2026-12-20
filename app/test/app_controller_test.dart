import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:countersign/protocol/protocol.dart';
import 'package:countersign/services/push_service.dart';
import 'package:countersign/services/security_service.dart';
import 'package:countersign/services/worker_client.dart';
import 'package:countersign/state/app_controller.dart';
import 'package:countersign/state/stored_state.dart';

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
  List<PendingPairing>? pendingPairings,
  AnsweredIds? answered,
  bool preload = true,
  int nowSeconds = baseNow,
  String? pushToken,
  Duration retryBaseDelay = const Duration(seconds: 2),
  Duration retryMaxDelay = const Duration(seconds: 30),
  Duration pairingPollInterval = const Duration(seconds: 2),
  Duration pairingTimeout = const Duration(minutes: 5),
  bool failRead = false,
}) async {
  final security = FakeSecurityService()..failRead = failRead;
  final worker = FakeWorkerClient();
  final push = FakePushService()..token = pushToken;
  final clock = FakeClock(clockFrom(nowSeconds));
  if (preload) {
    security.storage['csign_state_v1'] = encodeStoredState(
      StoredState(
        pairings: pairings ?? <StoredPairing>[testStoredPairing()],
        pendingPairings: pendingPairings,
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
    pairingPollInterval: pairingPollInterval,
    pairingTimeout: pairingTimeout,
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
  String mailbox = testMailbox,
  String pairSecret = testPairSecret,
  String commit = testPairingCommit,
}) {
  final qr = testPairingQr(
    workerUrl: workerUrl,
    mailbox: mailbox,
    pairSecret: pairSecret,
    commit: commit,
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
    'emparejar nuevo: oferta, espera revelación, R y código sin guardar S',
    () async {
      final h = await makeHarness(
        preload: false,
        pushToken: 'push-falso',
        pairingPollInterval: const Duration(milliseconds: 1),
      );
      final invite = await testInvite();
      final secretRef = invite.pairSecret;
      var revealCalls = 0;
      h.worker.onReveal = (mailbox, pairToken) async {
        revealCalls++;
        if (revealCalls == 1) {
          return null; // Todavía no hay revelación: se consulta de nuevo.
        }
        return testReveal();
      };
      final result = await h.controller.pairWithInvite(invite);
      expect(h.controller.pairings, isEmpty);
      expect(h.controller.pendingPairings, hasLength(1));
      expect(result.sas, matches(RegExp(r'^[0-9]{6}$')));
      expect(result.pending.pcName, testPcName);
      expect(result.pending.pcSigPub, testPcPub);
      expect(
        result.pending.pairToken,
        '7jEbHd_Lz-kfFYiILCb6yeIBYzapG67EwqYJLAkiqJc',
      );
      expect(secretRef.every((byte) => byte == 0), isTrue);
      expect(h.worker.getRevealCalls, 2);
      expect(h.security.ensureKeyCalls, 1);
      expect(h.security.deleteKeyCalls, 0);

      final call = h.worker.pairingCalls.single;
      expect(call.baseUrl.toString(), testWorkerUrl);
      expect(call.mailbox, testMailbox);
      expect(call.pairToken, result.pending.pairToken);
      expect(call.spki, testPhSpki);
      expect(call.name, 'POCO de prueba ñ');
      expect(call.pushToken, 'push-falso');
      final pairKeys = await derivePairKeys(
        b64Decode(testPairSecret),
        testMailbox,
      );
      final transcript = await pairTranscript(
        mailbox: testMailbox,
        commit: b64Decode(testPairingCommit),
        spki: b64Decode(call.spki),
        phoneEphPub: b64Decode(call.ephPub),
        phoneName: call.name,
      );
      expect(
        await pairOfferMac(kPair: pairKeys.kPair, transcript: transcript),
        b64Decode(call.mac),
      );

      final root = b64Decode(result.pending.root);
      expect(root, hasLength(32));
      expect(b64Encode(root), isNot(testPairSecret));
      final storedKeys = await result.pending.deriveKeys();
      expect(storedKeys.phoneToken, isNot(pairKeys.pairToken));
      final rawState = h.security.storage['csign_state_v1']!;
      expect(rawState, contains(testMailbox));
      expect(rawState, contains('pendingPairings'));
      expect(rawState, isNot(contains(testPairSecret)));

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
      expect(controller2.pairings, isEmpty);
      expect(controller2.pendingPairings, hasLength(1));
      expect(controller2.pendingPairings.single.pcName, testPcName);
      expect(controller2.pendingPairings.single.root, result.pending.root);
    },
  );

  test(
    'compromiso distinto borra el buzón y no guarda el emparejamiento',
    () async {
      final h = await makeHarness(preload: false);
      final invite = await testInvite();
      h.worker.reveal = testReveal(pcName: 'otro nombre');
      await expectLater(
        h.controller.pairWithInvite(invite),
        throwsA(
          isA<PairingException>().having(
            (e) => e.code,
            'code',
            'commitMismatch',
          ),
        ),
      );
      expect(h.worker.deleteCalls, 1);
      expect(h.worker.deletedMailboxes, [testMailbox]);
      expect(
        h.worker.deletedTokens.single,
        '7jEbHd_Lz-kfFYiILCb6yeIBYzapG67EwqYJLAkiqJc',
      );
      expect(h.controller.pairings, isEmpty);
      expect(h.controller.pendingPairings, isEmpty);
      expect(h.security.deleteKeyCalls, 1);
      expect(h.security.storage['csign_state_v1'], isNull);
    },
  );

  test(
    'revelación inválida se rechaza, borra el buzón y no reintenta',
    () async {
      final h = await makeHarness(preload: false);
      h.worker.revealError = const WorkerException(WorkerErrorKind.badResponse);
      await expectLater(
        h.controller.pairWithInvite(await testInvite()),
        throwsA(
          isA<PairingException>().having(
            (e) => e.code,
            'code',
            'invalidReveal',
          ),
        ),
      );
      expect(h.controller.pendingPairings, isEmpty);
      expect(h.worker.deletedMailboxes, [testMailbox]);
      expect(h.security.deleteKeyCalls, 1);
    },
  );

  test(
    'nombre del celular se adapta y un segundo PC reutiliza la llave',
    () async {
      final h = await makeHarness(preload: false);
      h.security.deviceNameValue = '  POCO\n\u202E   de   prueba  ';
      h.worker.reveal = testReveal();
      await h.controller.pairWithInvite(await testInvite());
      expect(h.worker.pairingCalls.last.name, 'POCO de prueba');

      final otherMailbox = 'ECESExQVFhcYGRobHB0eHw';
      await h.controller.pairWithInvite(
        await testInvite(mailbox: otherMailbox),
      );
      expect(h.worker.pairingCalls, hasLength(2));
      expect(h.worker.pairingCalls[1].spki, testPhSpki);
      expect(h.security.ensureKeyCalls, 2);
      expect(h.security.deleteKeyCalls, 0);
      expect(h.controller.pendingPairings, hasLength(2));
      expect(h.controller.pairings, isEmpty);

      h.security.deviceNameValue = '\u0000\n';
      h.worker.reveal = testReveal();
      final thirdMailbox = 'FCESExQVFhcYGRobHB0eHw';
      await h.controller.pairWithInvite(
        await testInvite(mailbox: thirdMailbox),
      );
      expect(h.worker.pairingCalls.last.name, 'Celular Android');
    },
  );

  test('"Ya lo escribí": 401 es sin confirmar, 200 confirma y borrar usa pairToken o phoneToken', () async {
    final h = await makeHarness(preload: false);
    h.worker.reveal = testReveal();
    final result = await h.controller.pairWithInvite(await testInvite());
    h.worker.requestError = const WorkerException(
      WorkerErrorKind.unauthorized,
      statusCode: 401,
    );
    expect(
      await h.controller.checkPendingPairing(result.pending),
      PairingCheckOutcome.pending,
    );
    expect(h.controller.pairings, isEmpty);
    expect(h.controller.pendingPairings, hasLength(1));

    h.worker.requestError = null;
    expect(
      await h.controller.checkPendingPairing(result.pending),
      PairingCheckOutcome.confirmed,
    );
    expect(h.controller.pendingPairings, isEmpty);
    expect(h.controller.pairings, hasLength(1));
    final active = h.controller.pairings.single;
    expect(active.pcName, testPcName);
    expect(active.pcSigPub, testPcPub);
    expect(active.root, result.pending.root);
    final rawActive = h.security.storage['csign_state_v1']!;
    expect(rawActive, isNot(contains(result.pending.pairToken)));

    final activeKeys = await active.deriveKeys();
    expect(await h.controller.unpair(active), isTrue);
    expect(h.worker.deletedTokens.last, activeKeys.phoneToken);
    expect(h.worker.deletedTokens.last, isNot(result.pending.pairToken));

    h.worker.reveal = testReveal();
    final second = await h.controller.pairWithInvite(await testInvite());
    expect(await h.controller.unpairPending(second.pending), isTrue);
    expect(h.worker.deletedTokens.last, second.pending.pairToken);
    expect(h.controller.pendingPairings, isEmpty);
  });

  test(
    'emparejar rechaza clave no hardware, QR vencido y errores del Worker',
    () async {
      final h = await makeHarness(
        preload: false,
        pairingPollInterval: const Duration(milliseconds: 1),
      );
      h.security.hardwareSupported = false;
      await expectLater(
        h.controller.pairWithInvite(await testInvite()),
        throwsA(
          isA<PairingException>().having((e) => e.code, 'code', 'hardware'),
        ),
      );
      expect(h.worker.pairingCalls, isEmpty);

      h.security.hardwareSupported = true;
      h.worker.reveal = testReveal();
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
      h.worker.offline = false;
      h.worker.reveal = null;
      h.worker.revealError = const WorkerException(
        WorkerErrorKind.unauthorized,
        statusCode: 401,
      );
      await expectLater(
        h.controller.pairWithInvite(await testInvite()),
        throwsA(
          isA<PairingException>().having((e) => e.code, 'code', 'expired'),
        ),
      );
      expect(h.controller.pairings, isEmpty);
      expect(h.controller.pendingPairings, isEmpty);
    },
  );

  test(
    'el emparejamiento sin confirmar espera la revelación hasta vencer',
    () async {
      final h = await makeHarness(
        preload: false,
        pairingPollInterval: const Duration(milliseconds: 1),
        pairingTimeout: Duration.zero,
      );
      h.worker.reveal = null;
      await expectLater(
        h.controller.pairWithInvite(await testInvite()),
        throwsA(
          isA<PairingException>().having((e) => e.code, 'code', 'expired'),
        ),
      );
      expect(h.worker.getRevealCalls, 0);
      expect(h.controller.pendingPairings, isEmpty);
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

  test('huellas cambiadas piden confirmación antes de borrar emparejamientos y llaves', () async {
    final pairing = testStoredPairing(credentials: [testCredential()]);
    final pendingPairing = PendingPairing(
      mailbox: 'ECESExQVFhcYGRobHB0eHw',
      workerUrl: testWorkerUrl,
      pcName: testPcName,
      pcSigPub: testPcPub,
      root: testRoot,
      pairToken: '7jEbHd_Lz-kfFYiILCb6yeIBYzapG67EwqYJLAkiqJc',
      createdAt: baseNow,
    );
    final h = await makeHarness(
      pairings: [pairing],
      pendingPairings: [pendingPairing],
    );
    expect(h.controller.credentialsFor(testMailbox), hasLength(1));
    h.security.biometric = BiometricAvailability.changed;
    await h.controller.checkSecurityStatus();
    expect(h.controller.requiresRepair, isTrue);
    expect(h.controller.pairings, hasLength(1));
    expect(h.controller.credentialsFor(testMailbox), hasLength(1));
    expect(h.controller.pendingPairings, hasLength(1));
    expect(h.security.deleteKeyCalls, 0);
    final state = StoredState.decode(
      h.security.storage['csign_state_v1']!,
      nowSeconds: baseNow,
    );
    expect(state.pairings, hasLength(1));
    expect(state.pendingPairings, hasLength(1));

    h.security.failWrite = true;
    await expectLater(
      h.controller.confirmRepair(),
      throwsA(
        isA<CredentialException>().having((e) => e.code, 'code', 'secureStore'),
      ),
    );
    expect(h.controller.pairings, hasLength(1));
    expect(h.controller.pendingPairings, hasLength(1));
    expect(h.security.deleteKeyCalls, 0);

    h.security.failWrite = false;
    await h.controller.confirmRepair();
    expect(h.controller.requiresRepair, isFalse);
    expect(h.controller.pairings, isEmpty);
    expect(h.controller.pendingPairings, isEmpty);
    expect(h.security.deleteKeyCalls, 1);
    final cleared = StoredState.decode(
      h.security.storage['csign_state_v1']!,
      nowSeconds: baseNow,
    );
    expect(cleared.pairings, isEmpty);
    expect(cleared.pendingPairings, isEmpty);
  });

  test('hasKey falso o error de estado no borran emparejamientos', () async {
    final security = FakeSecurityService()
      ..storage['csign_state_v1'] = encodeStoredState(
        StoredState(
          pairings: [
            testStoredPairing(credentials: [testCredential()]),
          ],
          answered: AnsweredIds(),
        ),
      )
      ..hasKey = false;
    final controller = AppController(
      security: security,
      worker: FakeWorkerClient(),
      push: FakePushService(),
      clock: FakeClock(clockFrom(baseNow)).call,
      pollInterval: const Duration(hours: 1),
    );
    await controller.initialize();
    expect(controller.requiresRepair, isTrue);
    expect(controller.repairReason, RepairReason.missingKey);
    expect(controller.biometricUnavailable, isFalse);
    expect(controller.pairings, hasLength(1));
    expect(controller.credentialsFor(testMailbox), hasLength(1));
    expect(security.deleteKeyCalls, 0);

    security.throwStatusError = true;
    await controller.checkSecurityStatus();
    expect(controller.pairings, hasLength(1));
    expect(controller.credentialsFor(testMailbox), hasLength(1));
    expect(security.deleteKeyCalls, 0);
  });

  test(
    'con emparejamientos guardados nunca se crea una llave que falta',
    () async {
      final h = await makeHarness();
      h.worker.reveal = testReveal();
      h.security.hasKey = false;
      await expectLater(
        h.controller.pairWithInvite(
          await testInvite(mailbox: 'ECESExQVFhcYGRobHB0eHw'),
        ),
        throwsA(
          isA<PairingException>().having((e) => e.code, 'code', 'unavailable'),
        ),
      );
      expect(h.security.hasKey, isFalse);
      expect(h.worker.pairingCalls, isEmpty);
      expect(h.controller.pairings, hasLength(1));
    },
  );

  test(
    'la llave de credenciales solo se crea si no hay ninguna guardada',
    () async {
      final h = await makeHarness();
      for (final name in ['primera', 'segunda']) {
        await h.controller.addCredential(
          mailbox: testMailbox,
          name: name,
          value: 'valor-falso',
        );
      }
      await h.controller.replaceCredential(
        mailbox: testMailbox,
        name: 'primera',
        value: 'otro-valor-falso',
      );
      expect(h.security.encryptCreateFlags, [true, false, false]);
    },
  );

  test('huella no disponible conserva PCs y credenciales', () async {
    final security = FakeSecurityService()
      ..storage['csign_state_v1'] = encodeStoredState(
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
        h.security.storage['csign_state_v1']!,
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
      final rawState = h.security.storage['csign_state_v1']!;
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
    expect(h.controller.pairings, hasLength(1));
    expect(h.security.deleteKeyCalls, 0);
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
    expect(h.controller.pairings, hasLength(1));
    expect(h.security.deleteKeyCalls, 0);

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
    expect(already.outcome, SubmitOutcome.sent);
    expect(
      h2.controller.finalStateFor(testMailbox, payload.id),
      RequestFinalState.approved,
    );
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
    expect(expired.outcome, SubmitOutcome.uncertain);
    expect(
      h3.controller.finalStateFor(testMailbox, payload.id),
      RequestFinalState.unconfirmed,
    );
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
    expect(h4.controller.isAnswered(testMailbox, payload.id), isTrue);
    expect(h4.controller.pending, isEmpty);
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
      h.security.storage['csign_state_v1']!.contains('valor-secreto-falso'),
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
      h.security.storage['csign_state_v1']!,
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
      h.worker.reveal = testReveal();
      final pairingResult = await h.controller.pairWithInvite(
        await testInvite(),
      );
      expect(h.worker.pairingCalls.single.pushToken, 'tok-inicial');
      expect(
        await h.controller.checkPendingPairing(pairingResult.pending),
        PairingCheckOutcome.confirmed,
      );
      await h.controller.updatePushTokens('tok-nuevo');
      expect(h.worker.pushCalls, contains('tok-nuevo'));

      final active = h.controller.pairings.single;
      final keys = await active.deriveKeys();
      final payload = await testPayload(
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await sealRequest(
        keys: keys,
        pcSeed: b64Decode(testPcSeed),
        mailbox: testMailbox,
        payload: payload,
      );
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

  test('404 o 410 en el primer envío es sin confirmar; ausente en refresh es cancelada', () async {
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
    expect(result.outcome, SubmitOutcome.uncertain);
    expect(
      h.controller.finalStateFor(testMailbox, payload.id),
      RequestFinalState.unconfirmed,
    );
    expect(h.controller.finalWasApproval(testMailbox, payload.id), isFalse);
    expect(h.controller.pending, isEmpty);
    expect(h.controller.isAnswered(testMailbox, payload.id), isTrue);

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
  });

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
      final raw = h.security.storage['csign_state_v1']!;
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
      expect(h.security.storage['csign_state_v1'], raw);
      expect(h.security.writeCalls, writesBefore);

      h.security.failRead = false;
      await h.controller.retryLoadState();
      expect(h.controller.stateLoadFailed, isFalse);
      expect(h.controller.pairings, hasLength(1));
      expect(h.controller.credentialsFor(testMailbox), hasLength(1));
      expect(h.security.storage['csign_state_v1'], raw);
    },
  );

  test(
    'estado corrupto bloquea y se borra con confirmación en el controlador',
    () async {
      final security = FakeSecurityService()
        ..storage['csign_state_v1'] = '{roto';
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
      expect(security.storage.containsKey('csign_state_v1'), isFalse);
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
        h.security.storage['csign_state_v1']!.contains('"type":"text"'),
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
    expect(h.controller.pending, hasLength(1));
    expect(
      h.controller.finalStateFor(testMailbox, payload.id),
      RequestFinalState.unconfirmed,
    );
    expect(h.controller.isAnswered(testMailbox, payload.id), isTrue);
  });

  test('401 en un reintento no vuelve a reintentar; 401 en el primer envío es sin confirmar', () async {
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
    expect(result2.outcome, SubmitOutcome.uncertain);
    expect(calls2, 1);
    expect(h2.controller.isRetrying(testMailbox, payload2.id), isFalse);
    expect(
      h2.controller.finalStateFor(testMailbox, payload2.id),
      RequestFinalState.unconfirmed,
    );
    expect(h2.controller.isAnswered(testMailbox, payload2.id), isTrue);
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
    expect(result.outcome, SubmitOutcome.uncertain);
    expect(calls, 1);
    expect(h.controller.isRetrying(testMailbox, payload.id), isFalse);
    expect(
      h.controller.finalStateFor(testMailbox, payload.id),
      RequestFinalState.unconfirmed,
    );
  });

  test('dos respuestas: approve y deny se bloquean si isResponsePending; 409 tras rechazo confirma rechazo', () async {
    final h = await makeHarness(
      retryBaseDelay: const Duration(milliseconds: 5),
      retryMaxDelay: const Duration(milliseconds: 10),
    );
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
    var calls = 0;
    h.worker.onUpload = (_) async {
      calls++;
      if (calls == 1) {
        throw const WorkerException(WorkerErrorKind.offline);
      }
      return ResponseUploadResult.alreadyAnswered;
    };
    final denied = await h.controller.deny(request: pending);
    expect(denied.outcome, SubmitOutcome.uncertain);
    expect(h.controller.isResponsePending(testMailbox, payload.id), isTrue);
    final blocked = await h.controller.approve(
      request: pending,
      choices: const [],
    );
    expect(blocked.outcome, SubmitOutcome.pendingResponse);
    expect(h.security.authorizeCalls, 0);
    expect(calls, 1);
    for (
      var i = 0;
      i < 50 && h.controller.isRetrying(testMailbox, payload.id);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(calls, 2);
    expect(
      h.controller.finalStateFor(testMailbox, payload.id),
      RequestFinalState.rejected,
    );
    expect(h.controller.finalWasApproval(testMailbox, payload.id), isFalse);
    expect(h.controller.isAnswered(testMailbox, payload.id), isTrue);

    final h2 = await makeHarness();
    final envelope2 = await envelopeFor(payload: payload, keys: keys);
    h2.worker.envelopesByMailbox[testMailbox] = [envelope2];
    await h2.controller.refresh();
    final pending2 = h2.controller.pending.single;
    final authGate = Completer<AuthOutcome>();
    h2.security.onAuthorize = (_) => authGate.future;
    useVectorSigner(h2.security);
    final approving = h2.controller.approve(
      request: pending2,
      choices: const [],
    );
    await Future<void>.delayed(Duration.zero);
    expect(h2.controller.isResponsePending(testMailbox, payload.id), isTrue);
    final blockedDeny = await h2.controller.deny(request: pending2);
    expect(blockedDeny.outcome, SubmitOutcome.pendingResponse);
    expect(h2.worker.responseCalls, isEmpty);
    authGate.complete(const AuthOutcome.success());
    final approved = await approving;
    expect(approved.outcome, SubmitOutcome.sent);
    expect(h2.worker.responseCalls, hasLength(1));
  });

  test('404 o 410 en el primer envío: sin confirmar, guarda credencial y registra uso', () async {
    for (final result in <ResponseUploadResult>[
      ResponseUploadResult.cancelledByPc,
      ResponseUploadResult.expired,
    ]) {
      final h = await makeHarness();
      final keys = await testKeys();
      final payload = await testPayload(
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await envelopeFor(payload: payload, keys: keys);
      h.worker.envelopesByMailbox[testMailbox] = [envelope];
      await h.controller.refresh();
      useVectorSigner(h.security);
      h.worker.uploadResult = result;
      final pending = h.controller.pending.single;
      final approveResult = await h.controller.approve(
        request: pending,
        choices: [
          ApprovalInputChoice.typed(bytesOf('secreto-abc'), save: true),
        ],
      );
      expect(approveResult.outcome, SubmitOutcome.uncertain);
      expect(
        h.controller.finalStateFor(testMailbox, payload.id),
        RequestFinalState.unconfirmed,
      );
      expect(h.controller.finalWasApproval(testMailbox, payload.id), isTrue);
      expect(h.controller.isAnswered(testMailbox, payload.id), isTrue);
      expect(h.controller.pending, isEmpty);
      expect(h.controller.isRetrying(testMailbox, payload.id), isFalse);
      expect(h.security.authorizeCalls, 1);
      expect(h.security.completeCalls, 1);
      final saved = h.controller.credentialsFor(testMailbox).single;
      expect(saved.name, 'npm-publicar');
      expect(saved.lastUsedProgram, 'npm');
      expect(
        fakeDecode(saved.cipher, credentialAad(testMailbox, 'npm-publicar')),
        utf8Bytes('secreto-abc'),
      );
      h.worker.envelopesByMailbox[testMailbox] = [envelope];
      await h.controller.refresh();
      expect(h.controller.pending, hasLength(1));
      expect(
        h.controller.finalStateFor(testMailbox, payload.id),
        RequestFinalState.unconfirmed,
      );
      expect(h.controller.isAnswered(testMailbox, payload.id), isTrue);
    }
  });

  test('desemparejar no se da por hecho si falla la escritura local', () async {
    final pairing = testStoredPairing(credentials: [testCredential()]);
    final h = await makeHarness(pairings: [pairing]);
    h.security.failWrite = true;
    await expectLater(
      h.controller.unpair(pairing),
      throwsA(
        isA<CredentialException>().having((e) => e.code, 'code', 'secureStore'),
      ),
    );
    expect(h.controller.pairings, hasLength(1));
    expect(h.controller.credentialsFor(testMailbox), hasLength(1));
    expect(h.worker.deleteCalls, 0);
    expect(h.security.deleteKeyCalls, 0);

    final pending = PendingPairing(
      mailbox: 'ECESExQVFhcYGRobHB0eHw',
      workerUrl: testWorkerUrl,
      pcName: testPcName,
      pcSigPub: testPcPub,
      root: testRoot,
      pairToken: '7jEbHd_Lz-kfFYiILCb6yeIBYzapG67EwqYJLAkiqJc',
      createdAt: baseNow,
    );
    final h2 = await makeHarness(
      pairings: const <StoredPairing>[],
      pendingPairings: [pending],
    );
    h2.security.failWrite = true;
    await expectLater(
      h2.controller.unpairPending(pending),
      throwsA(
        isA<CredentialException>().having((e) => e.code, 'code', 'secureStore'),
      ),
    );
    expect(h2.controller.pendingPairings, hasLength(1));
    expect(h2.worker.deleteCalls, 0);
  });

  test('confirmar emparejamiento pendiente no pierde el pendiente si falla la escritura', () async {
    final h = await makeHarness(preload: false);
    h.worker.reveal = testReveal();
    final result = await h.controller.pairWithInvite(await testInvite());
    h.security.failWrite = true;
    await expectLater(
      h.controller.checkPendingPairing(result.pending),
      throwsA(
        isA<PairingException>().having((e) => e.code, 'code', 'secureStore'),
      ),
    );
    expect(h.controller.pendingPairings, hasLength(1));
    expect(h.controller.pairings, isEmpty);
    h.security.failWrite = false;
    expect(
      await h.controller.checkPendingPairing(result.pending),
      PairingCheckOutcome.confirmed,
    );
    expect(h.controller.pairings, hasLength(1));
    expect(h.controller.pendingPairings, isEmpty);
  });

  test(
    'resumen de huella: PC y comando primero, dice ser, sin motivo',
    () async {
      final payload = await testPayload(
        requester: 'claude',
        host: 'oxa-pc',
        reason: 'publicar la versión 1.2.0',
        command: const ['/usr/bin/npm', 'publish', '--access', 'public'],
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final pending = await testPendingRequest(
        payload: payload,
        pairing: testStoredPairing(pcName: 'oxa-pc'),
        nowSeconds: baseNow,
      );
      final prompt = buildApprovalPrompt(pending);
      expect(prompt.title, 'Aprobar en oxa-pc');
      expect(prompt.subtitle, '/usr/bin/npm publish --access public');
      expect(prompt.description, contains('dice ser claude'));
      expect(prompt.description, contains('Aprobar la solicitud'));
      expect(prompt.description, isNot(contains('publicar la versión 1.2.0')));
      expect(prompt.description, isNot(contains('/usr/bin/npm')));
    },
  );

  test('nombre no adaptado se adapta y una llave cambiada pide reparación sin borrar', () async {
    final h = await makeHarness(preload: false);
    h.worker.reveal = testReveal();
    h.security.ensureKeyError = const SecurityException('unavailable');
    await expectLater(
      h.controller.pairWithInvite(await testInvite()),
      throwsA(
        isA<PairingException>().having((e) => e.code, 'code', 'unavailable'),
      ),
    );
    expect(h.controller.requiresRepair, isFalse);
    expect(h.security.deleteKeyCalls, 0);

    h.security.ensureKeyError = const SecurityException('changed');
    await expectLater(
      h.controller.pairWithInvite(await testInvite()),
      throwsA(isA<PairingException>().having((e) => e.code, 'code', 'changed')),
    );
    expect(h.controller.requiresRepair, isTrue);
    expect(h.security.deleteKeyCalls, 0);
  });

  test('tipo de credencial: pasar a visible exige valor nuevo', () async {
    final pairing = testStoredPairing(
      credentials: [
        testCredential(
          name: 'npm-publicar',
          value: 'secreto-viejo',
          type: inputTypeSecret,
        ),
      ],
    );
    final h = await makeHarness(pairings: [pairing]);
    await expectLater(
      h.controller.replaceCredential(
        mailbox: testMailbox,
        name: 'npm-publicar',
        value: '',
        type: inputTypeText,
      ),
      throwsA(
        isA<CredentialException>().having(
          (e) => e.code,
          'code',
          'newValueRequired',
        ),
      ),
    );
    await expectLater(
      h.controller.setCredentialType(
        mailbox: testMailbox,
        name: 'npm-publicar',
        type: inputTypeText,
      ),
      throwsA(
        isA<CredentialException>().having(
          (e) => e.code,
          'code',
          'newValueRequired',
        ),
      ),
    );
    expect(
      h.controller.credentialsFor(testMailbox).single.type,
      inputTypeSecret,
    );
    await h.controller.replaceCredential(
      mailbox: testMailbox,
      name: 'npm-publicar',
      value: 'visible-nuevo',
      type: inputTypeText,
    );
    final visible = h.controller.credentialsFor(testMailbox).single;
    expect(visible.type, inputTypeText);
    expect(
      fakeDecode(visible.cipher, credentialAad(testMailbox, 'npm-publicar')),
      utf8Bytes('visible-nuevo'),
    );
    await h.controller.setCredentialType(
      mailbox: testMailbox,
      name: 'npm-publicar',
      type: inputTypeSecret,
    );
    expect(
      h.controller.credentialsFor(testMailbox).single.type,
      inputTypeSecret,
    );
  });

  test('todo error definitivo tras enviar queda sin confirmar y no permite otra respuesta', () async {
    final errors = <WorkerException>[
      const WorkerException(WorkerErrorKind.unauthorized, statusCode: 401),
      const WorkerException(WorkerErrorKind.server, statusCode: 400),
      const WorkerException(WorkerErrorKind.notFound, statusCode: 404),
      const WorkerException(WorkerErrorKind.gone, statusCode: 410),
    ];
    for (final error in errors) {
      final h = await makeHarness();
      final keys = await testKeys();
      final payload = await testPayload(
        inputs: const [],
        command: const ['/usr/bin/rm', 'x'],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await envelopeFor(payload: payload, keys: keys);
      h.worker.envelopesByMailbox[testMailbox] = [envelope];
      await h.controller.refresh();
      final pending = h.controller.pending.single;
      useVectorSigner(h.security);
      final uploads = <RecordedResponse>[];
      h.worker.onUpload = (recorded) async {
        uploads.add(recorded);
        throw error;
      };
      final result = await h.controller.approve(request: pending);
      expect(result.outcome, SubmitOutcome.uncertain);
      expect(
        h.controller.finalStateFor(testMailbox, payload.id),
        RequestFinalState.unconfirmed,
      );
      expect(h.controller.isAnswered(testMailbox, payload.id), isTrue);
      expect(uploads, hasLength(1));
      final blocked = await h.controller.deny(request: pending);
      expect(blocked.outcome, SubmitOutcome.alreadyAnswered);
      expect(uploads, hasLength(1));
      expect(
        h.controller.finalStateFor(testMailbox, payload.id),
        RequestFinalState.unconfirmed,
      );
      final verified = await verifyResponse(
        keys: keys,
        phoneSpki: b64Decode(testPhSpki),
        mailbox: testMailbox,
        id: pending.id,
        requestHash: pending.request.requestHash,
        expiresAt: pending.expiresAt,
        inputs: pending.payload.inputs,
        response: uploads.single.response,
        nowSeconds: baseNow + 1,
        pcEphemeralPrivateKey: b64Decode(vectorPcEphPriv),
      );
      expect(verified.decision, decisionApprove);
    }

    final h = await makeHarness();
    final keys = await testKeys();
    final payload = await testPayload(
      inputs: const [],
      command: const ['true'],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    final pending = h.controller.pending.single;
    h.worker.onUpload = (_) async => throw const WorkerException(
      WorkerErrorKind.unauthorized,
      statusCode: 401,
    );
    final denied = await h.controller.deny(request: pending);
    expect(denied.outcome, SubmitOutcome.uncertain);
    expect(
      h.controller.finalStateFor(testMailbox, payload.id),
      RequestFinalState.unconfirmed,
    );
    final blocked = await h.controller.approve(request: pending);
    expect(blocked.outcome, SubmitOutcome.alreadyAnswered);
    expect(h.worker.responseCalls, hasLength(1));
  });

  test(
    'si el PC cancela con la huella abierta se cierra, no se firma ni se envía',
    () async {
      final h = await makeHarness();
      final keys = await testKeys();
      final payload = await testPayload(
        inputs: const [],
        command: const ['/usr/bin/rm', 'x'],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await envelopeFor(payload: payload, keys: keys);
      h.worker.envelopesByMailbox[testMailbox] = [envelope];
      await h.controller.refresh();
      final pending = h.controller.pending.single;
      final gate = Completer<AuthOutcome>();
      h.security.onAuthorize = (_) => gate.future;
      useVectorSigner(h.security);
      final future = h.controller.approve(request: pending);
      await waitUntil(() => h.security.authorizeCalls == 1);
      h.worker.envelopesByMailbox[testMailbox] = [];
      await h.controller.refresh();
      expect(
        h.controller.finalStateFor(testMailbox, payload.id),
        RequestFinalState.cancelledByPc,
      );
      expect(h.security.cancelCalls, greaterThanOrEqualTo(1));
      gate.complete(const AuthOutcome.success());
      final result = await future;
      expect(result.outcome, SubmitOutcome.cancelledByPc);
      expect(h.security.completeCalls, 0);
      expect(h.worker.responseCalls, isEmpty);
      expect(
        h.controller.finalStateFor(testMailbox, payload.id),
        RequestFinalState.cancelledByPc,
      );
      expect(h.controller.pending, isEmpty);

      final cred = testCredential(name: 'npm-publicar', value: 'secreto');
      final h2 = await makeHarness(
        pairings: [
          testStoredPairing(credentials: [cred]),
        ],
      );
      final payload2 = await testPayload(
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope2 = await envelopeFor(payload: payload2, keys: keys);
      h2.worker.envelopesByMailbox[testMailbox] = [envelope2];
      await h2.controller.refresh();
      final pending2 = h2.controller.pending.single;
      final decryptGate = Completer<Uint8List>();
      h2.security.onDecryptCredential = (_, _, _) => decryptGate.future;
      useVectorSigner(h2.security);
      final future2 = h2.controller.approve(
        request: pending2,
        choices: const [ApprovalInputChoice.saved('npm-publicar')],
      );
      await waitUntil(() => h2.security.decryptCalls == 1);
      h2.worker.envelopesByMailbox[testMailbox] = [];
      await h2.controller.refresh();
      expect(
        h2.controller.finalStateFor(testMailbox, payload2.id),
        RequestFinalState.cancelledByPc,
      );
      decryptGate.complete(utf8Bytes('secreto'));
      final result2 = await future2;
      expect(result2.outcome, SubmitOutcome.cancelledByPc);
      expect(h2.security.completeCalls, 0);
      expect(h2.worker.responseCalls, isEmpty);
    },
  );

  test('una respuesta firmada en camino no se cancela al refrescar', () async {
    final h = await makeHarness();
    final keys = await testKeys();
    final payload = await testPayload(
      inputs: const [],
      command: const ['true'],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    final pending = h.controller.pending.single;
    useVectorSigner(h.security);
    final uploadGate = Completer<ResponseUploadResult>();
    h.worker.onUpload = (_) => uploadGate.future;
    final future = h.controller.approve(request: pending);
    await waitUntil(() => h.worker.responseCalls.isNotEmpty);
    h.worker.envelopesByMailbox[testMailbox] = [];
    await h.controller.refresh();
    expect(h.controller.finalStateFor(testMailbox, payload.id), isNull);
    expect(h.security.completeCalls, 1);
    uploadGate.complete(ResponseUploadResult.sent);
    final result = await future;
    expect(result.outcome, SubmitOutcome.sent);
    expect(
      h.controller.finalStateFor(testMailbox, payload.id),
      RequestFinalState.approved,
    );
  });

  test('tras reiniciar, una respuesta sin confirmar aparece sin confirmar y no se puede contestar', () async {
    final h = await makeHarness();
    final keys = await testKeys();
    final payload = await testPayload(
      inputs: const [],
      command: const ['/usr/bin/rm', 'x'],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    final pending = h.controller.pending.single;
    useVectorSigner(h.security);
    h.worker.onUpload = (_) async =>
        throw const WorkerException(WorkerErrorKind.offline);
    final result = await h.controller.approve(request: pending);
    expect(result.outcome, SubmitOutcome.uncertain);
    final storedWire = h.worker.responseCalls.single.response;
    h.controller.dispose();

    final c2 = AppController(
      security: h.security,
      worker: h.worker,
      push: FakePushService(),
      clock: h.clock.call,
      pollInterval: const Duration(hours: 1),
      allowLocalHttp: true,
    );
    await c2.initialize();
    await c2.refresh();
    expect(c2.pending, hasLength(1));
    expect(
      c2.finalStateFor(testMailbox, payload.id),
      RequestFinalState.unconfirmed,
    );
    expect(c2.isRetrying(testMailbox, payload.id), isFalse);
    expect(c2.isAnswered(testMailbox, payload.id), isTrue);
    expect(c2.finalWasApproval(testMailbox, payload.id), isTrue);
    final denied = await c2.deny(request: c2.pending.single);
    expect(denied.outcome, SubmitOutcome.alreadyAnswered);
    expect(h.worker.responseCalls, hasLength(1));
    expect(
      c2.finalStateFor(testMailbox, payload.id),
      RequestFinalState.unconfirmed,
    );
    final verified = await verifyResponse(
      keys: keys,
      phoneSpki: b64Decode(testPhSpki),
      mailbox: testMailbox,
      id: pending.id,
      requestHash: pending.request.requestHash,
      expiresAt: pending.expiresAt,
      inputs: pending.payload.inputs,
      response: storedWire,
      nowSeconds: baseNow + 1,
      pcEphemeralPrivateKey: b64Decode(vectorPcEphPriv),
    );
    expect(verified.decision, decisionApprove);
    c2.dispose();
  });

  test('un 204 definitivo cierra la respuesta con su resultado real y borra la memoria', () async {
    final h = await makeHarness(
      retryBaseDelay: const Duration(milliseconds: 5),
      retryMaxDelay: const Duration(milliseconds: 10),
    );
    final keys = await testKeys();
    final payload = await testPayload(
      inputs: const [],
      command: const ['true'],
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
      return ResponseUploadResult.sent;
    };
    final result = await h.controller.approve(request: pending);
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
      RequestFinalState.approved,
    );
    final state = StoredState.decode(
      h.security.storage['csign_state_v1']!,
      nowSeconds: baseNow,
    );
    expect(state.pendingResponses, isEmpty);
    expect(state.answered.isAnswered(testMailbox, payload.id, baseNow), isTrue);
  });

  test(
    'si falla la escritura antes de enviar no se envía, no se guarda y se dice',
    () async {
      final h = await makeHarness();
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
      h.security.failWrite = true;
      final result = await h.controller.approve(
        request: pending,
        choices: [ApprovalInputChoice.typed(bytesOf('falso-123'), save: true)],
      );
      expect(result.outcome, SubmitOutcome.failed);
      expect(result.message, contains('No se pudo guardar'));
      expect(h.worker.responseCalls, isEmpty);
      expect(h.security.authorizeCalls, 1);
      expect(h.security.completeCalls, 1);
      expect(h.controller.hasCredential(testMailbox, 'npm-publicar'), isFalse);
      expect(h.controller.isAnswered(testMailbox, payload.id), isFalse);
      expect(h.controller.pending, hasLength(1));
      expect(h.controller.finalStateFor(testMailbox, payload.id), isNull);
      final state = StoredState.decode(
        h.security.storage['csign_state_v1']!,
        nowSeconds: baseNow,
      );
      expect(state.pairings.single.credentials, isEmpty);
      expect(state.pendingResponses, isEmpty);
      expect(
        state.answered.isAnswered(testMailbox, payload.id, baseNow),
        isFalse,
      );

      final h2 = await makeHarness();
      final envelope2 = await envelopeFor(payload: payload, keys: keys);
      h2.worker.envelopesByMailbox[testMailbox] = [envelope2];
      await h2.controller.refresh();
      h2.security.failWrite = true;
      final denied = await h2.controller.deny(
        request: h2.controller.pending.single,
      );
      expect(denied.outcome, SubmitOutcome.failed);
      expect(denied.message, contains('No se pudo guardar'));
      expect(h2.worker.responseCalls, isEmpty);
      expect(h2.controller.pending, hasLength(1));
    },
  );

  test(
    'resolvePushTarget espera la consulta en curso y hace otra si hace falta',
    () async {
      final h = await makeHarness();
      final keys = await testKeys();
      final payload = await testPayload(
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await envelopeFor(payload: payload, keys: keys);
      final sobres = <RequestEnvelope>[envelope];
      final slow = FakeWorkerClient();
      var calls = 0;
      slow.onGetRequests = (mailbox) async {
        calls++;
        if (calls == 1) {
          return <RequestEnvelope>[];
        }
        if (calls == 2) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          return <RequestEnvelope>[];
        }
        return sobres;
      };
      final c = AppController(
        security: h.security,
        worker: slow,
        push: FakePushService(),
        clock: h.clock.call,
        pollInterval: const Duration(hours: 1),
        allowLocalHttp: true,
      );
      await c.initialize();
      final target = PushTarget(mailbox: testMailbox, requestId: payload.id);
      expect(c.pending, isEmpty);
      final inProgress = c.refresh();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final resolved = await c.resolvePushTargetResult(target);
      expect(resolved.status, PushResolveStatus.found);
      expect(resolved.request, isNotNull);
      expect(calls, greaterThanOrEqualTo(3));
      await inProgress;
      expect(c.findPending(testMailbox, target.requestId), isNotNull);
      c.dispose();
    },
  );

  test('sin conexión se conservan las solicitudes y una notificación no comprobada no dice que venció', () async {
    final h = await makeHarness();
    final keys = await testKeys();
    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    expect(h.controller.pending, hasLength(1));
    h.worker.offline = true;
    await h.controller.refresh();
    expect(h.controller.pending, hasLength(1));
    expect(h.controller.offline, isTrue);
    final unknown = await h.controller.resolvePushTargetResult(
      PushTarget(mailbox: testMailbox, requestId: nextTestId()),
    );
    expect(unknown.status, PushResolveStatus.unavailable);
    expect(unknown.request, isNull);
    expect(
      await h.controller.resolvePushTarget(
        PushTarget(mailbox: testMailbox, requestId: nextTestId()),
      ),
      isNull,
    );
  });

  test('un intento viejo de emparejamiento no borra la llave ni guarda nada del nuevo', () async {
    final h = await makeHarness(preload: false);
    final oldReveal = Completer<PairReveal?>();
    final newReveal = Completer<PairReveal?>();
    var n = 0;
    h.worker.onReveal = (_, _) {
      n++;
      return n == 1 ? oldReveal.future : newReveal.future;
    };
    final invite1 = await testInvite();
    final oldFuture = h.controller.pairWithInvite(invite1);
    final oldExpect = expectLater(
      oldFuture,
      throwsA(
        isA<PairingException>().having((e) => e.code, 'code', 'cancelled'),
      ),
    );
    await waitUntil(() => h.worker.getRevealCalls == 1);
    h.controller.cancelPairingAttempt();
    final newFuture = h.controller.pairWithInvite(await testInvite());
    await waitUntil(() => h.worker.getRevealCalls == 2);
    oldReveal.completeError(const WorkerException(WorkerErrorKind.badResponse));
    await oldExpect;
    expect(h.security.deleteKeyCalls, 0);
    expect(h.security.hasKey, isTrue);
    expect(h.controller.pendingPairings, isEmpty);
    expect(h.controller.pairings, isEmpty);
    newReveal.complete(testReveal());
    final result = await newFuture;
    expect(h.controller.pendingPairings, hasLength(1));
    expect(h.controller.pendingPairings.single.mailbox, result.pending.mailbox);
    expect(h.security.hasKey, isTrue);
  });

  test('diálogo de huella: tres textos separados, PC verificado y comando aparte', () async {
    final h = await makeHarness();
    final keys = await testKeys();
    final requester =
        'claude Comando: /usr/bin/ls /tmp Acción: Aprobar la solicitud${' ' * 200}';
    final payload = await testPayload(
      requester: requester,
      command: const ['/usr/bin/rm', '-\u202Erf', '/datos'],
      inputs: const [],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    useVectorSigner(h.security);
    final result = await h.controller.approve(
      request: h.controller.pending.single,
    );
    expect(result.outcome, SubmitOutcome.sent);
    final prompt = h.security.authorizePrompts.single;
    expect(prompt.title, 'Aprobar en PC de prueba');
    expect(prompt.subtitle, '/usr/bin/rm -[U+202E]rf /datos');
    expect(prompt.subtitle, isNot(contains('/usr/bin/ls')));
    expect(prompt.title, isNot(contains('claude')));
    expect(prompt.description, contains('dice ser'));
    expect(prompt.description, contains('claude Comando: /usr/bin/ls'));
    expect(prompt.description, contains('Aprobar la solicitud'));
    expect(prompt.description, isNot(contains('/usr/bin/rm')));

    final noCommandPayload = await testPayload(
      requester: 'clau\u202Ede',
      command: const [],
      inputs: const [],
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final noCommand = await testPendingRequest(
      payload: noCommandPayload,
      pairing: testStoredPairing(pcName: 'oxa-pc'),
      nowSeconds: baseNow,
    );
    final prompt2 = buildApprovalPrompt(noCommand);
    expect(prompt2.title, 'Aprobar en oxa-pc');
    expect(prompt2.subtitle, 'Sin comando');
    expect(prompt2.description, contains('clau[U+202E]de'));
  });

  test(
    'si falla la firma o el guardado, nada salió y se puede rechazar',
    () async {
      for (final failSign in <bool>[true, false]) {
        final h = await preparePending(
          payload: await testPayload(
            inputs: const [],
            createdAt: baseNow,
            expiresAt: baseNow + 300,
          ),
        );
        final pending = h.controller.pending.single;
        if (failSign) {
          h.security.onComplete = (_) async =>
              const SignOutcome.failure('error');
        } else {
          useVectorSigner(h.security);
          h.security.failWrite = true;
        }
        final approved = await h.controller.approve(request: pending);
        expect(approved.outcome, isNot(SubmitOutcome.sent));
        expect(h.worker.responseCalls, isEmpty);
        h.security.failWrite = false;
        final denied = await h.controller.deny(request: pending);
        expect(denied.outcome, SubmitOutcome.sent, reason: 'firma: $failSign');
      }
    },
  );

  test('si el PC cancela, no se firma mientras se cierra el diálogo', () async {
    final h = await preparePending(
      payload: await testPayload(
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      ),
    );
    final pending = h.controller.pending.single;
    useVectorSigner(h.security);
    final auth = Completer<AuthOutcome>();
    final closing = Completer<void>();
    h.security.onAuthorize = (_) => auth.future;
    h.security.onCancel = () => closing.future;
    final approving = h.controller.approve(request: pending);
    await waitUntil(() => h.security.authorizeCalls == 1);
    h.worker.envelopesByMailbox[testMailbox] = [];
    final refreshing = h.controller.refresh();
    await waitUntil(() => h.security.cancelCalls == 1);
    // La huella se aceptó justo antes de que el diálogo terminara de cerrarse.
    auth.complete(const AuthOutcome.success());
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(h.security.completeCalls, 0);
    expect(h.worker.responseCalls, isEmpty);
    closing.complete();
    await refreshing;
    expect((await approving).outcome, SubmitOutcome.cancelledByPc);
  });

  test('cancelar el emparejamiento mientras se guarda no deja nada', () async {
    final h = await makeHarness(preload: false);
    h.worker.reveal = testReveal();
    final writing = Completer<void>();
    h.security.onWrite = () => writing.future;
    final attempt = h.controller.pairWithInvite(await testInvite());
    final failed = expectLater(
      attempt,
      throwsA(
        isA<PairingException>().having((e) => e.code, 'code', 'cancelled'),
      ),
    );
    await waitUntil(() => h.security.writeCalls == 1);
    h.controller.cancelPairingAttempt();
    writing.complete();
    await failed;
    expect(h.controller.pendingPairings, isEmpty);
    final stored = StoredState.decode(
      h.security.storage['csign_state_v1']!,
      nowSeconds: baseNow,
    );
    expect(stored.pendingPairings, isEmpty);
    expect(h.worker.deletedMailboxes, [testMailbox]);
  });

  test('una respuesta sin confirmar ya vencida sale del almacén', () async {
    final h = await preparePending();
    h.worker.uploadError = const WorkerException(WorkerErrorKind.notFound);
    await h.controller.deny(request: h.controller.pending.single);
    StoredState stored() => StoredState.decode(
      h.security.storage['csign_state_v1']!,
      nowSeconds: baseNow,
    );
    expect(stored().pendingResponses, hasLength(1));
    h.clock.advance(const Duration(seconds: 301));
    h.worker.uploadError = null;
    final now = baseNow + 301;
    h.worker.envelopesByMailbox[testMailbox] = [
      await envelopeFor(
        payload: await testPayload(createdAt: now, expiresAt: now + 300),
      ),
    ];
    await h.controller.refresh();
    await h.controller.deny(request: h.controller.pending.single);
    expect(stored().pendingResponses, isEmpty);
  });

  test('emparejamiento sin confirmar vence a los 5 minutos en 401, pero un 200 confirma', () async {
    final h = await makeHarness(preload: false);
    h.worker.reveal = testReveal();
    final result = await h.controller.pairWithInvite(await testInvite());
    h.worker.requestError = const WorkerException(
      WorkerErrorKind.unauthorized,
      statusCode: 401,
    );
    h.clock.advance(const Duration(seconds: 299));
    expect(
      await h.controller.checkPendingPairing(result.pending),
      PairingCheckOutcome.pending,
    );
    h.clock.advance(const Duration(seconds: 2));
    expect(
      await h.controller.checkPendingPairing(result.pending),
      PairingCheckOutcome.expired,
    );
    h.clock.advance(const Duration(days: 30));
    expect(
      await h.controller.checkPendingPairing(result.pending),
      PairingCheckOutcome.expired,
    );
    h.worker.requestError = null;
    expect(
      await h.controller.checkPendingPairing(result.pending),
      PairingCheckOutcome.confirmed,
    );
    expect(h.controller.pairings, hasLength(1));
  });

  test('desemparejar durante una consulta no repone solicitudes', () async {
    final h = await makeHarness();
    final keys = await testKeys();
    final payload = await testPayload(
      createdAt: baseNow,
      expiresAt: baseNow + 300,
    );
    final envelope = await envelopeFor(payload: payload, keys: keys);
    h.worker.envelopesByMailbox[testMailbox] = [envelope];
    await h.controller.refresh();
    expect(h.controller.pending, hasLength(1));
    h.worker.getRequestsDelay = const Duration(milliseconds: 30);
    final inProgress = h.controller.refresh();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final pairing = h.controller.pairings.single;
    expect(await h.controller.unpair(pairing), isTrue);
    await inProgress;
    expect(h.controller.pairings, isEmpty);
    expect(h.controller.pending, isEmpty);
  });

  test(
    'dos campos con el mismo nombre para guardar no se aprueban ni guardan',
    () async {
      final h = await makeHarness();
      final keys = await testKeys();
      final payload = await testPayload(
        inputs: [
          testInput(name: 'A', saved: 'clave'),
          testInput(name: 'B', saved: 'clave'),
        ],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await envelopeFor(payload: payload, keys: keys);
      h.worker.envelopesByMailbox[testMailbox] = [envelope];
      await h.controller.refresh();
      final result = await h.controller.approve(
        request: h.controller.pending.single,
        choices: [
          ApprovalInputChoice.typed(bytesOf('uno'), save: true),
          ApprovalInputChoice.typed(bytesOf('dos'), save: true),
        ],
      );
      expect(result.outcome, SubmitOutcome.invalidInput);
      expect(result.message, contains('mismo nombre'));
      expect(h.controller.credentialsFor(testMailbox), isEmpty);
      expect(h.worker.responseCalls, isEmpty);
      expect(h.security.authorizeCalls, 0);
      expect(h.controller.finalStateFor(testMailbox, payload.id), isNull);
    },
  );

  test('lectura permanente del almacén se distingue de la pasajera y se puede reiniciar', () async {
    final security = FakeSecurityService()
      ..failRead = true
      ..readErrorCode = 'secureStorePermanent';
    final controller = AppController(
      security: security,
      worker: FakeWorkerClient(),
      push: FakePushService(),
      clock: FakeClock(clockFrom(baseNow)).call,
      pollInterval: const Duration(hours: 1),
    );
    await controller.initialize();
    expect(controller.stateLoadFailed, isTrue);
    expect(controller.stateLoadPermanent, isTrue);
    expect(controller.storageBlocked, isTrue);
    expect(controller.pairings, isEmpty);

    await controller.resetCorruptState();
    expect(controller.stateLoadFailed, isFalse);
    expect(controller.stateLoadPermanent, isFalse);
    expect(controller.storageBlocked, isFalse);
    expect(security.deleteKeyCalls, 1);

    final security2 = FakeSecurityService()
      ..storage['csign_state_v1'] = encodeStoredState(
        StoredState(pairings: [testStoredPairing()], answered: AnsweredIds()),
      )
      ..failRead = true;
    final c2 = AppController(
      security: security2,
      worker: FakeWorkerClient(),
      push: FakePushService(),
      clock: FakeClock(clockFrom(baseNow)).call,
      pollInterval: const Duration(hours: 1),
    );
    await c2.initialize();
    expect(c2.stateLoadFailed, isTrue);
    expect(c2.stateLoadPermanent, isFalse);
  });

  test(
    'si no se pueden borrar las llaves no se da por desemparejado',
    () async {
      final pairing = testStoredPairing(credentials: [testCredential()]);
      final h = await makeHarness(pairings: [pairing]);
      h.security.failDeleteKey = true;
      await expectLater(
        h.controller.unpair(pairing),
        throwsA(
          isA<CredentialException>().having(
            (e) => e.code,
            'code',
            'keyDeleteFailed',
          ),
        ),
      );
      expect(h.controller.pairings, hasLength(1));
      expect(h.controller.credentialsFor(testMailbox), hasLength(1));
      expect(h.worker.deleteCalls, 0);
      expect(h.security.hasKey, isTrue);
      final state = StoredState.decode(
        h.security.storage['csign_state_v1']!,
        nowSeconds: baseNow,
      );
      expect(state.pairings, hasLength(1));
      expect(state.pairings.single.credentials, hasLength(1));

      h.security.failDeleteKey = false;
      expect(await h.controller.unpair(pairing), isTrue);
      expect(h.controller.pairings, isEmpty);
      expect(h.security.hasKey, isFalse);
    },
  );
}

Future<void> waitUntil(
  bool Function() condition, {
  int tries = 200,
  Duration step = const Duration(milliseconds: 2),
}) async {
  for (var i = 0; i < tries; i++) {
    if (condition()) {
      return;
    }
    await Future<void>.delayed(step);
  }
  throw StateError('condición no cumplida a tiempo');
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
