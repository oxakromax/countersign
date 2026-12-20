import 'dart:convert';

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

class V2Harness {
  V2Harness({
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

  int get now => clock.now.millisecondsSinceEpoch ~/ 1000;
}

StoredCredential v2Credential({
  String name = 'npm-publicar',
  String value = 'valor-guardado',
  String type = inputTypeSecret,
  List<CredentialPair> pairs = const <CredentialPair>[],
}) {
  return StoredCredential(
    name: name,
    cipher: fakeCipherFor(testMailbox, name, value),
    savedAt: baseNow - 500,
    type: type,
    pairs: pairs,
  );
}

Future<V2Harness> makeV2Harness({List<StoredPairing>? pairings}) async {
  final security = FakeSecurityService();
  final worker = FakeWorkerClient();
  final push = FakePushService();
  final clock = FakeClock(clockFrom(baseNow));
  security.storage['csign_state_v1'] = encodeStoredState(
    StoredState(
      pairings: pairings ?? <StoredPairing>[testStoredPairing()],
      answered: AnsweredIds(),
    ),
  );
  final controller = AppController(
    security: security,
    worker: worker,
    push: push,
    clock: clock.call,
    pollInterval: const Duration(hours: 1),
    allowLocalHttp: true,
    retryBaseDelay: const Duration(seconds: 2),
    retryMaxDelay: const Duration(seconds: 30),
  );
  await controller.initialize();
  return V2Harness(
    security: security,
    worker: worker,
    push: push,
    clock: clock,
    controller: controller,
  );
}

void useVectorSigner(FakeSecurityService security) {
  security.onComplete = (data) async =>
      SignOutcome.success(await signWithVectorPhoneKey(data));
}

Future<RequestEnvelope> enqueue(V2Harness h, RequestPayload payload) async {
  final envelope = await sealRequest(
    keys: await testKeys(),
    pcSeed: b64Decode(testPcSeed),
    mailbox: testMailbox,
    payload: payload,
  );
  h.worker.envelopesByMailbox[testMailbox] = <RequestEnvelope>[envelope];
  return envelope;
}

Future<RequestPayload> v2Payload(
  V2Harness h, {
  int version = requestVersionV2,
  List<RequestInput>? inputs,
  List<String> command = const <String>['npm', 'publish'],
  int expiresIn = 300,
  String? id,
}) {
  final now = h.now;
  return testPayload(
    v: version,
    id: id,
    inputs: inputs ?? <RequestInput>[testInput(saved: 'npm-publicar')],
    command: command,
    createdAt: now,
    expiresAt: now + expiresIn,
  );
}

Map<String, dynamic> responseBody(WireResponse wire) {
  return jsonDecode(utf8.decode(b64Decode(wire.body))) as Map<String, dynamic>;
}

Future<void> deliverAutoKey(V2Harness h, String name) async {
  final payload = await testPayload(
    v: requestVersionV2,
    inputs: <RequestInput>[testInput(saved: name)],
    command: const <String>[],
    createdAt: h.now,
    expiresAt: h.now + 300,
  );
  await enqueue(h, payload);
  await h.controller.refresh();
  final pending = h.controller.pending.single;
  useVectorSigner(h.security);
  final result = await h.controller.approve(
    request: pending,
    choices: <ApprovalInputChoice>[ApprovalInputChoice.saved(name)],
  );
  expect(result.outcome, SubmitOutcome.sent);
  h.worker.responseCalls.clear();
  h.push.autoDelivered.clear();
  h.security.authorizeCalls = 0;
  h.security.completeCalls = 0;
  h.security.signAutoKeyCalls = 0;
  h.security.getAutoKeyCalls = 0;
}

Future<V2Harness> deliveredRuleHarness({
  String name = 'npm-publicar',
  String value = 'valor-guardado',
  String type = inputTypeSecret,
  int? durationSeconds = 3600,
  List<StoredCredential> extraCredentials = const <StoredCredential>[],
}) async {
  final h = await makeV2Harness(
    pairings: <StoredPairing>[
      testStoredPairing(
        credentials: <StoredCredential>[
          v2Credential(name: name, value: value, type: type),
          ...extraCredentials,
        ],
      ),
    ],
  );
  await h.controller.enableAutoRule(
    mailbox: testMailbox,
    name: name,
    durationSeconds: durationSeconds,
  );
  await deliverAutoKey(h, name);
  return h;
}

Future<VerifiedResponse> verifyAutoResponse(
  V2Harness h,
  DecryptedRequest request,
  WireResponse response,
) async {
  final verified = await verifyResponse(
    keys: await testKeys(),
    phoneSpki: b64Decode(testPhSpki),
    mailbox: testMailbox,
    id: request.id,
    requestHash: request.requestHash,
    expiresAt: request.expiresAt,
    inputs: request.payload.inputs,
    response: response,
    nowSeconds: h.now + 1,
    pcEphemeralPrivateKey: b64Decode(vectorPcEphPriv),
    requestVersion: requestVersionV2,
    autoKeySpki: h.security.autoKeys[testMailbox]!.spki,
  );
  expect(verified.decision, decisionApprove);
  expect(verified.remember, 0);
  expect(verified.autoKey, '');
  return verified;
}

Future<DecryptedRequest> openSealed(
  RequestEnvelope envelope, {
  int nowSeconds = baseNow,
}) {
  return testKeys().then(
    (keys) => openRequest(
      keys: keys,
      pcSigPub: b64Decode(testPcPub),
      mailbox: testMailbox,
      envelope: envelope,
      nowSeconds: nowSeconds,
    ),
  );
}

void main() {
  test(
    'v1 sin campos v2; v2 con remember y autoKey; sin saved no recuerda',
    () async {
      final h = await makeV2Harness(
        pairings: <StoredPairing>[
          testStoredPairing(credentials: <StoredCredential>[v2Credential()]),
        ],
      );
      useVectorSigner(h.security);

      await enqueue(
        h,
        await v2Payload(
          h,
          version: requestVersionV1,
          command: const <String>[],
        ),
      );
      await h.controller.refresh();
      var pending = h.controller.pending.single;
      var result = await h.controller.approve(
        request: pending,
        choices: <ApprovalInputChoice>[
          ApprovalInputChoice.saved('npm-publicar'),
        ],
      );
      expect(result.outcome, SubmitOutcome.sent);
      var body = responseBody(h.worker.responseCalls.last.response);
      expect(body['v'], 1);
      expect(body.containsKey('remember'), isFalse);
      expect(body.containsKey('autoKey'), isFalse);
      h.worker.responseCalls.clear();

      await enqueue(h, await v2Payload(h));
      await h.controller.refresh();
      pending = h.controller.pending.single;
      result = await h.controller.approve(
        request: pending,
        choices: <ApprovalInputChoice>[
          ApprovalInputChoice.saved('npm-publicar'),
        ],
        remember: 3600,
      );
      expect(result.outcome, SubmitOutcome.sent);
      body = responseBody(h.worker.responseCalls.last.response);
      expect(body['v'], 2);
      expect(body['remember'], 3600);
      expect(body['autoKey'], '');
      final verified = await verifyResponse(
        keys: await testKeys(),
        phoneSpki: b64Decode(testPhSpki),
        mailbox: testMailbox,
        id: pending.id,
        requestHash: pending.request.requestHash,
        expiresAt: pending.expiresAt,
        inputs: pending.payload.inputs,
        response: h.worker.responseCalls.last.response,
        nowSeconds: h.now + 1,
        pcEphemeralPrivateKey: b64Decode(vectorPcEphPriv),
        requestVersion: requestVersionV2,
      );
      expect(verified.remember, 3600);
      expect(verified.autoKey, '');

      await enqueue(
        h,
        await v2Payload(h, inputs: <RequestInput>[testInput(saved: '')]),
      );
      await h.controller.refresh();
      pending = h.controller.pending.single;
      final beforeAuth = h.security.authorizeCalls;
      final rejected = await h.controller.approve(
        request: pending,
        choices: <ApprovalInputChoice>[
          ApprovalInputChoice.typed(utf8Bytes('escrito')),
        ],
        remember: 3600,
      );
      expect(rejected.outcome, SubmitOutcome.invalidInput);
      expect(h.security.authorizeCalls, beforeAuth);
      h.controller.dispose();
    },
  );

  test(
    'clave entregada solo se marca tras 204 y se invalida si cambia',
    () async {
      final h = await makeV2Harness(
        pairings: <StoredPairing>[
          testStoredPairing(credentials: <StoredCredential>[v2Credential()]),
        ],
      );
      useVectorSigner(h.security);
      await h.controller.enableAutoRule(
        mailbox: testMailbox,
        name: 'npm-publicar',
        durationSeconds: 3600,
      );
      expect(h.security.confirmCalls, 1);
      final spki = h.security.autoKeys[testMailbox]!.spki;
      final spkiB64 = b64Encode(spki);
      expect(
        h.controller.pairingForMailbox(testMailbox)!.deliveredAutoKey,
        isNull,
      );

      await enqueue(h, await v2Payload(h));
      await h.controller.refresh();
      expect(h.worker.responseCalls, isEmpty);
      var pending = h.controller.pending.single;

      // 409 no es 204: no marca la clave entregada.
      h.worker.uploadResult = ResponseUploadResult.alreadyAnswered;
      var result = await h.controller.approve(
        request: pending,
        choices: <ApprovalInputChoice>[
          ApprovalInputChoice.saved('npm-publicar'),
        ],
      );
      expect(result.outcome, SubmitOutcome.sent);
      expect(h.worker.responseCalls.last.response.alg, algES256);
      expect(
        responseBody(h.worker.responseCalls.last.response)['autoKey'],
        spkiB64,
      );
      expect(
        h.controller.pairingForMailbox(testMailbox)!.deliveredAutoKey,
        isNull,
      );

      // 204 marca la SPKI enviada y la persiste.
      h.worker.uploadResult = ResponseUploadResult.sent;
      await enqueue(h, await v2Payload(h));
      await h.controller.refresh();
      pending = h.controller.pending.single;
      result = await h.controller.approve(
        request: pending,
        choices: <ApprovalInputChoice>[
          ApprovalInputChoice.saved('npm-publicar'),
        ],
      );
      expect(result.outcome, SubmitOutcome.sent);
      expect(
        responseBody(h.worker.responseCalls.last.response)['autoKey'],
        spkiB64,
      );
      expect(
        h.controller.pairingForMailbox(testMailbox)!.deliveredAutoKey,
        spkiB64,
      );
      final stored = StoredState.decode(
        h.security.storage['csign_state_v1']!,
        nowSeconds: h.now,
      );
      expect(stored.pairings.single.deliveredAutoKey, spkiB64);

      // Si la clave cambia, la clave entregada se invalida y no responde solo.
      await h.security.deleteAutoKey(mailbox: testMailbox);
      await h.security.ensureAutoKey(mailbox: testMailbox);
      final newSpkiB64 = b64Encode(h.security.autoKeys[testMailbox]!.spki);
      expect(newSpkiB64, isNot(spkiB64));
      h.worker.responseCalls.clear();
      await enqueue(h, await v2Payload(h));
      await h.controller.refresh();
      expect(h.worker.responseCalls, isEmpty);
      expect(h.controller.pending, hasLength(1));
      expect(
        h.controller.pairingForMailbox(testMailbox)!.deliveredAutoKey,
        isNull,
      );

      pending = h.controller.pending.single;
      result = await h.controller.approve(
        request: pending,
        choices: <ApprovalInputChoice>[
          ApprovalInputChoice.saved('npm-publicar'),
        ],
      );
      expect(result.outcome, SubmitOutcome.sent);
      expect(
        responseBody(h.worker.responseCalls.last.response)['autoKey'],
        newSpkiB64,
      );
      expect(
        h.controller.pairingForMailbox(testMailbox)!.deliveredAutoKey,
        newSpkiB64,
      );
      h.controller.dispose();
    },
  );

  test(
    'aviso con la app abierta: abre la solicitud normal y resincroniza avisos',
    () async {
      final h = await makeV2Harness(
        pairings: <StoredPairing>[
          testStoredPairing(credentials: <StoredCredential>[v2Credential()]),
        ],
      );
      final payload = await v2Payload(h);
      await enqueue(h, payload);
      final opened = <PushTarget>[];
      final sub = h.controller.openTargets.listen(opened.add);
      h.push.syncedNotifications.clear();

      h.push.messageController.add(
        PushTarget(mailbox: testMailbox, requestId: payload.id),
      );
      await pumpEventQueue();

      expect(opened, hasLength(1));
      expect(opened.single.requestId, payload.id);
      expect(h.push.syncedNotifications, isNotEmpty);
      expect(
        h.push.syncedNotifications.last,
        contains('$testMailbox/${payload.id}'),
      );
      await sub.cancel();
      h.controller.dispose();
    },
  );

  test('aviso con la app abierta de una solicitud entregada sola: no la abre y borra el aviso', () async {
    final h = await deliveredRuleHarness();
    // Primera sincronización con la lista vacía, como en la app ya abierta.
    h.controller.resyncNotifications();
    await pumpEventQueue();
    h.push.syncedNotifications.clear();

    final payload = await v2Payload(h);
    await enqueue(h, payload);
    final opened = <PushTarget>[];
    final sub = h.controller.openTargets.listen(opened.add);

    h.push.messageController.add(
      PushTarget(mailbox: testMailbox, requestId: payload.id),
    );
    await pumpEventQueue();

    expect(h.worker.responseCalls, hasLength(1));
    expect(h.worker.responseCalls.single.response.alg, algES256A);
    expect(opened, isEmpty);
    // Aunque la lista de abiertas no cambió (siguió vacía), se vuelve a
    // sincronizar para quitar el aviso que pudo quedar arriba.
    expect(h.push.syncedNotifications, isNotEmpty);
    expect(h.push.syncedNotifications.last, isEmpty);
    await sub.cancel();
    h.controller.dispose();
  });

  test('respuesta automática ES256A sin huella, uso y notificación', () async {
    final h = await deliveredRuleHarness();
    final payload = await v2Payload(h);
    final envelope = await enqueue(h, payload);
    await h.controller.refresh();

    expect(h.controller.pending, isEmpty);
    expect(h.worker.responseCalls, hasLength(1));
    final uploaded = h.worker.responseCalls.single.response;
    expect(uploaded.alg, algES256A);
    expect(h.security.authorizeCalls, 0);
    expect(h.security.completeCalls, 0);
    expect(h.security.confirmCalls, 1);
    expect(h.security.signAutoKeyCalls, 1);

    final request = await openSealed(envelope);
    final verified = await verifyAutoResponse(h, request, uploaded);
    expect(verified.values, const <String>['valor-guardado']);

    expect(h.push.autoDelivered, hasLength(1));
    final notice = h.push.autoDelivered.single;
    expect(notice.credentialNames, const <String>['npm-publicar']);
    expect(notice.pcName, 'PC de prueba');
    expect(notice.mailbox, testMailbox);
    expect(notice.requestId, payload.id);
    expect(
      autoDeliveredNotificationText(notice.credentialNames, notice.pcName),
      'Entregado automáticamente: npm-publicar a PC de prueba',
    );

    final credential = h.controller.credentialsFor(testMailbox).single;
    expect(credential.lastUsedAt, h.now);
    expect(credential.lastUsedProgram, 'npm');
    expect(credential.hasPair('npm', 'NPM_TOKEN'), isTrue);
    h.controller.dispose();
  });

  test(
    'v1 con credencial no responde sola y sigue el flujo con huella',
    () async {
      final h = await deliveredRuleHarness();
      useVectorSigner(h.security);
      await enqueue(h, await v2Payload(h, version: requestVersionV1));
      await h.controller.refresh();
      expect(h.worker.responseCalls, isEmpty);
      expect(h.push.autoDelivered, isEmpty);
      expect(h.controller.pending, hasLength(1));
      final pending = h.controller.pending.single;
      final result = await h.controller.approve(
        request: pending,
        choices: <ApprovalInputChoice>[
          ApprovalInputChoice.saved('npm-publicar'),
        ],
      );
      expect(result.outcome, SubmitOutcome.sent);
      expect(h.security.authorizeCalls, 1);
      expect(h.worker.responseCalls.single.response.alg, algES256);
      h.controller.dispose();
    },
  );

  test('falta de campos, saved, credencial, regla o delivered lleva al flujo normal', () async {
    Future<void> expectPendingNoAuto(
      V2Harness h, {
      required RequestPayload payload,
    }) async {
      await enqueue(h, payload);
      await h.controller.refresh();
      expect(h.controller.pending, hasLength(1));
      expect(h.worker.responseCalls, isEmpty);
      expect(h.push.autoDelivered, isEmpty);
    }

    // Sin campos.
    var h = await deliveredRuleHarness();
    await expectPendingNoAuto(
      h,
      payload: await v2Payload(h, inputs: const <RequestInput>[]),
    );
    h.controller.dispose();

    // Un campo sin saved.
    h = await deliveredRuleHarness();
    await expectPendingNoAuto(
      h,
      payload: await v2Payload(
        h,
        inputs: <RequestInput>[
          testInput(name: 'UNO', saved: 'npm-publicar'),
          testInput(name: 'DOS', saved: ''),
        ],
      ),
    );
    h.controller.dispose();

    // Una credencial sin regla vigente.
    h = await deliveredRuleHarness(
      extraCredentials: <StoredCredential>[v2Credential(name: 'sin-regla')],
    );
    await expectPendingNoAuto(
      h,
      payload: await v2Payload(
        h,
        inputs: <RequestInput>[
          testInput(name: 'UNO', saved: 'npm-publicar'),
          testInput(name: 'DOS', saved: 'sin-regla'),
        ],
      ),
    );
    h.controller.dispose();

    // Una credencial inexistente.
    h = await deliveredRuleHarness();
    await expectPendingNoAuto(
      h,
      payload: await v2Payload(
        h,
        inputs: <RequestInput>[testInput(saved: 'no-existe')],
      ),
    );
    h.controller.dispose();

    // Regla activa pero sin clave entregada.
    h = await makeV2Harness(
      pairings: <StoredPairing>[
        testStoredPairing(credentials: <StoredCredential>[v2Credential()]),
      ],
    );
    await h.controller.enableAutoRule(
      mailbox: testMailbox,
      name: 'npm-publicar',
      durationSeconds: 3600,
    );
    await expectPendingNoAuto(h, payload: await v2Payload(h));
    expect(h.security.signAutoKeyCalls, 0);
    h.controller.dispose();

    // Falla la firma con phAuto: no responde y queda para huella.
    h = await deliveredRuleHarness();
    h.security.onSignAutoKey = (mailbox, data) async =>
        const SignOutcome.failure('error');
    await expectPendingNoAuto(h, payload: await v2Payload(h));
    final pending = h.controller.pending.single;
    h.security.onSignAutoKey = null;
    useVectorSigner(h.security);
    final normal = await h.controller.approve(
      request: pending,
      choices: <ApprovalInputChoice>[ApprovalInputChoice.saved('npm-publicar')],
    );
    expect(normal.outcome, SubmitOutcome.sent);
    expect(h.security.authorizeCalls, 1);
    h.controller.dispose();
  });

  test(
    'secret no llena text: no responde sola y el flujo normal lo rechaza',
    () async {
      final h = await deliveredRuleHarness(type: inputTypeSecret);
      await enqueue(
        h,
        await v2Payload(
          h,
          inputs: <RequestInput>[
            testInput(type: inputTypeText, saved: 'npm-publicar'),
          ],
        ),
      );
      await h.controller.refresh();
      expect(h.controller.pending, hasLength(1));
      expect(h.worker.responseCalls, isEmpty);
      expect(h.push.autoDelivered, isEmpty);

      final pending = h.controller.pending.single;
      final beforeAuth = h.security.authorizeCalls;
      final result = await h.controller.approve(
        request: pending,
        choices: <ApprovalInputChoice>[
          ApprovalInputChoice.saved('npm-publicar'),
        ],
      );
      expect(result.outcome, SubmitOutcome.invalidInput);
      expect(result.message, contains('visible'));
      expect(h.security.authorizeCalls, beforeAuth);
      expect(h.worker.responseCalls, isEmpty);
      h.controller.dispose();
    },
  );

  test('regla vencida no aplica y borra phAuto y la copia cifrada', () async {
    final h = await deliveredRuleHarness(durationSeconds: 3600);
    expect(h.security.autoKeys.containsKey(testMailbox), isTrue);
    h.clock.advance(const Duration(seconds: 3601));
    final payload = await v2Payload(h);
    await enqueue(h, payload);
    await h.controller.refresh();

    expect(h.worker.responseCalls, isEmpty);
    expect(h.push.autoDelivered, isEmpty);
    expect(h.controller.pending, hasLength(1));
    expect(h.controller.autoRuleFor(testMailbox, 'npm-publicar'), isNull);
    expect(
      h.controller.pairingForMailbox(testMailbox)!.deliveredAutoKey,
      isNull,
    );
    expect(h.security.autoKeys.containsKey(testMailbox), isFalse);
    expect(h.security.deleteAutoKeyCalls, 1);
    final stored = StoredState.decode(
      h.security.storage['csign_state_v1']!,
      nowSeconds: h.now,
    );
    expect(stored.pairings.single.credentials.single.autoRule, isNull);
    h.controller.dispose();
  });

  test('quitar la última regla borra phAuto; con otra regla se conserva; desemparejar limpia', () async {
    final h = await makeV2Harness(
      pairings: <StoredPairing>[
        testStoredPairing(
          credentials: <StoredCredential>[
            v2Credential(name: 'uno'),
            v2Credential(name: 'dos'),
          ],
        ),
      ],
    );
    await h.controller.enableAutoRule(
      mailbox: testMailbox,
      name: 'uno',
      durationSeconds: 3600,
    );
    expect(h.security.autoKeys.containsKey(testMailbox), isTrue);
    expect(h.security.deleteAutoKeyCalls, 0);
    await h.controller.removeAutoRule(mailbox: testMailbox, name: 'uno');
    expect(h.security.deleteAutoKeyCalls, 1);
    expect(h.security.autoKeys.containsKey(testMailbox), isFalse);
    expect(h.controller.autoRuleFor(testMailbox, 'uno'), isNull);
    expect(
      h.controller.pairingForMailbox(testMailbox)!.deliveredAutoKey,
      isNull,
    );

    await h.controller.enableAutoRule(
      mailbox: testMailbox,
      name: 'uno',
      durationSeconds: 3600,
    );
    await h.controller.enableAutoRule(
      mailbox: testMailbox,
      name: 'dos',
      durationSeconds: 86400,
    );
    final spki = b64Encode(h.security.autoKeys[testMailbox]!.spki);
    await h.controller.removeAutoRule(mailbox: testMailbox, name: 'uno');
    expect(h.security.deleteAutoKeyCalls, 1);
    expect(h.security.autoKeys.containsKey(testMailbox), isTrue);
    expect(b64Encode(h.security.autoKeys[testMailbox]!.spki), spki);

    await h.controller.removeAutoRule(mailbox: testMailbox, name: 'dos');
    expect(h.security.deleteAutoKeyCalls, 2);
    expect(h.security.autoKeys.containsKey(testMailbox), isFalse);

    // Desemparejar con regla activa borra reglas y phAuto.
    await h.controller.enableAutoRule(
      mailbox: testMailbox,
      name: 'uno',
      durationSeconds: 3600,
    );
    expect(h.security.autoKeys.containsKey(testMailbox), isTrue);
    final pairing = h.controller.pairingForMailbox(testMailbox)!;
    final ok = await h.controller.unpair(pairing);
    expect(ok, isTrue);
    expect(h.controller.pairings, isEmpty);
    expect(h.security.autoKeys, isEmpty);
    expect(h.security.deleteAutoKeyCalls, 3);
    h.controller.dispose();
  });

  test(
    'activar regla cancela si la huella falla y no guarda el valor en claro',
    () async {
      final h = await makeV2Harness(
        pairings: <StoredPairing>[
          testStoredPairing(
            credentials: <StoredCredential>[
              v2Credential(value: 'valor-nunca-en-claro'),
            ],
          ),
        ],
      );
      h.security.onConfirmBiometric = (prompt) async =>
          const AuthOutcome.failure('cancelled');
      await expectLater(
        h.controller.enableAutoRule(
          mailbox: testMailbox,
          name: 'npm-publicar',
          durationSeconds: 3600,
        ),
        throwsA(
          isA<CredentialException>().having(
            (error) => error.code,
            'code',
            'cancelled',
          ),
        ),
      );
      expect(h.security.confirmCalls, 1);
      expect(h.security.decryptAutoRuleCalls, 0);
      expect(h.controller.autoRuleFor(testMailbox, 'npm-publicar'), isNull);
      expect(h.security.autoKeys, isEmpty);

      h.security.onConfirmBiometric = null;
      await h.controller.enableAutoRule(
        mailbox: testMailbox,
        name: 'npm-publicar',
        durationSeconds: 3600,
      );
      expect(h.controller.autoRuleFor(testMailbox, 'npm-publicar'), isNotNull);
      expect(
        h.security.storage['csign_state_v1']!.contains('valor-nunca-en-claro'),
        isFalse,
      );
      h.controller.dispose();
    },
  );

  test(
    'aviso en segundo plano responde sola con ES256A y deja la notificación',
    () async {
      final security = FakeSecurityService();
      final worker = FakeWorkerClient();
      final push = FakePushService();
      final clock = FakeClock(clockFrom(baseNow));
      final spki = await security.ensureAutoKey(mailbox: testMailbox);
      final rule = AutoRule(
        expiresAt: baseNow + 3600,
        cipher: fakeEncode(
          utf8Bytes('valor-auto'),
          autoRuleAad(testMailbox, 'npm-publicar'),
        ),
      );
      final pairing = testStoredPairing(
        deliveredAutoKey: b64Encode(spki),
        credentials: <StoredCredential>[
          StoredCredential(
            name: 'npm-publicar',
            cipher: fakeCipherFor(testMailbox, 'npm-publicar', 'valor-auto'),
            savedAt: baseNow - 10,
            autoRule: rule,
          ),
        ],
      );
      security.storage['csign_state_v1'] = encodeStoredState(
        StoredState(
          pairings: <StoredPairing>[pairing],
          answered: AnsweredIds(),
        ),
      );
      final payload = await testPayload(
        v: requestVersionV2,
        inputs: <RequestInput>[testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      final envelope = await sealRequest(
        keys: await testKeys(),
        pcSeed: b64Decode(testPcSeed),
        mailbox: testMailbox,
        payload: payload,
      );
      worker.envelopesByMailbox[testMailbox] = <RequestEnvelope>[envelope];

      final handled = await runBackgroundAutoDelivery(
        PushTarget(mailbox: testMailbox, requestId: payload.id),
        security: security,
        worker: worker,
        push: push,
        clock: clock.call,
      );
      expect(handled, isTrue);
      expect(worker.responseCalls, hasLength(1));
      final response = worker.responseCalls.single.response;
      expect(response.alg, algES256A);
      expect(security.authorizeCalls, 0);
      expect(push.autoDelivered, hasLength(1));
      expect(push.autoDelivered.single.credentialNames, const <String>[
        'npm-publicar',
      ]);
      expect(push.autoDelivered.single.pcName, 'PC de prueba');

      final request = await openSealed(envelope);
      final verified = await verifyResponse(
        keys: await testKeys(),
        phoneSpki: b64Decode(testPhSpki),
        mailbox: testMailbox,
        id: request.id,
        requestHash: request.requestHash,
        expiresAt: request.expiresAt,
        inputs: request.payload.inputs,
        response: response,
        nowSeconds: baseNow + 1,
        pcEphemeralPrivateKey: b64Decode(vectorPcEphPriv),
        requestVersion: requestVersionV2,
        autoKeySpki: spki,
      );
      expect(verified.values, const <String>['valor-auto']);

      // Si la solicitud no cumple (sin saved), no responde y devuelve false.
      final security2 = FakeSecurityService();
      final worker2 = FakeWorkerClient();
      final push2 = FakePushService();
      final clock2 = FakeClock(clockFrom(baseNow));
      final spki2 = await security2.ensureAutoKey(mailbox: testMailbox);
      security2.storage['csign_state_v1'] = encodeStoredState(
        StoredState(
          pairings: <StoredPairing>[
            testStoredPairing(
              deliveredAutoKey: b64Encode(spki2),
              credentials: <StoredCredential>[
                StoredCredential(
                  name: 'npm-publicar',
                  cipher: fakeCipherFor(
                    testMailbox,
                    'npm-publicar',
                    'valor-auto',
                  ),
                  savedAt: baseNow - 10,
                  autoRule: AutoRule(
                    expiresAt: baseNow + 3600,
                    cipher: fakeEncode(
                      utf8Bytes('valor-auto'),
                      autoRuleAad(testMailbox, 'npm-publicar'),
                    ),
                  ),
                ),
              ],
            ),
          ],
          answered: AnsweredIds(),
        ),
      );
      final payload2 = await testPayload(
        v: requestVersionV2,
        inputs: <RequestInput>[testInput(saved: '')],
        createdAt: baseNow,
        expiresAt: baseNow + 300,
      );
      worker2.envelopesByMailbox[testMailbox] = <RequestEnvelope>[
        await sealRequest(
          keys: await testKeys(),
          pcSeed: b64Decode(testPcSeed),
          mailbox: testMailbox,
          payload: payload2,
        ),
      ];
      final handled2 = await runBackgroundAutoDelivery(
        PushTarget(mailbox: testMailbox, requestId: payload2.id),
        security: security2,
        worker: worker2,
        push: push2,
        clock: clock2.call,
      );
      expect(handled2, isFalse);
      expect(worker2.responseCalls, isEmpty);
      expect(push2.autoDelivered, isEmpty);
    },
  );
}
