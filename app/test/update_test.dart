import 'dart:async';
import 'dart:convert';

import 'package:countersign/l10n/l10n.dart';
import 'package:countersign/services/update_service.dart';
import 'package:countersign/state/update_controller.dart';
import 'package:countersign/ui/theme.dart';
import 'package:countersign/ui/update_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support/fakes.dart';

final String _sha = 'ab' * 32;
final String _cert = 'cd' * 32;

Map<String, Object?> manifest({
  String version = '1.4.0',
  Object? versionCode = 8,
  Object? size = 1000,
  Object? sha256,
  Object? certSha256,
  Object? url = '/countersign.apk',
}) => <String, Object?>{
  'version': version,
  'versionCode': versionCode,
  'size': size,
  'sha256': sha256 ?? _sha,
  'certSha256': certSha256 ?? _cert,
  'url': url,
};

class MemoryStore implements UpdateStore {
  UpdateStoredState state = const UpdateStoredState();
  int saves = 0;

  @override
  Future<UpdateStoredState> load() async => state;

  @override
  Future<void> save(UpdateStoredState value) async {
    saves++;
    state = value;
  }
}

class FakePlatform implements UpdatePlatform {
  int installedCode = 7;
  String installedName = '1.3.1';
  bool canInstall = true;
  UpdateFailure? downloadFails;
  UpdateFailure? installFails;
  Completer<void>? downloadGate;
  final List<String> calls = <String>[];

  @override
  Future<InstalledApp> installedApp() async {
    calls.add('installedApp');
    return InstalledApp(versionCode: installedCode, versionName: installedName);
  }

  @override
  Future<void> download(
    UpdateInfo info, {
    required void Function(int received, int total) onProgress,
  }) async {
    calls.add('download');
    onProgress(250, info.size);
    await downloadGate?.future;
    final failure = downloadFails;
    if (failure != null) throw UpdateException(failure);
  }

  @override
  Future<bool> canRequestInstall() async => canInstall;

  @override
  Future<void> openInstallSettings() async => calls.add('settings');

  @override
  Future<void> install(UpdateInfo info) async {
    calls.add('install');
    final failure = installFails;
    if (failure != null) throw UpdateException(failure);
  }

  @override
  Future<void> cleanup() async => calls.add('cleanup');
}

class Harness {
  Harness({Object? body, this.status = 200, Duration? timeout}) {
    this.body = body ?? manifest();
    client = MockClient.streaming((request, _) async {
      requests.add(request);
      if (hang) await Completer<void>().future;
      final bytes = utf8.encode(rawBody ?? jsonEncode(this.body));
      return http.StreamedResponse(
        Stream<List<int>>.value(bytes),
        status,
        contentLength: bytes.length,
      );
    });
    service = UpdateService(
      platform: platform,
      store: store,
      client: client,
      clock: clock.call,
      timeout: timeout ?? const Duration(seconds: 10),
    );
    controller = UpdateController(service: service);
  }

  late Object? body;
  int status;
  String? rawBody;
  bool hang = false;
  final List<http.BaseRequest> requests = <http.BaseRequest>[];
  final FakePlatform platform = FakePlatform();
  final MemoryStore store = MemoryStore();
  final FakeClock clock = FakeClock(DateTime.utc(2026, 12, 21, 12));
  late final http.Client client;
  late final UpdateService service;
  late final UpdateController controller;
}

void main() {
  group('ficha publicada', () {
    test('acepta una ficha completa y válida', () {
      final info = UpdateInfo.tryParse(manifest())!;
      expect(info.version, '1.4.0');
      expect(info.versionCode, 8);
      expect(info.size, 1000);
    });

    test('rechaza cada campo mal formado', () {
      final bad = <Object?>[
        null,
        'texto',
        <Object>[1],
        manifest(versionCode: 0),
        manifest(versionCode: -1),
        manifest(versionCode: 8.5),
        manifest(versionCode: '8'),
        manifest(size: 0),
        manifest(size: 200 * 1024 * 1024 + 1),
        manifest(size: '1000'),
        manifest(sha256: 'AB' * 32),
        manifest(sha256: 'ab' * 31),
        manifest(sha256: 'zz' * 32),
        manifest(certSha256: ''),
        manifest()..remove('certSha256'),
        manifest()..remove('sha256'),
        manifest(version: '1.4'),
        manifest(version: '1.4.0.1'),
        manifest(version: '1.4.0-beta'),
        manifest(version: 'v1.4.0'),
        manifest(version: '1.4.0\n'),
        manifest(url: 'https://otro.example/countersign.apk'),
        manifest(url: '/otro.apk'),
        manifest(url: null),
      ];
      for (final value in bad) {
        expect(UpdateInfo.tryParse(value), isNull, reason: '$value');
      }
    });

    test('acepta el tamaño máximo y campos de más', () {
      final value = manifest(size: 200 * 1024 * 1024)..['extra'] = 1;
      expect(UpdateInfo.tryParse(value), isNotNull);
    });
  });

  group('consulta', () {
    test('ofrece una versión con versionCode mayor', () async {
      final h = Harness();
      final result = await h.service.check();
      expect(result.status, UpdateCheckStatus.available);
      expect(result.info!.versionCode, 8);
    });

    test('no ofrece la misma versión ni una menor', () async {
      for (final code in <int>[7, 6]) {
        final h = Harness(body: manifest(versionCode: code));
        expect((await h.service.check()).status, UpdateCheckStatus.upToDate);
      }
    });

    test(
      'la petición es un GET simple al origen fijo, sin identificadores',
      () async {
        final h = Harness();
        await h.service.check();
        final request = h.requests.single;
        expect(request.method, 'GET');
        expect(
          request.url.toString(),
          'https://countersign.slimes.dev/countersign.json',
        );
        expect(request.url.hasQuery, isFalse);
        expect(request.headers.keys.map((key) => key.toLowerCase()), <String>[
          'accept',
        ]);
        expect((request as http.Request).followRedirects, isFalse);
      },
    );

    test('cualquier problema no ofrece nada', () async {
      final cases = <String, Harness>{
        '500': Harness(status: 500),
        '404': Harness(status: 404),
        '302': Harness(status: 302),
        'json roto': Harness()..rawBody = '{no es json',
        'utf8 roto': Harness()..rawBody = String.fromCharCodes(<int>[0xD800]),
        'versionCode inválido': Harness(body: manifest(versionCode: 0)),
        'demasiado grande': Harness()..rawBody = 'x' * (maxUpdateInfoBytes + 1),
      };
      for (final entry in cases.entries) {
        final result = await entry.value.service.check();
        expect(result.status, UpdateCheckStatus.failed, reason: entry.key);
        expect(result.info, isNull, reason: entry.key);
      }
    });

    test('un servidor que no responde vence por tiempo', () async {
      final h = Harness(timeout: const Duration(milliseconds: 20))..hang = true;
      final result = await h.service.check();
      expect(result.status, UpdateCheckStatus.failed);
    });

    test('la red caída no ofrece nada', () async {
      final h = Harness();
      final service = UpdateService(
        platform: h.platform,
        store: h.store,
        client: MockClient((_) async => throw http.ClientException('sin red')),
        clock: h.clock.call,
      );
      expect((await service.check()).status, UpdateCheckStatus.failed);
    });
  });

  group('límite de 6 horas', () {
    test('no vuelve a consultar antes de 6 horas y sí después', () async {
      final h = Harness();
      await h.service.check();
      expect(h.requests, hasLength(1));
      h.clock.advance(const Duration(hours: 5, minutes: 59));
      expect((await h.service.check()).status, UpdateCheckStatus.skipped);
      expect(h.requests, hasLength(1));
      h.clock.advance(const Duration(minutes: 1));
      expect((await h.service.check()).status, UpdateCheckStatus.available);
      expect(h.requests, hasLength(2));
    });

    test('un intento fallido también cuenta', () async {
      final h = Harness(status: 500);
      await h.service.check();
      h.clock.advance(const Duration(hours: 1));
      expect((await h.service.check()).status, UpdateCheckStatus.skipped);
      expect(h.requests, hasLength(1));
    });

    test('la consulta manual no espera', () async {
      final h = Harness();
      await h.service.check();
      expect(
        (await h.service.check(force: true)).status,
        UpdateCheckStatus.available,
      );
      expect(h.requests, hasLength(2));
    });

    test('una hora guardada en el futuro no frena la consulta', () async {
      final h = Harness();
      h.store.state = UpdateStoredState(
        lastCheck: h.clock.now.add(const Duration(days: 30)),
      );
      expect((await h.service.check()).status, UpdateCheckStatus.available);
    });

    test('el límite sobrevive a reiniciar la app', () async {
      final h = Harness();
      await h.service.check();
      final again = Harness();
      again.store.state = h.store.state;
      expect((await again.service.check()).status, UpdateCheckStatus.skipped);
      expect(again.requests, isEmpty);
    });
  });

  group('aviso y cierre', () {
    test('el aviso aparece y se puede cerrar', () async {
      final h = Harness();
      await h.controller.checkOnStart();
      expect(h.controller.bannerVisible, isTrue);
      expect(h.controller.info!.version, '1.4.0');
      await h.controller.dismiss();
      expect(h.controller.bannerVisible, isFalse);
      // Ajustes lo sigue mostrando.
      expect(h.controller.hasUpdate, isTrue);
    });

    test('un aviso cerrado sigue cerrado al reiniciar la app', () async {
      final h = Harness();
      await h.controller.checkOnStart();
      await h.controller.dismiss();
      final again = Harness();
      again.store.state = h.store.state;
      await again.controller.checkOnStart();
      expect(again.controller.hasUpdate, isTrue);
      expect(again.controller.bannerVisible, isFalse);
    });

    test('una versión más nueva vuelve a mostrar el aviso', () async {
      final h = Harness();
      await h.controller.checkOnStart();
      await h.controller.dismiss();
      h.body = manifest(version: '1.5.0', versionCode: 9);
      h.clock.advance(const Duration(hours: 7));
      await h.controller.onResumed();
      expect(h.controller.info!.versionCode, 9);
      expect(h.controller.bannerVisible, isTrue);
    });

    test('la misma versión no reaparece tras cerrarla', () async {
      final h = Harness();
      await h.controller.checkOnStart();
      await h.controller.dismiss();
      h.clock.advance(const Duration(hours: 7));
      await h.controller.onResumed();
      expect(h.controller.bannerVisible, isFalse);
    });

    test('buscar a mano vuelve a mostrar el aviso cerrado', () async {
      final h = Harness();
      await h.controller.checkOnStart();
      await h.controller.dismiss();
      final status = await h.controller.checkNow();
      expect(status, UpdateCheckStatus.available);
      expect(h.controller.bannerVisible, isTrue);
    });

    test(
      'al abrir limpia restos y al volver dentro de 6 horas no consulta',
      () async {
        final h = Harness();
        await h.controller.checkOnStart();
        expect(h.platform.calls.first, 'cleanup');
        await h.controller.onResumed();
        expect(h.requests, hasLength(1));
      },
    );

    test('si ya no hay versión nueva el aviso desaparece', () async {
      final h = Harness();
      await h.controller.checkOnStart();
      h.platform.installedCode = 8;
      expect(await h.controller.checkNow(), UpdateCheckStatus.upToDate);
      expect(h.controller.hasUpdate, isFalse);
    });

    test(
      'una ficha guardada que el teléfono ya alcanzó no se muestra',
      () async {
        final h = Harness();
        await h.controller.checkOnStart();
        final again = Harness(status: 500);
        again.store.state = h.store.state;
        again.platform.installedCode = 8;
        await again.controller.checkOnStart();
        expect(again.controller.hasUpdate, isFalse);
      },
    );
  });

  group('actualizar', () {
    test(
      'descarga, verifica y abre el instalador solo tras el toque',
      () async {
        final h = Harness();
        await h.controller.checkOnStart();
        expect(h.platform.calls, isNot(contains('download')));
        expect(h.platform.calls, isNot(contains('install')));
        await h.controller.startUpdate();
        expect(
          h.platform.calls,
          containsAllInOrder(<String>['download', 'install']),
        );
        expect(h.controller.phase, UpdatePhase.installerOpened);
      },
    );

    test('muestra el avance mientras descarga', () async {
      final h = Harness();
      await h.controller.checkOnStart();
      h.platform.downloadGate = Completer<void>();
      final done = h.controller.startUpdate();
      await Future<void>.delayed(Duration.zero);
      expect(h.controller.phase, UpdatePhase.downloading);
      expect(h.controller.progress, 0.25);
      // Un segundo toque no empieza otra descarga.
      await h.controller.startUpdate();
      expect(
        h.platform.calls.where((call) => call == 'download'),
        hasLength(1),
      );
      h.platform.downloadGate!.complete();
      await done;
      expect(h.controller.phase, UpdatePhase.installerOpened);
    });

    test('una descarga inválida no instala y lo dice', () async {
      final h = Harness();
      await h.controller.checkOnStart();
      h.platform.downloadFails = UpdateFailure.invalid;
      await h.controller.startUpdate();
      expect(h.controller.phase, UpdatePhase.failed);
      expect(h.controller.problem, UpdateProblem.invalid);
      expect(h.platform.calls, isNot(contains('install')));
    });

    test('cada error nativo llega con su causa', () async {
      final causes = <UpdateFailure, UpdateProblem>{
        UpdateFailure.network: UpdateProblem.network,
        UpdateFailure.storage: UpdateProblem.storage,
        UpdateFailure.other: UpdateProblem.other,
      };
      for (final entry in causes.entries) {
        final h = Harness();
        await h.controller.checkOnStart();
        h.platform.downloadFails = entry.key;
        await h.controller.startUpdate();
        expect(h.controller.problem, entry.value);
        expect(h.platform.calls, isNot(contains('install')));
      }
    });

    test('un fallo del instalador no se da por instalado', () async {
      final h = Harness();
      await h.controller.checkOnStart();
      h.platform.installFails = UpdateFailure.invalid;
      await h.controller.startUpdate();
      expect(h.controller.phase, UpdatePhase.failed);
      expect(h.controller.problem, UpdateProblem.invalid);
    });

    test('sin permiso no abre el instalador y espera a que lo den', () async {
      final h = Harness();
      await h.controller.checkOnStart();
      h.platform.canInstall = false;
      await h.controller.startUpdate();
      expect(h.controller.phase, UpdatePhase.needsPermission);
      expect(h.platform.calls, isNot(contains('install')));
      expect(h.platform.calls, isNot(contains('settings')));

      await h.controller.openInstallSettings();
      expect(h.platform.calls, contains('settings'));

      // Vuelve sin haberlo dado: sigue esperando.
      await h.controller.onResumed();
      expect(h.controller.phase, UpdatePhase.needsPermission);

      // Vuelve con el permiso: queda lista, pero instala solo con otro toque.
      h.platform.canInstall = true;
      await h.controller.onResumed();
      expect(h.controller.phase, UpdatePhase.ready);
      expect(h.platform.calls, isNot(contains('install')));
      await h.controller.install();
      expect(h.platform.calls, contains('install'));
      expect(h.controller.phase, UpdatePhase.installerOpened);
    });

    test('si el instalador se cancela vuelve a ofrecerse', () async {
      final h = Harness();
      await h.controller.checkOnStart();
      await h.controller.startUpdate();
      h.controller.installerClosed();
      expect(h.controller.phase, UpdatePhase.available);
    });

    test('sin ficha no hace nada', () async {
      final h = Harness(status: 500);
      await h.controller.checkOnStart();
      await h.controller.startUpdate();
      expect(h.platform.calls, isNot(contains('download')));
    });
  });

  group('canal nativo', () {
    const channel = MethodChannel('dev.slimes.countersign/update');
    final binding = TestWidgetsFlutterBinding.ensureInitialized();

    tearDown(() {
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    });

    UpdateInfo info() => UpdateInfo.tryParse(manifest())!;

    test(
      'manda a Kotlin solo lo que dice la ficha, sin rutas ni URL',
      () async {
        MethodCall? seen;
        binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
          call,
        ) async {
          seen = call;
          return null;
        });
        await MethodChannelUpdatePlatform().download(
          info(),
          onProgress: (_, _) {},
        );
        expect(seen!.method, 'download');
        expect((seen!.arguments as Map).keys.toSet(), <String>{
          'version',
          'versionCode',
          'size',
          'sha256',
          'certSha256',
        });
      },
    );

    test('traduce los códigos de error', () async {
      final codes = <String, UpdateFailure>{
        'network': UpdateFailure.network,
        'invalid': UpdateFailure.invalid,
        'missing': UpdateFailure.invalid,
        'storage': UpdateFailure.storage,
        'permission': UpdateFailure.permission,
        'noInstaller': UpdateFailure.other,
        'busy': UpdateFailure.other,
      };
      for (final entry in codes.entries) {
        binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
          call,
        ) async {
          throw PlatformException(code: entry.key);
        });
        await expectLater(
          MethodChannelUpdatePlatform().download(info(), onProgress: (_, _) {}),
          throwsA(
            isA<UpdateException>().having(
              (e) => e.failure,
              'failure',
              entry.value,
            ),
          ),
          reason: entry.key,
        );
      }
    });

    test('la versión instalada debe venir completa', () async {
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        return <String, Object?>{'versionCode': 0, 'versionName': '1.0.0'};
      });
      await expectLater(
        MethodChannelUpdatePlatform().installedApp(),
        throwsA(isA<UpdateException>()),
      );
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        return <String, Object?>{'versionCode': 7, 'versionName': '1.3.1'};
      });
      final app = await MethodChannelUpdatePlatform().installedApp();
      expect(app.versionCode, 7);
    });
  });

  group('almacén', () {
    test('un valor ilegible equivale a no tener nada', () {
      for (final raw in <String?>[
        null,
        '',
        'no json',
        '[]',
        '{"lastCheck":"x"}',
      ]) {
        final state = UpdateStoredState.decode(raw);
        expect(state.lastCheck, isNull, reason: '$raw');
        expect(state.dismissedCode, isNull, reason: '$raw');
      }
    });

    test('ida y vuelta', () {
      final state = UpdateStoredState(
        lastCheck: DateTime.utc(2026, 12, 21),
        dismissedCode: 8,
        latest: UpdateInfo.tryParse(manifest()),
      );
      final back = UpdateStoredState.decode(state.encode());
      expect(back.lastCheck, state.lastCheck);
      expect(back.dismissedCode, 8);
      expect(back.latest, state.latest);
    });

    test('guarda en una clave propia del almacén seguro', () async {
      final security = FakeSecurityService();
      final store = SecureUpdateStore(security);
      await store.save(UpdateStoredState(dismissedCode: 8));
      expect(
        UpdateStoredState.decode(await security.readSecure('update.v1'))
            .dismissedCode,
        8,
      );
      expect((await store.load()).dismissedCode, 8);
    });
  });

  group('pantallas', () {
    Widget app(Widget child) => MaterialApp(
      locale: const Locale('es'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      theme: buildCsTheme(Brightness.light),
      home: Scaffold(body: SingleChildScrollView(child: child)),
    );

    testWidgets('el aviso muestra la versión, descarga y se cierra', (
      tester,
    ) async {
      final h = Harness();
      await tester.runAsync(h.controller.checkOnStart);
      await tester.pumpWidget(app(UpdateBanner(updates: h.controller)));
      expect(find.text('Hay una versión nueva (1.4.0)'), findsOneWidget);
      expect(find.text('Actualizar'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('update-start')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
      expect(h.platform.calls, contains('install'));

      await tester.tap(find.byKey(const ValueKey('update-dismiss')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('update-banner')), findsNothing);
    });

    testWidgets('sin versión nueva no hay aviso', (tester) async {
      final h = Harness(body: manifest(versionCode: 7));
      await tester.runAsync(h.controller.checkOnStart);
      await tester.pumpWidget(app(UpdateBanner(updates: h.controller)));
      expect(find.byKey(const ValueKey('update-banner')), findsNothing);
    });

    testWidgets('descargas inválidas dicen que no es Countersign', (
      tester,
    ) async {
      final h = Harness();
      await tester.runAsync(h.controller.checkOnStart);
      h.platform.downloadFails = UpdateFailure.invalid;
      await tester.pumpWidget(app(UpdateBanner(updates: h.controller)));
      await tester.tap(find.byKey(const ValueKey('update-start')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('La descarga no es una versión válida de Countersign'),
        findsOneWidget,
      );
      expect(h.platform.calls, isNot(contains('install')));
    });

    testWidgets('sin permiso explica y ofrece abrir los ajustes', (
      tester,
    ) async {
      final h = Harness();
      await tester.runAsync(h.controller.checkOnStart);
      h.platform.canInstall = false;
      await tester.pumpWidget(app(UpdateBanner(updates: h.controller)));
      await tester.tap(find.byKey(const ValueKey('update-start')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Android necesita tu permiso'),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('update-open-settings')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
      expect(h.platform.calls, contains('settings'));
    });

    testWidgets('ajustes muestra la versión y busca a mano', (tester) async {
      final h = Harness(body: manifest(versionCode: 7));
      await tester.pumpWidget(
        app(UpdateSettingsSection(updates: h.controller)),
      );
      await tester.tap(find.byKey(const ValueKey('update-check')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
      expect(find.text('Versión instalada: 1.3.1'), findsOneWidget);
      expect(find.text('Tienes la última versión.'), findsOneWidget);
      expect(h.requests, hasLength(1));

      // A mano no espera las 6 horas.
      await tester.tap(find.byKey(const ValueKey('update-check')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
      expect(h.requests, hasLength(2));
    });

    testWidgets('ajustes avisa si no pudo comprobar', (tester) async {
      final h = Harness(status: 500);
      await tester.pumpWidget(
        app(UpdateSettingsSection(updates: h.controller)),
      );
      await tester.tap(find.byKey(const ValueKey('update-check')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('No se pudo comprobar'), findsOneWidget);
    });

    testWidgets('ajustes ofrece actualizar aunque se haya cerrado el aviso', (
      tester,
    ) async {
      final h = Harness();
      await tester.runAsync(h.controller.checkOnStart);
      await tester.runAsync(h.controller.dismiss);
      await tester.pumpWidget(
        app(UpdateSettingsSection(updates: h.controller)),
      );
      expect(find.text('Hay una versión nueva (1.4.0)'), findsOneWidget);
      expect(find.byKey(const ValueKey('update-start')), findsOneWidget);
    });
  });
}
