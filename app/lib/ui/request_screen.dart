import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../protocol/protocol.dart';
import '../state/app_controller.dart';
import '../text/untrusted.dart';
import 'common.dart';
import 'pair_screen.dart';

class RequestScreen extends StatefulWidget {
  const RequestScreen({
    super.key,
    required this.controller,
    required this.request,
  });

  final AppController controller;
  final PendingRequest request;

  @override
  State<RequestScreen> createState() => _RequestScreenState();
}

class _RequestScreenState extends State<RequestScreen>
    with WidgetsBindingObserver {
  final TextEditingController _secretController = TextEditingController();
  Timer? _ticker;
  Uint8List? _activeSecretBytes;
  bool _busy = false;
  bool _expired = false;
  bool _answered = false;
  bool _messageIsError = false;
  String? _message;
  String? _doneDecision;

  AppController get controller => widget.controller;
  PendingRequest get request => widget.request;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final now = controller.nowSeconds();
    if (now >= request.expiresAt) {
      _expired = true;
    }
    if (controller.isAnswered(request.mailbox, request.id)) {
      _answered = true;
    }
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(controller.checkSecurityStatus());
      }
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _clearSecret();
    _secretController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _clearSecret();
    } else if (state == AppLifecycleState.resumed && mounted) {
      unawaited(controller.checkSecurityStatus());
      setState(() {});
    }
  }

  void _zeroActiveSecret() {
    final bytes = _activeSecretBytes;
    if (bytes != null) {
      bytes.fillRange(0, bytes.length, 0);
      _activeSecretBytes = null;
    }
  }

  void _clearSecret() {
    if (_secretController.text.isNotEmpty) {
      _secretController.clear();
    }
    _zeroActiveSecret();
  }

  void _tick() {
    if (!mounted) {
      return;
    }
    final now = controller.nowSeconds();
    var changed = false;
    if (!_expired && now >= request.expiresAt) {
      _expired = true;
      _clearSecret();
      changed = true;
    }
    if (!_answered && controller.isAnswered(request.mailbox, request.id)) {
      _answered = true;
      _clearSecret();
      changed = true;
    }
    if (changed) {
      _ticker?.cancel();
      _ticker = null;
    }
    setState(() {});
  }

  Future<void> _approve() async {
    if (_busy) {
      return;
    }
    final now = controller.nowSeconds();
    if (now >= request.expiresAt) {
      _clearSecret();
      _ticker?.cancel();
      _ticker = null;
      setState(() {
        _expired = true;
        _message = 'Esta solicitud venció.';
        _messageIsError = true;
      });
      return;
    }
    if (_answered || controller.isAnswered(request.mailbox, request.id)) {
      _clearSecret();
      setState(() {
        _answered = true;
      });
      return;
    }
    Uint8List? secretBytes;
    if (request.payload.kind == kindSecret) {
      if (_secretController.text.isEmpty) {
        setState(() {
          _message = 'Escribe el secreto.';
          _messageIsError = true;
        });
        return;
      }
      secretBytes = Uint8List.fromList(utf8.encode(_secretController.text));
      if (secretBytes.length > maxSecretBytes) {
        secretBytes.fillRange(0, secretBytes.length, 0);
        setState(() {
          _message = 'El secreto es demasiado largo (máximo 16384 bytes).';
          _messageIsError = true;
        });
        return;
      }
      _secretController.clear();
      _activeSecretBytes = secretBytes;
    } else {
      _clearSecret();
    }
    setState(() {
      _busy = true;
      _message = null;
      _messageIsError = false;
    });
    try {
      final result = await controller.approve(
        request: request,
        secretBytes: secretBytes,
      );
      if (!mounted) {
        return;
      }
      _handleResult(result, approving: true);
    } finally {
      if (secretBytes != null) {
        secretBytes.fillRange(0, secretBytes.length, 0);
        if (identical(_activeSecretBytes, secretBytes)) {
          _activeSecretBytes = null;
        }
      }
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Future<void> _deny() async {
    if (_busy) {
      return;
    }
    final now = controller.nowSeconds();
    if (now >= request.expiresAt) {
      _clearSecret();
      _ticker?.cancel();
      _ticker = null;
      setState(() {
        _expired = true;
        _message = 'Esta solicitud venció.';
        _messageIsError = true;
      });
      return;
    }
    if (_answered || controller.isAnswered(request.mailbox, request.id)) {
      _clearSecret();
      setState(() {
        _answered = true;
      });
      return;
    }
    _clearSecret();
    setState(() {
      _busy = true;
      _message = null;
      _messageIsError = false;
    });
    try {
      final result = await controller.deny(request: request);
      if (!mounted) {
        return;
      }
      _handleResult(result, approving: false);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  void _handleResult(SubmitResult result, {required bool approving}) {
    if (!mounted) {
      return;
    }
    switch (result.outcome) {
      case SubmitOutcome.sent:
        _ticker?.cancel();
        _ticker = null;
        _clearSecret();
        setState(() {
          _answered = true;
          _doneDecision = approving ? 'Aprobada' : 'Rechazada';
          _message = approving ? 'Solicitud aprobada.' : 'Solicitud rechazada.';
          _messageIsError = false;
        });
      case SubmitOutcome.alreadyAnswered:
        _ticker?.cancel();
        _ticker = null;
        _clearSecret();
        setState(() {
          _answered = true;
          _doneDecision = null;
          _message = 'Esta solicitud ya fue respondida.';
          _messageIsError = false;
        });
      case SubmitOutcome.expired:
        _ticker?.cancel();
        _ticker = null;
        _clearSecret();
        setState(() {
          _expired = true;
          _message = 'Esta solicitud venció.';
          _messageIsError = true;
        });
      case SubmitOutcome.cancelled:
        setState(() {
          _message = 'Aprobación cancelada.';
          _messageIsError = false;
        });
      case SubmitOutcome.biometricUnavailable:
        unawaited(controller.checkSecurityStatus());
        setState(() {
          _message = 'La huella no está disponible. No se puede aprobar.';
          _messageIsError = true;
        });
      case SubmitOutcome.locked:
        setState(() {
          _message = 'Demasiados intentos fallidos. Espera un momento.';
          _messageIsError = true;
        });
      case SubmitOutcome.requiresRepair:
        _ticker?.cancel();
        _ticker = null;
        _clearSecret();
        setState(() {
          _message = 'La huella cambió. Vuelve a emparejar tu PC.';
          _messageIsError = true;
        });
      case SubmitOutcome.invalidInput:
        setState(() {
          _message = result.message ?? 'Revisa los datos e inténtalo de nuevo.';
          _messageIsError = true;
        });
      case SubmitOutcome.offline:
        setState(() {
          _message = 'Sin conexión. No se pudo enviar la respuesta.';
          _messageIsError = true;
        });
      case SubmitOutcome.failed:
        setState(() {
          _message = 'No se pudo enviar la respuesta. Inténtalo de nuevo.';
          _messageIsError = true;
        });
    }
  }

  void _goRepair() {
    _clearSecret();
    Navigator.of(context).pushReplacement(
      MaterialPageRoute<void>(
        builder: (_) => PairScreen(
          controller: controller,
          requiresRepairMessage:
              'La huella de este teléfono cambió. Por seguridad se borraron los '
              'emparejamientos; vuelve a emparejar tu PC.',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final now = controller.nowSeconds();
        final isExpired = _expired || now >= request.expiresAt;
        final isAnswered =
            _answered || controller.isAnswered(request.mailbox, request.id);
        final requiresRepair = controller.requiresRepair;
        final unavailable = controller.biometricUnavailable;
        final remaining = request.expiresAt - now;
        final payload = request.payload;
        final canDeny = !_busy && !isExpired && !isAnswered && !requiresRepair;
        final canApprove = canDeny && !unavailable;
        return Scaffold(
          appBar: AppBar(title: const Text('Solicitud')),
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (requiresRepair) ...[
                  MessageCard(
                    icon: Icons.warning_amber_rounded,
                    title: 'Vuelve a emparejar',
                    message:
                        'La huella de este teléfono cambió. Por seguridad '
                        'se borraron los emparejamientos; vuelve a emparejar tu PC.',
                    tone: Theme.of(context).colorScheme.error,
                    action: FilledButton.icon(
                      key: const ValueKey('request-repair-button'),
                      onPressed: _goRepair,
                      icon: const Icon(Icons.qr_code_scanner),
                      label: const Text('Emparejar de nuevo'),
                    ),
                  ),
                ] else ...[
                  if (isExpired)
                    const MessageCard(
                      icon: Icons.timer_off_outlined,
                      title: 'Solicitud vencida',
                      message:
                          'Esta solicitud venció y ya no se puede responder.',
                      tone: Color(0xFFB3261E),
                      liveRegion: true,
                    ),
                  if (isAnswered) ...[
                    const SizedBox(height: 4),
                    MessageCard(
                      icon: Icons.task_alt,
                      title: 'Solicitud ya respondida',
                      message: _doneDecision == null
                          ? 'Ya respondiste esta solicitud.'
                          : 'Ya respondiste esta solicitud: $_doneDecision.',
                      liveRegion: true,
                    ),
                  ],
                  if (!isExpired && !isAnswered)
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Semantics(
                          label:
                              'Tiempo restante: ${spokenRemaining(remaining)}',
                          child: Row(
                            children: [
                              Icon(
                                Icons.timer_outlined,
                                color: Theme.of(context).colorScheme.primary,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Tiempo restante: ${formatRemaining(remaining)}',
                                  key: const ValueKey('request-countdown'),
                                  style: Theme.of(context).textTheme.titleMedium
                                      ?.copyWith(fontWeight: FontWeight.w700),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  if (unavailable && !isExpired && !isAnswered) ...[
                    const SizedBox(height: 12),
                    MessageCard(
                      icon: Icons.fingerprint,
                      title: 'Huella no disponible',
                      message:
                          'Puedes rechazar la solicitud, pero para aprobar '
                          'necesitas configurar una huella en el teléfono.',
                      tone: Theme.of(context).colorScheme.tertiary,
                      liveRegion: true,
                    ),
                  ],
                  const SizedBox(height: 12),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            payload.kind == kindSecret
                                ? 'Solicitud de secreto'
                                : 'Solicitud de aprobación',
                            style: Theme.of(context).textTheme.titleLarge
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 12),
                          if (payload.kind == kindSecret)
                            _DetailField(
                              label: 'Variable',
                              child: payload.label.isEmpty
                                  ? const Text('(sin etiqueta)')
                                  : UntrustedText(
                                      payload.label,
                                      style: const TextStyle(
                                        fontFamily: 'monospace',
                                      ),
                                    ),
                            ),
                          _DetailField(
                            label: 'Quién pide',
                            child: UntrustedText(payload.requester),
                          ),
                          _DetailField(
                            label: 'Motivo',
                            child: UntrustedText(
                              payload.reason.isEmpty
                                  ? '(sin motivo)'
                                  : payload.reason,
                            ),
                          ),
                          _DetailField(
                            label: 'Comando completo',
                            child: CommandArguments(arguments: payload.command),
                          ),
                          _DetailField(
                            label: 'Carpeta',
                            child: UntrustedText(
                              payload.cwd,
                              style: const TextStyle(fontFamily: 'monospace'),
                            ),
                          ),
                          _DetailField(
                            label: 'Equipo',
                            child: UntrustedText(payload.host),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (!isExpired && !isAnswered) ...[
                    if (payload.kind == kindSecret) ...[
                      const SizedBox(height: 16),
                      TextField(
                        key: const ValueKey('secret-field'),
                        controller: _secretController,
                        obscureText: true,
                        enableSuggestions: false,
                        autocorrect: false,
                        enableIMEPersonalizedLearning: false,
                        smartDashesType: SmartDashesType.disabled,
                        smartQuotesType: SmartQuotesType.disabled,
                        spellCheckConfiguration:
                            const SpellCheckConfiguration.disabled(),
                        autofillHints: null,
                        keyboardType: TextInputType.text,
                        textInputAction: TextInputAction.done,
                        onSubmitted: (_) {
                          unawaited(_approve());
                        },
                        decoration: const InputDecoration(
                          labelText: 'Secreto',
                          helperText:
                              'Oculto al escribir. No se guarda ni se '
                              'aprende en el teclado.',
                          helperMaxLines: 3,
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                    if (_busy)
                      const Padding(
                        padding: EdgeInsets.only(bottom: 12),
                        child: LinearProgressIndicator(),
                      ),
                    Wrap(
                      spacing: 12,
                      runSpacing: 8,
                      alignment: WrapAlignment.end,
                      children: [
                        OutlinedButton.icon(
                          key: const ValueKey('deny-button'),
                          onPressed: canDeny ? () => unawaited(_deny()) : null,
                          icon: const Icon(Icons.close),
                          label: const Text('Rechazar'),
                        ),
                        FilledButton.icon(
                          key: const ValueKey('approve-button'),
                          onPressed: canApprove
                              ? () => unawaited(_approve())
                              : null,
                          icon: const Icon(Icons.fingerprint),
                          label: const Text('Aprobar'),
                        ),
                      ],
                    ),
                    if (_message != null) ...[
                      const SizedBox(height: 12),
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          _message!,
                          style: TextStyle(
                            color: _messageIsError
                                ? Theme.of(context).colorScheme.error
                                : Theme.of(context).colorScheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ],
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

class _DetailField extends StatelessWidget {
  const _DetailField({required this.label, required this.child});

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: Theme.of(context).textTheme.labelLarge
                ?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 4),
          child,
        ],
      ),
    );
  }
}

class CommandArguments extends StatelessWidget {
  const CommandArguments({super.key, required this.arguments});

  final List<String> arguments;

  @override
  Widget build(BuildContext context) {
    if (arguments.isEmpty) {
      return const Text('(sin argumentos)');
    }
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var index = 0; index < arguments.length; index++)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Semantics(
              label:
                  'Argumento ${index + 1}: '
                  '${escapeUntrusted(arguments[index])}',
              child: Container(
                key: ValueKey('command-arg-$index'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: scheme.outlineVariant),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ExcludeSemantics(
                      child: Text(
                        '${index + 1}',
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontWeight: FontWeight.w700,
                          color: scheme.primary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: UntrustedText(
                        arguments[index].isEmpty ? '(vacío)' : arguments[index],
                        style: const TextStyle(fontFamily: 'monospace'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}
