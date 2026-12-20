import 'package:flutter/material.dart';

import 'l10n/l10n.dart';
import 'state/csign_controller.dart';
import 'ui/home_screen.dart';
import 'ui/request_screen.dart';
import 'ui/theme.dart';

class CsApp extends StatelessWidget {
  const CsApp({super.key, required this.controller});

  final CsignController controller;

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
      home: ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final active = controller.activeRequest;
          if (active != null) {
            return RequestScreen(
              key: ValueKey('request-${active.id}'),
              controller: controller,
              request: active,
            );
          }
          return HomeScreen(controller: controller);
        },
      ),
    );
  }
}
