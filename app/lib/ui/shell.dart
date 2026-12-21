import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../state/app_controller.dart';
import '../state/update_controller.dart';
import 'credentials_screen.dart';
import 'home_screen.dart';
import 'settings_screen.dart';
import 'theme.dart';

class MainShell extends StatefulWidget {
  const MainShell({super.key, required this.controller, this.updates});

  final AppController controller;
  final UpdateController? updates;

  @override
  State<MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<MainShell> {
  int _index = 0;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    return Scaffold(
      backgroundColor: colors.background,
      body: switch (_index) {
        0 => HomeScreen(
          key: const ValueKey('home-screen'),
          controller: widget.controller,
          updates: widget.updates,
          onOpenPc: () {
            setState(() {
              _index = 2;
            });
          },
        ),
        1 => CredentialsScreen(
          key: const ValueKey('credentials-screen'),
          controller: widget.controller,
        ),
        _ => SettingsScreen(
          key: const ValueKey('settings-screen'),
          controller: widget.controller,
          updates: widget.updates,
        ),
      },
      bottomNavigationBar: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: colors.line)),
        ),
        child: NavigationBar(
          selectedIndex: _index,
          onDestinationSelected: (value) {
            setState(() {
              _index = value;
            });
          },
          destinations: [
            NavigationDestination(
              key: const ValueKey('nav-solicitudes'),
              icon: const Icon(Icons.inbox_outlined),
              selectedIcon: const Icon(Icons.inbox),
              label: l10n.shellRequests,
            ),
            NavigationDestination(
              key: const ValueKey('nav-credenciales'),
              icon: const Icon(Icons.key_outlined),
              selectedIcon: const Icon(Icons.key),
              label: l10n.shellCredentials,
            ),
            NavigationDestination(
              key: const ValueKey('nav-pc'),
              icon: const Icon(Icons.settings_outlined),
              selectedIcon: const Icon(Icons.settings),
              label: l10n.shellPc,
            ),
          ],
        ),
      ),
    );
  }
}
