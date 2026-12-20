import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:countersign/protocol/protocol.dart';
import 'package:countersign/services/push_service.dart';
import 'package:countersign/services/security_service.dart';
import 'package:countersign/services/worker_client.dart';
import 'package:countersign/state/stored_state.dart';

import 'support/fakes.dart';

void main() {
  group('push', () {
    test('el aviso de entrega automática se va solo de la bandeja', () {
      final details = autoDeliveredDetails();
      expect(details.timeoutAfter, isNotNull);
      expect(details.timeoutAfter, autoDeliveredNoticeLifetime.inMilliseconds);
      expect(autoDeliveredNoticeLifetime, lessThan(const Duration(days: 1)));
      expect(
        autoDeliveredNoticeLifetime,
        greaterThanOrEqualTo(const Duration(hours: 1)),
      );
    });

    test('notificación genérica y payload solo con m e id', () {
      expect(pendingNotificationText, 'Tienes una solicitud pendiente');
      expect(pendingNotificationText, isNot(contains('motivo')));
      const target = PushTarget(mailbox: 'buzon', requestId: 'id-1');
      final payload = encodePushPayload(target);
      final decoded = jsonDecode(payload) as Map<String, dynamic>;
      expect(decoded.keys.toSet(), {'m', 'id'});
      expect(decoded['m'], 'buzon');
      expect(decoded['id'], 'id-1');
      expect(decodePushPayload(payload), target);
      expect(decodePushPayload(''), isNull);
      expect(decodePushPayload('no-json'), isNull);
      expect(decodePushPayload('{"m":"x"}'), isNull);
      expect(
        pushTargetFromData(<String, dynamic>{
          'm': 'buzon',
          'id': 'id-1',
          'reason': 'no debe usarse',
          'command': 'secreto',
        }),
        target,
      );
      expect(pushTargetFromData(<String, dynamic>{'m': 1, 'id': 'x'}), isNull);
    });

    test('sin dart-define no hay push y la app sigue', () async {
      expect(FcmConfig.isConfigured, isFalse);
      final service = createPushService();
      expect(service, isA<NoopPushService>());
      await service.initialize();
      expect(await service.getToken(), isNull);
      expect(await service.onNotificationOpened.isEmpty, isTrue);
      expect(await service.onMessage.isEmpty, isTrue);
      await service.dispose();
    });
  });

  group('canal de seguridad', () {
    test(
      'tres textos, createIfMissing y error permanente del almacén',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        final calls = <MethodCall>[];
        const channel = MethodChannel('dev.slimes.countersign/security');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          switch (call.method) {
            case 'beginApproval':
              return <String, dynamic>{'ok': true};
            case 'ensurePhoneKey':
              return <String, dynamic>{
                'spki': b64Decode(testPhSpki),
                'level': 'strongbox',
              };
            case 'encryptCredential':
              return 'cifrado';
            case 'secureRead':
              throw PlatformException(code: 'secureStorePermanent');
            default:
              return null;
          }
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final service = MethodChannelSecurityService(channel: channel);
        final auth = await service.authorizeApproval(
          title: 'Aprobar en oxa-pc',
          subtitle: '/usr/bin/rm -rf /datos',
          description: 'Aprobar la solicitud · dice ser claude',
        );
        expect(auth.succeeded, isTrue);
        expect(calls.last.method, 'beginApproval');
        expect(calls.last.arguments, <String, dynamic>{
          'title': 'Aprobar en oxa-pc',
          'subtitle': '/usr/bin/rm -rf /datos',
          'description': 'Aprobar la solicitud · dice ser claude',
        });
        await service.ensurePhoneKey(createIfMissing: false);
        expect(calls.last.arguments, <String, dynamic>{
          'createIfMissing': false,
        });
        await service.encryptCredential(
          value: utf8Bytes('falso'),
          aad: utf8Bytes('aad'),
          prompt: 'Guardar',
          createIfMissing: false,
        );
        expect(calls.last.arguments, <String, dynamic>{
          'value': utf8Bytes('falso'),
          'aad': utf8Bytes('aad'),
          'prompt': 'Guardar',
          'createIfMissing': false,
        });
        await expectLater(
          service.readSecure('csign_state_v1'),
          throwsA(
            isA<SecurityException>().having(
              (e) => e.code,
              'code',
              'secureStorePermanent',
            ),
          ),
        );
      },
    );
  });

  group('Worker HTTP', () {
    final base = Uri.parse('https://worker.example');
    final keysFuture = testKeys();

    test(
      'emparejar, obtener, responder, push y borrar usan las rutas y token',
      () async {
        final keys = await keysFuture;
        final pairKeys = await derivePairKeys(
          b64Decode(testPairSecret),
          testMailbox,
        );
        final calls = <http.Request>[];
        final client = HttpWorkerClient(
          allowLocalHttp: false,
          client: MockClient((request) async {
            calls.add(request);
            final path = request.url.path;
            if (request.method == 'PUT' && path.endsWith('/pairing')) {
              return http.Response('', 204);
            }
            if (request.method == 'GET' && path.endsWith('/pairing/reveal')) {
              return http.Response(
                jsonEncode(<String, dynamic>{
                  'sigPub': testPcPub,
                  'ephPub': testPcEphPub,
                  'nonce': b64Encode(Uint8List(32)),
                  'name': 'PC de prueba',
                }),
                200,
              );
            }
            if (request.method == 'GET' && path.endsWith('/requests')) {
              final envelope = await testEnvelope(
                keys: keys,
                payload: await testPayload(
                  createdAt: 1800000000,
                  expiresAt: 1800000300,
                ),
              );
              return http.Response(
                jsonEncode({
                  'requests': [envelope.toJson()],
                }),
                200,
              );
            }
            if (request.method == 'PUT' && path.endsWith('/response')) {
              return http.Response('', 204);
            }
            if (request.method == 'PUT' && path.endsWith('/push')) {
              return http.Response('', 204);
            }
            if (request.method == 'DELETE') {
              return http.Response('', 204);
            }
            return http.Response('{"error":"no"}', 500);
          }),
        );

        await client.putPairing(
          baseUrl: base,
          mailbox: testMailbox,
          pairToken: pairKeys.pairToken,
          spki: testPhSpki,
          ephPub: testPcEphPub,
          name: 'POCO',
          mac: 'mac-falso',
          pushToken: 'push-falso',
        );
        expect(calls.last.followRedirects, isFalse);
        expect(
          calls.last.headers['Authorization'],
          'Bearer ${pairKeys.pairToken}',
        );
        final pairBody = jsonDecode(calls.last.body) as Map<String, dynamic>;
        expect(pairBody['spki'], testPhSpki);
        expect(pairBody['ephPub'], testPcEphPub);
        expect(pairBody['name'], 'POCO');
        expect(pairBody['mac'], 'mac-falso');
        expect(pairBody['pushToken'], 'push-falso');

        final reveal = await client.getPairingReveal(
          baseUrl: base,
          mailbox: testMailbox,
          pairToken: pairKeys.pairToken,
        );
        expect(reveal, isNotNull);
        expect(reveal!.pcName, 'PC de prueba');
        expect(
          calls.last.headers['Authorization'],
          'Bearer ${pairKeys.pairToken}',
        );

        final requests = (await client.getRequests(
          baseUrl: base,
          mailbox: testMailbox,
          token: keys.phoneToken,
        )).requests;
        expect(requests, hasLength(1));
        expect(requests.single.expiresAt, 1800000300);

        final wire = WireResponse(
          body: b64Encode(utf8Bytes('{}')),
          alg: algHS256,
          sig: b64Encode(Uint8List(32)),
        );
        final upload = await client.putResponse(
          baseUrl: base,
          mailbox: testMailbox,
          token: keys.phoneToken,
          requestId: requests.single.id,
          response: wire,
        );
        expect(upload, ResponseUploadResult.sent);
        final responseBody =
            jsonDecode(calls.last.body) as Map<String, dynamic>;
        expect(responseBody['alg'], algHS256);

        await client.putPush(
          baseUrl: base,
          mailbox: testMailbox,
          token: keys.phoneToken,
          pushToken: 'tok',
        );
        await client.deleteMailbox(
          baseUrl: base,
          mailbox: testMailbox,
          token: keys.phoneToken,
        );
      },
    );

    test('corta la lectura al superar el límite sin cargar todo', () async {
      var emitted = 0;
      var cancelled = false;
      final client = _BigBodyClient(
        onEmit: () => emitted++,
        onCancel: () => cancelled = true,
      );
      final worker = HttpWorkerClient(allowLocalHttp: false, client: client);
      final keys = await keysFuture;
      await expectLater(
        worker.getRequests(
          baseUrl: base,
          mailbox: testMailbox,
          token: keys.phoneToken,
        ),
        throwsA(
          isA<WorkerException>().having(
            (e) => e.kind,
            'kind',
            WorkerErrorKind.badResponse,
          ),
        ),
      );
      expect(emitted, lessThan(20));
      expect(cancelled, isTrue);
    });

    test('mapea 401, 409, 410, JSON inválido y sin conexión', () async {
      final keys = await keysFuture;
      Future<WorkerClient> clientWith(http.Response response) async {
        return HttpWorkerClient(
          allowLocalHttp: false,
          client: MockClient((_) async => response),
        );
      }

      final unauthorized = await clientWith(
        http.Response('{"error":"token"}', 401),
      );
      await expectLater(
        unauthorized.getRequests(
          baseUrl: base,
          mailbox: testMailbox,
          token: keys.phoneToken,
        ),
        throwsA(
          isA<WorkerException>().having(
            (e) => e.kind,
            'kind',
            WorkerErrorKind.unauthorized,
          ),
        ),
      );

      final conflict = await clientWith(
        http.Response('{"error":"existe"}', 409),
      );
      await expectLater(
        conflict.putPairing(
          baseUrl: base,
          mailbox: testMailbox,
          pairToken: 'tok',
          spki: 'x',
          ephPub: 'x',
          name: 'x',
          mac: 'x',
          pushToken: '',
        ),
        throwsA(
          isA<WorkerException>().having(
            (e) => e.kind,
            'kind',
            WorkerErrorKind.conflict,
          ),
        ),
      );

      final gone = await clientWith(http.Response('', 410));
      expect(
        await gone.putResponse(
          baseUrl: base,
          mailbox: testMailbox,
          token: keys.phoneToken,
          requestId: 'x',
          response: const WireResponse(body: '', alg: algHS256, sig: ''),
        ),
        ResponseUploadResult.expired,
      );
      final conflictResponse = await clientWith(http.Response('', 409));
      expect(
        await conflictResponse.putResponse(
          baseUrl: base,
          mailbox: testMailbox,
          token: keys.phoneToken,
          requestId: 'x',
          response: const WireResponse(body: '', alg: algHS256, sig: ''),
        ),
        ResponseUploadResult.alreadyAnswered,
      );

      final malformed = await clientWith(http.Response('no-json', 200));
      await expectLater(
        malformed.getRequests(
          baseUrl: base,
          mailbox: testMailbox,
          token: keys.phoneToken,
        ),
        throwsA(
          isA<WorkerException>().having(
            (e) => e.kind,
            'kind',
            WorkerErrorKind.badResponse,
          ),
        ),
      );

      final revealWaiting = await clientWith(http.Response('', 404));
      expect(
        await revealWaiting.getPairingReveal(
          baseUrl: base,
          mailbox: testMailbox,
          pairToken: 'tok',
        ),
        isNull,
      );
      final revealMalformed = await clientWith(http.Response('no-json', 200));
      await expectLater(
        revealMalformed.getPairingReveal(
          baseUrl: base,
          mailbox: testMailbox,
          pairToken: 'tok',
        ),
        throwsA(
          isA<WorkerException>().having(
            (e) => e.kind,
            'kind',
            WorkerErrorKind.badResponse,
          ),
        ),
      );

      final offline = HttpWorkerClient(
        allowLocalHttp: false,
        client: MockClient((_) async => throw http.ClientException('sin red')),
      );
      await expectLater(
        offline.getRequests(
          baseUrl: base,
          mailbox: testMailbox,
          token: keys.phoneToken,
        ),
        throwsA(
          isA<WorkerException>().having(
            (e) => e.kind,
            'kind',
            WorkerErrorKind.offline,
          ),
        ),
      );

      final localBlocked = HttpWorkerClient(
        allowLocalHttp: false,
        client: MockClient((_) async => http.Response('', 204)),
      );
      await expectLater(
        localBlocked.deleteMailbox(
          baseUrl: Uri.parse('http://127.0.0.1:8787'),
          mailbox: testMailbox,
          token: keys.phoneToken,
        ),
        throwsA(isA<ProtocolException>()),
      );
      final localAllowed = HttpWorkerClient(
        allowLocalHttp: true,
        client: MockClient((_) async => http.Response('', 204)),
      );
      await localAllowed.deleteMailbox(
        baseUrl: Uri.parse('http://127.0.0.1:8787/base/'),
        mailbox: testMailbox,
        token: keys.phoneToken,
      );
    });
  });

  group('estado guardado', () {
    test('roundtrip, poda de vencidos y fallo cerrado ante corrupción', () {
      final answered = AnsweredIds()
        ..remember(testMailbox, nextTestId(), 1800000000 + 60)
        ..remember(testMailbox, nextTestId(), 1800000000 + 500);
      final raw = encodeStoredState(
        StoredState(
          pairings: [
            testStoredPairing(
              credentials: [
                StoredCredential(
                  name: 'npm-publicar',
                  cipher: fakeCipherFor(
                    testMailbox,
                    'npm-publicar',
                    'valor-falso',
                  ),
                  savedAt: 1800000000,
                  pairs: const [
                    CredentialPair(program: '/usr/bin/npm', field: 'NPM_TOKEN'),
                  ],
                ),
              ],
            ),
          ],
          answered: answered,
        ),
      );
      final decoded = StoredState.decode(raw, nowSeconds: 1800000000 + 100);
      expect(decoded.pairings, hasLength(1));
      expect(decoded.answered.toJson(), hasLength(1));
      expect(decoded.pairings.single.pcName, 'PC de prueba');
      expect(decoded.pairings.single.credentials, hasLength(1));
      expect(
        decoded.pairings.single.credentials.single.hasPair(
          '/usr/bin/npm',
          'NPM_TOKEN',
        ),
        isTrue,
      );
      expect(raw.contains('valor-falso'), isFalse);

      expect(
        () => StoredState.decode('', nowSeconds: 0),
        throwsA(isA<StoredStateCorruptException>()),
      );
      expect(
        () => StoredState.decode('{', nowSeconds: 0),
        throwsA(isA<StoredStateCorruptException>()),
      );
      expect(
        () => StoredState.decode(
          '{"v":2,"pairings":[],"answered":{}}',
          nowSeconds: 0,
        ),
        throwsA(isA<StoredStateCorruptException>()),
      );
      expect(
        () => StoredState.decode(
          '{"v":1,"pairings":[{"mailbox":"x"}],"answered":{}}',
          nowSeconds: 0,
        ),
        throwsA(isA<StoredStateCorruptException>()),
      );
      final decodedCredential = decoded.pairings.single.credentials.single;
      expect(decodedCredential.type, inputTypeSecret);

      final withType = encodeStoredState(
        StoredState(
          pairings: [
            testStoredPairing(
              credentials: [
                StoredCredential(
                  name: 'correo',
                  cipher: fakeCipherFor(testMailbox, 'correo', 'visible'),
                  savedAt: 1800000000,
                  type: inputTypeText,
                ),
              ],
            ),
          ],
          answered: AnsweredIds(),
        ),
      );
      final textDecoded = StoredState.decode(withType, nowSeconds: 1800000000);
      expect(
        textDecoded.pairings.single.credentials.single.type,
        inputTypeText,
      );
    });
  });
}

class _BigBodyClient extends http.BaseClient {
  _BigBodyClient({required this.onEmit, required this.onCancel});

  final void Function() onEmit;
  final void Function() onCancel;

  Stream<List<int>> _body() async* {
    try {
      for (var i = 0; i < 200; i++) {
        onEmit();
        yield List<int>.filled(64 * 1024, 65);
        await Future<void>.delayed(Duration.zero);
      }
    } finally {
      onCancel();
    }
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    return http.StreamedResponse(_body(), 200);
  }
}
