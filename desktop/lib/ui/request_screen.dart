import 'dart:async';

import 'package:flutter/material.dart';

import '../agent/models.dart';
import '../l10n/l10n.dart';
import '../state/csign_controller.dart';
import 'common.dart';
import 'theme.dart';

class RequestScreen extends StatefulWidget {
  const RequestScreen({
    super.key,
    required this.controller,
    required this.request,
  });

  final CsignController controller;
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
  CsignController get controller => widget.controller;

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
          _error = agentErrorMessage(error, context.l10n);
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
          _error = agentErrorMessage(error, context.l10n);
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
        _pinError = context.l10n.requestPinEmpty;
      });
      return;
    }
    if (pin.length < 6 || pin.length > 64) {
      setState(() {
        _pinError = context.l10n.requestPinInvalid;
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
          _pinError = agentErrorMessage(error, context.l10n);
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
        final colors = CsColors.of(context);
        final now = csNow();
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
            title: Text(context.l10n.requestTitle),
          ),
          body: _ResultView(outcome: outcome, onClose: controller.closeRequest),
        );
      },
    );
  }

  Widget _buildActive(BuildContext context, int remaining) {
    final colors = CsColors.of(context);
    return Scaffold(
      backgroundColor: colors.background,
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: context.l10n.requestBackTooltip,
          onPressed: _busy ? null : controller.closeRequest,
        ),
        automaticallyImplyLeading: false,
        title: Text(context.l10n.requestTitle),
      ),
      body: Column(
        children: [
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(
                CsSpace.screenPadding,
                CsSpace.s4,
                CsSpace.screenPadding,
                CsSpace.s24,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _CountdownBar(remaining: remaining),
                  const SizedBox(height: CsSpace.s16),
                  Text(
                    context.l10n.requestReasonLabel,
                    style: CsType.label.copyWith(color: colors.secondary),
                  ),
                  const SizedBox(height: CsSpace.s4),
                  UntrustedText(
                    request.reason,
                    key: const ValueKey('request-reason'),
                    style: CsType.reason.copyWith(color: colors.text),
                  ),
                  const SizedBox(height: CsSpace.s20),
                  CsCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _InfoRow(
                          label: context.l10n.requestRequestedByLabel,
                          child: UntrustedText(
                            request.requester.isEmpty
                                ? context.l10n.requestUnnamed
                                : request.requester,
                            key: const ValueKey('request-requester'),
                            style: CsType.body.copyWith(color: colors.text),
                          ),
                        ),
                        const SizedBox(height: CsSpace.s14),
                        Text(
                          context.l10n.requestCommandLabel,
                          style: CsType.label.copyWith(color: colors.secondary),
                        ),
                        const SizedBox(height: CsSpace.s4),
                        _MonoBox(
                          key: const ValueKey('request-command'),
                          text: request.command.isEmpty
                              ? context.l10n.requestNoCommand
                              : request.command.join(' '),
                        ),
                        const SizedBox(height: CsSpace.s14),
                        Text(
                          context.l10n.requestFolderLabel,
                          style: CsType.label.copyWith(color: colors.secondary),
                        ),
                        const SizedBox(height: CsSpace.s4),
                        _MonoBox(
                          key: const ValueKey('request-cwd'),
                          text: request.cwd.isEmpty
                              ? context.l10n.requestNoFolder
                              : request.cwd,
                        ),
                      ],
                    ),
                  ),
                  if (request.inputs.isNotEmpty) ...[
                    const SizedBox(height: CsSpace.s20),
                    Text(
                      context.l10n.requestInputsTitle,
                      style: CsType.cardHeading.copyWith(color: colors.text),
                    ),
                    const SizedBox(height: CsSpace.s10),
                    for (var i = 0; i < request.inputs.length; i++)
                      Padding(
                        padding: const EdgeInsets.only(bottom: CsSpace.s14),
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
    final colors = CsColors.of(context);
    final title = inputTitle(input);
    if (input.fromVault) {
      final vaultName = input.vaultEntryName;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (input.label.trim().isNotEmpty) ...[
            UntrustedText(
              title,
              style: CsType.label.copyWith(color: colors.text),
            ),
            const SizedBox(height: CsSpace.s4),
          ],
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(CsSpace.s14),
            decoration: BoxDecoration(
              color: colors.selection,
              borderRadius: BorderRadius.circular(CsSpace.radiusField),
              border: Border.all(color: colors.line),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.lock_outline, size: 20, color: colors.primary),
                const SizedBox(width: CsSpace.s10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        context.l10n.requestFromVault(
                          escapeUntrusted(vaultName),
                        ),
                        key: ValueKey('from-vault-$vaultName'),
                        style: CsType.body.copyWith(color: colors.text),
                      ),
                      if (input.name != vaultName) ...[
                        const SizedBox(height: CsSpace.s2),
                        Text(
                          escapeUntrusted(input.name),
                          style: CsType.monoSmall.copyWith(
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
            ? (input.isSecret ? context.l10n.requestInputHiddenHint : null)
            : context.l10n.requestInputVariable(escapeUntrusted(input.name)),
      ),
    );
  }

  Widget _buildBottomBar(BuildContext context) {
    final colors = CsColors.of(context);
    return Container(
      decoration: BoxDecoration(
        color: colors.background,
        border: Border(top: BorderSide(color: colors.line)),
      ),
      padding: const EdgeInsets.fromLTRB(
        CsSpace.screenPadding,
        CsSpace.s12,
        CsSpace.screenPadding,
        CsSpace.s20,
      ),
      child: SafeArea(
        top: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: CsSpace.s10),
                child: Text(
                  _error!,
                  key: const ValueKey('request-error'),
                  style: CsType.secondary.copyWith(color: colors.bad),
                ),
              ),
            if (_askingPin) ...[
              Text(
                context.l10n.requestUnlockToApprove,
                style: CsType.cardHeading.copyWith(color: colors.text),
              ),
              const SizedBox(height: CsSpace.s4),
              Text(
                context.l10n.requestPinPrompt,
                style: CsType.secondary.copyWith(color: colors.secondary),
              ),
              const SizedBox(height: CsSpace.s12),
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
                  labelText: context.l10n.requestPinLabel,
                  errorText: _pinError,
                ),
              ),
              const SizedBox(height: CsSpace.s12),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      key: const ValueKey('pin-cancel'),
                      onPressed: _busy ? null : _cancelPin,
                      child: Text(context.l10n.requestCancel),
                    ),
                  ),
                  const SizedBox(width: CsSpace.s12),
                  Expanded(
                    child: FilledButton(
                      key: const ValueKey('pin-approve'),
                      onPressed: _busy ? null : _unlockAndApprove,
                      child: Text(
                        _busy
                            ? context.l10n.requestOpening
                            : context.l10n.requestOpenAndApprove,
                      ),
                    ),
                  ),
                ],
              ),
            ] else ...[
              if (!controller.vaultOpen)
                Padding(
                  padding: const EdgeInsets.only(bottom: CsSpace.s10),
                  child: Text(
                    context.l10n.requestVaultClosedHint,
                    key: const ValueKey('vault-closed-hint'),
                    style: CsType.secondary.copyWith(color: colors.secondary),
                  ),
                ),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      key: const ValueKey('request-deny'),
                      onPressed: _busy ? null : _deny,
                      child: Text(context.l10n.requestDeny),
                    ),
                  ),
                  const SizedBox(width: CsSpace.s12),
                  Expanded(
                    child: FilledButton(
                      key: const ValueKey('request-approve'),
                      onPressed: (_busy || !_fieldsComplete) ? null : _approve,
                      child: Text(
                        _busy
                            ? context.l10n.requestSending
                            : context.l10n.requestApprove,
                      ),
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
    final colors = CsColors.of(context);
    final expired = remaining <= 0;
    final text = expired
        ? context.l10n.requestExpired
        : context.l10n.requestExpiresIn(formatRemaining(remaining));
    return Semantics(
      label: expired
          ? context.l10n.requestTimeLeftExpired
          : context.l10n.requestTimeLeft(
              spokenRemaining(remaining, context.l10n),
            ),
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: CsSpace.s12,
          vertical: CsSpace.s6,
        ),
        decoration: BoxDecoration(
          color: colors.warningBackground,
          border: Border.all(color: colors.warningBorder),
          borderRadius: BorderRadius.circular(CsSpace.radiusCard),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.timer_outlined, size: 18, color: colors.warningText),
            const SizedBox(width: CsSpace.s6),
            Text(
              text,
              key: const ValueKey('request-countdown'),
              style: CsType.secondary.copyWith(
                color: colors.warningText,
                fontFamily: CsType.mono,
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
    final colors = CsColors.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 64,
          child: Text(
            label,
            style: CsType.label.copyWith(color: colors.secondary),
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
    final colors = CsColors.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(CsSpace.s10),
      decoration: BoxDecoration(
        color: colors.background,
        border: Border.all(color: colors.line),
        borderRadius: BorderRadius.circular(CsSpace.radiusSmall),
      ),
      child: UntrustedText(
        text,
        style: CsType.monoSmall.copyWith(color: colors.text),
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
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    final (
      IconData icon,
      String title,
      String message,
      Color color,
    ) = switch (outcome) {
      'approved' => (
        Icons.check_circle_outline,
        l10n.requestApprovedTitle,
        l10n.requestApprovedMessage,
        colors.primary,
      ),
      'denied' => (
        Icons.block,
        l10n.requestDeniedTitle,
        l10n.requestDeniedMessage,
        colors.bad,
      ),
      'cancelled' => (
        Icons.cancel_outlined,
        l10n.requestCancelledTitle,
        l10n.requestCancelledMessage,
        colors.secondary,
      ),
      _ => (
        Icons.timer_off_outlined,
        l10n.requestExpiredTitle,
        l10n.requestExpiredMessage,
        colors.secondary,
      ),
    };
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(CsSpace.screenPadding),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: CsSpace.maxBodyWidth),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 56, color: color),
              const SizedBox(height: CsSpace.s16),
              Text(
                title,
                key: const ValueKey('request-result-title'),
                textAlign: TextAlign.center,
                style: CsType.reason.copyWith(color: colors.text),
              ),
              const SizedBox(height: CsSpace.s10),
              Text(
                message,
                key: const ValueKey('request-result-message'),
                textAlign: TextAlign.center,
                style: CsType.body.copyWith(color: colors.secondary),
              ),
              const SizedBox(height: CsSpace.s24),
              FilledButton(
                key: const ValueKey('request-close'),
                onPressed: onClose,
                child: Text(l10n.requestBackButton),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
