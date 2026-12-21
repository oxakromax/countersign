import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:countersign/l10n/l10n.dart';
import 'package:countersign/protocol/protocol.dart';
import 'package:countersign/services/security_service.dart';
import 'package:countersign/services/worker_client.dart';
import 'package:countersign/state/app_controller.dart';
import 'package:countersign/state/stored_state.dart';
import 'package:countersign/ui/pair_screen.dart';
import 'package:countersign/ui/request_screen.dart';
import 'package:countersign/ui/shell.dart';
import 'package:countersign/ui/state_load_views.dart';
import 'package:countersign/ui/update_widgets.dart';
import 'package:countersign/ui/common.dart';
import 'package:countersign/state/update_controller.dart';
import 'package:countersign/ui/theme.dart';
import 'package:countersign/ui/vault_screen.dart';

import 'support/fake_pc.dart';
import 'update_test.dart' show Harness, manifest;
import 'support/fakes.dart';

const int baseNow = 1800000000;

DateTime clockFrom(int seconds) =>
    DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);

Future<void> loadAppFonts() async {
  final roboto = FontLoader('Roboto')
    ..addFont(rootBundle.load('assets/fonts/Roboto-Regular.ttf'))
    ..addFont(rootBundle.load('assets/fonts/Roboto-Medium.ttf'))
    ..addFont(rootBundle.load('assets/fonts/Roboto-Bold.ttf'));
  await roboto.load();
  final mono = FontLoader('RobotoMono')
    ..addFont(rootBundle.load('assets/fonts/RobotoMono-Regular.ttf'))
    ..addFont(rootBundle.load('assets/fonts/RobotoMono-Bold.ttf'));
  await mono.load();
  final icons = FontLoader('MaterialIcons');
  var iconsLoaded = false;
  try {
    icons.addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
    await icons.load();
    iconsLoaded = true;
  } catch (_) {
    // Se intenta desde el SDK local de Flutter.
  }
  if (!iconsLoaded) {
    final root = Platform.environment['FLUTTER_ROOT'];
    if (root != null) {
      final file = File(
        '$root/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
      );
      if (file.existsSync()) {
        final bytes = file.readAsBytesSync();
        final loader = FontLoader('MaterialIcons')
          ..addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
        await loader.load();
      }
    }
  }
}

class GoldenHarness {
  GoldenHarness({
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

Future<GoldenHarness> makeHarness({
  List<StoredPairing>? pairings,
  List<PendingPairing>? pendingPairings,
  List<StoredPendingResponse>? pendingResponses,
  AnsweredIds? answered,
  bool preload = true,
  int nowSeconds = baseNow,
  List<RequestEnvelope>? envelopes,
  bool failRead = false,
  String? rawState,
  Duration retryBaseDelay = const Duration(seconds: 2),
  Duration retryMaxDelay = const Duration(seconds: 30),
}) async {
  final security = FakeSecurityService()..failRead = failRead;
  final worker = FakeWorkerClient();
  final push = FakePushService();
  final clock = FakeClock(clockFrom(nowSeconds));
  if (rawState != null) {
    security.storage['csign_state_v1'] = rawState;
  } else if (preload) {
    security.storage['csign_state_v1'] = encodeStoredState(
      StoredState(
        pairings: pairings ?? <StoredPairing>[testStoredPairing()],
        pendingPairings: pendingPairings,
        pendingResponses: pendingResponses,
        answered: answered ?? AnsweredIds(),
      ),
    );
  }
  if (envelopes != null) {
    worker.envelopesByMailbox[testMailbox] = envelopes;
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
    pairingRandom: (length) =>
        Uint8List.fromList(List<int>.generate(length, (i) => 0xd0 + i)),
  );
  await controller.initialize();
  return GoldenHarness(
    security: security,
    worker: worker,
    push: push,
    clock: clock,
    controller: controller,
  );
}

Future<RequestEnvelope> makeEnvelope({required RequestPayload payload}) async {
  final keys = await testKeys();
  return sealRequest(
    keys: keys,
    pcSeed: b64Decode(testPcSeed),
    mailbox: testMailbox,
    payload: payload,
  );
}

StoredCredential credentialFor({
  required String name,
  required String value,
  required int savedAt,
  int? lastUsedAt,
  String? lastUsedProgram,
  List<CredentialPair> pairs = const <CredentialPair>[],
}) {
  return StoredCredential(
    name: name,
    cipher: fakeCipherFor(testMailbox, name, value),
    savedAt: savedAt,
    lastUsedAt: lastUsedAt,
    lastUsedProgram: lastUsedProgram,
    pairs: pairs,
  );
}

void useVectorSigner(FakeSecurityService security) {
  security.onComplete = (data) async =>
      SignOutcome.success(await signWithVectorPhoneKey(data));
}

Future<void> pumpScreen(
  WidgetTester tester,
  Widget home, {
  required Brightness brightness,
  required double textScale,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildCsTheme(brightness),
      locale: const Locale('es'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: home,
    ),
  );
  await tester.pump();
  await tester.pumpAndSettle();
}

Future<void> cleanup(WidgetTester tester, AppController controller) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
  controller.dispose();
}

Future<void> unfocus(WidgetTester tester) async {
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pump();
}

Future<void> scrollAndTap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
  await unfocus(tester);
}

String makeQr({
  String workerUrl = testWorkerUrl,
  String mailbox = testMailbox,
  String commit = testPairingCommit,
}) {
  return testPairingQr(workerUrl: workerUrl, mailbox: mailbox, commit: commit);
}

Future<AppController> pumpScenario(
  WidgetTester tester,
  String scenario, {
  required Brightness brightness,
  required double textScale,
}) async {
  switch (scenario) {
    case 'inicio_vacio':
      final h = await makeHarness(preload: false);
      await pumpScreen(
        tester,
        MainShell(controller: h.controller),
        brightness: brightness,
        textScale: textScale,
      );
      return h.controller;
    case 'inicio_solicitudes':
      final secretPayload = await testPayload(
        requester: 'Claude',
        host: 'oxa-pc',
        reason: 'Publicar la versión 1.2.0',
        command: const ['/usr/bin/npm', 'publish', '--access', 'public'],
        cwd: '/home/ana/proyectos/demo',
        inputs: [testInput(name: 'NPM_TOKEN', label: 'Token de npm')],
        createdAt: baseNow,
        expiresAt: baseNow + 272,
      );
      final approvalPayload = await testPayload(
        requester: 'Claude',
        host: 'oxa-pc',
        reason: '¿Borro la rama feature/vieja?',
        command: const [],
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 68,
      );
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
        envelopes: [
          await makeEnvelope(payload: secretPayload),
          await makeEnvelope(payload: approvalPayload),
        ],
      );
      await pumpScreen(
        tester,
        MainShell(controller: h.controller),
        brightness: brightness,
        textScale: textScale,
      );
      return h.controller;
    case 'solicitud_un_secreto':
      final payload = await testPayload(
        requester: 'Claude',
        host: 'oxa-pc',
        reason: 'Publicar la versión 1.2.0',
        command: const ['/usr/bin/npm', 'publish', '--access', 'public'],
        cwd: '/home/ana/proyectos/demo',
        inputs: [
          testInput(
            name: 'NPM_TOKEN',
            label: 'Token de npm',
            saved: 'npm-publicar',
          ),
        ],
        createdAt: baseNow,
        expiresAt: baseNow + 272,
      );
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpScreen(
        tester,
        RequestScreen(
          controller: h.controller,
          request: h.controller.pending.single,
        ),
        brightness: brightness,
        textScale: textScale,
      );
      if (textScale < 1.5) {
        await tester.enterText(
          find.byKey(const ValueKey('input-field-NPM_TOKEN')),
          'valor-falso',
        );
        await unfocus(tester);
        await tester.pumpAndSettle();
      }
      return h.controller;
    case 'solicitud_tres_campos':
      final payload = await testPayload(
        requester: 'Claude',
        host: 'oxa-pc',
        reason: 'Subir el respaldo a S3',
        command: const [
          '/usr/bin/aws',
          's3',
          'sync',
          './respaldo',
          's3://demo-respaldo',
        ],
        cwd: '/home/ana/demo',
        inputs: [
          testInput(
            name: 'AWS_SECRET',
            label: 'Clave de AWS',
            saved: 'aws-clave',
          ),
          testInput(
            name: 'CIFRADO',
            label: 'Clave de cifrado',
            saved: 'npm-publicar',
          ),
          testInput(
            name: 'REGION',
            label: 'Región',
            type: inputTypeText,
            saved: '',
          ),
        ],
        createdAt: baseNow,
        expiresAt: baseNow + 230,
      );
      final aws = credentialFor(
        name: 'aws-clave',
        value: 'valor-falso-aws',
        savedAt: baseNow - 86400 * 17,
        lastUsedAt: baseNow - 86400 * 3,
        lastUsedProgram: '/usr/bin/aws',
        pairs: const [
          CredentialPair(program: '/usr/bin/aws', field: 'AWS_SECRET'),
        ],
      );
      final h = await makeHarness(
        pairings: [
          testStoredPairing(pcName: 'oxa-pc', credentials: [aws]),
        ],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpScreen(
        tester,
        RequestScreen(
          controller: h.controller,
          request: h.controller.pending.single,
        ),
        brightness: brightness,
        textScale: textScale,
      );
      await tester.enterText(
        find.byKey(const ValueKey('input-field-REGION')),
        'sa-east-1',
      );
      await unfocus(tester);
      await tester.pumpAndSettle();
      return h.controller;
    case 'solicitud_advertencia':
      final payload = await testPayload(
        requester: 'Claude',
        host: 'oxa-pc',
        reason: 'Revisar el paquete publicado',
        command: const [
          '/usr/bin/curl',
          '--variable',
          '%NPM_TOKEN',
          '--expand-header',
          'Authorization: Bearer {{NPM_TOKEN}}',
          'https://registro.example/demo',
        ],
        cwd: '/home/ana/proyectos/demo',
        inputs: [
          testInput(
            name: 'NPM_TOKEN',
            label: 'Token de npm',
            saved: 'npm-publicar',
          ),
        ],
        createdAt: baseNow,
        expiresAt: baseNow + 245,
      );
      final npm = credentialFor(
        name: 'npm-publicar',
        value: 'valor-falso-npm',
        savedAt: baseNow - 86400 * 15,
        lastUsedAt: baseNow - 100,
        lastUsedProgram: '/usr/bin/npm',
        pairs: const [
          CredentialPair(program: '/usr/bin/npm', field: 'NPM_TOKEN'),
        ],
      );
      final h = await makeHarness(
        pairings: [
          testStoredPairing(pcName: 'oxa-pc', credentials: [npm]),
        ],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpScreen(
        tester,
        RequestScreen(
          controller: h.controller,
          request: h.controller.pending.single,
        ),
        brightness: brightness,
        textScale: textScale,
      );
      return h.controller;
    case 'solicitud_aprobacion_simple':
      final payload = await testPayload(
        requester: 'Claude',
        host: 'oxa-pc',
        reason: '¿Borro la rama feature/vieja?',
        command: const [],
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 68,
      );
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpScreen(
        tester,
        RequestScreen(
          controller: h.controller,
          request: h.controller.pending.single,
        ),
        brightness: brightness,
        textScale: textScale,
      );
      return h.controller;
    case 'solicitud_comando_largo':
      final payload = await testPayload(
        requester: 'Claude',
        host: 'oxa-pc',
        reason: 'Limpiar archivos temporales',
        command: const [
          '/usr/bin/find',
          '/home/ana/demo/tmp',
          '-type',
          'f',
          '-name',
          '*.log\u202Egol',
          '-mtime',
          '+30',
          '-not',
          '-path',
          '*/conservar/*',
          '-size',
          '+1M',
          '-print',
          '-delete',
        ],
        cwd: '/home/ana/demo',
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 288,
      );
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpScreen(
        tester,
        RequestScreen(
          controller: h.controller,
          request: h.controller.pending.single,
        ),
        brightness: brightness,
        textScale: textScale,
      );
      return h.controller;
    case 'solicitud_ocho_datos':
      final payload = await testPayload(
        requester: 'Claude',
        host: 'oxa-pc',
        reason: 'Completar los ocho datos',
        command: const ['/usr/bin/tool', 'a\u202Eb'],
        cwd: '/home/ana/demo',
        inputs: [
          for (var i = 0; i < 8; i++)
            testInput(
              name: 'CAMPO_$i',
              label: 'Campo ${'ñ' * 74}',
              type: inputTypeSecret,
              saved: '',
            ),
        ],
        createdAt: baseNow,
        expiresAt: baseNow + 272,
      );
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpScreen(
        tester,
        RequestScreen(
          controller: h.controller,
          request: h.controller.pending.single,
        ),
        brightness: brightness,
        textScale: textScale,
      );
      return h.controller;
    case 'credenciales':
      final h = await makeHarness(
        pairings: [
          testStoredPairing(
            pcName: 'oxa-pc',
            credentials: [
              credentialFor(
                name: 'npm-publicar',
                value: 'valor-falso-1',
                savedAt: baseNow - 86400 * 15,
                lastUsedAt: baseNow - 100,
                lastUsedProgram: '/usr/bin/npm',
                pairs: const [
                  CredentialPair(program: '/usr/bin/npm', field: 'NPM_TOKEN'),
                ],
              ),
              credentialFor(
                name: 'aws-clave',
                value: 'valor-falso-2',
                savedAt: baseNow - 86400 * 17,
                lastUsedAt: baseNow - 86400 * 3,
                lastUsedProgram: '/usr/bin/aws',
                pairs: const [
                  CredentialPair(program: '/usr/bin/aws', field: 'AWS_SECRET'),
                ],
              ),
              credentialFor(
                name: 'cloudflare-demo',
                value: 'valor-falso-3',
                savedAt: baseNow - 86400 * 5,
              ),
            ],
          ),
        ],
      );
      await pumpScreen(
        tester,
        MainShell(controller: h.controller),
        brightness: brightness,
        textScale: textScale,
      );
      await tester.tap(find.byKey(const ValueKey('nav-credenciales')));
      await tester.pumpAndSettle();
      return h.controller;
    case 'credenciales_eleccion':
    case 'boveda_activar':
    case 'boveda_otra':
    case 'boveda_novedades':
    case 'inicio_boveda':
      final pc = await FakePcVault.create();
      final active = await pc.activePairing(
        pcName: 'oxa-pc',
        credentials: [
          testCredential('npm-publicar', share: CredentialShare.shared),
          testCredential('aws-clave', share: CredentialShare.outdated),
          testCredential('cloudflare-demo'),
        ],
        deleted: [
          if (scenario != 'boveda_otra')
            DeletedCredential(
              name: 'clave-vieja',
              cipher: fakeCipherFor(testMailbox, 'clave-vieja', 'valor'),
              type: inputTypeSecret,
              deletedAt: baseNow - 86400,
            ),
        ],
      );
      final h = await makeHarness(
        pairings: [
          scenario == 'boveda_activar'
              ? testStoredPairing(pcName: 'oxa-pc')
              : active,
        ],
      );
      h.worker.vaultChanges[testMailbox] = [
        switch (scenario) {
          'boveda_activar' => await pc.greeting(),
          'boveda_otra' => await (await FakePcVault.create()).greeting(),
          _ => await pc.send(const [
            SyncChange.set('deploy-srv', inputTypeSecret, 'valor-falso'),
            SyncChange.set('cloudflare-demo', inputTypeSecret, 'valor-falso'),
          ]),
        },
      ];
      await h.controller.refresh();
      await pumpScreen(
        tester,
        scenario.startsWith('boveda')
            ? VaultScreen(controller: h.controller, mailbox: testMailbox)
            : MainShell(controller: h.controller),
        brightness: brightness,
        textScale: textScale,
      );
      if (scenario == 'credenciales_eleccion') {
        await tester.tap(find.byKey(const ValueKey('nav-credenciales')));
        await tester.pumpAndSettle();
        final row = find.byKey(
          const ValueKey('credential-row-$testMailbox-aws-clave'),
        );
        await tester.scrollUntilVisible(row, 200);
        await tester.longPress(row);
        await tester.pumpAndSettle();
      }
      return h.controller;
    case 'emparejar':
      final h = await makeHarness(preload: false);
      h.worker.reveal = testReveal();
      await pumpScreen(
        tester,
        PairScreen(
          controller: h.controller,
          scannerBuilder: (context, onDetected) => ElevatedButton(
            key: const ValueKey('fake-scan'),
            onPressed: () => onDetected(makeQr()),
            child: const Text('Escanear QR'),
          ),
        ),
        brightness: brightness,
        textScale: textScale,
      );
      await scrollAndTap(tester, find.byKey(const ValueKey('fake-scan')));
      return h.controller;
    case 'ajustes':
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
      );
      await pumpScreen(
        tester,
        MainShell(controller: h.controller),
        brightness: brightness,
        textScale: textScale,
      );
      await tester.tap(find.byKey(const ValueKey('nav-ajustes')));
      await tester.pumpAndSettle();
      return h.controller;
    case 'estado_aprobada':
      final payload = await testPayload(
        requester: 'Claude',
        host: 'oxa-pc',
        reason: '¿Borro la rama feature/vieja?',
        command: const [],
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 68,
      );
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      useVectorSigner(h.security);
      await pumpScreen(
        tester,
        RequestScreen(
          controller: h.controller,
          request: h.controller.pending.single,
        ),
        brightness: brightness,
        textScale: textScale,
      );
      await scrollAndTap(tester, find.byKey(const ValueKey('approve-button')));
      return h.controller;
    case 'estado_rechazada':
      final payload = await testPayload(
        requester: 'Claude',
        host: 'oxa-pc',
        reason: '¿Borro la rama feature/vieja?',
        command: const [],
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 68,
      );
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpScreen(
        tester,
        RequestScreen(
          controller: h.controller,
          request: h.controller.pending.single,
        ),
        brightness: brightness,
        textScale: textScale,
      );
      await scrollAndTap(tester, find.byKey(const ValueKey('deny-button')));
      return h.controller;
    case 'estado_vencida':
      final payload = await testPayload(
        requester: 'Claude',
        host: 'oxa-pc',
        reason: 'Publicar la versión 1.2.0',
        command: const ['/usr/bin/npm', 'publish'],
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 3,
      );
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpScreen(
        tester,
        RequestScreen(
          controller: h.controller,
          request: h.controller.pending.single,
        ),
        brightness: brightness,
        textScale: textScale,
      );
      await tester.enterText(
        find.byKey(const ValueKey('input-field-NPM_TOKEN')),
        'secreto-falso',
      );
      await unfocus(tester);
      h.clock.advance(const Duration(seconds: 4));
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      return h.controller;
    case 'estado_sin_conexion':
      final payload = await testPayload(
        requester: 'Claude',
        host: 'oxa-pc',
        reason: '¿Borro la rama feature/vieja?',
        command: const [],
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 130,
      );
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      final pending = h.controller.pending.single;
      h.worker.offline = true;
      await h.controller.refresh();
      await pumpScreen(
        tester,
        RequestScreen(controller: h.controller, request: pending),
        brightness: brightness,
        textScale: textScale,
      );
      return h.controller;
    case 'estado_ya_respondida':
      final payload = await testPayload(
        requester: 'Claude',
        host: 'oxa-pc',
        reason: 'Publicar la versión 1.2.0',
        command: const ['/usr/bin/npm', 'publish'],
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 272,
      );
      final pending = await testPendingRequest(
        payload: payload,
        pairing: testStoredPairing(pcName: 'oxa-pc'),
        nowSeconds: baseNow,
      );
      final answered = AnsweredIds()
        ..remember(testMailbox, payload.id, baseNow + 272);
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
        answered: answered,
      );
      await pumpScreen(
        tester,
        RequestScreen(controller: h.controller, request: pending),
        brightness: brightness,
        textScale: textScale,
      );
      return h.controller;
    case 'estado_huella_no_disponible':
      final payload = await testPayload(
        requester: 'Claude',
        host: 'oxa-pc',
        reason: '¿Borro la rama feature/vieja?',
        command: const [],
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 68,
      );
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      h.security.biometric = BiometricAvailability.unavailable;
      await h.controller.checkSecurityStatus();
      await pumpScreen(
        tester,
        RequestScreen(
          controller: h.controller,
          request: h.controller.pending.single,
        ),
        brightness: brightness,
        textScale: textScale,
      );
      return h.controller;
    case 'estado_sin_confirmar_aprobacion':
    case 'estado_sin_confirmar_datos':
    case 'estado_sin_confirmar_rechazo':
      final withData = scenario == 'estado_sin_confirmar_datos';
      final payload = await testPayload(
        requester: 'Claude',
        host: 'oxa-pc',
        reason: 'Publicar la versión 1.2.0',
        command: const ['/usr/bin/npm', 'publish'],
        inputs: withData
            ? [testInput(name: 'NPM_TOKEN', label: 'Token de npm', saved: '')]
            : const [],
        createdAt: baseNow,
        expiresAt: baseNow + 272,
      );
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
        envelopes: [await makeEnvelope(payload: payload)],
        retryBaseDelay: const Duration(milliseconds: 20),
        retryMaxDelay: const Duration(milliseconds: 40),
      );
      useVectorSigner(h.security);
      var calls = 0;
      h.worker.onUpload = (_) async {
        calls++;
        if (calls == 1) {
          throw const WorkerException(WorkerErrorKind.offline);
        }
        return ResponseUploadResult.cancelledByPc;
      };
      final pending = h.controller.pending.single;
      await pumpScreen(
        tester,
        RequestScreen(controller: h.controller, request: pending),
        brightness: brightness,
        textScale: textScale,
      );
      if (withData) {
        await tester.enterText(
          find.byKey(const ValueKey('input-field-NPM_TOKEN')),
          'valor-falso',
        );
        await unfocus(tester);
      }
      if (scenario == 'estado_sin_confirmar_rechazo') {
        await scrollAndTap(tester, find.byKey(const ValueKey('deny-button')));
      } else {
        await scrollAndTap(
          tester,
          find.byKey(const ValueKey('approve-button')),
        );
      }
      for (var i = 0; i < 40; i++) {
        if (h.controller.finalStateFor(testMailbox, pending.id) != null) {
          break;
        }
        await tester.pump(const Duration(milliseconds: 10));
      }
      await tester.pumpAndSettle();
      return h.controller;
    case 'estado_cancelada_pc':
      final payload = await testPayload(
        requester: 'Claude',
        host: 'oxa-pc',
        reason: 'Publicar la versión 1.2.0',
        command: const ['/usr/bin/npm', 'publish'],
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 272,
      );
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpScreen(
        tester,
        RequestScreen(
          controller: h.controller,
          request: h.controller.pending.single,
        ),
        brightness: brightness,
        textScale: textScale,
      );
      h.worker.envelopesByMailbox[testMailbox] = [];
      await h.controller.refresh();
      await tester.pumpAndSettle();
      return h.controller;
    case 'pc_sin_confirmar':
      final pending = PendingPairing(
        mailbox: 'ECESExQVFhcYGRobHB0eHw',
        workerUrl: testWorkerUrl,
        pcName: 'oxa-pc nuevo',
        pcSigPub: testPcPub,
        root: testRoot,
        pairToken: '7jEbHd_Lz-kfFYiILCb6yeIBYzapG67EwqYJLAkiqJc',
        createdAt: baseNow,
      );
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
        pendingPairings: [pending],
      );
      await pumpScreen(
        tester,
        MainShell(controller: h.controller),
        brightness: brightness,
        textScale: textScale,
      );
      await tester.tap(find.byKey(const ValueKey('nav-ajustes')));
      await tester.pumpAndSettle();
      return h.controller;
    case 'solicitud_host_distinto':
      final payload = await testPayload(
        requester: 'Claude',
        host: 'otro-pc',
        reason: 'Publicar la versión 1.2.0',
        command: const ['/usr/bin/npm', 'publish'],
        inputs: [testInput(saved: 'npm-publicar')],
        createdAt: baseNow,
        expiresAt: baseNow + 272,
      );
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpScreen(
        tester,
        RequestScreen(
          controller: h.controller,
          request: h.controller.pending.single,
        ),
        brightness: brightness,
        textScale: textScale,
      );
      return h.controller;
    case 'solicitud_letras_no_latinas':
      final payload = await testPayload(
        requester: 'claude',
        host: 'oxa-pc',
        reason: 'Publicar la versión ñ 😀',
        command: const ['/usr/bin/npm', 'publish', 'привет'],
        cwd: '/home/ana/proyectos/demo',
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 272,
      );
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
        envelopes: [await makeEnvelope(payload: payload)],
      );
      await pumpScreen(
        tester,
        RequestScreen(
          controller: h.controller,
          request: h.controller.pending.single,
        ),
        brightness: brightness,
        textScale: textScale,
      );
      return h.controller;
    case 'inicio_sin_confirmar':
      final payload = await testPayload(
        requester: 'Claude',
        host: 'oxa-pc',
        reason: 'Publicar la versión 1.2.0',
        command: const ['/usr/bin/npm', 'publish'],
        inputs: const [],
        createdAt: baseNow,
        expiresAt: baseNow + 272,
      );
      final h = await makeHarness(
        pairings: [testStoredPairing(pcName: 'oxa-pc')],
        envelopes: [await makeEnvelope(payload: payload)],
        pendingResponses: [
          StoredPendingResponse(
            mailbox: testMailbox,
            id: payload.id,
            expiresAt: payload.expiresAt,
            decision: decisionApprove,
          ),
        ],
      );
      await pumpScreen(
        tester,
        MainShell(controller: h.controller),
        brightness: brightness,
        textScale: textScale,
      );
      return h.controller;
    case 'estado_llave_perdida':
      final h = await makeHarness(
        pairings: [
          testStoredPairing(
            pcName: 'oxa-pc',
            credentials: [
              credentialFor(
                name: 'npm-publicar',
                value: 'valor-falso',
                savedAt: baseNow - 100,
              ),
            ],
          ),
        ],
      );
      h.security.hasKey = false;
      await h.controller.checkSecurityStatus();
      await pumpScreen(
        tester,
        MainShell(controller: h.controller),
        brightness: brightness,
        textScale: textScale,
      );
      return h.controller;
    case 'estado_error_lectura':
      final h = await makeHarness(failRead: true);
      await pumpScreen(
        tester,
        StateLoadFailedView(controller: h.controller),
        brightness: brightness,
        textScale: textScale,
      );
      return h.controller;
    case 'estado_datos_danados':
      final h = await makeHarness(rawState: '{roto');
      await pumpScreen(
        tester,
        CorruptStateView(controller: h.controller),
        brightness: brightness,
        textScale: textScale,
      );
      return h.controller;
    case 'estado_huellas_cambiadas':
      final h = await makeHarness(
        pairings: [
          testStoredPairing(
            pcName: 'oxa-pc',
            credentials: [
              credentialFor(
                name: 'npm-publicar',
                value: 'valor-falso',
                savedAt: baseNow - 100,
              ),
            ],
          ),
        ],
      );
      h.security.biometric = BiometricAvailability.changed;
      await h.controller.checkSecurityStatus();
      await pumpScreen(
        tester,
        MainShell(controller: h.controller),
        brightness: brightness,
        textScale: textScale,
      );
      return h.controller;
    default:
      throw StateError('escenario desconocido: $scenario');
  }
}

class _UpdateScene {
  _UpdateScene(this.home, this.controller, {this.after, this.release});

  final Widget home;
  final UpdateController controller;

  /// Pasos con la pantalla ya en pie (el toque en «Buscar»).
  final Future<void> Function(WidgetTester tester)? after;

  /// Suelta lo que dejó una fase a medias (la descarga).
  final void Function()? release;
}

Future<void> _waitAsync(WidgetTester tester) async {
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 50)),
  );
  await tester.pumpAndSettle();
}

/// Arma cada fase de actualización de forma determinista, sin red.
Future<_UpdateScene> _buildUpdateScene(
  WidgetTester tester,
  String scenario,
) async {
  final isBanner = scenario.startsWith('inicio_');
  Widget wrap(Widget child) => Scaffold(
    body: SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(CsSpace.screenPadding),
        child: SingleChildScrollView(
          child: Builder(
            builder: (context) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!isBanner) CsSectionLabel(context.l10n.settingsAppSection),
                child,
              ],
            ),
          ),
        ),
      ),
    ),
  );

  switch (scenario) {
    case 'ajustes_actualizacion_al_dia':
      final h = Harness(body: manifest(versionCode: 7));
      await tester.runAsync(h.controller.checkOnStart);
      return _UpdateScene(
        wrap(UpdateSettingsSection(updates: h.controller)),
        h.controller,
        after: (tester) async {
          await tester.tap(find.byKey(const ValueKey('update-check')));
          await _waitAsync(tester);
        },
      );
    case 'ajustes_actualizacion_descargando':
      // 250 de 625 bytes: 40 %.
      final h = Harness(body: manifest(size: 625));
      final gate = Completer<void>();
      h.platform.downloadGate = gate;
      await tester.runAsync(h.controller.checkOnStart);
      unawaited(h.controller.startUpdate());
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      return _UpdateScene(
        wrap(UpdateSettingsSection(updates: h.controller)),
        h.controller,
        release: gate.complete,
      );
  }
  final h = Harness();
  await tester.runAsync(h.controller.checkOnStart);
  if (scenario == 'ajustes_actualizacion_lista' ||
      scenario == 'inicio_aviso_actualizacion_permiso') {
    h.platform.canInstall = false;
    await tester.runAsync(h.controller.startUpdate);
    if (scenario == 'ajustes_actualizacion_lista') {
      h.platform.canInstall = true;
      await tester.runAsync(h.controller.onResumed);
    }
  }
  return _UpdateScene(
    wrap(
      isBanner
          ? UpdateBanner(updates: h.controller)
          : UpdateSettingsSection(updates: h.controller),
    ),
    h.controller,
  );
}

void main() {
  setUpAll(loadAppFonts);

  const scenarios = <String>[
    'inicio_vacio',
    'inicio_solicitudes',
    'solicitud_un_secreto',
    'solicitud_tres_campos',
    'solicitud_advertencia',
    'solicitud_ocho_datos',
    'solicitud_aprobacion_simple',
    'solicitud_comando_largo',
    'credenciales',
    'emparejar',
    'ajustes',
    'estado_aprobada',
    'estado_rechazada',
    'estado_vencida',
    'estado_sin_conexion',
    'estado_ya_respondida',
    'estado_huella_no_disponible',
    'estado_huellas_cambiadas',
    'estado_llave_perdida',
    'inicio_sin_confirmar',
    'estado_cancelada_pc',
    'pc_sin_confirmar',
    'solicitud_host_distinto',
    'solicitud_letras_no_latinas',
    'estado_sin_confirmar_aprobacion',
    'estado_sin_confirmar_datos',
    'estado_sin_confirmar_rechazo',
    'estado_error_lectura',
    'estado_datos_danados',
    'credenciales_eleccion',
    'boveda_activar',
    'boveda_otra',
    'boveda_novedades',
    'inicio_boveda',
  ];
  const variants = <({String name, Brightness brightness, double textScale})>[
    (name: 'claro', brightness: Brightness.light, textScale: 1.0),
    (name: 'oscuro', brightness: Brightness.dark, textScale: 1.0),
    (name: 'texto200', brightness: Brightness.light, textScale: 2.0),
  ];

  for (final scenario in scenarios) {
    testWidgets('golden $scenario', (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      for (final variant in variants) {
        final controller = await pumpScenario(
          tester,
          scenario,
          brightness: variant.brightness,
          textScale: variant.textScale,
        );
        await tester.pumpAndSettle();
        await expectLater(
          find.byType(Scaffold).first,
          matchesGoldenFile('goldens/${scenario}_${variant.name}.png'),
        );
        await cleanup(tester, controller);
      }
    });
  }

  group('actualizaciones', () {
    const updateScenarios = <String>[
      'ajustes_actualizacion_al_dia',
      'ajustes_actualizacion_disponible',
      'ajustes_actualizacion_descargando',
      'ajustes_actualizacion_lista',
      'inicio_aviso_actualizacion',
      'inicio_aviso_actualizacion_permiso',
    ];
    for (final scenario in updateScenarios) {
      testWidgets('golden $scenario', (tester) async {
        tester.view.physicalSize = const Size(412, 915);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        for (final variant in variants) {
          final scene = await _buildUpdateScene(tester, scenario);
          await pumpScreen(
            tester,
            scene.home,
            brightness: variant.brightness,
            textScale: variant.textScale,
          );
          await scene.after?.call(tester);
          await tester.pumpAndSettle();
          await expectLater(
            find.byType(Scaffold).first,
            matchesGoldenFile('goldens/${scenario}_${variant.name}.png'),
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          scene.release?.call();
          scene.controller.dispose();
        }
      });
    }
  });
}
