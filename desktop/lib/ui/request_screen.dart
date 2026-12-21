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
    this.embedded = false,
  });

  final CsignController controller;
  final PendingRequest request;

  /// `true` dentro del maestro-detalle de Solicitudes: sin `Scaffold`, el
  /// título y la cuenta regresiva van en una cabecera propia.
  final bool embedded;

  @override
  State<RequestScreen> createState() => RequestScreenState();
}

class RequestScreenState extends State<RequestScreen> {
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

  /// Lo que hace Ctrl+Enter: lo mismo que el botón Aprobar (si la bóveda está
  /// cerrada, pide el PIN; sin PIN no se aprueba nada).
  void approveFromShortcut() {
    if (_askingPin) {
      _unlockAndApprove();
    } else {
      _approve();
    }
  }

  /// Lo que hace Ctrl+Mayús+Supr.
  void denyFromShortcut() {
    _deny();
  }

  /// Esc: sale del PIN o cierra el detalle. Nunca rechaza ni aprueba.
  /// Devuelve `false` si no hizo nada.
  bool escape({required bool inTextField}) {
    if (_askingPin) {
      _cancelPin();
      return true;
    }
    if (inTextField || _busy) {
      return false;
    }
    controller.closeRequest();
    return true;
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
        final remaining = request.expires.difference(csNow()).inSeconds;
        final outcome =
            controller.outcomeFor(request.id) ??
            (remaining <= 0 ? 'expired' : null);
        if (outcome != null) {
          return _frame(
            context,
            remaining: null,
            body: _ResultView(
              outcome: outcome,
              onClose: controller.closeRequest,
            ),
          );
        }
        return _frame(
          context,
          remaining: remaining,
          body: LayoutBuilder(
            builder: (context, constraints) =>
                _buildActive(context, constraints.maxWidth),
          ),
        );
      },
    );
  }

  /// El marco: `Scaffold` a pantalla completa o cabecera simple dentro del
  /// maestro-detalle.
  Widget _frame(
    BuildContext context, {
    required int? remaining,
    required Widget body,
  }) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    final countdown = remaining == null
        ? null
        : _Countdown(remaining: remaining);
    if (widget.embedded) {
      return ColoredBox(
        color: colors.background,
        child: Column(
          children: [
            SizedBox(
              height: CsSpace.appBarHeight,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: CsSpace.screenPadding,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        l10n.requestTitle,
                        style: CsType.cardHeading.copyWith(color: colors.text),
                      ),
                    ),
                    ?countdown,
                  ],
                ),
              ),
            ),
            Divider(height: 1, color: colors.line),
            Expanded(child: body),
          ],
        ),
      );
    }
    return Scaffold(
      backgroundColor: colors.background,
      appBar: AppBar(
        automaticallyImplyLeading: false,
        leading: remaining == null
            ? null
            : IconButton(
                icon: const Icon(Icons.arrow_back),
                tooltip: l10n.requestBackTooltip,
                onPressed: _busy ? null : controller.closeRequest,
              ),
        title: Text(l10n.requestTitle),
        actions: [
          if (countdown != null)
            Padding(
              padding: const EdgeInsets.only(right: CsSpace.screenPadding),
              child: Center(child: countdown),
            ),
        ],
      ),
      body: Column(
        children: [
          if (!controller.agentOnline) const AgentDownBanner(),
          Expanded(child: body),
        ],
      ),
    );
  }

  Widget _buildActive(BuildContext context, double width) {
    // La columna derecha solo existe si tiene algo que mostrar: datos que
    // escribir o el PIN. Si no, el comando usa todo el ancho.
    final twoColumns =
        width >= CsSpace.twoColumnBreakpoint &&
        (request.inputs.isNotEmpty || _askingPin);
    final summary = _summary(context);
    if (twoColumns) {
      final colors = CsColors.of(context);
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(
                CsSpace.screenPadding,
                CsSpace.s16,
                CsSpace.screenPadding,
                CsSpace.s24,
              ),
              child: Align(
                alignment: Alignment.topLeft,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: CsSpace.maxBodyWidth,
                  ),
                  child: summary,
                ),
              ),
            ),
          ),
          VerticalDivider(width: 1, color: colors.line),
          SizedBox(
            width: CsSpace.sideColumnWidth,
            child: Column(
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(
                      CsSpace.s16,
                      CsSpace.s16,
                      CsSpace.s16,
                      CsSpace.s8,
                    ),
                    child: _inputsSection(context),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    CsSpace.s16,
                    CsSpace.s8,
                    CsSpace.s16,
                    CsSpace.s16,
                  ),
                  child: _actions(context, inColumn: true),
                ),
              ],
            ),
          ),
        ],
      );
    }
    final colors = CsColors.of(context);
    return Column(
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(
              CsSpace.screenPadding,
              CsSpace.s16,
              CsSpace.screenPadding,
              CsSpace.s24,
            ),
            child: Align(
              alignment: Alignment.topLeft,
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: CsSpace.maxBodyWidth,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    summary,
                    if (request.inputs.isNotEmpty) ...[
                      const SizedBox(height: CsSpace.s20),
                      _inputsSection(context),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
        Container(
          width: double.infinity,
          decoration: BoxDecoration(
            color: colors.background,
            border: Border(top: BorderSide(color: colors.line)),
          ),
          padding: const EdgeInsets.fromLTRB(
            CsSpace.screenPadding,
            CsSpace.s12,
            CsSpace.screenPadding,
            CsSpace.s16,
          ),
          child: SafeArea(
            top: false,
            child: Align(
              alignment: Alignment.centerRight,
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: CsSpace.maxBodyWidth,
                ),
                child: _actions(context, inColumn: false),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// Quién pide, para qué y qué se ejecutaría: lo que hay que leer antes de
  /// aprobar.
  Widget _summary(BuildContext context) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    final command = request.command;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(
              l10n.requestRequestedByLabel,
              style: CsType.label.copyWith(color: colors.secondary),
            ),
            const SizedBox(width: CsSpace.s8),
            Expanded(
              child: UntrustedText(
                request.requester.isEmpty
                    ? l10n.requestUnnamed
                    : request.requester,
                key: const ValueKey('request-requester'),
                style: CsType.body.copyWith(
                  color: colors.text,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: CsSpace.s16),
        Text(
          l10n.requestReasonLabel,
          style: CsType.label.copyWith(color: colors.secondary),
        ),
        const SizedBox(height: CsSpace.s4),
        UntrustedText(
          request.reason,
          key: const ValueKey('request-reason'),
          style: CsType.reason.copyWith(color: colors.text),
        ),
        const SizedBox(height: CsSpace.s24),
        Text(
          l10n.requestCommandHeading,
          style: CsType.sectionTitle.copyWith(color: colors.secondary),
        ),
        const SizedBox(height: CsSpace.s8),
        CsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (command.isEmpty)
                Text(
                  l10n.requestNoCommand,
                  key: const ValueKey('request-command'),
                  style: CsType.body.copyWith(color: colors.secondary),
                )
              else
                SelectableText.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: escapeUntrusted(command.first),
                        style: CsType.monoBody.copyWith(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: colors.text,
                        ),
                      ),
                      if (command.length > 1)
                        TextSpan(
                          text:
                              ' ${command.skip(1).map(escapeUntrusted).join(' ')}',
                          style: CsType.monoBody.copyWith(
                            fontSize: 15,
                            color: colors.text,
                          ),
                        ),
                    ],
                  ),
                  key: const ValueKey('request-command'),
                ),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: CsSpace.s12),
                child: Divider(height: 1, color: colors.line),
              ),
              if (request.cwd.isEmpty)
                Text(
                  l10n.requestNoFolder,
                  key: const ValueKey('request-cwd'),
                  style: CsType.secondary.copyWith(color: colors.secondary),
                )
              else
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.requestInFolder,
                      style: CsType.monoSmall.copyWith(
                        fontSize: 14,
                        color: colors.secondary,
                      ),
                    ),
                    const SizedBox(width: CsSpace.s8),
                    Expanded(
                      child: SelectableText(
                        escapeUntrusted(request.cwd),
                        key: const ValueKey('request-cwd'),
                        style: CsType.monoSmall.copyWith(
                          fontSize: 14,
                          color: colors.secondary,
                        ),
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _inputsSection(BuildContext context) {
    final colors = CsColors.of(context);
    if (request.inputs.isEmpty) {
      return const SizedBox.shrink();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          context.l10n.requestInputsTitle,
          style: CsType.cardHeading.copyWith(color: colors.text),
        ),
        const SizedBox(height: CsSpace.s12),
        for (var i = 0; i < request.inputs.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: CsSpace.s16),
            child: _buildInput(context, request.inputs[i]),
          ),
      ],
    );
  }

  /// «Token de npm  NPM_TOKEN»: el nombre para personas y la variable, igual
  /// para lo que se escribe y para lo que sale de la bóveda.
  Widget _inputHeader(BuildContext context, PendingInput input) {
    final colors = CsColors.of(context);
    final label = input.label.trim();
    final name = escapeUntrusted(input.name);
    return ExcludeSemantics(
      child: Text.rich(
        TextSpan(
          children: [
            if (label.isNotEmpty && label != input.name) ...[
              TextSpan(
                text: escapeUntrusted(label),
                style: CsType.label.copyWith(color: colors.text),
              ),
              const TextSpan(text: '  '),
            ],
            TextSpan(
              text: name,
              style: CsType.monoSmall.copyWith(
                color: label.isEmpty || label == input.name
                    ? colors.text
                    : colors.secondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInput(BuildContext context, PendingInput input) {
    final colors = CsColors.of(context);
    final title = inputTitle(input);
    final header = _inputHeader(context, input);
    if (input.fromVault) {
      final vaultName = input.vaultEntryName;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          header,
          const SizedBox(height: CsSpace.s6),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(CsSpace.s12),
            decoration: BoxDecoration(
              color: colors.selection,
              borderRadius: BorderRadius.circular(CsSpace.radiusField),
              border: Border.all(color: colors.line),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.lock_outline,
                  size: scaledIcon(context, 20),
                  color: colors.primary,
                ),
                const SizedBox(width: CsSpace.s10),
                Expanded(
                  child: Text(
                    context.l10n.requestFromVault(escapeUntrusted(vaultName)),
                    key: ValueKey('from-vault-$vaultName'),
                    style: CsType.body.copyWith(color: colors.text),
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        header,
        const SizedBox(height: CsSpace.s6),
        Semantics(
          label: escapeUntrusted(title),
          child: TextField(
            key: ValueKey('input-${input.name}'),
            controller: _fieldFor(input),
            obscureText: input.isSecret,
            enableSuggestions: !input.isSecret,
            autocorrect: !input.isSecret,
            enabled: !_busy,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              helperText: input.isSecret
                  ? context.l10n.requestInputHiddenHint
                  : null,
              helperMaxLines: 2,
            ),
          ),
        ),
      ],
    );
  }

  /// Error, PIN si la bóveda está cerrada y Rechazar/Aprobar. En la columna
  /// derecha los botones ocupan el ancho; en la barra inferior van a la
  /// derecha con su ancho natural.
  Widget _actions(BuildContext context, {required bool inColumn}) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    Widget buttons(List<Widget> items, {bool fill = true}) {
      if (inColumn && fill) {
        return Row(
          children: [
            for (var i = 0; i < items.length; i++) ...[
              if (i > 0) const SizedBox(width: CsSpace.s12),
              Expanded(child: items[i]),
            ],
          ],
        );
      }
      return Wrap(
        alignment: WrapAlignment.end,
        spacing: CsSpace.s12,
        runSpacing: CsSpace.s8,
        children: items,
      );
    }

    return Column(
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
            l10n.requestUnlockToApprove,
            style: CsType.cardHeading.copyWith(color: colors.text),
          ),
          const SizedBox(height: CsSpace.s4),
          Text(
            l10n.requestPinPrompt,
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
              labelText: l10n.requestPinLabel,
              errorText: _pinError,
            ),
          ),
          const SizedBox(height: CsSpace.s12),
          buttons([
            OutlinedButton(
              key: const ValueKey('pin-cancel'),
              onPressed: _busy ? null : _cancelPin,
              child: Text(l10n.requestCancel),
            ),
            FilledButton(
              key: const ValueKey('pin-approve'),
              onPressed: _busy ? null : _unlockAndApprove,
              child: Text(
                _busy ? l10n.requestOpening : l10n.requestOpenAndApprove,
              ),
            ),
          ], fill: false),
        ] else ...[
          if (!controller.vaultOpen)
            Padding(
              padding: const EdgeInsets.only(bottom: CsSpace.s10),
              child: Text(
                l10n.requestVaultClosedHint,
                key: const ValueKey('vault-closed-hint'),
                style: CsType.secondary.copyWith(color: colors.secondary),
              ),
            ),
          buttons([
            Tooltip(
              message: l10n.requestDenyTooltip,
              child: OutlinedButton(
                key: const ValueKey('request-deny'),
                onPressed: _busy ? null : _deny,
                child: Text(l10n.requestDeny),
              ),
            ),
            Tooltip(
              message: l10n.requestApproveTooltip,
              child: FilledButton(
                key: const ValueKey('request-approve'),
                onPressed: (_busy || !_fieldsComplete) ? null : _approve,
                child: Text(_busy ? l10n.requestSending : l10n.requestApprove),
              ),
            ),
          ]),
        ],
      ],
    );
  }
}

class _Countdown extends StatelessWidget {
  const _Countdown({required this.remaining});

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
      child: ExcludeSemantics(
        child: Text(
          text,
          key: const ValueKey('request-countdown'),
          style: CsType.countdownFor(colors, remaining),
        ),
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
    final iconSize = MediaQuery.textScalerOf(context)
        .clamp(maxScaleFactor: 1.5)
        .scale(28);
    final circle = iconSize + 28;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(CsSpace.screenPadding),
      child: Align(
        alignment: Alignment.topLeft,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: CsSpace.maxBodyWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: circle,
                height: circle,
                decoration: BoxDecoration(
                  color: colors.selection,
                  shape: BoxShape.circle,
                ),
                child: Icon(icon, size: iconSize, color: color),
              ),
              const SizedBox(height: CsSpace.s16),
              Text(
                title,
                key: const ValueKey('request-result-title'),
                style: CsType.reason.copyWith(color: colors.text),
              ),
              const SizedBox(height: CsSpace.s8),
              Text(
                message,
                key: const ValueKey('request-result-message'),
                style: CsType.body.copyWith(color: colors.secondary),
              ),
              const SizedBox(height: CsSpace.s24),
              OutlinedButton(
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
