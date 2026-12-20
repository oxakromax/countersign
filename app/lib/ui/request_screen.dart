import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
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

enum _NonLatinField { command, folder, requester }

enum _DoneLabel { approved, rejected }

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
  _DoneLabel? _doneLabel;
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
        _doneLabel = _DoneLabel.approved;
      case RequestFinalState.rejected:
        _state = _RequestState.rejected;
        _doneLabel = _DoneLabel.rejected;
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
    if (commandBottom <= viewportBottom + CsSpace.s2) {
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

  String? _actionHint(
    AppLocalizations l10n, {
    required bool offline,
    required bool commandReady,
    required bool responsePending,
  }) {
    if (controller.isRetrying(request.mailbox, request.id)) {
      return l10n.requestActionHintRetrying;
    }
    if (responsePending) {
      return l10n.requestActionHintPending;
    }
    if (offline) {
      return l10n.requestActionHintOffline;
    }
    final missing = _missingFieldTitles();
    if (!commandReady) {
      if (_hasDuplicateSave) {
        return l10n.requestHintDuplicateSaveScroll;
      }
      if (missing.isEmpty) {
        return l10n.requestHintScroll;
      }
      if (missing.length == 1 && _entries.length == 1) {
        return l10n.requestHintMissingOneScroll(missing.single);
      }
      if (missing.length == 1) {
        return l10n.requestHintMissingOneOfManyScroll(
          _entries.length,
          missing.single,
        );
      }
      return l10n.requestHintMissingManyScroll(missing.length);
    }
    if (_hasDuplicateSave) {
      return l10n.requestHintDuplicateSave;
    }
    if (missing.isEmpty) {
      return null;
    }
    if (missing.length == 1 && _entries.length == 1) {
      return l10n.requestHintMissingOne(missing.single);
    }
    if (missing.length == 1) {
      return l10n.requestHintMissingOneOfMany(_entries.length, missing.single);
    }
    return l10n.requestHintMissingMany(missing.length);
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
      _handleResult(result, approving: true, l10n: context.l10n);
    } finally {
      for (final bytes in buffers) {
        zeroBytes(bytes);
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
      _handleResult(result, approving: false, l10n: context.l10n);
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

  void _finishTerminal(_RequestState state, {_DoneLabel? doneLabel}) {
    _ticker?.cancel();
    _ticker = null;
    _clearInputFields();
    setState(() {
      _state = state;
      _doneLabel = doneLabel;
      _message = null;
    });
  }

  void _handleResult(
    SubmitResult result, {
    required bool approving,
    required AppLocalizations l10n,
  }) {
    if (!mounted) {
      return;
    }
    switch (result.outcome) {
      case SubmitOutcome.sent:
        _finishTerminal(
          approving ? _RequestState.approved : _RequestState.rejected,
          doneLabel: approving ? _DoneLabel.approved : _DoneLabel.rejected,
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
          _message = l10n.requestResponseAlreadyPending;
          _messageIsError = true;
        });
      case SubmitOutcome.cancelled:
        setState(() {
          _message = approving
              ? l10n.requestApprovalCancelled
              : l10n.requestDenialCancelled;
          _messageIsError = false;
        });
      case SubmitOutcome.biometricUnavailable:
        unawaited(controller.checkSecurityStatus());
        setState(() {
          _message = l10n.requestFingerprintUnavailableMessage;
          _messageIsError = true;
        });
      case SubmitOutcome.locked:
        setState(() {
          _message = l10n.requestLocked;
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
          _message = result.message ?? l10n.requestInvalidInput;
          _messageIsError = true;
        });
      case SubmitOutcome.offline:
        _startOfflineRetry();
        setState(() {
          _offline = true;
          _message = l10n.requestOfflineRetrying;
          _messageIsError = true;
        });
      case SubmitOutcome.failed:
        setState(() {
          _message = result.message ?? l10n.requestSendFailed;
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

  List<_NonLatinField> _nonLatinFields() {
    final fields = <_NonLatinField>[];
    if (payload.command.any(hasNonLatinLetters)) {
      fields.add(_NonLatinField.command);
    }
    if (hasNonLatinLetters(payload.cwd)) {
      fields.add(_NonLatinField.folder);
    }
    if (hasNonLatinLetters(payload.requester)) {
      fields.add(_NonLatinField.requester);
    }
    return fields;
  }

  String _nonLatinMessage(AppLocalizations l10n, List<_NonLatinField> fields) {
    if (fields.length == 1) {
      return switch (fields.single) {
        _NonLatinField.command => l10n.requestNonLatinCommand,
        _NonLatinField.folder => l10n.requestNonLatinFolder,
        _NonLatinField.requester => l10n.requestNonLatinRequester,
      };
    }
    final hasCommand = fields.contains(_NonLatinField.command);
    final hasFolder = fields.contains(_NonLatinField.folder);
    final hasRequester = fields.contains(_NonLatinField.requester);
    if (hasCommand && hasFolder) {
      return hasRequester
          ? l10n.requestNonLatinCommandFolderRequester
          : l10n.requestNonLatinCommandFolder;
    }
    if (hasCommand && hasRequester) {
      return l10n.requestNonLatinCommandRequester;
    }
    return l10n.requestNonLatinFolderRequester;
  }

  List<int> _invisibleArgumentParts() {
    final parts = <int>[];
    final command = payload.command;
    if (command.isEmpty) {
      return parts;
    }
    if (command.first.runes.any(needsVisibleEscape)) {
      parts.add(0);
    }
    for (var i = 1; i < command.length; i++) {
      if (command[i].runes.any(needsVisibleEscape)) {
        parts.add(i);
      }
    }
    return parts;
  }

  String _invisibleSingularLabel(AppLocalizations l10n, int part) {
    return part == 0
        ? l10n.requestInvisibleExecutable
        : l10n.requestInvisibleArgument(part);
  }

  String _invisibleItemLabel(AppLocalizations l10n, int part) {
    return part == 0
        ? l10n.requestInvisibleExecutableItem
        : l10n.requestInvisibleArgumentItem(part);
  }

  String _invisibleMessage(AppLocalizations l10n, List<int> parts) {
    if (parts.isEmpty) {
      return '';
    }
    if (parts.length > 1) {
      final last = parts.removeLast();
      final items = parts
          .map((part) => _invisibleItemLabel(l10n, part))
          .join(', ');
      return l10n.requestInvisibleMarkedMany(
        items,
        _invisibleItemLabel(l10n, last),
      );
    }
    return l10n.requestInvisibleMarkedOne(
      _invisibleSingularLabel(l10n, parts.single),
    );
  }

  String _inputModeLabel(AppLocalizations l10n, PendingRequest request) {
    final count = payload.inputs.length;
    if (count == 0) {
      return l10n.requestAsksPermission;
    }
    if (count == 1) {
      return l10n.requestAsksOneField;
    }
    return l10n.requestAsksFields(count);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final l10n = context.l10n;
        final colors = CsColors.of(context);
        if (controller.requiresRepair) {
          return Scaffold(
            appBar: AppBar(title: Text(l10n.requestTitle)),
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
          l10n,
          offline: offline,
          commandReady: commandReady,
          responsePending: responsePending,
        );
        final invisibleParts = _invisibleArgumentParts();
        final nonLatin = _nonLatinFields();
        final largeText = MediaQuery.textScalerOf(context).scale(14) > 18;
        final countdown = Semantics(
          label: l10n.requestTimeRemaining(spokenRemaining(remaining, l10n)),
          child: Text(
            l10n.requestExpiresIn(formatRemaining(remaining)),
            key: const ValueKey('request-countdown'),
            style: CsType.secondary.copyWith(
              color: colors.secondary,
              fontFamily: CsType.mono,
              fontWeight: FontWeight.w500,
            ),
          ),
        );
        if (!_commandSeen && payload.command.isNotEmpty) {
          _scheduleCommandCheck();
        }
        return Scaffold(
          appBar: AppBar(
            leading: CsIconButton(
              icon: Icons.arrow_back,
              label: l10n.requestBack,
              onPressed: () => Navigator.of(context).maybePop(),
            ),
            automaticallyImplyLeading: false,
            title: Text(l10n.requestTitle),
            actions: [
              if (!largeText)
                Padding(
                  padding: const EdgeInsets.only(right: CsSpace.s20),
                  child: Center(child: countdown),
                ),
            ],
          ),
          body: Column(
            children: [
              if (offline)
                Padding(
                  padding: const EdgeInsets.only(bottom: CsSpace.s4),
                  child: WarningNotice(
                    icon: Icons.cloud_off,
                    message: l10n.requestOfflineRetrying,
                    rounded: false,
                    liveRegion: true,
                  ),
                ),
              if (unavailable && !offline)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    CsSpace.screenPadding,
                    0,
                    CsSpace.screenPadding,
                    CsSpace.s8,
                  ),
                  child: WarningNotice(
                    icon: Icons.fingerprint,
                    title: l10n.requestFingerprintUnavailableTitle,
                    message: l10n.requestFingerprintUnavailableBody,
                    liveRegion: true,
                  ),
                ),
              Expanded(
                child: SingleChildScrollView(
                  key: _scrollViewportKey,
                  controller: _scrollController,
                  padding: const EdgeInsets.fromLTRB(
                    CsSpace.screenPadding,
                    CsSpace.s4,
                    CsSpace.screenPadding,
                    CsSpace.s24,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (largeText)
                        Padding(
                          padding: const EdgeInsets.only(bottom: CsSpace.s8),
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: countdown,
                          ),
                        ),
                      if (_hostMismatch) ...[
                        WarningNotice(
                          key: const ValueKey('host-mismatch-warning'),
                          icon: Icons.warning_amber_rounded,
                          title: l10n.requestHostMismatchTitle,
                          message: l10n.requestHostMismatchBody(
                            escapeUntrusted(payload.host),
                            escapeUntrusted(request.pairing.pcName),
                          ),
                        ),
                        const SizedBox(height: CsSpace.s12),
                      ],
                      _buildWhoAndReason(context),
                      if (payload.command.isEmpty)
                        _buildNoCommand(context)
                      else ...[
                        if (invisibleParts.isNotEmpty) ...[
                          WarningNotice(
                            key: const ValueKey('invisible-warning'),
                            icon: Icons.warning_amber_rounded,
                            title: invisibleParts.length == 1
                                ? l10n.requestInvisibleCharTitle
                                : l10n.requestInvisibleCharsTitle,
                            message: _invisibleMessage(
                              l10n,
                              List<int>.of(invisibleParts),
                            ),
                          ),
                          const SizedBox(height: CsSpace.s12),
                        ],
                        if (nonLatin.isNotEmpty) ...[
                          WarningNotice(
                            key: const ValueKey('non-latin-warning'),
                            icon: Icons.warning_amber_rounded,
                            title: l10n.requestNonLatinTitle,
                            message: _nonLatinMessage(l10n, nonLatin),
                          ),
                          const SizedBox(height: CsSpace.s12),
                        ],
                        CsSectionLabel(l10n.requestRunsIfApproved),
                        _buildCommand(context),
                        const SizedBox(height: CsSpace.s20),
                      ],
                      for (final entry in _entries) ...[
                        _buildInputSection(context, entry),
                        const SizedBox(height: CsSpace.s20),
                      ],
                      if (_showRememberInPc) ...[
                        _buildRememberSection(
                          context,
                          locked: _busy || responsePending || offline,
                        ),
                        const SizedBox(height: CsSpace.s20),
                      ],
                      if (_message != null && _state == _RequestState.active)
                        Padding(
                          padding: const EdgeInsets.only(bottom: CsSpace.s8),
                          child: Semantics(
                            liveRegion: true,
                            child: Text(
                              _message!,
                              style: CsType.secondary.copyWith(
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
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    final requester = escapeUntrusted(payload.requester);
    final pcName = escapeUntrusted(request.pairing.pcName);
    Widget body;
    switch (_state) {
      case _RequestState.approved:
        body = TerminalStateView(
          icon: Icons.check,
          title: l10n.requestApprovedTitle,
          paragraphs: [l10n.requestApprovedBody(pcName)],
          onBack: () => Navigator.of(context).maybePop(),
        );
      case _RequestState.rejected:
        body = TerminalStateView(
          icon: Icons.close,
          title: l10n.requestRejectedTitle,
          paragraphs: [l10n.requestRejectedBody(pcName)],
          onBack: () => Navigator.of(context).maybePop(),
        );
      case _RequestState.expired:
        body = TerminalStateView(
          icon: Icons.access_time,
          title: l10n.requestExpiredTitle,
          paragraphs: [
            l10n.requestExpiredBody,
            l10n.requestExpiredAskResend(requester, pcName),
          ],
          onBack: () => Navigator.of(context).maybePop(),
        );
      case _RequestState.alreadyAnswered:
        body = TerminalStateView(
          icon: Icons.info_outline,
          title: l10n.requestAlreadyAnsweredTitle,
          paragraphs: [
            switch (_doneLabel) {
              null => l10n.requestAlreadyAnsweredBody(pcName),
              _DoneLabel.approved => l10n.requestAlreadyAnsweredApproved(
                pcName,
              ),
              _DoneLabel.rejected => l10n.requestAlreadyAnsweredRejected(
                pcName,
              ),
            },
          ],
          onBack: () => Navigator.of(context).maybePop(),
        );
      case _RequestState.cancelledByPc:
        body = TerminalStateView(
          icon: Icons.cancel_outlined,
          title: l10n.requestCancelledByPcTitle,
          paragraphs: [
            l10n.requestCancelledByPcBody,
            l10n.requestPairedPcIs(pcName),
          ],
          onBack: () => Navigator.of(context).maybePop(),
        );
      case _RequestState.unconfirmed:
        final approved = _unconfirmedApproving;
        final String message;
        if (!approved) {
          message = l10n.requestUnconfirmedNotApproved;
        } else if (payload.inputs.isNotEmpty) {
          message = l10n.requestUnconfirmedWithData;
        } else if (payload.command.isNotEmpty) {
          message = l10n.requestUnconfirmedWithCommand;
        } else {
          message = l10n.requestUnconfirmedApprovalOnly;
        }
        body = TerminalStateView(
          icon: Icons.help_outline,
          title: l10n.requestUnconfirmedTitle,
          paragraphs: [message, l10n.requestUnconfirmedPairedPc(pcName)],
          onBack: () => Navigator.of(context).maybePop(),
        );
      case _RequestState.active:
        body = const SizedBox.shrink();
    }
    return Scaffold(
      appBar: AppBar(
        leading: CsIconButton(
          icon: Icons.arrow_back,
          label: l10n.requestBack,
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        automaticallyImplyLeading: false,
        title: Text(l10n.requestTitle),
      ),
      body: DefaultTextStyle(
        style: TextStyle(color: colors.text),
        child: body,
      ),
    );
  }

  Widget _buildWhoAndReason(BuildContext context) {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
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
                style: CsType.secondary.copyWith(
                  color: colors.text,
                  fontWeight: FontWeight.w500,
                ),
              ),
              TextSpan(
                text: ' · ${l10n.requestClaimsToBe} ',
                style: CsType.secondary.copyWith(color: colors.secondary),
              ),
              TextSpan(
                text: escapeUntrusted(requester),
                style: CsType.secondary.copyWith(
                  color: colors.text,
                  fontWeight: FontWeight.w500,
                ),
              ),
              TextSpan(
                text: ' · ${_inputModeLabel(l10n, request)}',
                style: CsType.secondary.copyWith(color: colors.secondary),
              ),
            ],
          ),
        ),
        const SizedBox(height: CsSpace.s4),
        Text(
          payload.reason.isEmpty
              ? l10n.requestNoReason
              : escapeUntrustedReason(payload.reason),
          textDirection: TextDirection.ltr,
          style: CsType.reason.copyWith(color: colors.text),
        ),
        const SizedBox(height: CsSpace.s4),
        Text(
          l10n.requestReasonWrittenBy(escapeUntrusted(requester)),
          style: CsType.secondary.copyWith(color: colors.secondary),
        ),
        const SizedBox(height: CsSpace.s20),
      ],
    );
  }

  Widget _buildNoCommand(BuildContext context) {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    final requester = escapeUntrusted(payload.requester);
    return Padding(
      padding: const EdgeInsets.only(bottom: CsSpace.s20),
      child: CsCard(
        key: const ValueKey('no-command-note'),
        child: Text(
          l10n.requestNoCommandNote(requester),
          style: CsType.body.copyWith(color: colors.text),
        ),
      ),
    );
  }

  Widget _buildCommand(BuildContext context) {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    final command = payload.command;
    final executable = command.isEmpty ? '' : command.first;
    final args = command.length > 1 ? command.sublist(1) : const <String>[];
    return CsCard(
      key: _commandKey,
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              CsSpace.s14,
              CsSpace.s12,
              CsSpace.s14,
              CsSpace.s12,
            ),
            child: Semantics(
              label: l10n.requestExecutableLabel(
                executable.isEmpty
                    ? l10n.requestEmpty
                    : escapeUntrusted(executable),
              ),
              child: ExcludeSemantics(
                child: UntrustedText(
                  executable.isEmpty ? l10n.requestEmpty : executable,
                  key: const ValueKey('command-executable'),
                  style: CsType.monoBold.copyWith(color: colors.text),
                ),
              ),
            ),
          ),
          if (args.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: CsSpace.s14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < args.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: CsSpace.s6),
                      child: Container(
                        key: ValueKey('command-arg-${i + 1}'),
                        padding: const EdgeInsets.fromLTRB(
                          CsSpace.s12,
                          CsSpace.s4,
                          CsSpace.s4,
                          CsSpace.s4,
                        ),
                        decoration: BoxDecoration(
                          border: Border(
                            left: BorderSide(
                              color: colors.line,
                              width: CsSpace.borderSelected,
                            ),
                          ),
                        ),
                        child: Semantics(
                          label: l10n.requestArgumentLabel(
                            i + 1,
                            args[i].isEmpty
                                ? l10n.requestEmpty
                                : escapeUntrusted(args[i]),
                          ),
                          child: ExcludeSemantics(
                            child: UntrustedText(
                              args[i].isEmpty ? l10n.requestEmpty : args[i],
                              style: CsType.monoBody.copyWith(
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
              CsSpace.s14,
              CsSpace.s10,
              CsSpace.s14,
              CsSpace.s12,
            ),
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: colors.line)),
            ),
            child: UntrustedText(
              l10n.requestInFolder(
                payload.cwd.isEmpty ? l10n.requestNoFolder : payload.cwd,
              ),
              style: CsType.monoFooter.copyWith(color: colors.secondary),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRememberSection(BuildContext context, {required bool locked}) {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SaveToggle(
          key: const ValueKey('remember-in-pc-toggle'),
          label: l10n.requestRememberInPc,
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
        const SizedBox(height: CsSpace.s8),
        _OptionRow(
          key: const ValueKey('remember-option-1h'),
          selected: _rememberInPc && _rememberSeconds == 3600,
          enabled: _rememberInPc && !locked,
          label: l10n.requestOneHour,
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
          label: l10n.requestEightHours,
          onTap: () {
            if (!_rememberInPc || locked) {
              return;
            }
            setState(() {
              _rememberSeconds = 28800;
            });
          },
        ),
        const SizedBox(height: CsSpace.s4),
        Text(
          l10n.requestRememberHelp,
          key: const ValueKey('remember-in-pc-help'),
          style: CsType.secondary.copyWith(color: colors.secondary),
        ),
      ],
    );
  }

  Widget _buildInputSection(BuildContext context, _InputEntry entry) {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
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
    final programName = programDisplayName(program, l10n);
    final existingNamed =
        input.saved.isNotEmpty &&
        credentials.any((credential) => credential.name == input.saved);
    final saveLabel = existingNamed
        ? l10n.requestReplaceSaved(escapeUntrusted(input.saved))
        : l10n.requestSaveAs(escapeUntrusted(input.saved));
    final locked = _busy || _responsePending || _offline || controller.offline;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: CsSpace.s8,
          runSpacing: CsSpace.s2,
          children: [
            UntrustedText(
              input.label.isEmpty ? input.name : input.label,
              style: CsType.label.copyWith(
                color: colors.text,
                fontWeight: FontWeight.w500,
              ),
            ),
            if (input.label.isNotEmpty)
              UntrustedText(
                input.name,
                style: CsType.monoSmall.copyWith(color: colors.secondary),
              ),
          ],
        ),
        const SizedBox(height: CsSpace.s6),
        if (hiddenForType) ...[
          Text(
            l10n.requestSecretNotOffered(escapeUntrusted(input.saved)),
            key: ValueKey('credential-type-note-${input.name}'),
            style: CsType.secondary.copyWith(color: colors.secondary),
          ),
          const SizedBox(height: CsSpace.s10),
        ],
        if (warningCredential != null) ...[
          WarningNotice(
            key: ValueKey('new-pair-warning-${input.name}'),
            icon: Icons.warning_amber_rounded,
            title: l10n.requestFirstTimeProgramTitle,
            message: program.isEmpty
                ? l10n.requestFirstTimeNoCommand(
                    escapeUntrusted(warningCredential.name),
                  )
                : l10n.requestFirstTimeWithProgram(
                    escapeUntrusted(warningCredential.name),
                    escapeUntrusted(program),
                  ),
          ),
          const SizedBox(height: CsSpace.s10),
        ],
        if (showOptions) ...[
          if (requested != null)
            _OptionRow(
              key: ValueKey('opt-saved-${input.name}'),
              selected:
                  entry.mode == _InputMode.saved &&
                  entry.selectedCredential == requested.name,
              label: requested.hasPair(program, input.name)
                  ? l10n.requestUseCredential(requested.name)
                  : l10n.requestUseCredentialWithProgram(
                      requested.name,
                      programName,
                    ),
              subtitle: requested.hasPair(program, input.name)
                  ? l10n.requestSavedOnPhone
                  : (requested.lastUsedProgram != null &&
                            requested.lastUsedProgram!.isNotEmpty
                        ? l10n.requestBeforeProgram(
                            escapeUntrusted(requested.lastUsedProgram!),
                          )
                        : l10n.requestSavedOnPhone),
              onTap: () => _selectOption(entry, requested.name),
            ),
          for (final credential in others)
            _OptionRow(
              key: ValueKey('opt-cred-${input.name}-${credential.name}'),
              selected:
                  entry.mode == _InputMode.saved &&
                  entry.selectedCredential == credential.name,
              label: credential.hasPair(program, input.name)
                  ? l10n.requestUseCredential(credential.name)
                  : l10n.requestUseCredentialWithProgram(
                      credential.name,
                      programName,
                    ),
              subtitle: l10n.requestSavedOnPhone,
              onTap: () => _selectOption(entry, credential.name),
            ),
          _OptionRow(
            key: ValueKey('opt-write-${input.name}'),
            selected: entry.mode == _InputMode.typed,
            label: requested != null || others.isNotEmpty
                ? l10n.requestWriteAnotherValue
                : l10n.requestWriteValue,
            onTap: () => _selectOption(entry, null),
          ),
          const SizedBox(height: CsSpace.s10),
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
                  ? l10n.requestTypeOrPasteSecret
                  : l10n.requestTypeOrPasteValue,
              suffixIconConstraints: const BoxConstraints(
                minWidth: CsSpace.iconTarget,
                minHeight: CsSpace.iconTarget,
              ),
              suffixIcon: input.type == inputTypeSecret
                  ? Semantics(
                      button: true,
                      label: l10n.requestHoldToReveal,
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
                          width: CsSpace.iconTarget,
                          height: CsSpace.iconTarget,
                          child: Icon(
                            entry.revealed
                                ? Icons.visibility_off
                                : Icons.visibility,
                            color: colors.secondary,
                            size: CsSpace.iconSize,
                          ),
                        ),
                      ),
                    )
                  : null,
            ),
          ),
          if (input.saved.isNotEmpty) ...[
            const SizedBox(height: CsSpace.s4),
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
              const SizedBox(height: CsSpace.s4),
              Text(
                l10n.requestDuplicateSave(escapeUntrusted(input.saved)),
                key: ValueKey('duplicate-save-${input.name}'),
                style: CsType.secondary.copyWith(color: colors.bad),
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
    final l10n = context.l10n;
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
        CsSpace.s28,
      ),
      child: SafeArea(
        top: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hint != null)
              Padding(
                padding: const EdgeInsets.only(bottom: CsSpace.s10),
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    hint,
                    key: const ValueKey('approval-hint'),
                    style: CsType.secondary.copyWith(color: colors.secondary),
                  ),
                ),
              )
            else if (_busy)
              const SizedBox(height: CsSpace.s10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: OutlinedButton(
                    key: const ValueKey('deny-button'),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: CsSpace.s8,
                        vertical: CsSpace.s12,
                      ),
                    ),
                    onPressed: canDeny ? () => unawaited(_deny()) : null,
                    child: Text(
                      l10n.requestDeny,
                      textAlign: TextAlign.center,
                      softWrap: true,
                    ),
                  ),
                ),
                const SizedBox(width: CsSpace.s12),
                Expanded(
                  child: FilledButton(
                    key: const ValueKey('approve-button'),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: CsSpace.s8,
                        vertical: CsSpace.s12,
                      ),
                    ),
                    onPressed: canApprove ? () => unawaited(_approve()) : null,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.fingerprint,
                          size: CsSpace.iconSize,
                          color: canApprove
                              ? colors.onPrimary
                              : colors.secondary,
                        ),
                        const SizedBox(width: CsSpace.s6),
                        Flexible(
                          child: Text(
                            l10n.requestApprove,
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
    final colors = CsColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: CsSpace.s8),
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
              borderRadius: BorderRadius.circular(CsSpace.radiusField),
              side: BorderSide(
                color: selected ? colors.primary : colors.controlBorder,
                width: selected ? CsSpace.borderSelected : CsSpace.border,
              ),
            ),
            child: InkWell(
              borderRadius: BorderRadius.circular(CsSpace.radiusField),
              onTap: enabled ? onTap : null,
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  minHeight: CsSpace.optionMinHeight,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: CsSpace.s14,
                    vertical: CsSpace.s8,
                  ),
                  child: Row(
                    children: [
                      ExcludeSemantics(
                        child: Container(
                          width: CsSpace.radioOuter,
                          height: CsSpace.radioOuter,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: selected
                                ? colors.primary
                                : Colors.transparent,
                            border: Border.all(
                              color: selected
                                  ? colors.primary
                                  : colors.controlBorder,
                              width: CsSpace.borderSelected,
                            ),
                          ),
                          child: selected
                              ? Center(
                                  child: Container(
                                    width: CsSpace.radioInner,
                                    height: CsSpace.radioInner,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: colors.onPrimary,
                                    ),
                                  ),
                                )
                              : null,
                        ),
                      ),
                      const SizedBox(width: CsSpace.s12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            UntrustedText(
                              label,
                              style: CsType.body.copyWith(color: colors.text),
                            ),
                            if (subtitle != null)
                              UntrustedText(
                                subtitle!,
                                style: CsType.secondary.copyWith(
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
    final colors = CsColors.of(context);
    return Semantics(
      toggled: value,
      label: label,
      child: InkWell(
        borderRadius: BorderRadius.circular(CsSpace.radiusField),
        onTap: enabled ? () => onChanged(!value) : null,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: CsSpace.iconTarget),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: CsType.body.copyWith(color: colors.text),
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
