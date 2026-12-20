import 'dart:async';

import 'package:flutter/material.dart';

import '../agent/models.dart';
import '../state/csign_controller.dart';
import 'common.dart';
import 'pairing_card.dart';
import 'theme.dart';
import 'vault_view.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.controller});

  final CsignController controller;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final TextEditingController _pinController = TextEditingController();
  final TextEditingController _newPinController = TextEditingController();
  final TextEditingController _confirmPinController = TextEditingController();

  Timer? _ticker;
  int _tabIndex = 0;
  bool _showCreate = false;
  bool _unlocking = false;
  bool _creating = false;
  bool _forgetting = false;
  String? _unlockError;
  String? _createError;

  CsignController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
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
    _ticker?.cancel();
    _pinController.clear();
    _newPinController.clear();
    _confirmPinController.clear();
    _pinController.dispose();
    _newPinController.dispose();
    _confirmPinController.dispose();
    super.dispose();
  }

  void _showMessage(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _unlock() async {
    if (_unlocking) {
      return;
    }
    final pin = _pinController.text;
    _pinController.clear();
    if (pin.length < 6 || pin.length > 64) {
      setState(() {
        _unlockError = pin.isEmpty
            ? 'Escribe el PIN de la bóveda.'
            : 'El PIN debe tener entre 6 y 64 caracteres.';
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
        _showMessage('Bóveda abierta.');
      }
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
          _unlockError = agentErrorMessage(error);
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
    final pin = _newPinController.text;
    final confirmation = _confirmPinController.text;
    _newPinController.clear();
    _confirmPinController.clear();
    if (pin.length < 6 || pin.length > 64) {
      setState(() {
        _createError = 'El PIN debe tener entre 6 y 64 caracteres.';
      });
      return;
    }
    if (pin != confirmation) {
      setState(() {
        _createError = 'Los dos PIN no coinciden.';
      });
      return;
    }
    setState(() {
      _creating = true;
      _createError = null;
    });
    try {
      await controller.createVault(pin);
      if (!mounted) {
        return;
      }
      setState(() {
        _creating = false;
        _showCreate = false;
      });
      _showMessage('Bóveda creada y abierta.');
    } on Object catch (error) {
      if (!mounted) {
        return;
      }
      final exists = error is AgentException && error.code == 'vault_exists';
      setState(() {
        _creating = false;
        if (exists) {
          _showCreate = false;
          _unlockError = 'Ya existe una bóveda en este PC. Ábrela con tu PIN.';
          _createError = null;
        } else {
          _createError = agentErrorMessage(error);
        }
      });
    }
  }

  Future<void> _lock() async {
    try {
      await controller.lock();
      if (mounted) {
        _showMessage('Bóveda bloqueada.');
      }
    } on Object catch (error) {
      if (mounted) {
        _showMessage(agentErrorMessage(error));
      }
    }
  }

  Future<void> _forget() async {
    if (_forgetting) {
      return;
    }
    setState(() {
      _forgetting = true;
    });
    try {
      await controller.forget();
      if (mounted) {
        _showMessage('Se olvidó lo recordado.');
      }
    } on Object catch (error) {
      if (mounted) {
        _showMessage(agentErrorMessage(error));
      }
    } finally {
      if (mounted) {
        setState(() {
          _forgetting = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final colors = CsColors.of(context);
        return Scaffold(
          backgroundColor: colors.background,
          appBar: AppBar(
            title: Row(
              children: [
                Image.asset('assets/icons/app_icon.png', width: 30, height: 30),
                const SizedBox(width: CsSpace.s10),
                const Text('Countersign'),
              ],
            ),
          ),
          body: IndexedStack(
            index: _tabIndex,
            children: [
              _buildHomeTab(context),
              VaultView(
                controller: controller,
                onGoHome: () {
                  setState(() {
                    _tabIndex = 0;
                  });
                },
              ),
            ],
          ),
          bottomNavigationBar: NavigationBar(
            selectedIndex: _tabIndex,
            onDestinationSelected: (index) {
              setState(() {
                _tabIndex = index;
              });
            },
            destinations: const <NavigationDestination>[
              NavigationDestination(
                icon: Icon(Icons.home_outlined),
                selectedIcon: Icon(Icons.home),
                label: 'Inicio',
              ),
              NavigationDestination(
                icon: Icon(Icons.lock_outline),
                selectedIcon: Icon(Icons.lock),
                label: 'Bóveda',
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildHomeTab(BuildContext context) {
    final colors = CsColors.of(context);
    final pending = controller.pendingRequests;
    final remembered = controller.remembered;
    final rememberedText = remembered == 0
        ? 'No hay valores recordados.'
        : remembered == 1
        ? '1 valor recordado.'
        : '$remembered valores recordados.';
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        CsSpace.screenPadding,
        CsSpace.s12,
        CsSpace.screenPadding,
        CsSpace.s24,
      ),
      children: [
        CsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.circle,
                    size: 12,
                    color: controller.agentOnline ? colors.primary : colors.bad,
                  ),
                  const SizedBox(width: CsSpace.s10),
                  Expanded(
                    child: Text(
                      controller.agentOnline
                          ? 'Agente en ejecución'
                          : 'El agente no está en ejecución',
                      key: const ValueKey('agent-status'),
                      style: CsType.body.copyWith(
                        color: colors.text,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
              if (!controller.agentOnline) ...[
                const SizedBox(height: CsSpace.s8),
                Text(
                  'Para iniciarlo, ejecuta en una terminal:',
                  style: CsType.secondary.copyWith(color: colors.secondary),
                ),
                const SizedBox(height: CsSpace.s6),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(CsSpace.s10),
                  decoration: BoxDecoration(
                    color: colors.background,
                    border: Border.all(color: colors.line),
                    borderRadius: BorderRadius.circular(CsSpace.radiusSmall),
                  ),
                  child: SelectableText(
                    'systemctl --user start csign-agente',
                    key: const ValueKey('agent-hint'),
                    style: CsType.monoSmall.copyWith(color: colors.text),
                  ),
                ),
              ],
              if (controller.status.paired ?? false) ...[
                const SizedBox(height: CsSpace.s6),
                Text(
                  controller.status.phone.isEmpty
                      ? 'Emparejado con un celular.'
                      : 'Emparejado con '
                            '«${escapeUntrusted(controller.status.phone)}».',
                  key: const ValueKey('paired-status'),
                  style: CsType.secondary.copyWith(color: colors.secondary),
                ),
              ],
              const SizedBox(height: CsSpace.s14),
              Divider(height: 1, color: colors.line),
              const SizedBox(height: CsSpace.s14),
              Row(
                children: [
                  Icon(
                    controller.vaultOpen
                        ? Icons.lock_open_outlined
                        : Icons.lock_outline,
                    size: 20,
                    color: controller.vaultOpen
                        ? colors.primary
                        : colors.secondary,
                  ),
                  const SizedBox(width: CsSpace.s10),
                  Expanded(
                    child: Text(
                      controller.vaultOpen
                          ? 'Bóveda abierta'
                          : 'Bóveda cerrada',
                      key: const ValueKey('vault-status'),
                      style: CsType.body.copyWith(
                        color: colors.text,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: CsSpace.s6),
              Text(
                rememberedText,
                key: const ValueKey('remembered-status'),
                style: CsType.secondary.copyWith(color: colors.secondary),
              ),
            ],
          ),
        ),
        const SizedBox(height: CsSpace.s16),
        if (controller.showPairing) ...[
          PairingCard(controller: controller),
          const SizedBox(height: CsSpace.s16),
        ],
        if (controller.vaultOpen)
          OutlinedButton.icon(
            key: const ValueKey('lock-button'),
            onPressed: _lock,
            icon: const Icon(Icons.lock_outline),
            label: const Text('Bloquear bóveda'),
          )
        else if (_showCreate)
          _buildCreateForm(context)
        else
          _buildUnlockForm(context),
        const SizedBox(height: CsSpace.s12),
        OutlinedButton.icon(
          key: const ValueKey('forget-button'),
          onPressed: (controller.agentOnline && remembered > 0 && !_forgetting)
              ? _forget
              : null,
          icon: const Icon(Icons.delete_sweep_outlined),
          label: Text(_forgetting ? 'Olvidando…' : 'Olvidar lo recordado'),
        ),
        const SizedBox(height: CsSpace.s24),
        Row(
          children: [
            Expanded(
              child: Text(
                'Solicitudes pendientes',
                style: CsType.title.copyWith(color: colors.text),
              ),
            ),
            if (pending.isNotEmpty)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: CsSpace.s10,
                  vertical: CsSpace.s2,
                ),
                decoration: BoxDecoration(
                  color: colors.selection,
                  borderRadius: BorderRadius.circular(CsSpace.radiusCard),
                ),
                child: Text(
                  '${pending.length}',
                  style: CsType.label.copyWith(color: colors.primary),
                ),
              ),
          ],
        ),
        const SizedBox(height: CsSpace.s10),
        if (pending.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: CsSpace.s8),
            child: Text(
              'No hay solicitudes pendientes.',
              key: const ValueKey('no-pending'),
              style: CsType.body.copyWith(color: colors.secondary),
            ),
          )
        else
          for (final request in pending)
            Padding(
              padding: const EdgeInsets.only(bottom: CsSpace.s10),
              child: _PendingCard(
                request: request,
                onTap: () => controller.openRequest(request.id),
              ),
            ),
      ],
    );
  }

  Widget _buildUnlockForm(BuildContext context) {
    final colors = CsColors.of(context);
    return CsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Abrir la bóveda',
            style: CsType.cardTitle.copyWith(color: colors.text),
          ),
          const SizedBox(height: CsSpace.s4),
          Text(
            'Escribe el PIN para aprobar solicitudes y administrar la bóveda.',
            style: CsType.secondary.copyWith(color: colors.secondary),
          ),
          const SizedBox(height: CsSpace.s12),
          TextField(
            key: const ValueKey('unlock-pin'),
            controller: _pinController,
            obscureText: true,
            enabled: !_unlocking,
            enableSuggestions: false,
            autocorrect: false,
            onSubmitted: (_) => _unlock(),
            decoration: InputDecoration(
              labelText: 'PIN de la bóveda',
              errorText: _unlockError,
            ),
          ),
          const SizedBox(height: CsSpace.s12),
          FilledButton(
            key: const ValueKey('unlock-button'),
            onPressed: _unlocking ? null : _unlock,
            child: Text(_unlocking ? 'Abriendo…' : 'Abrir bóveda'),
          ),
          const SizedBox(height: CsSpace.s4),
          TextButton(
            key: const ValueKey('show-create'),
            onPressed: _unlocking ? null : _startCreate,
            child: const Text('¿No tienes bóveda? Crear una'),
          ),
        ],
      ),
    );
  }

  Widget _buildCreateForm(BuildContext context) {
    final colors = CsColors.of(context);
    return CsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Crear bóveda',
            style: CsType.cardTitle.copyWith(color: colors.text),
          ),
          const SizedBox(height: CsSpace.s4),
          Text(
            'No hay bóveda en este PC. Elige un PIN de 6 a 64 caracteres; '
            'si lo olvidas no se puede recuperar.',
            style: CsType.secondary.copyWith(color: colors.secondary),
          ),
          const SizedBox(height: CsSpace.s12),
          TextField(
            key: const ValueKey('create-pin'),
            controller: _newPinController,
            obscureText: true,
            enabled: !_creating,
            enableSuggestions: false,
            autocorrect: false,
            decoration: const InputDecoration(labelText: 'PIN nuevo'),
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
              labelText: 'Repite el PIN',
              errorText: _createError,
            ),
          ),
          const SizedBox(height: CsSpace.s12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  key: const ValueKey('create-cancel'),
                  onPressed: _creating ? null : _cancelCreate,
                  child: const Text('Cancelar'),
                ),
              ),
              const SizedBox(width: CsSpace.s12),
              Expanded(
                child: FilledButton(
                  key: const ValueKey('create-button'),
                  onPressed: _creating ? null : _createVault,
                  child: Text(_creating ? 'Creando…' : 'Crear bóveda'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _PendingCard extends StatelessWidget {
  const _PendingCard({required this.request, required this.onTap});

  final PendingRequest request;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final remaining = request.expires.difference(DateTime.now()).inSeconds;
    final remainingText = remaining <= 0
        ? 'Venció'
        : 'Vence en ${formatRemaining(remaining)}';
    return Material(
      color: colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(CsSpace.radiusCard),
        side: BorderSide(color: colors.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey('pending-${request.id}'),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(CsSpace.s14),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    UntrustedText(
                      request.reason,
                      key: ValueKey('pending-reason-${request.id}'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: CsType.cardTitle.copyWith(color: colors.text),
                    ),
                    const SizedBox(height: CsSpace.s4),
                    Text(
                      'Pide: ${escapeUntrusted(request.requester.isEmpty ? 'sin nombre' : request.requester)}',
                      style: CsType.secondary.copyWith(color: colors.secondary),
                    ),
                    const SizedBox(height: CsSpace.s4),
                    Text(
                      remainingText,
                      key: ValueKey('pending-time-${request.id}'),
                      style: CsType.secondary.copyWith(
                        color: colors.secondary,
                        fontFamily: CsType.mono,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: CsSpace.s8),
              Icon(Icons.chevron_right, color: colors.secondary),
            ],
          ),
        ),
      ),
    );
  }
}
