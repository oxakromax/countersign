import 'dart:async';

import 'package:flutter/material.dart';

import '../agent/models.dart';
import '../state/vb_controller.dart';
import 'common.dart';
import 'theme.dart';

class RequestScreen extends StatefulWidget {
  const RequestScreen({
    super.key,
    required this.controller,
    required this.request,
  });

  final VbController controller;
  final PendingRequest request;

  @override
  State<RequestScreen> createState() => _RequestScreenState();
}

class _RequestScreenState extends State<RequestScreen> {
  final TextEditingController _pinController = TextEditingController();
  final Map<String, TextEditingController> _inputControllers =
      <String, TextEditingController>{};
  Timer? _ticker;
  bool _busy = false;
  bool _askingPin = false;
  String? _error;
  String? _pinError;

  /// La versión más reciente de la solicitud: el agente la reenvía cuando
  /// cambia la bóveda y entonces `fromVault` puede cambiar.
  PendingRequest get request =>
      controller.requestById(widget.request.id) ?? widget.request;
  VbController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    controller.addListener(_syncInputControllers);
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) {
        return;
      }
      controller.expireLocal();
      setState(() {});
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        controller.expireLocal();
      }
    });
  }

  @override
  void dispose() {
    controller.removeListener(_syncInputControllers);
    _ticker?.cancel();
    _clearAllFields();
    _pinController.dispose();
    for (final inputController in _inputControllers.values) {
      inputController.dispose();
    }
    super.dispose();
  }

  TextEditingController _fieldFor(PendingInput input) =>
      _inputControllers.putIfAbsent(input.name, TextEditingController.new);

  /// Si una entrada pasa a `fromVault` (o desaparece) al reenviarse la
  /// solicitud, se borra lo escrito para que no quede un valor viejo en
  /// memoria ni reaparezca si la entrada vuelve a pedirse a mano.
  void _syncInputControllers() {
    final typedNames = <String>{
      for (final input in request.inputs)
        if (!input.fromVault) input.name,
    };
    for (final entry in _inputControllers.entries) {
      if (!typedNames.contains(entry.key) && entry.value.text.isNotEmpty) {
        entry.value.clear();
      }
    }
  }

  void _clearAllFields() {
    _pinController.clear();
    for (final inputController in _inputControllers.values) {
      inputController.clear();
    }
  }

  List<String> _typedValues() {
    return List<String>.generate(request.inputs.length, (index) {
      final input = request.inputs[index];
      if (input.fromVault) {
        return '';
      }
      return _fieldFor(input).text;
    });
  }

  bool get _fieldsComplete {
    for (final input in request.inputs) {
      if (input.fromVault) {
        continue;
      }
      if (_fieldFor(input).text.isEmpty) {
        return false;
      }
    }
    return true;
  }

  Future<void> _approve() async {
    if (_busy || !_fieldsComplete) {
      return;
    }
    if (!controller.vaultOpen) {
      setState(() {
        _askingPin = true;
        _pinError = null;
        _error = null;
      });
      return;
    }
    await _submitDecision(approved: true);
  }

  Future<void> _deny() async {
    if (_busy) {
      return;
    }
    final values = List<String>.filled(request.inputs.length, '');
    _clearAllFields();
    setState(() {
      _busy = true;
      _error = null;
      _askingPin = false;
      _pinError = null;
    });
    try {
      await controller.decide(id: request.id, approved: false, values: values);
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _error = agentErrorMessage(error);
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Future<void> _submitDecision({required bool approved}) async {
    if (_busy) {
      return;
    }
    final values = approved
        ? _typedValues()
        : List<String>.filled(request.inputs.length, '');
    _clearAllFields();
    setState(() {
      _busy = true;
      _error = null;
      _pinError = null;
      _askingPin = false;
    });
    try {
      await controller.decide(
        id: request.id,
        approved: approved,
        values: values,
      );
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _error = agentErrorMessage(error);
          if (approved &&
              error is AgentException &&
              error.code == 'unavailable') {
            _askingPin = true;
            _error = null;
          }
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Future<void> _unlockAndApprove() async {
    if (_busy) {
      return;
    }
    final pin = _pinController.text;
    _pinController.clear();
    if (pin.isEmpty) {
      setState(() {
        _pinError = 'Escribe el PIN de la bóveda.';
      });
      return;
    }
    if (pin.length < 6 || pin.length > 64) {
      setState(() {
        _pinError = 'El PIN debe tener entre 6 y 64 caracteres.';
      });
      return;
    }
    setState(() {
      _busy = true;
      _pinError = null;
      _error = null;
    });
    try {
      await controller.unlock(pin);
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _pinError = agentErrorMessage(error);
        });
      }
      return;
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _busy = false;
      _askingPin = false;
    });
    await _submitDecision(approved: true);
  }

  void _cancelPin() {
    _pinController.clear();
    setState(() {
      _askingPin = false;
      _pinError = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final colors = VbColors.of(context);
        final now = DateTime.now();
        final remaining = request.expires.difference(now).inSeconds;
        final outcome =
            controller.outcomeFor(request.id) ??
            (remaining <= 0 ? 'expired' : null);
        if (outcome == null) {
          return _buildActive(context, remaining);
        }
        return Scaffold(
          backgroundColor: colors.background,
          appBar: AppBar(
            automaticallyImplyLeading: false,
            title: const Text('Solicitud'),
          ),
          body: _ResultView(outcome: outcome, onClose: controller.closeRequest),
        );
      },
    );
  }

  Widget _buildActive(BuildContext context, int remaining) {
    final colors = VbColors.of(context);
    return Scaffold(
      backgroundColor: colors.background,
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Volver a las solicitudes',
          onPressed: _busy ? null : controller.closeRequest,
        ),
        automaticallyImplyLeading: false,
        title: const Text('Solicitud'),
      ),
      body: Column(
        children: [
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(
                VbSpace.screenPadding,
                VbSpace.s4,
                VbSpace.screenPadding,
                VbSpace.s24,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _CountdownBar(remaining: remaining),
                  const SizedBox(height: VbSpace.s16),
                  Text(
                    'Motivo',
                    style: VbType.label.copyWith(color: colors.secondary),
                  ),
                  const SizedBox(height: VbSpace.s4),
                  UntrustedText(
                    request.reason,
                    key: const ValueKey('request-reason'),
                    style: VbType.reason.copyWith(color: colors.text),
                  ),
                  const SizedBox(height: VbSpace.s20),
                  VbCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _InfoRow(
                          label: 'Pide',
                          child: UntrustedText(
                            request.requester.isEmpty
                                ? 'Sin nombre'
                                : request.requester,
                            key: const ValueKey('request-requester'),
                            style: VbType.body.copyWith(color: colors.text),
                          ),
                        ),
                        const SizedBox(height: VbSpace.s14),
                        Text(
                          'Comando',
                          style: VbType.label.copyWith(color: colors.secondary),
                        ),
                        const SizedBox(height: VbSpace.s4),
                        _MonoBox(
                          key: const ValueKey('request-command'),
                          text: request.command.isEmpty
                              ? 'Sin comando (solo aprobación)'
                              : request.command.join(' '),
                        ),
                        const SizedBox(height: VbSpace.s14),
                        Text(
                          'Carpeta',
                          style: VbType.label.copyWith(color: colors.secondary),
                        ),
                        const SizedBox(height: VbSpace.s4),
                        _MonoBox(
                          key: const ValueKey('request-cwd'),
                          text: request.cwd.isEmpty
                              ? 'Sin carpeta'
                              : request.cwd,
                        ),
                      ],
                    ),
                  ),
                  if (request.inputs.isNotEmpty) ...[
                    const SizedBox(height: VbSpace.s20),
                    Text(
                      'Datos que necesita',
                      style: VbType.title.copyWith(color: colors.text),
                    ),
                    const SizedBox(height: VbSpace.s10),
                    for (var i = 0; i < request.inputs.length; i++)
                      Padding(
                        padding: const EdgeInsets.only(bottom: VbSpace.s14),
                        child: _buildInput(context, i, request.inputs[i]),
                      ),
                  ],
                ],
              ),
            ),
          ),
          _buildBottomBar(context),
        ],
      ),
    );
  }

  Widget _buildInput(BuildContext context, int index, PendingInput input) {
    final colors = VbColors.of(context);
    final title = inputTitle(input);
    if (input.fromVault) {
      final vaultName = input.vaultEntryName;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (input.label.trim().isNotEmpty) ...[
            UntrustedText(
              title,
              style: VbType.label.copyWith(color: colors.text),
            ),
            const SizedBox(height: VbSpace.s4),
          ],
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(VbSpace.s14),
            decoration: BoxDecoration(
              color: colors.selection,
              borderRadius: BorderRadius.circular(VbSpace.radiusField),
              border: Border.all(color: colors.line),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.lock_outline, size: 20, color: colors.primary),
                const SizedBox(width: VbSpace.s10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Se usará «${escapeUntrusted(vaultName)}» de la bóveda',
                        key: ValueKey('from-vault-$vaultName'),
                        style: VbType.body.copyWith(color: colors.text),
                      ),
                      if (input.name != vaultName) ...[
                        const SizedBox(height: VbSpace.s2),
                        Text(
                          escapeUntrusted(input.name),
                          style: VbType.monoSmall.copyWith(
                            color: colors.secondary,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }
    return TextField(
      key: ValueKey('input-${input.name}'),
      controller: _fieldFor(input),
      obscureText: input.isSecret,
      enableSuggestions: !input.isSecret,
      autocorrect: !input.isSecret,
      enabled: !_busy,
      onChanged: (_) => setState(() {}),
      decoration: InputDecoration(
        labelText: escapeUntrusted(title),
        helperText: input.name == title
            ? (input.isSecret ? 'Se enviará oculto al agente.' : null)
            : 'Variable ${escapeUntrusted(input.name)}',
      ),
    );
  }

  Widget _buildBottomBar(BuildContext context) {
    final colors = VbColors.of(context);
    return Container(
      decoration: BoxDecoration(
        color: colors.background,
        border: Border(top: BorderSide(color: colors.line)),
      ),
      padding: const EdgeInsets.fromLTRB(
        VbSpace.screenPadding,
        VbSpace.s12,
        VbSpace.screenPadding,
        VbSpace.s20,
      ),
      child: SafeArea(
        top: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: VbSpace.s10),
                child: Text(
                  _error!,
                  key: const ValueKey('request-error'),
                  style: VbType.secondary.copyWith(color: colors.bad),
                ),
              ),
            if (_askingPin) ...[
              Text(
                'Abre la bóveda para aprobar',
                style: VbType.cardTitle.copyWith(color: colors.text),
              ),
              const SizedBox(height: VbSpace.s4),
              Text(
                'Escribe el PIN de la bóveda. Se pedirá solo esta vez.',
                style: VbType.secondary.copyWith(color: colors.secondary),
              ),
              const SizedBox(height: VbSpace.s12),
              TextField(
                key: const ValueKey('request-pin'),
                controller: _pinController,
                obscureText: true,
                enableSuggestions: false,
                autocorrect: false,
                autofocus: true,
                enabled: !_busy,
                onSubmitted: (_) => _unlockAndApprove(),
                decoration: InputDecoration(
                  labelText: 'PIN de la bóveda',
                  errorText: _pinError,
                ),
              ),
              const SizedBox(height: VbSpace.s12),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      key: const ValueKey('pin-cancel'),
                      onPressed: _busy ? null : _cancelPin,
                      child: const Text('Cancelar'),
                    ),
                  ),
                  const SizedBox(width: VbSpace.s12),
                  Expanded(
                    child: FilledButton(
                      key: const ValueKey('pin-approve'),
                      onPressed: _busy ? null : _unlockAndApprove,
                      child: Text(_busy ? 'Abriendo…' : 'Abrir y aprobar'),
                    ),
                  ),
                ],
              ),
            ] else ...[
              if (!controller.vaultOpen)
                Padding(
                  padding: const EdgeInsets.only(bottom: VbSpace.s10),
                  child: Text(
                    'La bóveda está cerrada. Para aprobar se pedirá el PIN.',
                    key: const ValueKey('vault-closed-hint'),
                    style: VbType.secondary.copyWith(color: colors.secondary),
                  ),
                ),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      key: const ValueKey('request-deny'),
                      onPressed: _busy ? null : _deny,
                      child: const Text('Rechazar'),
                    ),
                  ),
                  const SizedBox(width: VbSpace.s12),
                  Expanded(
                    child: FilledButton(
                      key: const ValueKey('request-approve'),
                      onPressed: (_busy || !_fieldsComplete) ? null : _approve,
                      child: Text(_busy ? 'Enviando…' : 'Aprobar'),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _CountdownBar extends StatelessWidget {
  const _CountdownBar({required this.remaining});

  final int remaining;

  @override
  Widget build(BuildContext context) {
    final colors = VbColors.of(context);
    final expired = remaining <= 0;
    final text = expired ? 'Venció' : 'Vence en ${formatRemaining(remaining)}';
    return Semantics(
      label: expired
          ? 'Tiempo restante: vencido'
          : 'Tiempo restante: ${spokenRemaining(remaining)}',
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: VbSpace.s12,
          vertical: VbSpace.s6,
        ),
        decoration: BoxDecoration(
          color: colors.warningBackground,
          border: Border.all(color: colors.warningBorder),
          borderRadius: BorderRadius.circular(VbSpace.radiusCard),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.timer_outlined, size: 18, color: colors.warningText),
            const SizedBox(width: VbSpace.s6),
            Text(
              text,
              key: const ValueKey('request-countdown'),
              style: VbType.secondary.copyWith(
                color: colors.warningText,
                fontFamily: VbType.mono,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.label, required this.child});

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = VbColors.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 64,
          child: Text(
            label,
            style: VbType.label.copyWith(color: colors.secondary),
          ),
        ),
        Expanded(child: child),
      ],
    );
  }
}

class _MonoBox extends StatelessWidget {
  const _MonoBox({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final colors = VbColors.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(VbSpace.s10),
      decoration: BoxDecoration(
        color: colors.background,
        border: Border.all(color: colors.line),
        borderRadius: BorderRadius.circular(VbSpace.radiusSmall),
      ),
      child: UntrustedText(
        text,
        style: VbType.monoSmall.copyWith(color: colors.text),
      ),
    );
  }
}

class _ResultView extends StatelessWidget {
  const _ResultView({required this.outcome, required this.onClose});

  final String outcome;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final colors = VbColors.of(context);
    final (
      IconData icon,
      String title,
      String message,
      Color color,
    ) = switch (outcome) {
      'approved' => (
        Icons.check_circle_outline,
        'Solicitud aprobada',
        'El agente recibió la aprobación y los valores.',
        colors.primary,
      ),
      'denied' => (
        Icons.block,
        'Solicitud rechazada',
        'No se envió ningún valor al agente.',
        colors.bad,
      ),
      'cancelled' => (
        Icons.cancel_outlined,
        'Solicitud cancelada',
        'Se respondió desde otro lado, por ejemplo el celular. '
            'Esta ventana ya no puede responderla.',
        colors.secondary,
      ),
      _ => (
        Icons.timer_off_outlined,
        'Solicitud vencida',
        'Pasó el tiempo para responder. No se aprobó ni se rechazó.',
        colors.secondary,
      ),
    };
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(VbSpace.screenPadding),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: VbSpace.maxBodyWidth),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 56, color: color),
              const SizedBox(height: VbSpace.s16),
              Text(
                title,
                key: const ValueKey('request-result-title'),
                textAlign: TextAlign.center,
                style: VbType.reason.copyWith(color: colors.text),
              ),
              const SizedBox(height: VbSpace.s10),
              Text(
                message,
                key: const ValueKey('request-result-message'),
                textAlign: TextAlign.center,
                style: VbType.body.copyWith(color: colors.secondary),
              ),
              const SizedBox(height: VbSpace.s24),
              FilledButton(
                key: const ValueKey('request-close'),
                onPressed: onClose,
                child: const Text('Volver'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
