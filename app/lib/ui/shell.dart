import 'package:flutter/material.dart';

import '../state/app_controller.dart';
import 'credentials_screen.dart';
import 'home_screen.dart';
import 'settings_screen.dart';
import 'theme.dart';

class MainShell extends StatefulWidget {
  const MainShell({super.key, required this.controller});

  final AppController controller;

  @override
  State<MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<MainShell> {
  int _index = 0;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    return Scaffold(
      backgroundColor: colors.background,
      body: switch (_index) {
        0 => HomeScreen(
          key: const ValueKey('home-screen'),
          controller: widget.controller,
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
        ),
      },
      bottomNavigationBar: NavigationBar(
        selectedIndex: _index,
        onDestinationSelected: (value) {
          setState(() {
            _index = value;
          });
        },
        destinations: const [
          NavigationDestination(
            key: ValueKey('nav-solicitudes'),
            icon: Icon(Icons.list),
            label: 'Solicitudes',
          ),
          NavigationDestination(
            key: ValueKey('nav-credenciales'),
            icon: Icon(Icons.key),
            label: 'Credenciales',
          ),
          NavigationDestination(
            key: ValueKey('nav-pc'),
            icon: Icon(Icons.computer),
            label: 'PC',
          ),
        ],
      ),
    );
  }
}
