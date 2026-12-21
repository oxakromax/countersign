import 'package:flutter/material.dart';

import '../agent/models.dart';
import '../l10n/l10n.dart';
import '../state/csign_controller.dart';
import 'common.dart';
import 'theme.dart';

/// La sección Bóveda con la bóveda cerrada: pide el PIN, o permite crearla
/// si todavía no existe. El PIN nunca se guarda: se vacía al enviarlo y al
/// cerrar la pantalla.
class VaultClosedView extends StatefulWidget {
  const VaultClosedView({
    super.key,
    required this.controller,
    required this.focusTicket,
  });

  final CsignController controller;

  /// Cambia cuando alguien pide abrir la bóveda (la bandeja): pone el foco
  /// en el PIN.
  final int focusTicket;

  @override
  State<VaultClosedView> createState() => _VaultClosedViewState();
}

class _VaultClosedViewState extends State<VaultClosedView> {
  final TextEditingController _pinController = TextEditingController();
  final TextEditingController _newPinController = TextEditingController();
  final TextEditingController _confirmPinController = TextEditingController();
  final FocusNode _pinFocus = FocusNode();

  bool _showCreate = false;
  bool _unlocking = false;
  bool _creating = false;
  String? _unlockError;
  String? _createError;

  CsignController get controller => widget.controller;

  @override
  void didUpdateWidget(VaultClosedView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusTicket != widget.focusTicket) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _pinFocus.canRequestFocus) {
          _pinFocus.requestFocus();
        }
      });
    }
  }

  @override
  void dispose() {
    _pinController.clear();
    _newPinController.clear();
    _confirmPinController.clear();
    _pinController.dispose();
    _newPinController.dispose();
    _confirmPinController.dispose();
    _pinFocus.dispose();
    super.dispose();
  }

  Future<void> _unlock() async {
    if (_unlocking) {
      return;
    }
    final l10n = context.l10n;
    final messenger = ScaffoldMessenger.of(context);
    final pin = _pinController.text;
    _pinController.clear();
    if (pin.length < 6 || pin.length > 64) {
      setState(() {
        _unlockError = pin.isEmpty ? l10n.homePinEmpty : l10n.homePinInvalid;
      });
      return;
    }
    setState(() {
      _unlocking = true;
      _unlockError = null;
    });
    try {
      await controller.unlock(pin);
      if (mounted) {
        setState(() {
          _unlocking = false;
        });
      }
      // Esta pantalla ya cambió a la lista: el aviso va por el mensajero.
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(l10n.homeVaultOpened)));
    } on Object catch (error) {
      if (!mounted) {
        return;
      }
      if (error is AgentException && error.code == 'no_vault') {
        setState(() {
          _unlocking = false;
          _showCreate = true;
          _unlockError = null;
          _createError = null;
        });
      } else {
        setState(() {
          _unlocking = false;
          _unlockError = agentErrorMessage(error, l10n);
        });
      }
    }
  }

  void _startCreate() {
    _pinController.clear();
    _newPinController.clear();
    _confirmPinController.clear();
    setState(() {
      _showCreate = true;
      _unlockError = null;
      _createError = null;
    });
  }

  void _cancelCreate() {
    _newPinController.clear();
    _confirmPinController.clear();
    setState(() {
      _showCreate = false;
      _createError = null;
    });
  }

  Future<void> _createVault() async {
    if (_creating) {
      return;
    }
    final l10n = context.l10n;
    final messenger = ScaffoldMessenger.of(context);
    final pin = _newPinController.text;
    final confirmation = _confirmPinController.text;
    _newPinController.clear();
    _confirmPinController.clear();
    if (pin.length < 6 || pin.length > 64) {
      setState(() {
        _createError = l10n.homePinInvalid;
      });
      return;
    }
    if (pin != confirmation) {
      setState(() {
        _createError = l10n.homePinMismatch;
      });
      return;
    }
    setState(() {
      _creating = true;
      _createError = null;
    });
    try {
      await controller.createVault(pin);
      if (mounted) {
        setState(() {
          _creating = false;
          _showCreate = false;
        });
      }
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(l10n.homeVaultCreated)));
    } on Object catch (error) {
      if (!mounted) {
        return;
      }
      final exists = error is AgentException && error.code == 'vault_exists';
      setState(() {
        _creating = false;
        if (exists) {
          _showCreate = false;
          _unlockError = l10n.homeVaultExistsOpen;
          _createError = null;
        } else {
          _createError = agentErrorMessage(error, l10n);
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return ReadingBox(
      maxWidth: CsSpace.formWidth + 2 * CsSpace.screenPadding,
      padding: const EdgeInsets.fromLTRB(
        CsSpace.screenPadding,
        CsSpace.s8,
        CsSpace.screenPadding,
        CsSpace.s24,
      ),
      child: SingleChildScrollView(
        child: _showCreate ? _createForm(context) : _unlockForm(context),
      ),
    );
  }

  Widget _unlockForm(BuildContext context) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    return CsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.homeUnlockTitle,
            style: CsType.cardHeading.copyWith(color: colors.text),
          ),
          const SizedBox(height: CsSpace.s4),
          Text(
            l10n.homeUnlockDescription,
            style: CsType.secondary.copyWith(color: colors.secondary),
          ),
          const SizedBox(height: CsSpace.s16),
          TextField(
            key: const ValueKey('unlock-pin'),
            controller: _pinController,
            focusNode: _pinFocus,
            autofocus: true,
            obscureText: true,
            enabled: !_unlocking,
            enableSuggestions: false,
            autocorrect: false,
            onSubmitted: (_) => _unlock(),
            decoration: InputDecoration(
              labelText: l10n.homePinLabel,
              errorText: _unlockError,
            ),
          ),
          const SizedBox(height: CsSpace.s16),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton(
              key: const ValueKey('unlock-button'),
              onPressed: _unlocking ? null : _unlock,
              child: Text(
                _unlocking ? l10n.homeOpening : l10n.homeUnlockButton,
              ),
            ),
          ),
          const SizedBox(height: CsSpace.s4),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              key: const ValueKey('show-create'),
              onPressed: _unlocking ? null : _startCreate,
              child: Text(l10n.homeCreateVaultLink),
            ),
          ),
        ],
      ),
    );
  }

  Widget _createForm(BuildContext context) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    return CsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.homeCreateVault,
            style: CsType.cardHeading.copyWith(color: colors.text),
          ),
          const SizedBox(height: CsSpace.s4),
          Text(
            l10n.homeCreateVaultDescription,
            style: CsType.secondary.copyWith(color: colors.secondary),
          ),
          const SizedBox(height: CsSpace.s16),
          TextField(
            key: const ValueKey('create-pin'),
            controller: _newPinController,
            autofocus: true,
            obscureText: true,
            enabled: !_creating,
            enableSuggestions: false,
            autocorrect: false,
            decoration: InputDecoration(labelText: l10n.homeNewPinLabel),
          ),
          const SizedBox(height: CsSpace.s12),
          TextField(
            key: const ValueKey('create-pin-confirm'),
            controller: _confirmPinController,
            obscureText: true,
            enabled: !_creating,
            enableSuggestions: false,
            autocorrect: false,
            onSubmitted: (_) => _createVault(),
            decoration: InputDecoration(
              labelText: l10n.homeRepeatPinLabel,
              errorText: _createError,
            ),
          ),
          const SizedBox(height: CsSpace.s16),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: CsSpace.s8,
            runSpacing: CsSpace.s8,
            children: [
              OutlinedButton(
                key: const ValueKey('create-cancel'),
                onPressed: _creating ? null : _cancelCreate,
                child: Text(l10n.homeCancel),
              ),
              FilledButton(
                key: const ValueKey('create-button'),
                onPressed: _creating ? null : _createVault,
                child: Text(
                  _creating ? l10n.homeCreating : l10n.homeCreateVault,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
