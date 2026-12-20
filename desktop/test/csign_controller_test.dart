import 'package:flutter_test/flutter_test.dart';
import 'package:countersign_desktop/agent/models.dart';
import 'package:countersign_desktop/state/csign_controller.dart';

import 'support/fake_api.dart';

PendingRequest makeRequest(
  String id, {
  String reason = 'Aprobar algo',
  DateTime? expires,
}) {
  return PendingRequest(
    id: id,
    reason: reason,
    requester: 'claude',
    command: const <String>['/usr/bin/true'],
    cwd: '/tmp',
    inputs: const <PendingInput>[],
    expires: expires ?? DateTime.now().toUtc().add(const Duration(minutes: 5)),
  );
}

void main() {
  test('eventos watch mantienen estado, orden y resultado', () {
    final api = FakeAgentApi();
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);

    controller.handleWatchMessage(const WatchConnectedEvent());
    expect(controller.agentOnline, isTrue);

    controller.handleWatchMessage(
      const WatchStatusEvent(
        AgentStatus(vaultOpen: false, remembered: 2, saved: <String>['a', 'b']),
      ),
    );
    expect(controller.remembered, 2);

    final first = makeRequest('uno', reason: 'Primera');
    final second = makeRequest('dos', reason: 'Segunda');
    controller.handleWatchMessage(WatchPendingEvent(first));
    expect(controller.activeRequest?.id, 'uno');
    controller.handleWatchMessage(WatchPendingEvent(second));
    expect(controller.activeRequest?.id, 'dos');
    expect(controller.pendingRequests.map((r) => r.id), <String>['dos', 'uno']);

    // Una actualización de la misma solicitud no cambia su posición.
    controller.handleWatchMessage(
      WatchPendingEvent(makeRequest('uno', reason: 'Primera actualizada')),
    );
    expect(controller.pendingRequests.map((r) => r.id), <String>['dos', 'uno']);
    expect(controller.requestById('uno')?.reason, 'Primera actualizada');

    controller.openRequest('uno');
    expect(controller.activeRequest?.id, 'uno');

    controller.handleWatchMessage(
      const WatchResolvedEvent(id: 'dos', outcome: 'cancelled'),
    );
    expect(controller.pendingRequests.map((r) => r.id), <String>['uno']);
    expect(controller.outcomeFor('dos'), 'cancelled');
    expect(controller.requestById('dos')?.reason, 'Segunda');

    // El primer resultado gana; ids desconocidos u outcomes inválidos se ignoran.
    controller.handleWatchMessage(
      const WatchResolvedEvent(id: 'dos', outcome: 'approved'),
    );
    controller.handleWatchMessage(
      const WatchResolvedEvent(id: 'fantasma', outcome: 'approved'),
    );
    controller.handleWatchMessage(
      const WatchResolvedEvent(id: 'uno', outcome: 'raro'),
    );
    expect(controller.outcomeFor('dos'), 'cancelled');
    expect(controller.outcomeFor('fantasma'), isNull);
    expect(controller.outcomeFor('uno'), isNull);

    controller.closeRequest();
    expect(controller.activeRequest, isNull);

    controller.handleWatchMessage(const WatchDisconnectedEvent());
    expect(controller.agentOnline, isFalse);
    // Al caerse el agente se cierra la bóveda y se olvida lo recordado.
    expect(controller.vaultOpen, isFalse);
    expect(controller.remembered, 0);
  });

  test(
    'un reenvío de la misma solicitud no la trae al frente ni cambia la activa',
    () {
      final api = FakeAgentApi();
      final arrived = <String>[];
      final controller = CsignController(
        api: api,
        onPendingArrived: (r) => arrived.add(r.id),
      );
      addTearDown(controller.dispose);

      controller.handleWatchMessage(WatchPendingEvent(makeRequest('uno')));
      controller.handleWatchMessage(WatchPendingEvent(makeRequest('dos')));
      expect(arrived, <String>['uno', 'dos']);
      expect(controller.activeRequest?.id, 'dos');

      // El agente reenvía 'uno' tras abrir la bóveda: solo se actualiza.
      controller.handleWatchMessage(
        WatchPendingEvent(makeRequest('uno', reason: 'reenviada')),
      );
      expect(arrived, <String>['uno', 'dos']);
      expect(controller.activeRequest?.id, 'dos');
      expect(controller.requestById('uno')?.reason, 'reenviada');
    },
  );

  test('avisa cuando todo terminó en otro lado, no si se decidió aquí', () {
    final api = FakeAgentApi();
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);
    final calls = <String>[];
    controller.onAllResolvedElsewhere = calls.add;

    controller.handleWatchMessage(WatchPendingEvent(makeRequest('uno')));
    controller.handleWatchMessage(WatchPendingEvent(makeRequest('dos')));
    // Queda otra pendiente: todavía no.
    controller.handleWatchMessage(
      const WatchResolvedEvent(id: 'uno', outcome: 'cancelled'),
    );
    expect(calls, isEmpty);
    controller.handleWatchMessage(
      const WatchResolvedEvent(id: 'dos', outcome: 'cancelled'),
    );
    expect(calls, <String>['dos']);

    // Decidida aquí (aprobada o rechazada): la ventana muestra el resultado.
    controller.handleWatchMessage(WatchPendingEvent(makeRequest('tres')));
    controller.handleWatchMessage(
      const WatchResolvedEvent(id: 'tres', outcome: 'approved'),
    );
    controller.handleWatchMessage(WatchPendingEvent(makeRequest('cuatro')));
    controller.handleWatchMessage(
      const WatchResolvedEvent(id: 'cuatro', outcome: 'denied'),
    );
    expect(calls, <String>['dos']);

    // Vencida también cuenta como terminada en otro lado.
    controller.handleWatchMessage(WatchPendingEvent(makeRequest('cinco')));
    controller.handleWatchMessage(
      const WatchResolvedEvent(id: 'cinco', outcome: 'expired'),
    );
    expect(calls, <String>['dos', 'cinco']);
  });

  test('expireLocal marca vencidas las solicitudes que ya pasaron', () {
    final api = FakeAgentApi();
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);
    final expired = makeRequest(
      'vieja',
      expires: DateTime.now().toUtc().subtract(const Duration(seconds: 1)),
    );
    final alive = makeRequest(
      'nueva',
      expires: DateTime.now().toUtc().add(const Duration(minutes: 1)),
    );
    controller.handleWatchMessage(WatchPendingEvent(expired));
    controller.handleWatchMessage(WatchPendingEvent(alive));

    controller.expireLocal();
    expect(controller.outcomeFor('vieja'), 'expired');
    expect(controller.outcomeFor('nueva'), isNull);
    expect(controller.pendingRequests.map((r) => r.id), <String>['nueva']);
  });

  test('bóveda: abrir, bloquear, olvidar y entradas', () async {
    final api = FakeAgentApi();
    api.entries = <VaultEntry>[
      const VaultEntry(name: 'npm-token', type: inputTypeSecret),
    ];
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);

    api.unlockError = const AgentException('wrong_pin');
    await expectLater(
      controller.unlock('000000'),
      throwsA(isA<AgentException>()),
    );
    expect(controller.vaultOpen, isFalse);

    api.unlockError = null;
    api.statusValue = const AgentStatus(
      vaultOpen: false,
      remembered: 1,
      saved: <String>['npm-token'],
    );
    await controller.unlock('123456');
    expect(api.lastPin, '123456');
    expect(controller.vaultOpen, isTrue);
    expect(controller.entries.single.name, 'npm-token');

    await controller.addEntry(
      name: 'nueva',
      type: inputTypeText,
      value: 'dato',
    );
    expect(api.lastName, 'nueva');
    expect(api.lastType, inputTypeText);
    expect(api.lastValue, 'dato');
    expect(controller.entries.any((e) => e.name == 'nueva'), isTrue);

    await controller.removeEntries(['npm-token']);
    expect(api.lastRemoved, ['npm-token']);
    expect(controller.entries.any((e) => e.name == 'npm-token'), isFalse);

    await controller.lock();
    expect(controller.vaultOpen, isFalse);
    expect(controller.entries, isEmpty);

    api.statusValue = const AgentStatus(
      vaultOpen: false,
      remembered: 4,
      saved: <String>['a', 'b', 'c', 'd'],
    );
    await controller.forget();
    expect(controller.remembered, 0);
    expect(controller.status.saved, isEmpty);
  });

  test('createVault abre la bóveda si el agente la dejó cerrada', () async {
    final api = FakeAgentApi();
    api.entries = <VaultEntry>[
      const VaultEntry(name: 'inicial', type: inputTypeText),
    ];
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);

    await controller.createVault('654321');
    expect(api.calls.contains('vault_create'), isTrue);
    expect(api.calls.contains('unlock'), isTrue);
    expect(api.lastPin, '654321');
    expect(controller.vaultOpen, isTrue);
    expect(controller.entries.single.name, 'inicial');
  });

  test('decide envía valores y resuelve; un error no resuelve', () async {
    final api = FakeAgentApi();
    final controller = CsignController(api: api);
    addTearDown(controller.dispose);
    final request = makeRequest('sol');
    controller.handleWatchMessage(WatchPendingEvent(request));

    api.decideError = const AgentException('unavailable');
    await expectLater(
      controller.decide(id: 'sol', approved: true, values: const <String>['']),
      throwsA(isA<AgentException>()),
    );
    expect(controller.outcomeFor('sol'), isNull);
    expect(controller.pendingRequests, hasLength(1));

    api.decideError = null;
    await controller.decide(
      id: 'sol',
      approved: true,
      values: const <String>[''],
    );
    expect(api.lastDecideId, 'sol');
    expect(api.lastApproved, isTrue);
    expect(api.lastValues, const <String>['']);
    expect(controller.outcomeFor('sol'), 'approved');
    expect(controller.pendingRequests, isEmpty);
  });
}
