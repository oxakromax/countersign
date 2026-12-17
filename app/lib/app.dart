import 'dart:async';

import 'package:flutter/material.dart';

import 'services/push_service.dart';
import 'state/app_controller.dart';
import 'ui/home_screen.dart';
import 'ui/request_screen.dart';

class VistobuenoApp extends StatefulWidget {
  const VistobuenoApp({super.key, required this.controller});

  final AppController controller;

  @override
  State<VistobuenoApp> createState() => _VistobuenoAppState();
}

class _VistobuenoAppState extends State<VistobuenoApp> {
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  final GlobalKey<ScaffoldMessengerState> _messengerKey =
      GlobalKey<ScaffoldMessengerState>();
  StreamSubscription<PushTarget>? _openSubscription;

  AppController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _openSubscription = controller.openTargets.listen((target) {
      unawaited(_handleOpenTarget(target));
    });
    unawaited(controller.initialize());
  }

  @override
  void dispose() {
    unawaited(_openSubscription?.cancel());
    super.dispose();
  }

  Future<void> _handleOpenTarget(PushTarget target) async {
    final pending = await controller.resolvePushTarget(target);
    if (!mounted) {
      return;
    }
    if (pending == null) {
      _messengerKey.currentState?.showSnackBar(
        const SnackBar(
          content: Text(
            'La solicitud ya no está disponible (venció o ya se respondió).',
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
    const seed = Color(0xFF0B6E4F);
    final lightTheme = ThemeData(
      useMaterial3: true,
      colorScheme: ColorScheme.fromSeed(seedColor: seed),
    );
    final darkTheme = ThemeData(
      useMaterial3: true,
      colorScheme: ColorScheme.fromSeed(
        seedColor: seed,
        brightness: Brightness.dark,
      ),
    );
    return MaterialApp(
      title: 'vistobueno',
      debugShowCheckedModeBanner: false,
      navigatorKey: _navigatorKey,
      scaffoldMessengerKey: _messengerKey,
      theme: lightTheme,
      darkTheme: darkTheme,
      themeMode: ThemeMode.system,
      home: ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          if (!controller.isInitialized) {
            return Scaffold(
              body: Center(
                child: Semantics(
                  label: 'Cargando vistobueno',
                  child: const CircularProgressIndicator(),
                ),
              ),
            );
          }
          return HomeScreen(controller: controller);
        },
      ),
    );
  }
}
