// Capturas (goldens) de la app de escritorio, para revisar la estética y
// comparar cambios. Ventana de 1100x720 lógicos con pixel ratio 1.
//
// Regenerar: flutter test --update-goldens test/golden_test.dart
// Todos los datos son de ejemplo y el reloj de la app está fijo.
import 'dart:io';

import 'package:countersign_desktop/agent/models.dart';
import 'package:countersign_desktop/agent/pairing.dart';
import 'package:countersign_desktop/l10n/l10n.dart';
import 'package:countersign_desktop/state/csign_controller.dart';
import 'package:countersign_desktop/ui/home_screen.dart';
import 'package:countersign_desktop/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_api.dart';
import 'support/nav.dart';

/// Hora fija de las capturas (UTC).
final DateTime fixedNow = DateTime.utc(2030, 1, 15, 12);

DateTime inSeconds(int seconds) => fixedNow.add(Duration(seconds: seconds));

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
  var iconsLoaded = false;
  try {
    final icons = FontLoader('MaterialIcons')
      ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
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

PendingRequest makeRequest({
  String id = 'sol-1',
  String reason = 'Publicar la versión 1.2.0',
  String requester = 'claude',
  List<String> command = const <String>['/usr/bin/npm', 'publish'],
  String cwd = '/home/ana/proyectos/demo',
  List<PendingInput> inputs = const <PendingInput>[],
  int expiresInSeconds = 272,
}) {
  return PendingRequest(
    id: id,
    reason: reason,
    requester: requester,
    command: command,
    cwd: cwd,
    inputs: inputs,
    expires: inSeconds(expiresInSeconds),
  );
}

const PendingInput npmFromVault = PendingInput(
  name: 'NPM_TOKEN',
  label: 'Token de npm',
  type: inputTypeSecret,
  saved: 'npm-publicar',
  fromVault: true,
);

const PendingInput awsKeyTyped = PendingInput(
  name: 'AWS_SECRET',
  label: 'Clave secreta de AWS',
  type: inputTypeSecret,
  saved: '',
  fromVault: false,
);

const PendingInput regionTyped = PendingInput(
  name: 'REGION',
  label: 'Región',
  type: inputTypeText,
  saved: '',
  fromVault: false,
);

const PendingInput userTyped = PendingInput(
  name: 'USUARIO',
  label: 'Usuario',
  type: inputTypeText,
  saved: '',
  fromVault: false,
);

const String longEntryName =
    'cloudflare-api-token-produccion-eventus-cuenta-principal-2030';

const List<VaultEntry> someEntries = <VaultEntry>[
  VaultEntry(name: 'npm-publicar', type: inputTypeSecret, sync: 'sent'),
  VaultEntry(name: 'aws-clave', type: inputTypeSecret),
  VaultEntry(name: 'usuario-demo', type: inputTypeText, sync: 'sent'),
  VaultEntry(name: longEntryName, type: inputTypeSecret),
  VaultEntry(name: 'region-por-defecto', type: inputTypeText, sync: 'skip'),
];

AgentStatus onlineStatus({
  bool vaultOpen = false,
  int remembered = 0,
  List<String> saved = const <String>[],
  bool? paired = true,
  String phone = 'Celular de ejemplo',
  SyncStatus? sync,
}) {
  return AgentStatus(
    vaultOpen: vaultOpen,
    remembered: remembered,
    saved: saved,
    paired: paired,
    phone: phone,
    sync: sync,
  );
}

/// Lo que se necesita para armar una captura.
class Scene {
  Scene(this.api, this.controller);

  final FakeAgentApi api;
  final CsignController controller;
  Widget Function(CsignController controller)? home;
}

typedef Prepare = Future<Widget> Function(Scene scene);
typedef Drive = Future<void> Function(WidgetTester tester, Scene scene);

class Scenario {
  const Scenario(
    this.name,
    this.prepare, {
    this.drive,
    this.largeText = false,
    this.size,
    this.animated = false,
  });

  /// Hay una animación que no termina (un spinner): en vez de esperar a que
  /// se asiente, se avanza un rato fijo.
  final bool animated;

  /// Tamaño de la ventana; por omisión 1100x720.
  final Size? size;

  final String name;
  final Prepare prepare;

  /// Pasos después de dibujar la pantalla (tocar, escribir, abrir diálogos).
  final Drive? drive;

  /// También se captura con el texto al 200 %.
  final bool largeText;
}

/// Conecta el agente con el estado dado y carga la bóveda si está abierta.
Future<void> connect(Scene scene, AgentStatus status) async {
  scene.api.statusValue = status;
  scene.controller.handleWatchMessage(const WatchConnectedEvent());
  await scene.controller.refreshStatus();
}

/// Dos solicitudes más viejas, para que la lista del maestro-detalle no esté
/// sola. La solicitud de la captura se agrega después y queda elegida.
void addOthers(Scene scene) {
  scene.controller.handleWatchMessage(
    WatchPendingEvent(
      makeRequest(
        id: 'otra-1',
        reason: 'Borrar la rama feature/vieja',
        command: const ['/usr/bin/git', 'branch', '-D', 'feature/vieja'],
        expiresInSeconds: 41,
      ),
    ),
  );
  scene.controller.handleWatchMessage(
    WatchPendingEvent(
      makeRequest(
        id: 'otra-2',
        reason: 'Pedir un permiso sin comando',
        command: const [],
        expiresInSeconds: 130,
      ),
    ),
  );
}

Widget homeOf(Scene scene) => HomeScreen(controller: scene.controller);

bool settleByPumping = false;

Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  if (settleByPumping) {
    await tester.pump(const Duration(milliseconds: 400));
    return;
  }
  await tester.pumpAndSettle();
}

Future<void> unfocus(WidgetTester tester) async {
  FocusManager.instance.primaryFocus?.unfocus();
  await settle(tester);
}

Future<void> tapKey(WidgetTester tester, String key) async {
  final finder = find.byKey(ValueKey(key));
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await settle(tester);
}

/// Vuelve al inicio de la lista de la bóveda (la barra de selección va arriba).
Future<void> scrollToTop(WidgetTester tester) async {
  await tester.drag(
    find.byType(Scrollable).hitTestable().first,
    const Offset(0, 3000),
  );
  await settle(tester);
}

Future<void> openVaultTab(WidgetTester tester) async {
  await goToSection(tester, 'Bóveda');
  await settle(tester);
}

Future<void> openThisPcTab(WidgetTester tester) async {
  await goToSection(tester, 'Este PC');
  await settle(tester);
}

/// Abre el diálogo de emparejar desde Este PC.
Future<void> openPairDialog(WidgetTester tester) async {
  await openThisPcTab(tester);
  final button = find.byKey(const ValueKey('pair-open'));
  await tester.ensureVisible(button);
  await tester.pumpAndSettle();
  await tester.tap(button);
  // Con el diálogo en «Preparando…» la barra gira sin parar: no se espera.
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> pumpScene(
  WidgetTester tester,
  Widget home, {
  required Brightness brightness,
  required double textScale,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      locale: const Locale('es'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      theme: buildCsTheme(brightness),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: home,
    ),
  );
  await settle(tester);
}

final List<Scenario> scenarios = <Scenario>[
  // Agente caído o sin conexión: es el estado por defecto del controlador.
  Scenario('inicio_agente_caido', (scene) async {
    scene.controller.handleWatchMessage(
      WatchPendingEvent(
        makeRequest(
          id: 'vieja',
          reason: 'Subir el respaldo a S3',
          command: const ['/usr/bin/aws', 's3', 'sync'],
          expiresInSeconds: 120,
        ),
      ),
    );
    scene.controller.closeRequest();
    return homeOf(scene);
  }, largeText: true),
  // Bóveda bloqueada: pide el PIN.
  Scenario(
    'boveda_bloqueada_pin',
    (scene) async {
      await connect(scene, onlineStatus());
      return homeOf(scene);
    },
    drive: (tester, scene) => openVaultTab(tester),
    largeText: true,
  ),
  Scenario(
    'boveda_bloqueada_estrecha',
    (scene) async {
      await connect(scene, onlineStatus());
      return homeOf(scene);
    },
    drive: (tester, scene) => openVaultTab(tester),
    size: const Size(558, 820),
  ),
  Scenario(
    'boveda_crear_pin',
    (scene) async {
      scene.api.unlockError = const AgentException('no_vault');
      await connect(scene, onlineStatus());
      return homeOf(scene);
    },
    drive: (tester, scene) async {
      await openVaultTab(tester);
      await tester.enterText(
        find.byKey(const ValueKey('unlock-pin')),
        '123456',
      );
      await tapKey(tester, 'unlock-button');
      await tester.enterText(
        find.byKey(const ValueKey('create-pin')),
        '123456',
      );
      await tester.enterText(
        find.byKey(const ValueKey('create-pin-confirm')),
        '654321',
      );
      await tapKey(tester, 'create-button');
      await unfocus(tester);
    },
  ),
  // Emparejamiento.
  Scenario(
    'emparejar_qr',
    (scene) async {
      await connect(scene, onlineStatus(paired: false, phone: ''));
      return homeOf(scene);
    },
    drive: (tester, scene) async {
      await openPairDialog(tester);
      scene.api.pairings.single.events.add(
        PairingQr(
          uri: 'countersign://pair?d=ejemplo-no-secreto-0123456789abcdef',
          expires: inSeconds(151),
        ),
      );
      await settle(tester);
    },
    largeText: true,
  ),
  Scenario(
    'emparejar_codigo_incorrecto',
    (scene) async {
      await connect(scene, onlineStatus(paired: false, phone: ''));
      return homeOf(scene);
    },
    drive: (tester, scene) async {
      await openPairDialog(tester);
      final events = scene.api.pairings.single.events;
      events.add(const PairingCode(phone: 'Celular de ejemplo', left: 3));
      await settle(tester);
      events.add(const PairingCode(phone: 'Celular de ejemplo', left: 2));
      await settle(tester);
      await tester.enterText(
        find.byKey(const ValueKey('pair-code')),
        '123 456',
      );
      await unfocus(tester);
    },
  ),
  Scenario(
    'emparejar_fallo',
    (scene) async {
      await connect(scene, onlineStatus(paired: false, phone: ''));
      return homeOf(scene);
    },
    drive: (tester, scene) async {
      await openPairDialog(tester);
      scene.api.pairings.single.events.add(const PairingFailed('expired'));
      await settle(tester);
    },
  ),
  Scenario(
    'emparejar_listo',
    (scene) async {
      await connect(scene, onlineStatus(paired: false, phone: ''));
      return homeOf(scene);
    },
    drive: (tester, scene) async {
      await openPairDialog(tester);
      scene.api.pairings.single.events.add(
        const PairingDone(phone: 'Celular de ejemplo'),
      );
      await settle(tester);
    },
  ),
  // Inicio.
  Scenario('inicio_sin_solicitudes', (scene) async {
    await connect(scene, onlineStatus(vaultOpen: true));
    return homeOf(scene);
  }, largeText: true),
  Scenario('inicio_solicitudes', (scene) async {
    await connect(
      scene,
      onlineStatus(
        vaultOpen: true,
        remembered: 2,
        saved: const ['npm-publicar', 'aws-clave'],
      ),
    );
    scene.controller.handleWatchMessage(
      WatchPendingEvent(
        makeRequest(
          id: 'a',
          reason: 'Publicar la versión 1.2.0',
          inputs: const [npmFromVault],
          expiresInSeconds: 272,
        ),
      ),
    );
    scene.controller.handleWatchMessage(
      WatchPendingEvent(
        makeRequest(
          id: 'b',
          reason:
              'Subir el respaldo completo de la base de datos de ejemplo a '
              'un bucket de pruebas y verificar que el archivo quedó íntegro',
          requester: 'asistente-de-ejemplo',
          command: const ['/usr/bin/aws', 's3', 'sync'],
          inputs: const [awsKeyTyped, regionTyped],
          expiresInSeconds: 95,
        ),
      ),
    );
    scene.controller.handleWatchMessage(
      WatchPendingEvent(
        makeRequest(
          id: 'c',
          reason: '¿Borro la rama feature/vieja?',
          command: const [],
          cwd: '',
          expiresInSeconds: 41,
        ),
      ),
    );
    scene.controller.closeRequest();
    return homeOf(scene);
  }, largeText: true),
  Scenario(
    'este_pc',
    (scene) async {
      await connect(
        scene,
        onlineStatus(
          vaultOpen: true,
          remembered: 2,
          saved: const ['npm-publicar', 'aws-clave'],
        ),
      );
      return homeOf(scene);
    },
    drive: (tester, scene) => openThisPcTab(tester),
    largeText: true,
  ),
  Scenario('este_pc_sin_celular', (scene) async {
    await connect(scene, onlineStatus(paired: false, phone: ''));
    return homeOf(scene);
  }, drive: (tester, scene) => openThisPcTab(tester)),
  // Solicitudes.
  Scenario('solicitud_comando_largo', (scene) async {
    final request = makeRequest(
      reason: 'Limpiar archivos temporales antiguos del proyecto',
      command: const [
        '/usr/bin/find',
        '/home/ana/proyectos/demo/tmp/cache/compilacion',
        '-type',
        'f',
        '-name',
        '*.log',
        '-mtime',
        '+30',
        '-not',
        '-path',
        '*/conservar/*',
        '-size',
        '+1M',
        '-exec',
        'sha256sum',
        '{}',
        '+',
        '-print',
        '-delete',
      ],
      cwd:
          '/home/ana/proyectos/demo/una-carpeta-con-un-nombre-bastante-largo/'
          'subcarpeta-de-trabajo/otra-mas',
    );
    addOthers(scene);
    scene.controller.handleWatchMessage(WatchPendingEvent(request));
    await connect(scene, onlineStatus(vaultOpen: true));
    return homeOf(scene);
  }, largeText: true),
  Scenario(
    'solicitud_varios_campos',
    (scene) async {
      final request = makeRequest(
        reason: 'Subir el respaldo a S3',
        command: const [
          '/usr/bin/aws',
          's3',
          'sync',
          './respaldo',
          's3://demo',
        ],
        cwd: '/home/ana/demo',
        inputs: const [npmFromVault, awsKeyTyped, userTyped, regionTyped],
        expiresInSeconds: 230,
      );
      addOthers(scene);
      scene.controller.handleWatchMessage(WatchPendingEvent(request));
      await connect(scene, onlineStatus(vaultOpen: true));
      return homeOf(scene);
    },
    drive: (tester, scene) async {
      await tester.enterText(
        find.byKey(const ValueKey('input-AWS_SECRET')),
        'valor-falso-de-ejemplo',
      );
      await tester.enterText(
        find.byKey(const ValueKey('input-USUARIO')),
        'ana-ejemplo',
      );
      await tester.enterText(
        find.byKey(const ValueKey('input-REGION')),
        'sa-east-1',
      );
      await unfocus(tester);
      await scrollToTop(tester);
    },
    largeText: true,
  ),
  Scenario(
    'solicitud_boveda_cerrada_pin',
    (scene) async {
      final request = makeRequest(
        inputs: const [npmFromVault, userTyped],
        expiresInSeconds: 200,
      );
      addOthers(scene);
      scene.controller.handleWatchMessage(WatchPendingEvent(request));
      await connect(scene, onlineStatus());
      return homeOf(scene);
    },
    drive: (tester, scene) async {
      await tester.enterText(
        find.byKey(const ValueKey('input-USUARIO')),
        'ana-ejemplo',
      );
      await unfocus(tester);
      await tapKey(tester, 'request-approve');
      await tester.enterText(
        find.byKey(const ValueKey('request-pin')),
        '123456',
      );
      await unfocus(tester);
      await scrollToTop(tester);
    },
  ),
  Scenario('solicitud_resultado_aprobada', (scene) async {
    final request = makeRequest(expiresInSeconds: 200);
    addOthers(scene);
    scene.controller.handleWatchMessage(WatchPendingEvent(request));
    await connect(scene, onlineStatus(vaultOpen: true));
    scene.controller.resolveRequest(request.id, 'approved');
    return homeOf(scene);
  }),
  Scenario(
    'solicitud_estrecha',
    (scene) async {
      final request = makeRequest(
        reason: 'Subir el respaldo a S3',
        command: const [
          '/usr/bin/aws',
          's3',
          'sync',
          './respaldo',
          's3://demo',
        ],
        cwd: '/home/ana/demo',
        inputs: const [npmFromVault, awsKeyTyped],
        expiresInSeconds: 230,
      );
      scene.controller.handleWatchMessage(WatchPendingEvent(request));
      await connect(scene, onlineStatus(vaultOpen: true));
      return homeOf(scene);
    },
    size: const Size(600, 720),
    largeText: true,
  ),
  Scenario('solicitud_dos_columnas', (scene) async {
    final request = makeRequest(
      reason: 'Subir el respaldo a S3',
      command: const ['/usr/bin/aws', 's3', 'sync', './respaldo', 's3://demo'],
      cwd: '/home/ana/demo',
      inputs: const [npmFromVault, awsKeyTyped],
      expiresInSeconds: 230,
    );
    scene.controller.handleWatchMessage(WatchPendingEvent(request));
    await connect(scene, onlineStatus(vaultOpen: true));
    return homeOf(scene);
  }, size: const Size(760, 720)),
  Scenario(
    'inicio_estrecho',
    (scene) async {
      scene.controller.handleWatchMessage(
        WatchPendingEvent(
          makeRequest(id: 'a', reason: 'Publicar la versión 1.2.0'),
        ),
      );
      scene.controller.handleWatchMessage(
        WatchPendingEvent(
          makeRequest(id: 'b', command: const [], expiresInSeconds: 41),
        ),
      );
      await connect(scene, onlineStatus());
      scene.controller.closeRequest();
      return homeOf(scene);
    },
    size: const Size(600, 720),
    largeText: true,
  ),
  Scenario('solicitud_sin_elegir', (scene) async {
    addOthers(scene);
    await connect(scene, onlineStatus());
    scene.controller.closeRequest();
    return homeOf(scene);
  }),
  // Bóveda.
  Scenario('boveda_vacia', (scene) async {
    await connect(scene, onlineStatus(vaultOpen: true));
    return homeOf(scene);
  }, drive: (tester, scene) => openVaultTab(tester)),
  Scenario(
    'boveda_con_entradas',
    (scene) async {
      scene.api.entries = someEntries;
      await connect(scene, onlineStatus(vaultOpen: true));
      return homeOf(scene);
    },
    drive: (tester, scene) => openVaultTab(tester),
    largeText: true,
  ),
  // Sincronización con el celular.
  for (final sync in <(String, SyncStatus?)>[
    ('esperando', const SyncStatus(state: SyncStatus.waiting)),
    ('sincronizando', const SyncStatus(state: SyncStatus.syncing)),
    ('pendiente', const SyncStatus(state: SyncStatus.ok, pending: 3)),
    ('error', const SyncStatus(state: SyncStatus.error, pending: 2)),
  ])
    Scenario(
      'boveda_sync_${sync.$1}',
      (scene) async {
        scene.api.entries = someEntries;
        await connect(scene, onlineStatus(vaultOpen: true, sync: sync.$2));
        return homeOf(scene);
      },
      drive: (tester, scene) => openVaultTab(tester),
      largeText: sync.$1 == 'pendiente',
      animated: sync.$1 == 'sincronizando',
    ),
  Scenario(
    'boveda_seleccion',
    (scene) async {
      scene.api.entries = someEntries;
      await connect(
        scene,
        onlineStatus(
          vaultOpen: true,
          sync: const SyncStatus(state: SyncStatus.ok, pending: 3),
        ),
      );
      return homeOf(scene);
    },
    drive: (tester, scene) async {
      await openVaultTab(tester);
      await tapKey(tester, 'vault-select-aws-clave');
      await tapKey(tester, 'vault-select-npm-publicar');
    },
  ),
  Scenario(
    'boveda_menu_fila',
    (scene) async {
      scene.api.entries = someEntries;
      await connect(
        scene,
        onlineStatus(
          vaultOpen: true,
          sync: const SyncStatus(state: SyncStatus.ok, pending: 3),
        ),
      );
      return homeOf(scene);
    },
    drive: (tester, scene) async {
      await openVaultTab(tester);
      await tapKey(tester, 'vault-menu-npm-publicar');
    },
  ),
  Scenario(
    'dialogo_agregar',
    (scene) async {
      scene.api.entries = someEntries;
      await connect(scene, onlineStatus(vaultOpen: true));
      return homeOf(scene);
    },
    drive: (tester, scene) async {
      await openVaultTab(tester);
      await tapKey(tester, 'vault-add-open');
      await tester.enterText(
        find.byKey(const ValueKey('vault-name')),
        'token-de-ejemplo',
      );
      await tester.enterText(
        find.byKey(const ValueKey('vault-value')),
        'valor-falso-de-ejemplo',
      );
      await tester.pump();
    },
    largeText: true,
  ),
  Scenario(
    'dialogo_agregar_error',
    (scene) async {
      await connect(scene, onlineStatus(vaultOpen: true));
      return homeOf(scene);
    },
    drive: (tester, scene) async {
      await openVaultTab(tester);
      await tapKey(tester, 'vault-add-empty');
      await tester.enterText(
        find.byKey(const ValueKey('vault-name')),
        'Nombre Inválido',
      );
      await tester.enterText(find.byKey(const ValueKey('vault-value')), 'x');
      await tapKey(tester, 'vault-add');
    },
  ),
  // Diálogos de confirmar borrado.
  Scenario(
    'dialogo_quitar_una',
    (scene) async {
      scene.api.entries = someEntries;
      await connect(
        scene,
        onlineStatus(
          vaultOpen: true,
          sync: const SyncStatus(state: SyncStatus.ok, pending: 3),
        ),
      );
      return homeOf(scene);
    },
    drive: (tester, scene) async {
      await openVaultTab(tester);
      await tapKey(tester, 'vault-menu-npm-publicar');
      await tapKey(tester, 'vault-remove-npm-publicar');
    },
  ),
  Scenario(
    'dialogo_quitar_varias',
    (scene) async {
      scene.api.entries = someEntries;
      await connect(
        scene,
        onlineStatus(
          vaultOpen: true,
          sync: const SyncStatus(state: SyncStatus.ok, pending: 3),
        ),
      );
      return homeOf(scene);
    },
    drive: (tester, scene) async {
      await openVaultTab(tester);
      await tapKey(tester, 'vault-select-npm-publicar');
      await tapKey(tester, 'vault-select-usuario-demo');
      await tapKey(tester, 'vault-select-$longEntryName');
      await scrollToTop(tester);
      await tapKey(tester, 'vault-remove-selected');
    },
    largeText: true,
  ),
  Scenario(
    'dialogo_quitar_muchas',
    (scene) async {
      scene.api.entries = <VaultEntry>[
        for (var i = 1; i <= 9; i++)
          VaultEntry(name: 'entrada-de-ejemplo-$i', type: inputTypeSecret),
      ];
      await connect(scene, onlineStatus(vaultOpen: true));
      return homeOf(scene);
    },
    drive: (tester, scene) async {
      await openVaultTab(tester);
      for (var i = 1; i <= 9; i++) {
        await tapKey(tester, 'vault-select-entrada-de-ejemplo-$i');
      }
      await tapKey(tester, 'vault-remove-selected');
    },
  ),
];

void main() {
  setUpAll(() async {
    await loadAppFonts();
    // El cursor siempre visible: sin parpadeo, la captura no depende del reloj.
    EditableText.debugDeterministicCursor = true;
  });

  setUp(() {
    csNow = () => fixedNow;
  });

  tearDown(() {
    csNow = DateTime.now;
    EditableText.debugDeterministicCursor = false;
  });

  const variants = <({String name, Brightness brightness, double textScale})>[
    (name: 'claro', brightness: Brightness.light, textScale: 1.0),
    (name: 'oscuro', brightness: Brightness.dark, textScale: 1.0),
    (name: 'texto200', brightness: Brightness.light, textScale: 2.0),
  ];

  for (final scenario in scenarios) {
    testWidgets('golden ${scenario.name}', (tester) async {
      EditableText.debugDeterministicCursor = true;
      tester.view.physicalSize = scenario.size ?? const Size(1100, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      settleByPumping = scenario.animated;
      addTearDown(() => settleByPumping = false);
      for (final variant in variants) {
        if (variant.name == 'texto200' && !scenario.largeText) {
          continue;
        }
        final api = FakeAgentApi();
        final controller = CsignController(api: api);
        final scene = Scene(api, controller);
        final home = await scenario.prepare(scene);
        await pumpScene(
          tester,
          home,
          brightness: variant.brightness,
          textScale: variant.textScale,
        );
        // El logo del riel se carga aparte: sin esperarlo, la primera captura
        // sale sin él.
        await tester.runAsync(() async {
          await precacheImage(
            const AssetImage('assets/icons/app_icon.png'),
            tester.element(find.byType(MaterialApp)),
          );
        });
        await settle(tester);
        await scenario.drive?.call(tester, scene);
        await settle(tester);
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/${scenario.name}_${variant.name}.png'),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        controller.dispose();
      }
    });
  }
}
