import 'dart:async';
import 'dart:convert';

import 'package:countersign/protocol/protocol.dart';
import 'package:countersign/services/push_service.dart';
import 'package:countersign/services/security_service.dart';
import 'package:countersign/services/worker_client.dart';
import 'package:countersign/state/app_controller.dart';
import 'package:countersign/state/stored_state.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_pc.dart';
import 'support/fakes.dart';

void main() {
  late FakePcVault pc;
  late FakeSecurityService security;
  late FakeWorkerClient worker;
  late FakePushService push;
  late FakeClock clock;

  setUp(() async {
    pc = await FakePcVault.create();
    security = signingSecurity();
    worker = FakeWorkerClient();
    push = FakePushService();
    clock = FakeClock(DateTime.fromMillisecondsSinceEpoch(1800000000000));
  });

  Future<AppController> start(
    StoredPairing pairing, {
    List<StoredPairing> others = const <StoredPairing>[],
    bool syncVaults = true,
  }) async {
    security.storage['csign_state_v1'] = encodeStoredState(
      StoredState(pairings: [pairing, ...others], answered: AnsweredIds()),
    );
    final controller = AppController(
      security: security,
      worker: worker,
      push: push,
      clock: clock.call,
      fcmConfigured: false,
      syncVaults: syncVaults,
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    await pumpEventQueue();
    return controller;
  }

  void fromPc(SyncMessage message) =>
      worker.vaultChanges.putIfAbsent(testMailbox, () => []).add(message);

  Future<void> refresh(AppController controller) async {
    await controller.refresh();
    await pumpEventQueue();
  }

  StoredPairing pairingOf(AppController controller) =>
      controller.pairingForMailbox(testMailbox)!;
  List<String> names(AppController controller) =>
      controller.credentialsFor(testMailbox).map((item) => item.name).toList();
  List<String> waiting(AppController controller) =>
      pairingOf(controller).sync.pending.map((op) => op.name).toList();
  String valueOf(AppController controller, String name) {
    final item = pairingOf(controller).credentialByName(name)!;
    return utf8.decode(
      fakeDecode(item.cipher, credentialAad(testMailbox, name)),
    );
  }

  Matcher fails(String code) => throwsA(
    isA<CredentialException>().having((error) => error.code, 'code', code),
  );

  /// Lo que quedaría al reiniciar la app.
  StoredPairing stored() => StoredState.decode(
    security.storage['csign_state_v1']!,
    nowSeconds: 1800000000,
  ).pairings.first;

  group('activación', () {
    test('el saludo solo ofrece; la huella fija la clave y responde', () async {
      fromPc(await pc.greeting());
      final controller = await start(testStoredPairing());
      expect(controller.vaultNews.single.offer, isTrue);
      expect(controller.vaultNews.single.changedVault, isFalse);
      expect(pairingOf(controller).sync.active, isFalse);
      expect(security.authorizeCalls, 0);

      await controller.activateVaultSync(testMailbox);
      await pumpEventQueue();
      expect(controller.vaultNews, isEmpty);
      final batch = await pc.open(worker.syncSent.single);
      expect(batch.signed, isTrue);
      expect(batch.to, pc.key.publicKey);
      expect(b64Encode(batch.key), pairingOf(controller).sync.phoneKey);
      expect(stored().sync.pcKey, b64Encode(pc.key.publicKey));
      expect(stored().sync.outbox, isEmpty);
      // La clave privada queda bajo la llave de huella, nunca en claro.
      final own = fakeDecode(
        stored().sync.phoneKeyCipher,
        syncKeyAad(testMailbox),
      );
      expect(
        security.storage['csign_state_v1'],
        isNot(contains(b64Encode(own))),
      );
    });

    test('cancelar la huella no fija nada', () async {
      fromPc(await pc.greeting());
      final controller = await start(testStoredPairing());
      security.onAuthorize = (_) async =>
          const AuthOutcome.failure('cancelled');
      await expectLater(
        controller.activateVaultSync(testMailbox),
        fails('cancelled'),
      );
      expect(pairingOf(controller).sync.active, isFalse);
      expect(worker.syncSent, isEmpty);
    });

    test('si no se puede firmar o guardar, tampoco', () async {
      fromPc(await pc.greeting());
      final controller = await start(testStoredPairing());
      security.failWrite = true;
      await expectLater(
        controller.activateVaultSync(testMailbox),
        fails('secureStore'),
      );
      security.failWrite = false;
      security.onComplete = (_) async => const SignOutcome.failure('locked');
      await expectLater(
        controller.activateVaultSync(testMailbox),
        fails('locked'),
      );
      await pumpEventQueue();
      expect(pairingOf(controller).sync.active, isFalse);
      expect(worker.syncSent, isEmpty);
    });

    test('«Ahora no» deja de avisar y se puede activar después', () async {
      fromPc(await pc.greeting());
      final controller = await start(testStoredPairing());
      await controller.dismissVaultOffer(testMailbox);
      expect(controller.vaultNews, isEmpty);
      await controller.activateVaultSync(testMailbox);
      expect(pairingOf(controller).sync.active, isTrue);
    });

    test(
      'otra bóveda avisa, no recibe nada y no hereda lo compartido',
      () async {
        final pairing = await pc.activePairing(
          credentials: [testCredential('npm', share: CredentialShare.shared)],
        );
        final controller = await start(pairing);
        final other = await FakePcVault.create();
        other.phoneKey = pc.phoneKey;
        fromPc(await other.send(const [SyncChange.delete('npm')]));
        await refresh(controller);
        expect(controller.vaultNews.single.changedVault, isTrue);
        expect(names(controller), ['npm']);

        await controller.activateVaultSync(testMailbox);
        await pumpEventQueue();
        expect((await other.open(worker.syncSent.single)).ops, isEmpty);
        expect(pairingOf(controller).credentials.single.isShared, isFalse);
      },
    );
  });

  group('del PC al celular', () {
    test('espera la huella y guarda lo aceptado', () async {
      final controller = await start(
        await pc.activePairing(credentials: [testCredential('mia')]),
      );
      fromPc(
        await pc.send(const [
          SyncChange.set('npm', inputTypeSecret, 'uno'),
          SyncChange.set('usuario', inputTypeText, 'ñandú'),
        ]),
      );
      await refresh(controller);
      expect(waiting(controller), ['npm', 'usuario']);
      expect(names(controller), ['mia']);
      expect(security.confirmCalls, 0);
      expect(security.storage['csign_state_v1'], isNot(contains('ñandú')));

      await controller.resolveIncoming(
        mailbox: testMailbox,
        shown: {'npm', 'usuario'},
        accepted: {'npm'},
      );
      expect(security.confirmCalls, 1);
      expect(names(controller), ['mia', 'npm']);
      expect(valueOf(controller, 'npm'), 'uno');
      expect(
        pairingOf(controller).credentialByName('npm')!.share,
        CredentialShare.shared,
      );
      expect(waiting(controller), isEmpty);
      expect(stored().sync.incoming, isEmpty);
    });

    test('descartar no pide huella', () async {
      final controller = await start(await pc.activePairing());
      fromPc(await pc.set('npm', 'uno'));
      await refresh(controller);
      await controller.resolveIncoming(
        mailbox: testMailbox,
        shown: {'npm'},
        accepted: const {},
      );
      expect(security.confirmCalls, 0);
      expect(controller.vaultNews, isEmpty);
      expect(names(controller), isEmpty);
    });

    test('el valor más nuevo gana y un borrado cancela la espera', () async {
      final controller = await start(await pc.activePairing());
      fromPc(
        await pc.send(const [
          SyncChange.set('npm', inputTypeSecret, 'viejo'),
          SyncChange.set('aws', inputTypeSecret, 'clave'),
        ]),
      );
      fromPc(await pc.set('npm', 'nuevo'));
      fromPc(await pc.send(const [SyncChange.delete('aws')]));
      await refresh(controller);
      expect(waiting(controller), ['npm']);
      await controller.resolveIncoming(
        mailbox: testMailbox,
        shown: {'npm'},
        accepted: {'npm'},
      );
      expect(valueOf(controller, 'npm'), 'nuevo');
    });

    test(
      'lo que cambia con la huella abierta no se guarda ni se pierde',
      () async {
        final controller = await start(await pc.activePairing());
        fromPc(await pc.set('npm', 'viejo'));
        await refresh(controller);
        final newer = await pc.set('npm', 'nuevo');
        security.onConfirmBiometric = (_) async {
          push.syncController.add(
            SyncPush(mailbox: testMailbox, message: newer),
          );
          await pumpEventQueue();
          return const AuthOutcome.success();
        };
        await controller.resolveIncoming(
          mailbox: testMailbox,
          shown: {'npm'},
          accepted: {'npm'},
        );
        expect(names(controller), isEmpty);
        expect(waiting(controller), ['npm']);
      },
    );

    test('reemplazar quita la regla automática y su clave', () async {
      final rule = AutoRule(
        expiresAt: null,
        cipher: fakeEncode(utf8Bytes('x'), autoRuleAad(testMailbox, 'npm')),
      );
      final controller = await start(
        await pc.activePairing(
          credentials: [testCredential('npm', autoRule: rule)],
        ),
      );
      fromPc(await pc.set('npm', 'otro'));
      await refresh(controller);
      await controller.resolveIncoming(
        mailbox: testMailbox,
        shown: {'npm'},
        accepted: {'npm'},
      );
      expect(controller.autoRuleFor(testMailbox, 'npm'), isNull);
      expect(security.deletedAutoKeyMailboxes, [testMailbox]);
    });

    test('un borrado solo alcanza a las compartidas y se recupera', () async {
      final controller = await start(
        await pc.activePairing(
          credentials: [
            testCredential('mia'),
            testCredential('npm', share: CredentialShare.shared),
          ],
        ),
      );
      fromPc(
        await pc.send(const [
          SyncChange.delete('mia'),
          SyncChange.delete('npm'),
        ]),
      );
      await refresh(controller);
      expect(names(controller), ['mia']);
      expect(controller.vaultNews.single.deleted.single.name, 'npm');

      await controller.markDeletedSeen(testMailbox);
      expect(controller.vaultNews, isEmpty);
      await controller.restoreDeleted(mailbox: testMailbox, name: 'npm');
      expect(valueOf(controller, 'npm'), 'valor');
      expect(pairingOf(controller).credentialByName('npm')!.isShared, isFalse);
      expect(pairingOf(controller).deleted, isEmpty);
    });

    test('la papelera se vacía a los 30 días', () async {
      final controller = await start(
        await pc.activePairing(
          deleted: [
            DeletedCredential(
              name: 'npm',
              cipher: 'x',
              type: inputTypeSecret,
              deletedAt: 1800000000,
            ),
          ],
        ),
      );
      clock.advance(const Duration(days: 29));
      await refresh(controller);
      expect(pairingOf(controller).deleted, hasLength(1));
      clock.advance(const Duration(days: 1));
      await refresh(controller);
      expect(pairingOf(controller).deleted, isEmpty);
    });

    test(
      'ignora repetidos, ajenos, alterados y los cifrados a otra clave',
      () async {
        final controller = await start(await pc.activePairing());
        final good = await pc.set('npm', 'uno');
        fromPc(good);
        await refresh(controller);
        await controller.resolveIncoming(
          mailbox: testMailbox,
          shown: {'npm'},
          accepted: const {},
        );
        for (final message in [
          good,
          SyncMessage(seq: good.seq + 50, nonce: good.nonce, box: good.box),
          await pc.send(const [
            SyncChange.set('aws', inputTypeSecret, 'x'),
          ], to: (await newSyncKeyPair()).publicKey),
        ]) {
          push.syncController.add(
            SyncPush(mailbox: testMailbox, message: message),
          );
          await pumpEventQueue();
        }
        expect(waiting(controller), isEmpty);
        // Un mensaje sin verificar no mueve el orden: el siguiente bueno entra.
        fromPc(await pc.set('aws', 'dos'));
        await refresh(controller);
        expect(waiting(controller), ['aws']);
      },
    );
  });

  group('llamadas al Worker', () {
    test('recibir no agrega ninguna: viene con las solicitudes', () async {
      final controller = await start(await pc.activePairing());
      final message = await pc.set('npm', 'uno');
      fromPc(message);
      await refresh(controller);
      await refresh(controller);
      expect(worker.syncCalls, 0);
      expect(worker.syncAcks, [0, 0, message.seq]);
    });

    test('un aviso con el cambio adentro tampoco', () async {
      final controller = await start(await pc.activePairing());
      final calls = worker.getRequestsCalls;
      push.syncController.add(
        SyncPush(mailbox: testMailbox, message: await pc.set('npm', 'uno')),
      );
      await pumpEventQueue();
      expect(waiting(controller), ['npm']);
      expect(worker.syncCalls, 0);
      expect(worker.getRequestsCalls, calls);
    });

    test('un aviso vacío los pide', () async {
      final controller = await start(await pc.activePairing());
      fromPc(await pc.set('npm', 'uno'));
      push.syncController.add(const SyncPush(mailbox: testMailbox));
      await pumpEventQueue();
      expect(waiting(controller), ['npm']);
      expect(worker.syncCalls, 1);
    });

    test('no confirma lo que no pudo guardar', () async {
      final controller = await start(await pc.activePairing());
      fromPc(await pc.set('npm', 'uno'));
      security.failWrite = true;
      await refresh(controller);
      expect(waiting(controller), isEmpty);
      security.failWrite = false;
      await refresh(controller);
      expect(worker.syncAcks, [0, 0, 0]);
      expect(waiting(controller), ['npm']);
    });

    test('no confirma mientras no termine de guardar', () async {
      final controller = await start(await pc.activePairing());
      final message = await pc.set('npm', 'uno');
      final gate = Completer<void>();
      var writes = 0;
      security.onWrite = () async {
        if (writes++ == 0) {
          await gate.future;
          throw const SecurityException('secureStore');
        }
      };
      push.syncController.add(SyncPush(mailbox: testMailbox, message: message));
      await pumpEventQueue();
      expect(writes, 1);
      fromPc(message);
      final refreshing = controller.refresh();
      await pumpEventQueue();
      expect(worker.syncAcks, [0]); // solo la consulta del arranque
      gate.complete();
      await refreshing;
      await pumpEventQueue();
      expect(worker.syncAcks, [0, 0]);
      expect(waiting(controller), ['npm']);
      expect(stored().sync.ack, message.seq);
    });

    test('un guardado que falla no deshace otro que sí se guardó', () async {
      final controller = await start(
        await pc.activePairing(credentials: [testCredential('a')]),
      );
      final message = await pc.set('npm', 'uno');
      final gate = Completer<void>();
      var writes = 0;
      security.onWrite = () async {
        if (writes++ == 0) {
          await gate.future;
          throw const SecurityException('secureStore');
        }
      };
      final deleting = expectLater(
        controller.deleteCredential(mailbox: testMailbox, name: 'a'),
        fails('secureStore'),
      );
      await pumpEventQueue();
      push.syncController.add(SyncPush(mailbox: testMailbox, message: message));
      await pumpEventQueue();
      gate.complete();
      await deleting;
      await pumpEventQueue();
      expect(names(controller), ['a']);
      expect(waiting(controller), ['npm']);
      expect(stored().sync.ack, message.seq);
    });

    test('el proceso de fondo no pisa lo que guardó la app', () async {
      final pairing = await pc.activePairing(
        credentials: [testCredential('npm')],
      );
      worker.fallbackEnvelopes.add(await testEnvelope());
      final background = await start(pairing, syncVaults: false);
      final saved = pairing.copyWith(
        credentials: [testCredential('npm', value: 'nuevo')],
        sync: pairing.sync.copyWith(ack: 77, seq: 88),
      );
      security.storage['csign_state_v1'] = encodeStoredState(
        StoredState(pairings: [saved], answered: AnsweredIds()),
      );
      await background.deny(request: background.pending.single);
      await pumpEventQueue();
      expect(stored().sync.ack, 77);
      expect(stored().sync.seq, 88);
      expect(
        stored().credentials.single.cipher,
        saved.credentials.single.cipher,
      );
    });

    test('un envío rechazado se reintenta cada vez más espaciado', () async {
      final controller = await start(
        await pc.activePairing(
          credentials: [testCredential('a', share: CredentialShare.shared)],
        ),
      );
      worker.syncError = const WorkerException(
        WorkerErrorKind.server,
        statusCode: 429,
      );
      await controller.deleteCredential(mailbox: testMailbox, name: 'a');
      await pumpEventQueue();
      expect(worker.syncCalls, 1);
      Future<void> after(int seconds) async {
        clock.advance(Duration(seconds: seconds));
        await refresh(controller);
      }

      await after(4);
      expect(worker.syncCalls, 1);
      await after(27);
      expect(worker.syncCalls, 2);
      await after(31);
      expect(worker.syncCalls, 2);
      worker.syncError = null;
      await after(31);
      expect(worker.syncCalls, 3);
      expect(pairingOf(controller).sync.outbox, isEmpty);
    });

    test('el proceso de fondo no recoge ni confirma', () async {
      final pairing = await pc.activePairing();
      fromPc(await pc.set('npm', 'uno'));
      final controller = await start(pairing, syncVaults: false);
      expect(worker.syncAcks, [null]);
      expect(waiting(controller), isEmpty);
    });

    test(
      'una página grande pide la siguiente, sin quedarse en bucle',
      () async {
        final controller = await start(await pc.activePairing());
        fromPc(await pc.set('npm', 'x' * 12000));
        await refresh(controller);
        expect(waiting(controller), ['npm']);
        expect(worker.syncCalls, 1);
      },
    );
  });

  group('del celular al PC', () {
    test('marcar una la manda con huella', () async {
      final controller = await start(
        await pc.activePairing(credentials: [testCredential('npm')]),
      );
      await controller.shareCredentials(mailbox: testMailbox, names: {'npm'});
      await pumpEventQueue();
      expect(security.authorizeCalls, 1);
      expect(await pc.values(worker.syncSent.single), {'npm': 'valor'});
      expect(
        pairingOf(controller).credentials.single.share,
        CredentialShare.shared,
      );
      expect(pairingOf(controller).sync.outbox, isEmpty);
    });

    test('sin sincronización activa no se manda nada', () async {
      final controller = await start(
        testStoredPairing(credentials: [testCredential('npm')]),
      );
      await expectLater(
        controller.shareCredentials(mailbox: testMailbox, names: {'npm'}),
        fails('syncInactive'),
      );
      expect(security.cancelCalls, 1);
      expect(worker.syncSent, isEmpty);
    });

    test('no pisa una que el PC mandó y nadie vio', () async {
      final controller = await start(
        await pc.activePairing(credentials: [testCredential('npm')]),
      );
      fromPc(await pc.set('npm', 'del pc'));
      await refresh(controller);
      await expectLater(
        controller.shareCredentials(mailbox: testMailbox, names: {'npm'}),
        fails('incomingConflict'),
      );
      expect(waiting(controller), ['npm']);
    });

    test('ningún cambio de una compartida pisa el valor que espera', () async {
      final controller = await start(
        await pc.activePairing(
          credentials: [testCredential('npm', share: CredentialShare.shared)],
        ),
      );
      fromPc(await pc.set('npm', 'del pc'));
      fromPc(await pc.set('otra', 'del pc'));
      await refresh(controller);
      for (final change in <Future<void> Function()>[
        () => controller.replaceCredential(
          mailbox: testMailbox,
          name: 'npm',
          value: 'nuevo',
        ),
        () => controller.renameCredential(
          mailbox: testMailbox,
          oldName: 'npm',
          newName: 'npm-2',
        ),
      ]) {
        await expectLater(change(), fails('incomingConflict'));
      }
      expect(security.authorizeCalls, 0);
      expect(waiting(controller), ['npm', 'otra']);
      expect(names(controller), ['npm']);
    });

    test('cambiar el tipo tampoco pisa el valor que espera', () async {
      final controller = await start(
        await pc.activePairing(
          credentials: [
            testCredential(
              'npm',
              share: CredentialShare.shared,
            ).copyWith(type: inputTypeText),
          ],
        ),
      );
      fromPc(await pc.set('npm', 'del pc'));
      await refresh(controller);
      await expectLater(
        controller.setCredentialType(
          mailbox: testMailbox,
          name: 'npm',
          type: inputTypeSecret,
        ),
        fails('incomingConflict'),
      );
      expect(waiting(controller), ['npm']);
    });

    test('si llega otro valor con la huella abierta, no lo pisa', () async {
      final controller = await start(
        await pc.activePairing(credentials: [testCredential('npm')]),
      );
      fromPc(await pc.set('npm', 'del pc'));
      final sign = security.onComplete!;
      security.onComplete = (data) async {
        await controller.refresh();
        return sign(data);
      };
      await expectLater(
        controller.shareCredentials(mailbox: testMailbox, names: {'npm'}),
        fails('incomingConflict'),
      );
      await pumpEventQueue();
      expect(waiting(controller), ['npm']);
      expect(worker.syncSent, isEmpty);
      expect(pairingOf(controller).credentials.single.isShared, isFalse);
    });

    test('dice hasta dónde había visto los cambios del PC', () async {
      final controller = await start(
        await pc.activePairing(
          credentials: [
            testCredential('npm'),
            testCredential('vieja', share: CredentialShare.shared),
          ],
        ),
      );
      final last = await pc.set('otra', 'del pc');
      fromPc(last);
      await refresh(controller);
      await controller.shareCredentials(mailbox: testMailbox, names: {'npm'});
      await pumpEventQueue();
      await controller.deleteCredential(mailbox: testMailbox, name: 'vieja');
      await pumpEventQueue();
      expect(worker.syncSent, hasLength(2));
      for (final message in worker.syncSent) {
        expect((await pc.open(message)).seen, last.seq);
      }
    });

    test('descartar la del PC deja la propia como desactualizada', () async {
      final controller = await start(
        await pc.activePairing(
          credentials: [testCredential('npm', share: CredentialShare.shared)],
        ),
      );
      fromPc(await pc.set('npm', 'del pc'));
      await refresh(controller);
      await controller.resolveIncoming(
        mailbox: testMailbox,
        shown: {'npm'},
        accepted: const {},
      );
      final item = pairingOf(controller).credentials.single;
      expect(item.share, CredentialShare.outdated);
      expect(valueOf(controller, 'npm'), 'valor');
    });

    test('no abre dos huellas a la vez', () async {
      final controller = await start(
        await pc.activePairing(credentials: [testCredential('npm')]),
      );
      fromPc(await pc.set('otra', 'del pc'));
      await refresh(controller);
      final sign = security.onComplete!;
      security.onComplete = (data) async {
        await expectLater(
          controller.resolveIncoming(
            mailbox: testMailbox,
            shown: {'otra'},
            accepted: {'otra'},
          ),
          fails('error'),
        );
        return sign(data);
      };
      await controller.shareCredentials(mailbox: testMailbox, names: {'npm'});
      expect(waiting(controller), ['otra']);
    });

    test('reemplazar, renombrar y cambiar el tipo llegan al PC', () async {
      final controller = await start(
        await pc.activePairing(
          credentials: [testCredential('npm', share: CredentialShare.shared)],
        ),
      );
      await controller.replaceCredential(
        mailbox: testMailbox,
        name: 'npm',
        value: 'nuevo',
        type: inputTypeText,
      );
      await controller.setCredentialType(
        mailbox: testMailbox,
        name: 'npm',
        type: inputTypeSecret,
      );
      await controller.renameCredential(
        mailbox: testMailbox,
        oldName: 'npm',
        newName: 'npm-2',
      );
      await pumpEventQueue();
      expect(security.authorizeCalls, 3);
      final batches = [for (final m in worker.syncSent) await pc.open(m)];
      expect(
        [
          for (final b in batches)
            b.ops.map((op) => '${op.op} ${op.name} ${op.type}').toList(),
        ],
        [
          ['set npm text'],
          ['set npm secret'],
          ['delete npm ', 'set npm-2 secret'],
        ],
      );
      for (final message in worker.syncSent) {
        expect((await pc.values(message)).values, ['nuevo']);
      }
      expect(valueOf(controller, 'npm-2'), 'nuevo');
      expect(
        pairingOf(controller).credentials.single.share,
        CredentialShare.shared,
      );
    });

    test('las que no se comparten no salen del celular', () async {
      final controller = await start(
        await pc.activePairing(credentials: [testCredential('npm')]),
      );
      await controller.replaceCredential(
        mailbox: testMailbox,
        name: 'npm',
        value: 'nuevo',
      );
      await controller.deleteCredential(mailbox: testMailbox, name: 'npm');
      await pumpEventQueue();
      expect(worker.syncCalls, 0);
    });

    test(
      'guardar una nueva al responder la deja desactualizada en el PC',
      () async {
        worker.fallbackEnvelopes.add(await testEnvelope());
        final controller = await start(
          await pc.activePairing(
            credentials: [
              testCredential('npm-publicar', share: CredentialShare.shared),
            ],
          ),
        );
        final result = await controller.approve(
          request: controller.pending.single,
          choices: [ApprovalInputChoice.typed(utf8Bytes('rotada'), save: true)],
        );
        expect(result.outcome, SubmitOutcome.sent);
        final item = pairingOf(controller).credentials.single;
        expect(item.share, CredentialShare.outdated);
        expect(worker.syncSent, isEmpty);

        await controller.shareCredentials(
          mailbox: testMailbox,
          names: {item.name},
        );
        await pumpEventQueue();
        expect(
          (await pc.values(worker.syncSent.single))['npm-publicar'],
          'rotada',
        );
      },
    );
  });

  group('borrar', () {
    test(
      'un lote se confirma una vez y solo propaga las compartidas',
      () async {
        final controller = await start(
          await pc.activePairing(
            credentials: [
              testCredential('a', share: CredentialShare.shared),
              testCredential('b', share: CredentialShare.outdated),
              testCredential('c'),
              testCredential('d', share: CredentialShare.shared),
            ],
          ),
        );
        await controller.deleteCredentials(
          mailbox: testMailbox,
          names: {'a', 'b', 'c'},
        );
        await pumpEventQueue();
        expect(names(controller), ['d']);
        final batch = await pc.open(worker.syncSent.single);
        expect(batch.signed, isFalse);
        expect(batch.ops.map((op) => op.name), ['a', 'b']);
        expect(b64Encode(batch.key), pairingOf(controller).sync.phoneKey);
        expect(security.authorizeCalls, 0);
      },
    );

    test('en los demás PC solo si se pide', () async {
      const otherMailbox = 'AAECAwQFBgcICQoLDA0ODw';
      final other = StoredPairing(
        mailbox: otherMailbox,
        workerUrl: testWorkerUrl,
        pcName: 'otro pc',
        pcSigPub: testPcPub,
        root: testRoot,
        credentials: [testCredential('npm'), testCredential('aws')],
      );
      final controller = await start(
        await pc.activePairing(
          credentials: [testCredential('npm'), testCredential('aws')],
        ),
        others: [other],
      );
      expect(
        controller.otherPairingsWith(testMailbox, {'npm'}).single.pcName,
        'otro pc',
      );
      await controller.deleteCredentials(mailbox: testMailbox, names: {'npm'});
      expect(controller.hasCredential(otherMailbox, 'npm'), isTrue);
      await controller.deleteCredentials(
        mailbox: testMailbox,
        names: {'aws'},
        everywhere: true,
      );
      expect(controller.hasCredential(otherMailbox, 'aws'), isFalse);
      expect(names(controller), isEmpty);
    });

    test(
      'sin conexión queda en cola, sobrevive al reinicio y sale una vez',
      () async {
        final controller = await start(
          await pc.activePairing(
            credentials: [testCredential('a', share: CredentialShare.shared)],
          ),
        );
        worker.offline = true;
        await controller.deleteCredential(mailbox: testMailbox, name: 'a');
        await pumpEventQueue();
        expect(stored().sync.outbox, hasLength(1));
        worker.offline = false;
        await refresh(controller);
        expect(worker.syncSent, hasLength(1));
        expect(stored().sync.outbox, isEmpty);
        await refresh(controller);
        expect(worker.syncSent, hasLength(1));
      },
    );

    test(
      'un 409 significa que ya había llegado; otros errores se reintentan',
      () async {
        final controller = await start(
          await pc.activePairing(
            credentials: [
              testCredential('a', share: CredentialShare.shared),
              testCredential('b', share: CredentialShare.shared),
            ],
          ),
        );
        worker.syncError = const WorkerException(
          WorkerErrorKind.server,
          statusCode: 429,
        );
        await controller.deleteCredential(mailbox: testMailbox, name: 'a');
        await pumpEventQueue();
        expect(pairingOf(controller).sync.outbox, hasLength(1));
        worker.syncError = const WorkerException(
          WorkerErrorKind.conflict,
          statusCode: 409,
        );
        clock.advance(const Duration(seconds: 30));
        await refresh(controller);
        expect(pairingOf(controller).sync.outbox, isEmpty);
      },
    );

    test('quitar del PC la deja en el celular', () async {
      final controller = await start(
        await pc.activePairing(
          credentials: [testCredential('a', share: CredentialShare.shared)],
        ),
      );
      fromPc(await pc.set('a', 'del pc'));
      await refresh(controller);
      await controller.unshareCredential(mailbox: testMailbox, name: 'a');
      await pumpEventQueue();
      expect(waiting(controller), isEmpty);
      expect(names(controller), ['a']);
      expect(pairingOf(controller).credentials.single.isShared, isFalse);
      expect((await pc.open(worker.syncSent.single)).ops.single.op, syncDelete);
    });
  });

  group('guardado', () {
    test('un estado anterior a la sincronización se lee igual', () {
      final json = testStoredPairing(
        credentials: [testCredential('npm')],
      ).toJson()..remove('sync');
      final pairing = StoredPairing.fromJson(json);
      expect(pairing.sync.active, isFalse);
      expect(pairing.deleted, isEmpty);
      expect(pairing.credentials.single.isShared, isFalse);
    });

    test('ida y vuelta completa, y rechazo de lo inválido', () async {
      final message = await (await FakePcVault.create()).greeting();
      final pairing = (await pc.activePairing(
        credentials: [testCredential('a', share: CredentialShare.outdated)],
        deleted: [
          const DeletedCredential(
            name: 'b',
            cipher: 'x',
            type: inputTypeText,
            deletedAt: 5,
            seen: true,
          ),
        ],
      ));
      final full = pairing.copyWith(
        sync: pairing.sync.copyWith(
          offeredKey: pairing.sync.pcKey,
          offerDismissed: true,
          seq: 7,
          ack: 8,
          outbox: [message],
          incoming: [
            IncomingSync(
              message: message,
              pending: const [SyncOp.set('c', inputTypeText)],
            ),
          ],
        ),
      );
      final json = jsonEncode(full.toJson());
      expect(
        jsonEncode(
          StoredPairing.fromJson(jsonDecode(json) as Map<String, dynamic>)
              .toJson(),
        ),
        json,
      );
      for (final bad in {
        'pcKey': 'AAAA',
        'phoneKey': '',
        'seq': -1,
        'ack': '1',
        'outbox': [1],
        'incoming': [<String, Object>{}],
      }.entries) {
        final map = jsonDecode(json) as Map<String, dynamic>;
        (map['sync'] as Map<String, dynamic>)[bad.key] = bad.value;
        expect(
          () => StoredPairing.fromJson(map),
          throwsA(isA<ProtocolException>()),
          reason: bad.key,
        );
      }
    });
  });

  test('el aviso de FCM se lee sin confiar en él', () async {
    final message = await pc.greeting();
    Map<String, dynamic> data(String sync) => {'m': testMailbox, 'sync': sync};
    final full = syncPushFromData(data(jsonEncode(message.toJson())))!;
    expect(full.message!.box, message.box);
    expect(syncPushFromData(data(''))!.message, isNull);
    expect(syncPushFromData(data('{"seq":"x"}'))!.message, isNull);
    expect(syncPushFromData({'m': testMailbox, 'id': 'x'}), isNull);
    expect(syncPushFromData({'sync': ''}), isNull);
    expect(pushTargetFromData(data('')), isNull);
    expect(decodeSyncPayload(encodeSyncPayload(testMailbox)), testMailbox);
    expect(decodeSyncPayload('{"m":"a","id":"b"}'), isNull);
  });
}
