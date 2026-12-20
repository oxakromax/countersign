import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'services/push_service.dart';
import 'state/app_controller.dart';
import 'ui/request_screen.dart';
import 'ui/state_load_views.dart';
import 'ui/shell.dart';
import 'ui/theme.dart';

class CountersignApp extends StatefulWidget {
  const CountersignApp({super.key, required this.controller});

  final AppController controller;

  @override
  State<CountersignApp> createState() => _CountersignAppState();
}

class _CountersignAppState extends State<CountersignApp>
    with WidgetsBindingObserver {
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  final GlobalKey<ScaffoldMessengerState> _messengerKey =
      GlobalKey<ScaffoldMessengerState>();
  StreamSubscription<PushTarget>? _openSubscription;

  AppController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _openSubscription = controller.openTargets.listen((target) {
      unawaited(_handleOpenTarget(target));
    });
    unawaited(controller.initialize());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_openSubscription?.cancel());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        controller.isInitialized &&
        !controller.storageBlocked) {
      unawaited(controller.checkSecurityStatus());
    }
  }

  Future<void> _handleOpenTarget(PushTarget target) async {
    final result = await controller.resolvePushTargetResult(target);
    if (!mounted) {
      return;
    }
    final pending = result.request;
    if (pending == null || result.status != PushResolveStatus.found) {
      _messengerKey.currentState?.showSnackBar(
        SnackBar(
          content: Text(
            result.status == PushResolveStatus.unavailable
                ? 'No se pudo comprobar la solicitud. Revisa la conexión.'
                : 'La solicitud ya no está disponible (venció o ya se respondió).',
          ),
        ),
      );
      return;
    }
    await _navigatorKey.currentState?.push<void>(
      MaterialPageRoute<void>(
        builder: (_) => RequestScreen(controller: controller, request: pending),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Countersign',
      debugShowCheckedModeBanner: false,
      navigatorKey: _navigatorKey,
      scaffoldMessengerKey: _messengerKey,
      theme: buildCsTheme(Brightness.light),
      darkTheme: buildCsTheme(Brightness.dark),
      themeMode: ThemeMode.system,
      locale: const Locale('es', 'CL'),
      supportedLocales: const [Locale('es', 'CL'), Locale('es')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          if (!controller.isInitialized) {
            return Scaffold(
              body: Center(
                child: Semantics(
                  label: 'Cargando countersign',
                  child: const CircularProgressIndicator(),
                ),
              ),
            );
          }
          if (controller.stateLoadFailed) {
            return StateLoadFailedView(controller: controller);
          }
          if (controller.stateCorrupt) {
            return CorruptStateView(controller: controller);
          }
          return MainShell(controller: controller);
        },
      ),
    );
  }
}
