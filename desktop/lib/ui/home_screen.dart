import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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

  /// Una llave por solicitud: al cambiar de solicitud el estado es nuevo y los
  /// campos escritos se borran; los atajos alcanzan al detalle por ella.
  final Map<String, GlobalKey<RequestScreenState>> _requestKeys =
      <String, GlobalKey<RequestScreenState>>{};
  final GlobalKey<VaultViewState> _vaultKey = GlobalKey<VaultViewState>();

  /// Si el último dibujo usó el riel (ancho) o la barra (angosto).
  bool _wide = true;

  GlobalKey<RequestScreenState> _keyFor(String id) =>
      _requestKeys.putIfAbsent(id, GlobalKey<RequestScreenState>.new);

  CsignController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _seenVaultTicket = controller.vaultFocusTicket;
    _seenActiveId = controller.activeRequest?.id;
    controller.addListener(_onController);
    HardwareKeyboard.instance.addHandler(_onKey);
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
    HardwareKeyboard.instance.removeHandler(_onKey);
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
    _requestKeys.removeWhere(
      (id, _) => id != activeId && controller.requestById(id) == null,
    );
    if (next != _section) {
      setState(() {
        _section = next;
      });
    }
  }

  /// Atajos de teclado. Con un diálogo o un menú abierto no hacen nada.
  /// Ninguno rechaza o aprueba por una tecla suelta: Esc solo cierra, Enter
  /// solo cuenta dentro del campo del PIN y aprobar es Ctrl+Enter.
  bool _onKey(KeyEvent event) {
    if (!mounted || event is! KeyDownEvent) {
      return false;
    }
    if (ModalRoute.of(context)?.isCurrent != true) {
      return false;
    }
    final keyboard = HardwareKeyboard.instance;
    final ctrl = keyboard.isControlPressed;
    final shift = keyboard.isShiftPressed;
    final key = event.logicalKey;
    final inText =
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<EditableText>() !=
        null;
    final wide = _wide;
    final active = controller.activeRequest;
    final request = active == null ? null : _requestKeys[active.id];
    // En angosto, con una solicitud abierta no se ven las secciones.
    final sectionsVisible = wide || active == null;
    // Aprobar o rechazar por teclado solo sobre la solicitud que está a la
    // vista: en ancho, únicamente dentro de la sección Solicitudes.
    final requestVisible =
        active != null && (!wide || _section == HomeSection.requests);

    if (ctrl && !shift) {
      final number = <LogicalKeyboardKey, HomeSection>{
        LogicalKeyboardKey.digit1: HomeSection.requests,
        LogicalKeyboardKey.digit2: HomeSection.vault,
        LogicalKeyboardKey.digit3: HomeSection.thisPc,
      }[key];
      if (number != null) {
        if (!sectionsVisible) {
          return false;
        }
        _select(number);
        return true;
      }
      if (key == LogicalKeyboardKey.keyL) {
        if (controller.vaultOpen) {
          _lock();
        }
        return true;
      }
      if (key == LogicalKeyboardKey.keyN) {
        if (sectionsVisible &&
            _section == HomeSection.vault &&
            controller.vaultOpen) {
          _vaultKey.currentState?.openAdd();
          return true;
        }
        return false;
      }
      if (key == LogicalKeyboardKey.enter ||
          key == LogicalKeyboardKey.numpadEnter) {
        final state = request?.currentState;
        if (requestVisible && state != null && state.mounted) {
          state.approveFromShortcut();
          return true;
        }
        return false;
      }
    }
    if (ctrl && shift && key == LogicalKeyboardKey.delete) {
      final state = request?.currentState;
      if (requestVisible && state != null && state.mounted) {
        state.denyFromShortcut();
        return true;
      }
      return false;
    }
    if (ctrl || keyboard.isAltPressed || keyboard.isMetaPressed) {
      return false;
    }
    if (key == LogicalKeyboardKey.f5) {
      if (_section == HomeSection.vault && controller.vaultOpen) {
        _vaultKey.currentState?.refresh();
      } else {
        controller.refreshStatus().ignore();
      }
      return true;
    }
    if (key == LogicalKeyboardKey.escape) {
      final state = request?.currentState;
      if (active != null && state != null && state.mounted) {
        return state.escape(inTextField: inText);
      }
      final vault = _vaultKey.currentState;
      if (!inText &&
          sectionsVisible &&
          _section == HomeSection.vault &&
          vault != null &&
          vault.hasSelection) {
        vault.clearSelection();
        return true;
      }
      return false;
    }
    if (inText) {
      return false;
    }
    if (key == LogicalKeyboardKey.delete) {
      final vault = _vaultKey.currentState;
      if (sectionsVisible &&
          _section == HomeSection.vault &&
          vault != null &&
          vault.hasSelection) {
        vault.removeSelected();
        return true;
      }
      return false;
    }
    if (wide &&
        _section == HomeSection.requests &&
        (key == LogicalKeyboardKey.arrowDown ||
            key == LogicalKeyboardKey.arrowUp)) {
      final pending = controller.pendingRequests;
      if (pending.isEmpty) {
        return false;
      }
      final index = pending.indexWhere((item) => item.id == active?.id);
      final next = key == LogicalKeyboardKey.arrowDown
          ? (index < 0 ? 0 : (index + 1).clamp(0, pending.length - 1))
          : (index < 0 ? 0 : (index - 1).clamp(0, pending.length - 1));
      // Moverse por la lista solo muestra la solicitud; no la responde.
      controller.openRequest(pending[next].id);
      return true;
    }
    return false;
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
      HomeSection.requests => RequestsView(
        controller: controller,
        wide: wide,
        detailKey: controller.activeRequest == null
            ? null
            : _keyFor(controller.activeRequest!.id),
      ),
      HomeSection.vault => VaultView(
        key: _vaultKey,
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
            _wide = wide;
            final active = controller.activeRequest;
            if (active != null && !wide) {
              return RequestScreen(
                key: _keyFor(active.id),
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
                      tooltip: context.l10n.homeNavShortcutTooltip(
                        _title(section),
                        section.index + 1,
                      ),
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
    // Sobre una lista centrada, el título empieza donde empieza la lista.
    final overList = switch (_section) {
      HomeSection.requests => false,
      HomeSection.vault => controller.vaultOpen,
      HomeSection.thisPc => true,
    };
    return LayoutBuilder(
      builder: (context, constraints) => AppBar(
        automaticallyImplyLeading: false,
        titleSpacing: overList ? readingMargin(constraints.maxWidth) : null,
        title: Text(_title(_section)),
      ),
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
          errorBuilder: (context, error, stackTrace) => Icon(
            Icons.verified_user_outlined,
            size: 32,
            color: CsColors.of(context).primary,
          ),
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
