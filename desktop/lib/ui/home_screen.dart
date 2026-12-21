import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../state/csign_controller.dart';
import 'common.dart';
import 'request_screen.dart';
import 'requests_view.dart';
import 'theme.dart';
import 'this_pc_view.dart';
import 'vault_view.dart';

/// Las tres secciones de la ventana.
enum HomeSection { requests, vault, thisPc }

/// El marco de la app: riel lateral con ancho suficiente, barra inferior si
/// la ventana es angosta, y la sección elegida.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.controller});

  final CsignController controller;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  Timer? _ticker;
  HomeSection _section = HomeSection.requests;
  int _seenVaultTicket = 0;
  String? _seenActiveId;

  CsignController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _seenVaultTicket = controller.vaultFocusTicket;
    _seenActiveId = controller.activeRequest?.id;
    controller.addListener(_onController);
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) {
        return;
      }
      controller.expireLocal();
      setState(() {});
    });
  }

  @override
  void dispose() {
    controller.removeListener(_onController);
    _ticker?.cancel();
    super.dispose();
  }

  /// Lo que llega de fuera lleva a la sección que corresponde: una solicitud
  /// nueva a Solicitudes, «Abrir bóveda…» de la bandeja a Bóveda.
  void _onController() {
    if (!mounted) {
      return;
    }
    var next = _section;
    final ticket = controller.vaultFocusTicket;
    if (ticket != _seenVaultTicket) {
      _seenVaultTicket = ticket;
      next = HomeSection.vault;
    }
    final activeId = controller.activeRequest?.id;
    if (activeId != _seenActiveId) {
      _seenActiveId = activeId;
      if (activeId != null) {
        next = HomeSection.requests;
      }
    }
    if (next != _section) {
      setState(() {
        _section = next;
      });
    }
  }

  void _select(HomeSection section) {
    if (section != _section) {
      setState(() {
        _section = section;
      });
    }
  }

  void _showMessage(String text) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _lock() async {
    final l10n = context.l10n;
    try {
      await controller.lock();
      _showMessage(l10n.homeVaultLocked);
    } on Object catch (error) {
      _showMessage(agentErrorMessage(error, l10n));
    }
  }

  String _title(HomeSection section) {
    final l10n = context.l10n;
    return switch (section) {
      HomeSection.requests => l10n.homeTabRequests,
      HomeSection.vault => l10n.homeTabVault,
      HomeSection.thisPc => l10n.homeTabThisPc,
    };
  }

  Widget _body(HomeSection section, {required bool wide}) {
    return switch (section) {
      HomeSection.requests => RequestsView(controller: controller, wide: wide),
      HomeSection.vault => VaultView(
        controller: controller,
        focusTicket: controller.vaultFocusTicket,
      ),
      HomeSection.thisPc => ThisPcView(
        controller: controller,
        onLock: _lock,
        onOpenVault: () => _select(HomeSection.vault),
        onMessage: _showMessage,
      ),
    };
  }

  /// Ícono con insignia con la cuenta de lo pendiente, si hay.
  Widget _badged(IconData icon, int count) {
    return Badge(
      isLabelVisible: count > 0,
      label: MediaQuery.withClampedTextScaling(
        maxScaleFactor: 1.2,
        child: Text('$count'),
      ),
      child: Icon(icon),
    );
  }

  int _badgeFor(HomeSection section) {
    return switch (section) {
      HomeSection.requests => controller.pendingCount,
      HomeSection.vault =>
        controller.vaultOpen && (controller.status.sync?.active ?? false)
            ? controller.status.sync!.pending
            : 0,
      HomeSection.thisPc => 0,
    };
  }

  static const Map<HomeSection, (IconData, IconData)> _icons =
      <HomeSection, (IconData, IconData)>{
        HomeSection.requests: (Icons.inbox_outlined, Icons.inbox),
        HomeSection.vault: (Icons.key_outlined, Icons.key),
        HomeSection.thisPc: (Icons.settings_outlined, Icons.settings),
      };

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final colors = CsColors.of(context);
        return LayoutBuilder(
          builder: (context, constraints) {
            final wide = constraints.maxWidth >= CsSpace.wideBreakpoint;
            final active = controller.activeRequest;
            if (active != null && !wide) {
              return RequestScreen(
                key: ValueKey('request-${active.id}'),
                controller: controller,
                request: active,
              );
            }
            final content = Column(
              children: [
                if (!controller.agentOnline) const AgentDownBanner(),
                Expanded(child: _body(_section, wide: wide)),
              ],
            );
            if (wide) {
              return Scaffold(
                backgroundColor: colors.background,
                body: Row(
                  children: [
                    _rail(context),
                    VerticalDivider(width: 1, color: colors.line),
                    Expanded(
                      child: Column(
                        children: [
                          _titleBar(context),
                          Expanded(child: content),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            }
            return Scaffold(
              backgroundColor: colors.background,
              appBar: AppBar(title: Text(_title(_section))),
              body: content,
              bottomNavigationBar: NavigationBar(
                selectedIndex: _section.index,
                onDestinationSelected: (index) =>
                    _select(HomeSection.values[index]),
                destinations: <NavigationDestination>[
                  for (final section in HomeSection.values)
                    NavigationDestination(
                      icon: _badged(_icons[section]!.$1, _badgeFor(section)),
                      selectedIcon: _badged(
                        _icons[section]!.$2,
                        _badgeFor(section),
                      ),
                      label: _title(section),
                    ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _titleBar(BuildContext context) {
    return AppBar(
      automaticallyImplyLeading: false,
      title: Text(_title(_section)),
    );
  }

  Widget _rail(BuildContext context) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    return NavigationRail(
      selectedIndex: _section.index,
      onDestinationSelected: (index) => _select(HomeSection.values[index]),
      leading: Padding(
        padding: const EdgeInsets.symmetric(vertical: CsSpace.s16),
        child: Image.asset(
          'assets/icons/app_icon.png',
          width: 32,
          height: 32,
          excludeFromSemantics: true,
        ),
      ),
      trailing: Expanded(
        child: Align(
          alignment: Alignment.bottomCenter,
          child: Padding(
            padding: const EdgeInsets.only(bottom: CsSpace.s16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  key: const ValueKey('rail-lock'),
                  tooltip: l10n.homeNavLockTooltip,
                  icon: Icon(
                    controller.vaultOpen
                        ? Icons.lock_open_outlined
                        : Icons.lock_outline,
                  ),
                  onPressed: controller.vaultOpen ? _lock : null,
                ),
                const SizedBox(height: CsSpace.s8),
                Tooltip(
                  message: controller.agentOnline
                      ? l10n.homeAgentRunning
                      : l10n.homeAgentStopped,
                  child: Container(
                    key: const ValueKey('rail-agent-dot'),
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: controller.agentOnline
                          ? colors.primary
                          : colors.bad,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
      destinations: <NavigationRailDestination>[
        for (final section in HomeSection.values)
          NavigationRailDestination(
            icon: _badged(_icons[section]!.$1, _badgeFor(section)),
            selectedIcon: _badged(_icons[section]!.$2, _badgeFor(section)),
            label: Text(_title(section)),
          ),
      ],
    );
  }
}
