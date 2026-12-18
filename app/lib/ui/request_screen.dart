import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../protocol/protocol.dart';
import '../state/app_controller.dart';
import '../state/stored_state.dart';
import '../text/untrusted.dart';
import 'common.dart';
import 'state_views.dart';
import 'theme.dart';

enum _RequestState {
  active,
  approved,
  rejected,
  expired,
  alreadyAnswered,
  cancelledByPc,
  unconfirmed,
}

enum _InputMode { none, saved, typed }

class _InputEntry {
  _InputEntry({
    required this.input,
    required this.controller,
    required this.mode,
    required this.selectedCredential,
  });

  final RequestInput input;
  final TextEditingController controller;
  _InputMode mode;
  String? selectedCredential;
  bool save = false;
  bool revealed = false;
}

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
  final ScrollController _scrollController = ScrollController();
  final GlobalKey _scrollViewportKey = GlobalKey();
  final GlobalKey _commandKey = GlobalKey();
  final List<_InputEntry> _entries = <_InputEntry>[];

  static const Duration _awayLimit = Duration(seconds: 60);
  Timer? _ticker;
  Timer? _offlineTimer;
  Timer? _awayTimer;
  bool _isAway = false;
  bool _awayFieldsCleared = false;
  int? _awayStartedAt;
  late _RequestState _state;
  bool _busy = false;
  bool _expiredFlag = false;
  bool _answeredFlag = false;
  bool _offline = false;
  bool _commandSeen = false;
  bool _commandCheckScheduled = false;
  bool _messageIsError = false;
  String? _message;
  String? _doneLabel;
  bool? _uncertainApproving;
  bool _unconfirmedApproving = false;
  bool _rememberInPc = false;
  int _rememberSeconds = 3600;

  AppController get controller => widget.controller;
  PendingRequest get request => widget.request;
  RequestPayload get payload => request.payload;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scrollController.addListener(_checkCommandSeen);
    _offline = controller.offline;
    _commandSeen = payload.command.isEmpty;
    _initEntries();
    final now = controller.nowSeconds();
    _state = _RequestState.active;
    if (controller.finalStateFor(request.mailbox, request.id) != null) {
      _applyControllerFinalState();
    } else if (now >= request.expiresAt) {
      _expiredFlag = true;
      _state = _RequestState.expired;
    } else if (controller.isAnswered(request.mailbox, request.id)) {
      _answeredFlag = true;
      _state = _RequestState.alreadyAnswered;
    }
    if (_state == _RequestState.active) {
      _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
      if (_offline) {
        _startOfflineRetry();
      }
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _scheduleCommandCheck();
      }
    });
  }

  bool _credentialAllowedForInput(
    RequestInput input,
    StoredCredential credential,
  ) {
    if (input.type == inputTypeText) {
      return credential.type == inputTypeText;
    }
    return true;
  }

  StoredCredential? _requestedCredential(
    RequestInput input,
    List<StoredCredential> credentials, {
    required bool onlyAllowed,
  }) {
    if (input.saved.isEmpty) {
      return null;
    }
    for (final credential in credentials) {
      if (credential.name == input.saved) {
        if (onlyAllowed && !_credentialAllowedForInput(input, credential)) {
          return null;
        }
        return credential;
      }
    }
    return null;
  }

  void _initEntries() {
    final credentials = controller.credentialsFor(request.mailbox);
    for (final input in payload.inputs) {
      final requested = _requestedCredential(
        input,
        credentials,
        onlyAllowed: true,
      );
      final pairKnown =
          requested != null && requested.hasPair(request.program, input.name);
      _entries.add(
        _InputEntry(
          input: input,
          controller: TextEditingController(),
          mode: requested != null
              ? (pairKnown ? _InputMode.saved : _InputMode.none)
              : _InputMode.typed,
          selectedCredential: requested != null && pairKnown
              ? requested.name
              : null,
        ),
      );
    }
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _offlineTimer?.cancel();
    _awayTimer?.cancel();
    _scrollController.removeListener(_checkCommandSeen);
    _scrollController.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _clearInputFields();
    for (final entry in _entries) {
      entry.controller.dispose();
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.inactive:
        // Perder el foco (por ejemplo, el diálogo de huella) no borra nada.
        break;
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        _markAway();
      case AppLifecycleState.detached:
        _cancelAway();
        _clearInputFields();
      case AppLifecycleState.resumed:
        _returnFromAway();
        if (mounted) {
          setState(() {});
        }
    }
  }

  void _markAway() {
    if (_isAway) {
      return;
    }
    _isAway = true;
    _awayFieldsCleared = false;
    _awayStartedAt = controller.nowSeconds();
    _awayTimer?.cancel();
    _awayTimer = Timer(_awayLimit, () {
      _awayTimer = null;
      if (!mounted || !_isAway || _awayFieldsCleared) {
        return;
      }
      _awayFieldsCleared = true;
      _clearInputFields();
      setState(() {});
    });
  }

  void _cancelAway() {
    _awayTimer?.cancel();
    _awayTimer = null;
    _isAway = false;
    _awayFieldsCleared = false;
    _awayStartedAt = null;
  }

  void _returnFromAway() {
    final started = _awayStartedAt;
    final shouldClear =
        _isAway &&
        !_awayFieldsCleared &&
        started != null &&
        controller.nowSeconds() - started >= _awayLimit.inSeconds;
    _cancelAway();
    if (shouldClear) {
      _clearInputFields();
    }
  }

  void _clearInputFields() {
    for (final entry in _entries) {
      if (entry.controller.text.isNotEmpty) {
        entry.controller.clear();
      }
      entry.revealed = false;
    }
  }

  void _startOfflineRetry() {
    _offlineTimer?.cancel();
    _offlineTimer = Timer.periodic(controller.pollInterval, (_) async {
      if (!mounted || !_offline) {
        return;
      }
      await controller.refresh();
      if (!mounted) {
        return;
      }
      if (!controller.offline) {
        _offlineTimer?.cancel();
        _offlineTimer = null;
        setState(() {
          _offline = false;
        });
      }
    });
  }

  bool _applyControllerFinalState() {
    if (_state != _RequestState.active) {
      return false;
    }
    final finalState = controller.finalStateFor(request.mailbox, request.id);
    if (finalState == null) {
      return false;
    }
    switch (finalState) {
      case RequestFinalState.approved:
        _state = _RequestState.approved;
        _doneLabel = 'Aprobada';
      case RequestFinalState.rejected:
        _state = _RequestState.rejected;
        _doneLabel = 'Rechazada';
      case RequestFinalState.expired:
        _state = _RequestState.expired;
        _expiredFlag = true;
      case RequestFinalState.cancelledByPc:
        _state = _RequestState.cancelledByPc;
      case RequestFinalState.unconfirmed:
        _state = _RequestState.unconfirmed;
        _unconfirmedApproving =
            controller.finalWasApproval(request.mailbox, request.id) ??
            _uncertainApproving ??
            false;
    }
    _clearInputFields();
    _ticker?.cancel();
    _ticker = null;
    return true;
  }

  void _tick() {
    if (!mounted) {
      return;
    }
    final now = controller.nowSeconds();
    if (_isAway &&
        !_awayFieldsCleared &&
        _awayStartedAt != null &&
        now - _awayStartedAt! >= _awayLimit.inSeconds) {
      _awayFieldsCleared = true;
      _clearInputFields();
    }
    if (_state == _RequestState.active) {
      if (now >= request.expiresAt) {
        controller.settleExpiredUploads();
      }
      if (_applyControllerFinalState()) {
        // Estado final resuelto.
      } else if (_responsePending) {
        // La respuesta va en camino: se espera su resultado aunque venza.
      } else if (!_expiredFlag && now >= request.expiresAt) {
        _expiredFlag = true;
        _state = _RequestState.expired;
        _clearInputFields();
      } else if (!_answeredFlag &&
          controller.isAnswered(request.mailbox, request.id)) {
        _answeredFlag = true;
        _state = _RequestState.alreadyAnswered;
        _clearInputFields();
      }
    }
    if (_state != _RequestState.active && _ticker != null) {
      _ticker?.cancel();
      _ticker = null;
    }
    setState(() {});
  }

  void _scheduleCommandCheck() {
    if (_commandSeen ||
        payload.command.isEmpty ||
        _commandCheckScheduled ||
        _state != _RequestState.active) {
      return;
    }
    _commandCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _commandCheckScheduled = false;
      if (!mounted || _commandSeen || _state != _RequestState.active) {
        return;
      }
      _checkCommandSeen();
    });
  }

  void _checkCommandSeen() {
    if (_commandSeen ||
        payload.command.isEmpty ||
        _state != _RequestState.active ||
        !mounted) {
      return;
    }
    final commandContext = _commandKey.currentContext;
    final viewportContext = _scrollViewportKey.currentContext;
    if (commandContext == null || viewportContext == null) {
      _scheduleCommandCheck();
      return;
    }
    final commandBox = commandContext.findRenderObject() as RenderBox?;
    final viewportBox = viewportContext.findRenderObject() as RenderBox?;
    if (commandBox == null ||
        viewportBox == null ||
        !commandBox.hasSize ||
        !viewportBox.hasSize) {
      _scheduleCommandCheck();
      return;
    }
    final commandBottom = commandBox
        .localToGlobal(Offset(0, commandBox.size.height))
        .dy;
    final viewportBottom = viewportBox
        .localToGlobal(Offset(0, viewportBox.size.height))
        .dy;
    if (commandBottom <= viewportBottom + VbSpace.s2) {
      setState(() {
        _commandSeen = true;
      });
    }
  }

  bool _isDuplicateSave(_InputEntry entry) {
    if (!entry.save ||
        entry.mode != _InputMode.typed ||
        entry.input.saved.isEmpty) {
      return false;
    }
    return _entries.any(
      (other) =>
          !identical(other, entry) &&
          other.save &&
          other.mode == _InputMode.typed &&
          other.input.saved == entry.input.saved,
    );
  }

  bool get _hasDuplicateSave => _entries.any(_isDuplicateSave);

  bool _entryComplete(_InputEntry entry) {
    switch (entry.mode) {
      case _InputMode.saved:
        final selected = entry.selectedCredential;
        return selected != null &&
            controller
                .credentialsFor(request.mailbox)
                .any((credential) => credential.name == selected);
      case _InputMode.typed:
        return entry.controller.text.isNotEmpty;
      case _InputMode.none:
        return false;
    }
  }

  String _entryTitle(_InputEntry entry) {
    final input = entry.input;
    return input.label.isEmpty ? input.name : input.label;
  }

  List<String> _missingFieldTitles() {
    return <String>[
      for (final entry in _entries)
        if (!_entryComplete(entry)) escapeUntrusted(_entryTitle(entry)),
    ];
  }

  String? _actionHint({
    required bool offline,
    required bool commandReady,
    required bool responsePending,
  }) {
    if (controller.isRetrying(request.mailbox, request.id)) {
      return 'No sabemos si llegó tu respuesta. Reintentando.';
    }
    if (responsePending) {
      return 'Tu respuesta está en curso.';
    }
    if (offline) {
      return 'Podrás responder cuando vuelva la conexión.';
    }
    final missing = _missingFieldTitles();
    String? fieldsHint;
    if (_hasDuplicateSave) {
      fieldsHint = 'Revisa los nombres de guardar duplicados';
    } else if (missing.isNotEmpty) {
      if (missing.length == 1 && _entries.length == 1) {
        fieldsHint = 'Falta un dato: ${missing.single}';
      } else if (missing.length == 1) {
        fieldsHint = 'Falta 1 de ${_entries.length} datos: ${missing.single}';
      } else {
        fieldsHint = 'Faltan ${missing.length} datos';
      }
    }
    if (!commandReady) {
      const scrollHint = 'Desplázate para ver todo el comando';
      return fieldsHint == null ? scrollHint : '$fieldsHint. $scrollHint';
    }
    return fieldsHint;
  }

  Future<void> _approve() async {
    if (_busy || _state != _RequestState.active || _responsePending) {
      return;
    }
    final offline = _offline || controller.offline;
    if (offline) {
      return;
    }
    final now = controller.nowSeconds();
    if (now >= request.expiresAt) {
      _ticker?.cancel();
      _ticker = null;
      setState(() {
        _state = _RequestState.expired;
        _expiredFlag = true;
        _clearInputFields();
      });
      return;
    }
    if (_answeredFlag || controller.isAnswered(request.mailbox, request.id)) {
      _ticker?.cancel();
      _ticker = null;
      setState(() {
        _state = _RequestState.alreadyAnswered;
        _answeredFlag = true;
        _clearInputFields();
      });
      return;
    }
    if (!_commandSeen || _entries.any((entry) => !_entryComplete(entry))) {
      return;
    }
    final choices = <ApprovalInputChoice>[];
    final buffers = <Uint8List>[];
    for (final entry in _entries) {
      if (entry.mode == _InputMode.saved) {
        choices.add(ApprovalInputChoice.saved(entry.selectedCredential!));
      } else if (entry.mode == _InputMode.typed) {
        final bytes = Uint8List.fromList(utf8.encode(entry.controller.text));
        buffers.add(bytes);
        choices.add(ApprovalInputChoice.typed(bytes, save: entry.save));
      } else {
        return;
      }
    }
    setState(() {
      _busy = true;
      _message = null;
      _messageIsError = false;
    });
    try {
      final result = await controller.approve(
        request: request,
        choices: payload.inputs.isEmpty ? null : choices,
        remember: _showRememberInPc && _rememberInPc ? _rememberSeconds : 0,
      );
      if (!mounted) {
        return;
      }
      _handleResult(result, approving: true);
    } finally {
      for (final bytes in buffers) {
        bytes.fillRange(0, bytes.length, 0);
      }
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Future<void> _deny() async {
    if (_busy || _state != _RequestState.active || _responsePending) {
      return;
    }
    final offline = _offline || controller.offline;
    if (offline) {
      return;
    }
    final now = controller.nowSeconds();
    if (now >= request.expiresAt) {
      _ticker?.cancel();
      _ticker = null;
      setState(() {
        _state = _RequestState.expired;
        _expiredFlag = true;
        _clearInputFields();
      });
      return;
    }
    if (_answeredFlag || controller.isAnswered(request.mailbox, request.id)) {
      _ticker?.cancel();
      _ticker = null;
      setState(() {
        _state = _RequestState.alreadyAnswered;
        _answeredFlag = true;
        _clearInputFields();
      });
      return;
    }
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

  bool get _responsePending =>
      controller.isResponsePending(request.mailbox, request.id);

  void _finishTerminal(_RequestState state, {String? doneLabel}) {
    _ticker?.cancel();
    _ticker = null;
    _clearInputFields();
    setState(() {
      _state = state;
      _doneLabel = doneLabel;
      _message = null;
    });
  }

  void _handleResult(SubmitResult result, {required bool approving}) {
    if (!mounted) {
      return;
    }
    switch (result.outcome) {
      case SubmitOutcome.sent:
        _finishTerminal(
          approving ? _RequestState.approved : _RequestState.rejected,
          doneLabel: approving ? 'Aprobada' : 'Rechazada',
        );
      case SubmitOutcome.alreadyAnswered:
        _ticker?.cancel();
        _ticker = null;
        _clearInputFields();
        setState(() {
          _state = _RequestState.alreadyAnswered;
          _answeredFlag = true;
          _doneLabel = null;
          _message = null;
        });
      case SubmitOutcome.expired:
        _finishTerminal(_RequestState.expired);
      case SubmitOutcome.cancelledByPc:
        _finishTerminal(_RequestState.cancelledByPc);
      case SubmitOutcome.uncertain:
        // La respuesta ya se firmó y quedó en reintento; los campos escritos
        // dejan de estar en pantalla, pero no se pide otra huella.
        _uncertainApproving = approving;
        _clearInputFields();
        setState(() {
          _message = null;
          _messageIsError = false;
        });
      case SubmitOutcome.pendingResponse:
        setState(() {
          _message = 'Ya hay una respuesta en camino para esta solicitud.';
          _messageIsError = true;
        });
      case SubmitOutcome.cancelled:
        setState(() {
          _message = approving
              ? 'Aprobación cancelada. No se envió nada.'
              : 'Rechazo cancelado.';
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
        _clearInputFields();
        setState(() {
          _message = null;
        });
      case SubmitOutcome.invalidInput:
        setState(() {
          _message = result.message ?? 'Revisa los datos e inténtalo de nuevo.';
          _messageIsError = true;
        });
      case SubmitOutcome.offline:
        _startOfflineRetry();
        setState(() {
          _offline = true;
          _message = 'Sin conexión. Reintentando.';
          _messageIsError = true;
        });
      case SubmitOutcome.failed:
        setState(() {
          _message =
              result.message ??
              'No se pudo enviar la respuesta. Inténtalo de nuevo.';
          _messageIsError = true;
        });
    }
  }

  void _selectOption(_InputEntry entry, String? credentialName) {
    if (_busy || _responsePending) {
      return;
    }
    setState(() {
      if (credentialName != null) {
        entry.mode = _InputMode.saved;
        entry.selectedCredential = credentialName;
        if (entry.controller.text.isNotEmpty) {
          entry.controller.clear();
        }
        entry.revealed = false;
        entry.save = false;
      } else {
        entry.mode = _InputMode.typed;
        entry.selectedCredential = null;
        entry.revealed = false;
        entry.save = false;
      }
    });
  }

  bool get _showRememberInPc =>
      payload.v == requestVersionV2 &&
      payload.inputs.any((input) => input.saved.isNotEmpty);

  bool get _hostMismatch => payload.host != request.pairing.pcName;

  List<String> _nonLatinFields() {
    final fields = <String>[];
    if (payload.command.any(hasNonLatinLetters)) {
      fields.add('el comando');
    }
    if (hasNonLatinLetters(payload.cwd)) {
      fields.add('la carpeta');
    }
    if (hasNonLatinLetters(payload.requester)) {
      fields.add('el solicitante');
    }
    return fields;
  }

  String _nonLatinMessage(List<String> fields) {
    if (fields.length == 1) {
      return 'Hay letras poco comunes en ${fields.single}.';
    }
    return 'Hay letras poco comunes en ${fields.join(', ')}.';
  }

  List<String> _invisibleArgumentLabels() {
    final labels = <String>[];
    final command = payload.command;
    if (command.isEmpty) {
      return labels;
    }
    if (command.first.runes.any(needsVisibleEscape)) {
      labels.add('el ejecutable');
    }
    for (var i = 1; i < command.length; i++) {
      if (command[i].runes.any(needsVisibleEscape)) {
        labels.add('el argumento $i');
      }
    }
    return labels;
  }

  String _invisibleMessage(List<String> labels) {
    if (labels.isEmpty) {
      return '';
    }
    final plural = labels.length > 1;
    if (plural) {
      final last = labels.removeLast();
      return 'Están marcados en ${labels.join(', ')} y $last.';
    }
    return 'Está marcado en ${labels.single}.';
  }

  String _inputModeLabel(PendingRequest request) {
    final count = payload.inputs.length;
    if (count == 0) {
      return payload.command.isEmpty ? 'pide permiso' : 'pide permiso';
    }
    if (count == 1) {
      return 'pide un dato';
    }
    return 'pide $count datos';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final colors = VbColors.of(context);
        if (controller.requiresRepair) {
          return Scaffold(
            appBar: AppBar(title: const Text('Solicitud')),
            body: RepairView(controller: controller),
          );
        }
        final now = controller.nowSeconds();
        if (_state == _RequestState.active) {
          if (_applyControllerFinalState()) {
            // Estado final resuelto por el controlador (reenvío o cancelación).
          } else if (_responsePending) {
            // La respuesta va en camino: se espera su resultado aunque venza.
          } else if (now >= request.expiresAt) {
            _state = _RequestState.expired;
            _expiredFlag = true;
            _clearInputFields();
            _ticker?.cancel();
            _ticker = null;
          } else if (controller.isAnswered(request.mailbox, request.id)) {
            _state = _RequestState.alreadyAnswered;
            _answeredFlag = true;
            _clearInputFields();
            _ticker?.cancel();
            _ticker = null;
          }
        }
        if (_state != _RequestState.active) {
          return _buildTerminal(context);
        }
        final remaining = request.expiresAt - now;
        final offline = _offline || controller.offline;
        final responsePending = _responsePending;
        final unavailable = controller.biometricUnavailable;
        final commandReady = payload.command.isEmpty || _commandSeen;
        final fieldsReady =
            _entries.every(_entryComplete) && !_hasDuplicateSave;
        final canDeny = !_busy && !responsePending && !offline;
        final canApprove =
            canDeny && !unavailable && commandReady && fieldsReady;
        final hint = _actionHint(
          offline: offline,
          commandReady: commandReady,
          responsePending: responsePending,
        );
        final invisibleLabels = _invisibleArgumentLabels();
        final nonLatin = _nonLatinFields();
        final largeText = MediaQuery.textScalerOf(context).scale(14) > 18;
        final countdown = Semantics(
          label: 'Tiempo restante: ${spokenRemaining(remaining)}',
          child: Text(
            'Vence en ${formatRemaining(remaining)}',
            key: const ValueKey('request-countdown'),
            style: VbType.secondary.copyWith(
              color: colors.secondary,
              fontFamily: VbType.mono,
              fontWeight: FontWeight.w500,
            ),
          ),
        );
        if (!_commandSeen && payload.command.isNotEmpty) {
          _scheduleCommandCheck();
        }
        return Scaffold(
          appBar: AppBar(
            leading: VbIconButton(
              icon: Icons.arrow_back,
              label: 'Volver',
              onPressed: () => Navigator.of(context).maybePop(),
            ),
            automaticallyImplyLeading: false,
            title: const Text('Solicitud'),
            actions: [
              if (!largeText)
                Padding(
                  padding: const EdgeInsets.only(right: VbSpace.s20),
                  child: Center(child: countdown),
                ),
            ],
          ),
          body: Column(
            children: [
              if (offline)
                Padding(
                  padding: const EdgeInsets.only(bottom: VbSpace.s4),
                  child: WarningNotice(
                    icon: Icons.cloud_off,
                    message: 'Sin conexión. Reintentando.',
                    rounded: false,
                    liveRegion: true,
                  ),
                ),
              if (unavailable && !offline)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    VbSpace.screenPadding,
                    0,
                    VbSpace.screenPadding,
                    VbSpace.s8,
                  ),
                  child: const WarningNotice(
                    icon: Icons.fingerprint,
                    title: 'Huella no disponible',
                    message:
                        'Puedes rechazar la solicitud, pero para aprobar '
                        'necesitas configurar una huella en el teléfono.',
                    liveRegion: true,
                  ),
                ),
              Expanded(
                child: SingleChildScrollView(
                  key: _scrollViewportKey,
                  controller: _scrollController,
                  padding: const EdgeInsets.fromLTRB(
                    VbSpace.screenPadding,
                    VbSpace.s4,
                    VbSpace.screenPadding,
                    VbSpace.s24,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (largeText)
                        Padding(
                          padding: const EdgeInsets.only(bottom: VbSpace.s8),
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: countdown,
                          ),
                        ),
                      if (_hostMismatch) ...[
                        WarningNotice(
                          key: const ValueKey('host-mismatch-warning'),
                          icon: Icons.warning_amber_rounded,
                          title: 'El equipo no coincide',
                          message:
                              'La solicitud dice venir de '
                              '${escapeUntrusted(payload.host)}, pero llegó del '
                              'PC emparejado '
                              '${escapeUntrusted(request.pairing.pcName)}.',
                        ),
                        const SizedBox(height: VbSpace.s12),
                      ],
                      _buildWhoAndReason(context),
                      if (payload.command.isEmpty)
                        _buildNoCommand(context)
                      else ...[
                        if (invisibleLabels.isNotEmpty) ...[
                          WarningNotice(
                            key: const ValueKey('invisible-warning'),
                            icon: Icons.warning_amber_rounded,
                            title: invisibleLabels.length == 1
                                ? 'Hay un carácter invisible'
                                : 'Hay caracteres invisibles',
                            message: _invisibleMessage(
                              List<String>.of(invisibleLabels),
                            ),
                          ),
                          const SizedBox(height: VbSpace.s12),
                        ],
                        if (nonLatin.isNotEmpty) ...[
                          WarningNotice(
                            key: const ValueKey('non-latin-warning'),
                            icon: Icons.warning_amber_rounded,
                            title: 'Hay letras poco comunes',
                            message: _nonLatinMessage(nonLatin),
                          ),
                          const SizedBox(height: VbSpace.s12),
                        ],
                        const VbSectionLabel('Si apruebas, se ejecuta'),
                        _buildCommand(context),
                        const SizedBox(height: VbSpace.s20),
                      ],
                      for (final entry in _entries) ...[
                        _buildInputSection(context, entry),
                        const SizedBox(height: VbSpace.s20),
                      ],
                      if (_showRememberInPc) ...[
                        _buildRememberSection(
                          context,
                          locked: _busy || responsePending || offline,
                        ),
                        const SizedBox(height: VbSpace.s20),
                      ],
                      if (_message != null && _state == _RequestState.active)
                        Padding(
                          padding: const EdgeInsets.only(bottom: VbSpace.s8),
                          child: Semantics(
                            liveRegion: true,
                            child: Text(
                              _message!,
                              style: VbType.secondary.copyWith(
                                color: _messageIsError
                                    ? colors.bad
                                    : colors.primary,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              _buildActionBar(
                hint: hint,
                canApprove: canApprove,
                canDeny: canDeny,
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildTerminal(BuildContext context) {
    final colors = VbColors.of(context);
    final requester = escapeUntrusted(payload.requester);
    final pcName = escapeUntrusted(request.pairing.pcName);
    Widget body;
    switch (_state) {
      case _RequestState.approved:
        body = TerminalStateView(
          icon: Icons.check,
          title: 'Aprobaste la solicitud',
          paragraphs: [
            'Tu respuesta se envió a $pcName. La app no sabe si el comando '
                'funcionó: eso se ve en el PC.',
          ],
          onBack: () => Navigator.of(context).maybePop(),
        );
      case _RequestState.rejected:
        body = TerminalStateView(
          icon: Icons.close,
          title: 'Rechazaste la solicitud',
          paragraphs: [
            'Tu respuesta se envió a $pcName. No se ejecutó el comando.',
          ],
          onBack: () => Navigator.of(context).maybePop(),
        );
      case _RequestState.expired:
        body = TerminalStateView(
          icon: Icons.access_time,
          title: 'La solicitud venció',
          paragraphs: [
            'No se envió nada y el comando no se ejecutó. Lo que escribiste se borró.',
            'Para seguir, pídele a quien dice ser $requester en $pcName que la envíe de nuevo.',
          ],
          onBack: () => Navigator.of(context).maybePop(),
        );
      case _RequestState.alreadyAnswered:
        body = TerminalStateView(
          icon: Icons.info_outline,
          title: 'Esta solicitud ya fue respondida',
          paragraphs: [
            _doneLabel == null
                ? 'Ya respondiste esta solicitud de $pcName; no se envió nada más.'
                : 'Ya respondiste esta solicitud de $pcName: $_doneLabel.',
          ],
          onBack: () => Navigator.of(context).maybePop(),
        );
      case _RequestState.cancelledByPc:
        body = TerminalStateView(
          icon: Icons.cancel_outlined,
          title: 'El PC canceló la solicitud',
          paragraphs: [
            'La solicitud ya no existe en el PC. No se envió nada.',
            'El PC emparejado es $pcName.',
          ],
          onBack: () => Navigator.of(context).maybePop(),
        );
      case _RequestState.unconfirmed:
        final approved = _unconfirmedApproving;
        final String message;
        if (!approved) {
          message =
              'Se perdió la conexión al enviarla. Si no llegó, la solicitud '
              'vence sola y el comando no se ejecuta.';
        } else if (payload.inputs.isNotEmpty) {
          message =
              'Se perdió la conexión al enviarla. El PC pudo recibir tu '
              'aprobación y los datos. Revísalo en el PC.';
        } else if (payload.command.isNotEmpty) {
          message =
              'Se perdió la conexión al enviarla. El PC pudo recibir tu '
              'aprobación y ejecutar el comando. Revísalo en el PC.';
        } else {
          message =
              'Se perdió la conexión al enviarla. El PC pudo recibir tu '
              'aprobación. Revísalo en el PC.';
        }
        body = TerminalStateView(
          icon: Icons.help_outline,
          title: 'No sabemos si llegó tu respuesta',
          paragraphs: [
            message,
            'El PC emparejado es $pcName. Revisa directamente en ese PC.',
          ],
          onBack: () => Navigator.of(context).maybePop(),
        );
      case _RequestState.active:
        body = const SizedBox.shrink();
    }
    return Scaffold(
      appBar: AppBar(
        leading: VbIconButton(
          icon: Icons.arrow_back,
          label: 'Volver',
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        automaticallyImplyLeading: false,
        title: const Text('Solicitud'),
      ),
      body: DefaultTextStyle(
        style: TextStyle(color: colors.text),
        child: body,
      ),
    );
  }

  Widget _buildWhoAndReason(BuildContext context) {
    final colors = VbColors.of(context);
    final requester = payload.requester;
    final pcName = request.pairing.pcName;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: escapeUntrusted(pcName),
                style: VbType.secondary.copyWith(
                  color: colors.text,
                  fontWeight: FontWeight.w500,
                ),
              ),
              TextSpan(
                text: ' · dice ser ',
                style: VbType.secondary.copyWith(color: colors.secondary),
              ),
              TextSpan(
                text: escapeUntrusted(requester),
                style: VbType.secondary.copyWith(
                  color: colors.text,
                  fontWeight: FontWeight.w500,
                ),
              ),
              TextSpan(
                text: ' · ${_inputModeLabel(request)}',
                style: VbType.secondary.copyWith(color: colors.secondary),
              ),
            ],
          ),
        ),
        const SizedBox(height: VbSpace.s4),
        Text(
          payload.reason.isEmpty
              ? '(sin motivo)'
              : escapeUntrustedReason(payload.reason),
          textDirection: TextDirection.ltr,
          style: VbType.reason.copyWith(color: colors.text),
        ),
        const SizedBox(height: VbSpace.s4),
        Text(
          'Motivo escrito por ${escapeUntrusted(requester)}, sin verificar',
          style: VbType.secondary.copyWith(color: colors.secondary),
        ),
        const SizedBox(height: VbSpace.s20),
      ],
    );
  }

  Widget _buildNoCommand(BuildContext context) {
    final colors = VbColors.of(context);
    final requester = escapeUntrusted(payload.requester);
    return Padding(
      padding: const EdgeInsets.only(bottom: VbSpace.s20),
      child: VbCard(
        key: const ValueKey('no-command-note'),
        child: Text(
          'Esta solicitud no incluye un comando. Apruebas solo la pregunta: '
          'la app no puede comprobar qué hará quien dice ser $requester después.',
          style: VbType.body.copyWith(color: colors.text),
        ),
      ),
    );
  }

  Widget _buildCommand(BuildContext context) {
    final colors = VbColors.of(context);
    final command = payload.command;
    final executable = command.isEmpty ? '' : command.first;
    final args = command.length > 1 ? command.sublist(1) : const <String>[];
    return VbCard(
      key: _commandKey,
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              VbSpace.s14,
              VbSpace.s12,
              VbSpace.s14,
              VbSpace.s12,
            ),
            child: Semantics(
              label:
                  'Ejecutable: '
                  '${executable.isEmpty ? '(vacío)' : escapeUntrusted(executable)}',
              child: ExcludeSemantics(
                child: UntrustedText(
                  executable.isEmpty ? '(vacío)' : executable,
                  key: const ValueKey('command-executable'),
                  style: VbType.monoBold.copyWith(color: colors.text),
                ),
              ),
            ),
          ),
          if (args.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: VbSpace.s14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < args.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: VbSpace.s6),
                      child: Container(
                        key: ValueKey('command-arg-${i + 1}'),
                        padding: const EdgeInsets.fromLTRB(
                          VbSpace.s12,
                          VbSpace.s4,
                          VbSpace.s4,
                          VbSpace.s4,
                        ),
                        decoration: BoxDecoration(
                          border: Border(
                            left: BorderSide(
                              color: colors.line,
                              width: VbSpace.borderSelected,
                            ),
                          ),
                        ),
                        child: Semantics(
                          label:
                              'Argumento ${i + 1}: '
                              '${args[i].isEmpty ? '(vacío)' : escapeUntrusted(args[i])}',
                          child: ExcludeSemantics(
                            child: UntrustedText(
                              args[i].isEmpty ? '(vacío)' : args[i],
                              style: VbType.monoBody.copyWith(
                                color: colors.text,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          Container(
            padding: const EdgeInsets.fromLTRB(
              VbSpace.s14,
              VbSpace.s10,
              VbSpace.s14,
              VbSpace.s12,
            ),
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: colors.line)),
            ),
            child: UntrustedText(
              'en ${payload.cwd.isEmpty ? '(sin carpeta)' : payload.cwd}',
              style: VbType.monoFooter.copyWith(color: colors.secondary),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRememberSection(BuildContext context, {required bool locked}) {
    final colors = VbColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SaveToggle(
          key: const ValueKey('remember-in-pc-toggle'),
          label: 'Recordar en este PC',
          value: _rememberInPc,
          enabled: !locked,
          onChanged: (value) {
            if (locked) {
              return;
            }
            setState(() {
              _rememberInPc = value;
            });
          },
        ),
        const SizedBox(height: VbSpace.s8),
        _OptionRow(
          key: const ValueKey('remember-option-1h'),
          selected: _rememberInPc && _rememberSeconds == 3600,
          enabled: _rememberInPc && !locked,
          label: '1 h',
          onTap: () {
            if (!_rememberInPc || locked) {
              return;
            }
            setState(() {
              _rememberSeconds = 3600;
            });
          },
        ),
        _OptionRow(
          key: const ValueKey('remember-option-8h'),
          selected: _rememberInPc && _rememberSeconds == 28800,
          enabled: _rememberInPc && !locked,
          label: '8 h',
          onTap: () {
            if (!_rememberInPc || locked) {
              return;
            }
            setState(() {
              _rememberSeconds = 28800;
            });
          },
        ),
        const SizedBox(height: VbSpace.s4),
        Text(
          'El PC no volverá a preguntar por estas credenciales mientras '
          'dure. Se borran al bloquear el PC.',
          key: const ValueKey('remember-in-pc-help'),
          style: VbType.secondary.copyWith(color: colors.secondary),
        ),
      ],
    );
  }

  Widget _buildInputSection(BuildContext context, _InputEntry entry) {
    final colors = VbColors.of(context);
    final input = entry.input;
    final credentials = controller.credentialsFor(request.mailbox);
    final rawRequested = _requestedCredential(
      input,
      credentials,
      onlyAllowed: false,
    );
    final requested = _requestedCredential(
      input,
      credentials,
      onlyAllowed: true,
    );
    final hiddenForType = rawRequested != null && requested == null;
    StoredCredential? selected;
    if (entry.selectedCredential != null) {
      for (final credential in credentials) {
        if (credential.name == entry.selectedCredential &&
            _credentialAllowedForInput(input, credential)) {
          selected = credential;
          break;
        }
      }
    }
    final program = request.program;
    StoredCredential? warningCredential;
    if (entry.mode == _InputMode.saved &&
        selected != null &&
        !selected.hasPair(program, input.name)) {
      warningCredential = selected;
    } else if (entry.mode == _InputMode.none &&
        requested != null &&
        !requested.hasPair(program, input.name)) {
      warningCredential = requested;
    }
    final others = credentials
        .where(
          (credential) =>
              _credentialAllowedForInput(input, credential) &&
              (requested == null || credential.name != requested.name),
        )
        .toList(growable: false);
    final showOptions = requested != null || others.isNotEmpty;
    final programName = programDisplayName(program);
    final existingNamed =
        input.saved.isNotEmpty &&
        credentials.any((credential) => credential.name == input.saved);
    final saveLabel = existingNamed
        ? 'Reemplazar ${escapeUntrusted(input.saved)} guardada'
        : 'Guardar como ${escapeUntrusted(input.saved)}';
    final locked = _busy || _responsePending || _offline || controller.offline;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: VbSpace.s8,
          runSpacing: VbSpace.s2,
          children: [
            UntrustedText(
              input.label.isEmpty ? input.name : input.label,
              style: VbType.label.copyWith(
                color: colors.text,
                fontWeight: FontWeight.w500,
              ),
            ),
            if (input.label.isNotEmpty)
              UntrustedText(
                input.name,
                style: VbType.monoSmall.copyWith(color: colors.secondary),
              ),
          ],
        ),
        const SizedBox(height: VbSpace.s6),
        if (hiddenForType) ...[
          Text(
            '${escapeUntrusted(input.saved)} es una credencial secreta y no se '
            'ofrece en un campo visible.',
            key: ValueKey('credential-type-note-${input.name}'),
            style: VbType.secondary.copyWith(color: colors.secondary),
          ),
          const SizedBox(height: VbSpace.s10),
        ],
        if (warningCredential != null) ...[
          WarningNotice(
            key: ValueKey('new-pair-warning-${input.name}'),
            icon: Icons.warning_amber_rounded,
            title: 'Primera vez con este programa',
            message: program.isEmpty
                ? '${escapeUntrusted(warningCredential.name)} nunca se ha usado '
                      'en una solicitud sin comando. Quien lo pide recibirá el '
                      'valor completo.'
                : '${escapeUntrusted(warningCredential.name)} nunca se ha usado '
                      'con ${escapeUntrusted(program)}. Ese programa recibirá el '
                      'valor completo.',
          ),
          const SizedBox(height: VbSpace.s10),
        ],
        if (showOptions) ...[
          if (requested != null)
            _OptionRow(
              key: ValueKey('opt-saved-${input.name}'),
              selected:
                  entry.mode == _InputMode.saved &&
                  entry.selectedCredential == requested.name,
              label: requested.hasPair(program, input.name)
                  ? 'Usar ${requested.name}'
                  : 'Usar ${requested.name} con $programName',
              subtitle: requested.hasPair(program, input.name)
                  ? 'Guardada en este celular'
                  : (requested.lastUsedProgram != null &&
                            requested.lastUsedProgram!.isNotEmpty
                        ? 'Antes: ${escapeUntrusted(requested.lastUsedProgram!)}'
                        : 'Guardada en este celular'),
              onTap: () => _selectOption(entry, requested.name),
            ),
          for (final credential in others)
            _OptionRow(
              key: ValueKey('opt-cred-${input.name}-${credential.name}'),
              selected:
                  entry.mode == _InputMode.saved &&
                  entry.selectedCredential == credential.name,
              label: credential.hasPair(program, input.name)
                  ? 'Usar ${credential.name}'
                  : 'Usar ${credential.name} con $programName',
              subtitle: 'Guardada en este celular',
              onTap: () => _selectOption(entry, credential.name),
            ),
          _OptionRow(
            key: ValueKey('opt-write-${input.name}'),
            selected: entry.mode == _InputMode.typed,
            label: requested != null || others.isNotEmpty
                ? 'Escribir otro valor'
                : 'Escribir un valor',
            onTap: () => _selectOption(entry, null),
          ),
          const SizedBox(height: VbSpace.s10),
        ],
        if (entry.mode == _InputMode.typed) ...[
          TextField(
            key: ValueKey('input-field-${input.name}'),
            controller: entry.controller,
            enabled: !locked,
            obscureText: input.type == inputTypeSecret && !entry.revealed,
            enableSuggestions: false,
            autocorrect: false,
            enableIMEPersonalizedLearning: false,
            smartDashesType: SmartDashesType.disabled,
            smartQuotesType: SmartQuotesType.disabled,
            spellCheckConfiguration: const SpellCheckConfiguration.disabled(),
            autofillHints: null,
            keyboardType: TextInputType.text,
            textInputAction: TextInputAction.done,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => unawaited(_approve()),
            decoration: InputDecoration(
              hintText: input.type == inputTypeSecret
                  ? 'Escribe o pega el secreto'
                  : 'Escribe o pega el valor',
              suffixIconConstraints: const BoxConstraints(
                minWidth: VbSpace.iconTarget,
                minHeight: VbSpace.iconTarget,
              ),
              suffixIcon: input.type == inputTypeSecret
                  ? Semantics(
                      button: true,
                      label: 'Mantén pulsado para mostrar el valor',
                      child: Listener(
                        key: ValueKey('reveal-${input.name}'),
                        onPointerDown: (_) {
                          if (locked) {
                            return;
                          }
                          setState(() {
                            entry.revealed = true;
                          });
                        },
                        onPointerUp: (_) {
                          setState(() {
                            entry.revealed = false;
                          });
                        },
                        onPointerCancel: (_) {
                          setState(() {
                            entry.revealed = false;
                          });
                        },
                        child: SizedBox(
                          width: VbSpace.iconTarget,
                          height: VbSpace.iconTarget,
                          child: Icon(
                            entry.revealed
                                ? Icons.visibility_off
                                : Icons.visibility,
                            color: colors.secondary,
                            size: VbSpace.iconSize,
                          ),
                        ),
                      ),
                    )
                  : null,
            ),
          ),
          if (input.saved.isNotEmpty) ...[
            const SizedBox(height: VbSpace.s4),
            _SaveToggle(
              key: ValueKey('save-${input.name}'),
              label: saveLabel,
              value: entry.save,
              enabled: !locked,
              onChanged: (value) {
                if (locked) {
                  return;
                }
                setState(() {
                  entry.save = value;
                });
              },
            ),
            if (_isDuplicateSave(entry)) ...[
              const SizedBox(height: VbSpace.s4),
              Text(
                'Otro campo también guarda como '
                '${escapeUntrusted(input.saved)}. Cambia el nombre o apaga '
                '«Guardar».',
                key: ValueKey('duplicate-save-${input.name}'),
                style: VbType.secondary.copyWith(color: colors.bad),
              ),
            ],
          ],
        ],
      ],
    );
  }

  Widget _buildActionBar({
    required String? hint,
    required bool canApprove,
    required bool canDeny,
  }) {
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
        VbSpace.s28,
      ),
      child: SafeArea(
        top: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hint != null)
              Padding(
                padding: const EdgeInsets.only(bottom: VbSpace.s10),
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    hint,
                    key: const ValueKey('approval-hint'),
                    style: VbType.secondary.copyWith(color: colors.secondary),
                  ),
                ),
              )
            else if (_busy)
              const SizedBox(height: VbSpace.s10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: OutlinedButton(
                    key: const ValueKey('deny-button'),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: VbSpace.s8,
                        vertical: VbSpace.s12,
                      ),
                    ),
                    onPressed: canDeny ? () => unawaited(_deny()) : null,
                    child: const Text(
                      'Rechazar',
                      textAlign: TextAlign.center,
                      softWrap: true,
                    ),
                  ),
                ),
                const SizedBox(width: VbSpace.s12),
                Expanded(
                  child: FilledButton(
                    key: const ValueKey('approve-button'),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: VbSpace.s8,
                        vertical: VbSpace.s12,
                      ),
                    ),
                    onPressed: canApprove ? () => unawaited(_approve()) : null,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.fingerprint,
                          size: VbSpace.iconSize,
                          color: canApprove
                              ? colors.onPrimary
                              : colors.secondary,
                        ),
                        const SizedBox(width: VbSpace.s6),
                        Flexible(
                          child: Text(
                            'Aprobar',
                            textAlign: TextAlign.center,
                            softWrap: true,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _OptionRow extends StatelessWidget {
  const _OptionRow({
    super.key,
    required this.selected,
    required this.label,
    this.subtitle,
    this.enabled = true,
    required this.onTap,
  });

  final bool selected;
  final String label;
  final String? subtitle;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = VbColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: VbSpace.s8),
      child: Semantics(
        button: true,
        selected: selected,
        enabled: enabled,
        label: subtitle == null ? label : '$label. $subtitle',
        child: Opacity(
          opacity: enabled ? 1 : 0.55,
          child: Material(
            color: selected ? colors.selection : colors.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(VbSpace.radiusField),
              side: BorderSide(
                color: selected ? colors.primary : colors.controlBorder,
                width: selected ? VbSpace.borderSelected : VbSpace.border,
              ),
            ),
            child: InkWell(
              borderRadius: BorderRadius.circular(VbSpace.radiusField),
              onTap: enabled ? onTap : null,
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  minHeight: VbSpace.optionMinHeight,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: VbSpace.s14,
                    vertical: VbSpace.s8,
                  ),
                  child: Row(
                    children: [
                      ExcludeSemantics(
                        child: Container(
                          width: VbSpace.radioOuter,
                          height: VbSpace.radioOuter,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: selected
                                ? colors.primary
                                : Colors.transparent,
                            border: Border.all(
                              color: selected
                                  ? colors.primary
                                  : colors.controlBorder,
                              width: VbSpace.borderSelected,
                            ),
                          ),
                          child: selected
                              ? Center(
                                  child: Container(
                                    width: VbSpace.radioInner,
                                    height: VbSpace.radioInner,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: colors.onPrimary,
                                    ),
                                  ),
                                )
                              : null,
                        ),
                      ),
                      const SizedBox(width: VbSpace.s12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            UntrustedText(
                              label,
                              style: VbType.body.copyWith(color: colors.text),
                            ),
                            if (subtitle != null)
                              UntrustedText(
                                subtitle!,
                                style: VbType.secondary.copyWith(
                                  color: colors.secondary,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SaveToggle extends StatelessWidget {
  const _SaveToggle({
    super.key,
    required this.label,
    required this.value,
    required this.enabled,
    required this.onChanged,
  });

  final String label;
  final bool value;
  final bool enabled;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = VbColors.of(context);
    return Semantics(
      toggled: value,
      label: label,
      child: InkWell(
        borderRadius: BorderRadius.circular(VbSpace.radiusField),
        onTap: enabled ? () => onChanged(!value) : null,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: VbSpace.iconTarget),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: VbType.body.copyWith(color: colors.text),
                ),
              ),
              Switch(value: value, onChanged: enabled ? onChanged : null),
            ],
          ),
        ),
      ),
    );
  }
}
