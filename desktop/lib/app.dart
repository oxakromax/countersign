import 'package:flutter/material.dart';

import 'state/vb_controller.dart';
import 'ui/home_screen.dart';
import 'ui/request_screen.dart';
import 'ui/theme.dart';

class VbApp extends StatelessWidget {
  const VbApp({super.key, required this.controller});

  final VbController controller;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Visto Bueno',
      debugShowCheckedModeBanner: false,
      theme: buildVbTheme(Brightness.light),
      darkTheme: buildVbTheme(Brightness.dark),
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
