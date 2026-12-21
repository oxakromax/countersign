import 'dart:async';

import 'package:flutter/material.dart';

import 'l10n/l10n.dart';
import 'services/push_service.dart';
import 'state/app_controller.dart';
import 'state/update_controller.dart';
import 'ui/request_screen.dart';
import 'ui/state_load_views.dart';
import 'ui/shell.dart';
import 'ui/theme.dart';
import 'ui/vault_screen.dart';

class CountersignApp extends StatefulWidget {
  const CountersignApp({super.key, required this.controller, this.updates});

  final AppController controller;

  /// Avisos de versión nueva; sin él la app no consulta nada.
  final UpdateController? updates;

  @override
  State<CountersignApp> createState() => _CountersignAppState();
}

class _CountersignAppState extends State<CountersignApp>
    with WidgetsBindingObserver {
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  final GlobalKey<ScaffoldMessengerState> _messengerKey =
      GlobalKey<ScaffoldMessengerState>();
  StreamSubscription<PushTarget>? _openSubscription;
  StreamSubscription<String>? _openVaultSubscription;

  AppController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _openSubscription = controller.openTargets.listen((target) {
      unawaited(_handleOpenTarget(target));
    });
    _openVaultSubscription = controller.openVaults.listen(_handleOpenVault);
    unawaited(controller.initialize());
    final updates = widget.updates;
    if (updates != null) {
      unawaited(updates.checkOnStart());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_openSubscription?.cancel());
    unawaited(_openVaultSubscription?.cancel());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      final updates = widget.updates;
      if (updates != null) {
        updates.installerClosed();
        unawaited(updates.onResumed());
      }
    }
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
                ? deviceL10n.appRequestCheckFailed
                : deviceL10n.appRequestGone,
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

  void _handleOpenVault(String mailbox) {
    if (!mounted || controller.pairingForMailbox(mailbox) == null) {
      return;
    }
    unawaited(
      _navigatorKey.currentState?.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => VaultScreen(controller: controller, mailbox: mailbox),
        ),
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
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      home: ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          if (!controller.isInitialized) {
            return Scaffold(
              body: Center(
                child: Semantics(
                  label: context.l10n.appLoading,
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
          return MainShell(controller: controller, updates: widget.updates);
        },
      ),
    );
  }
}
