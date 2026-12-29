import 'package:flutter/material.dart';

import 'l10n/l10n.dart';
import 'state/csign_controller.dart';
import 'ui/home_screen.dart';
import 'ui/numpad_digits.dart';
import 'ui/theme.dart';

class CsApp extends StatefulWidget {
  const CsApp({super.key, required this.controller});

  final CsignController controller;

  @override
  State<CsApp> createState() => _CsAppState();
}

class _CsAppState extends State<CsApp> {
  late final AppLifecycleListener _lifecycle;

  CsignController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: controller.syncIfStale);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      onGenerateTitle: (context) => context.l10n.appTitle,
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      debugShowCheckedModeBanner: false,
      theme: buildCsTheme(Brightness.light),
      darkTheme: buildCsTheme(Brightness.dark),
      themeMode: ThemeMode.system,
      builder: (context, child) =>
          NumpadDigits(child: child ?? const SizedBox.shrink()),
      home: HomeScreen(controller: controller),
    );
  }
}
