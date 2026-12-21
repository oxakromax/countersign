import 'dart:async';
import 'dart:io';
import 'dart:ui' show Size;

import 'package:tray_manager/tray_manager.dart' as tray;
import 'package:window_manager/window_manager.dart' as wm;

import '../l10n/l10n.dart';
import '../state/csign_controller.dart';

/// Ventana principal y bandeja del sistema. La ventana se esconde al
/// cerrarla; solo "Salir" en la bandeja termina la app.
class DesktopHost {
  DesktopHost({required this.controller});

  final CsignController controller;

  wm.Window? _window;
  tray.TrayIcon? _trayIcon;
  tray.Menu? _menu;
  final List<tray.MenuItem> _menuItems = <tray.MenuItem>[];
  tray.MenuItem? _lockItem;
  int _lastPendingCount = -1;
  bool _quitting = false;
  bool _listeningController = false;
  bool _shouldShow = false;
  bool _autoShown = false;

  Future<void> init({required bool hidden}) async {
    _window = await _findWindow();
    final window = _window;
    if (window != null) {
      window.title = deviceL10n.hostAppTitle;
      window.minimumSize = const Size(420, 600).toNative();
      window.center();
      window.addListener((event) {
        if (event is wm.WindowCloseRequestedEvent) {
          if (_quitting) {
            return;
          }
          event.request.cancel();
          window.hide();
        }
      });
      if (hidden && !_shouldShow) {
        window.hide();
      } else {
        window.show();
        window.focus();
      }
    }
    await _initTray();
    controller.addListener(_onControllerChanged);
    _listeningController = true;
    _onControllerChanged();
  }

  Future<wm.Window?> _findWindow() async {
    for (var i = 0; i < 40; i++) {
      final current = wm.WindowManager.instance.getCurrent();
      if (current != null) {
        return current;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return null;
  }

  Future<void> _initTray() async {
    try {
      final icon = tray.TrayIcon.create();
      if (icon == null) {
        return;
      }
      _trayIcon = icon;
      final l10n = deviceL10n;
      icon.icon = tray.ImageAsset.fromAsset('assets/icons/tray_icon.png');
      icon.setTooltip(l10n.hostAppTitle);
      icon.addListener((event) {
        if (event is tray.TrayIconClickedEvent) {
          unawaited(showWindow());
        }
      });

      final menu = tray.Menu.create();
      if (menu == null) {
        return;
      }
      _menu = menu;

      final openItem = tray.MenuItem.createWithLabelAndType(
        l10n.hostOpen,
        tray.MenuItemType.normal,
      );
      final lockItem = tray.MenuItem.createWithLabelAndType(
        l10n.hostOpenVault,
        tray.MenuItemType.normal,
      );
      final forgetItem = tray.MenuItem.createWithLabelAndType(
        l10n.hostForgetRemembered,
        tray.MenuItemType.normal,
      );
      final quitItem = tray.MenuItem.createWithLabelAndType(
        l10n.hostQuit,
        tray.MenuItemType.normal,
      );
      final separator = tray.MenuItem.createWithLabelAndType(
        '',
        tray.MenuItemType.separator,
      );
      _lockItem = lockItem;

      openItem?.addListener((event) {
        if (event is tray.MenuItemClickedEvent) {
          unawaited(showWindow());
        }
      });
      lockItem?.addListener((event) {
        if (event is tray.MenuItemClickedEvent) {
          unawaited(_lockOrOpen());
        }
      });
      forgetItem?.addListener((event) {
        if (event is tray.MenuItemClickedEvent) {
          unawaited(_forgetFromTray());
        }
      });
      quitItem?.addListener((event) {
        if (event is tray.MenuItemClickedEvent) {
          unawaited(_quit());
        }
      });

      for (final item in <tray.MenuItem?>[
        openItem,
        lockItem,
        forgetItem,
        separator,
        quitItem,
      ]) {
        if (item != null) {
          _menuItems.add(item);
          menu.addItem(item);
        }
      }
      icon.setContextMenu(menu);
      icon.setContextMenuTrigger(tray.ContextMenuTrigger.rightClicked);
      icon.setVisible(true);
    } on Object {
      // Si no hay bandeja disponible, la ventana sigue funcionando.
    }
  }

  void _onControllerChanged() {
    final pending = controller.pendingCount;
    final l10n = deviceL10n;
    final icon = _trayIcon;
    if (icon != null && pending != _lastPendingCount) {
      _lastPendingCount = pending;
      try {
        icon.icon = tray.ImageAsset.fromAsset(
          pending > 0
              ? 'assets/icons/tray_pending.png'
              : 'assets/icons/tray_icon.png',
        );
        icon.setTooltip(l10n.hostTrayPending(pending));
      } on Object {
        // Mantener el ícono anterior si falla.
      }
    }
    _lockItem?.label = controller.vaultOpen
        ? l10n.hostLockVault
        : l10n.hostOpenVault;
  }

  /// Muestra la ventana por una solicitud nueva. Si estaba escondida, la
  /// vuelve a esconder cuando todas las solicitudes terminan en otro lado.
  Future<void> showWindowForRequest() async {
    final window = _window;
    final wasHidden = window != null && !window.isVisible;
    _show();
    _autoShown = _autoShown || wasHidden;
  }

  /// Esconde la ventana si se abrió sola por una solicitud que ya terminó en
  /// otro lado (p. ej. el celular la respondió antes).
  void dismissAutoShown() {
    if (!_autoShown) {
      return;
    }
    _autoShown = false;
    _shouldShow = false;
    controller.closeRequest();
    _window?.hide();
  }

  /// Muestra la ventana a pedido de la persona (bandeja, menú): ya no se
  /// esconde sola.
  Future<void> showWindow() async {
    _autoShown = false;
    _show();
  }

  void _show() {
    _shouldShow = true;
    final window = _window;
    if (window == null) {
      return;
    }
    if (window.isMinimized) {
      window.restore();
    }
    window.show();
    window.focus();
  }

  Future<void> _lockOrOpen() async {
    if (controller.vaultOpen) {
      try {
        await controller.lock();
      } on Object {
        unawaited(showWindow());
      }
    } else {
      controller.showVault();
      await showWindow();
    }
  }

  Future<void> _forgetFromTray() async {
    try {
      await controller.forget();
    } on Object {
      // Sin ventana no se muestra error; el estado se corrige al reconectar.
    }
  }

  Future<void> _quit() async {
    if (_quitting) {
      return;
    }
    _quitting = true;
    if (_listeningController) {
      controller.removeListener(_onControllerChanged);
      _listeningController = false;
    }
    try {
      _trayIcon?.dispose();
      for (final item in _menuItems) {
        item.dispose();
      }
      _menuItems.clear();
      _menu?.dispose();
    } on Object {
      // Ignorar al salir.
    }
    controller.dispose();
    exit(0);
  }
}
