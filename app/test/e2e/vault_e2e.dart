// El celular de la prueba conjunta: la lógica y la red son las de la app; solo
// el almacén seguro es de prueba. Lo lanza cli/internal/agent/e2e_test.go.
import 'dart:convert';
import 'dart:io';

import 'package:countersign/protocol/protocol.dart';
import 'package:countersign/services/worker_client.dart';
import 'package:countersign/state/app_controller.dart';
import 'package:countersign/state/stored_state.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_pc.dart';
import '../support/fakes.dart';

void main() {
  test('activa, recibe, comparte y borra en los dos sentidos', () async {
    final url = Platform.environment['CSIGN_E2E_URL']!;
    final security = signingSecurity();
    final json = testStoredPairing().toJson();
    expect(json.values, contains(testWorkerUrl));
    security.storage['csign_state_v1'] = encodeStoredState(
      StoredState(
        pairings: [
          StoredPairing.fromJson({
            for (final MapEntry(:key, :value) in json.entries)
              key: value == testWorkerUrl ? url : value,
          }),
        ],
        answered: AnsweredIds(),
      ),
    );
    final controller = AppController(
      security: security,
      worker: HttpWorkerClient(),
      push: FakePushService(),
      allowLocalHttp: true,
      fcmConfigured: false,
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    StoredPairing pairing() => controller.pairingForMailbox(testMailbox)!;

    Future<void> until(String what, bool Function() ok) async {
      final limit = DateTime.now().add(const Duration(seconds: 40));
      while (!ok()) {
        if (DateTime.now().isAfter(limit)) {
          fail('no pasó que $what');
        }
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await controller.refresh();
      }
    }

    await until('el PC saludara', () => pairing().sync.hasOffer);
    await controller.activateVaultSync(testMailbox);
    await until(
      'llegara lo del PC',
      () => pairing().credentialByName('desde-pc') != null,
    );
    // Llega sellado, sin huella; se abre con la primera huella que haga falta.
    expect(pairing().credentialByName('desde-pc')!.isSealed, isTrue);
    await controller.enableAutoRule(mailbox: testMailbox, name: 'desde-pc');
    expect(pairing().credentialByName('desde-pc')!.isSealed, isFalse);
    expect(
      utf8.decode(
        fakeDecode(
          pairing().credentialByName('desde-pc')!.cipher,
          credentialAad(testMailbox, 'desde-pc'),
        ),
      ),
      'secreto-falso-e2e-PC',
    );

    await controller.addCredential(
      mailbox: testMailbox,
      name: 'desde-celular',
      value: 'secreto-falso-e2e-celular',
    );
    await controller.shareCredentials(
      mailbox: testMailbox,
      names: {'desde-celular'},
    );
    await until(
      'se borrara desde el PC',
      () => pairing().credentialByName('desde-pc') == null,
    );
    expect(pairing().deleted.single.name, 'desde-pc');

    await controller.deleteCredentials(
      mailbox: testMailbox,
      names: {'desde-celular'},
    );
    await until('saliera el borrado', () => pairing().sync.outbox.isEmpty);
    expect(pairing().credentials, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
