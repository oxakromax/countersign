// Copiar a app/test/. Debe pasar cuando el envío incierto no afirme cosas que la app no sabe.
import 'package:flutter_test/flutter_test.dart';
import 'package:countersign/protocol/protocol.dart';
import 'package:countersign/services/worker_client.dart';
import 'package:countersign/state/app_controller.dart';
import 'package:countersign/state/stored_state.dart';

import 'support/fakes.dart';

const int now0 = 1800000000;

void main() {
  late FakeWorkerClient worker;
  late FakeClock clock;
  late AppController controller;
  late String id;

  Future<PendingRequest> preparar() async {
    final security = FakeSecurityService();
    worker = FakeWorkerClient();
    clock = FakeClock(
      DateTime.fromMillisecondsSinceEpoch(now0 * 1000, isUtc: true),
    );
    security.storage['csign_state_v1'] = encodeStoredState(
      StoredState(
        pairings: <StoredPairing>[testStoredPairing()],
        answered: AnsweredIds(),
      ),
    );
    controller = AppController(
      security: security,
      worker: worker,
      push: FakePushService(),
      clock: clock.call,
      pollInterval: const Duration(hours: 1),
      allowLocalHttp: true,
      retryBaseDelay: const Duration(milliseconds: 5),
      retryMaxDelay: const Duration(milliseconds: 10),
    );
    await controller.initialize();
    final payload = await testPayload(
      inputs: const [],
      createdAt: now0,
      expiresAt: now0 + 300,
    );
    id = payload.id;
    worker.envelopesByMailbox[testMailbox] = [
      await sealRequest(
        keys: await testKeys(),
        pcSeed: b64Decode(testPcSeed),
        mailbox: testMailbox,
        payload: payload,
      ),
    ];
    await controller.refresh();
    return controller.pending.single;
  }

  Future<void> esperar() async {
    for (var i = 0; i < 60 && controller.isRetrying(testMailbox, id); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  test('204 perdido y 404 al reintentar: no dice que el PC canceló', () async {
    final pending = await preparar();
    var calls = 0;
    worker.onUpload = (_) async {
      calls++;
      if (calls == 1) {
        // Llegó al Worker, el PC la leyó y borró la solicitud; se perdió el 204.
        throw const WorkerException(WorkerErrorKind.offline);
      }
      return ResponseUploadResult.cancelledByPc;
    };
    final result = await controller.deny(request: pending);
    expect(result.outcome, SubmitOutcome.uncertain);
    await esperar();
    expect(
      controller.finalStateFor(testMailbox, id),
      isNot(RequestFinalState.cancelledByPc),
    );
    controller.dispose();
  });

  test('204 perdido y vence: no dice que no se envió nada', () async {
    final pending = await preparar();
    worker.onUpload = (_) async =>
        throw const WorkerException(WorkerErrorKind.offline);
    await controller.deny(request: pending);
    clock.now = clock.now.add(const Duration(seconds: 301));
    await esperar();
    expect(
      controller.finalStateFor(testMailbox, id),
      isNot(RequestFinalState.expired),
    );
    controller.dispose();
  });

  for (final status in <int>[429, 500, 503]) {
    test('un $status al responder también se reintenta', () async {
      final pending = await preparar();
      var calls = 0;
      worker.onUpload = (_) async {
        calls++;
        if (calls == 1) {
          throw WorkerException(WorkerErrorKind.server, statusCode: status);
        }
        return ResponseUploadResult.sent;
      };
      final result = await controller.deny(request: pending);
      expect(result.outcome, SubmitOutcome.uncertain);
      await esperar();
      expect(calls, 2);
      controller.dispose();
    });
  }
}
