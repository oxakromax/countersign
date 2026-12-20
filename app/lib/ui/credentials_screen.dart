import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../protocol/protocol.dart'
    show inputTypeSecret, inputTypeText, isValidCredentialName;
import '../state/app_controller.dart';
import '../state/stored_state.dart';
import 'common.dart';
import 'credential_detail_screen.dart';
import 'state_views.dart';
import 'theme.dart';

class _CredentialEntry {
  const _CredentialEntry({required this.pairing, required this.credential});

  final StoredPairing pairing;
  final StoredCredential credential;
}

class CredentialsScreen extends StatefulWidget {
  const CredentialsScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<CredentialsScreen> createState() => _CredentialsScreenState();
}

class _CredentialsScreenState extends State<CredentialsScreen> {
  AppController get controller => widget.controller;

  List<_CredentialEntry> _entries() {
    final out = <_CredentialEntry>[];
    for (final pairing in controller.pairings) {
      for (final credential in pairing.credentials) {
        out.add(_CredentialEntry(pairing: pairing, credential: credential));
      }
    }
    return out;
  }

  String _lastUseText(StoredCredential credential, int nowSeconds) {
    final l10n = context.l10n;
    final last = credential.lastUsedAt;
    if (last == null) {
      return l10n.credentialsUnused;
    }
    final program = credential.lastUsedProgram ?? '';
    final programText = program.isEmpty
        ? null
        : escapeUntrusted(programDisplayName(program, l10n));
    final now = DateTime.fromMillisecondsSinceEpoch(nowSeconds * 1000)
        .toLocal();
    final then = DateTime.fromMillisecondsSinceEpoch(last * 1000).toLocal();
    final sameDay =
        now.year == then.year && now.month == then.month && now.day == then.day;
    if (sameDay) {
      return programText == null
          ? l10n.credentialsUsedToday
          : l10n.credentialsUsedTodayWithProgram(programText);
    }
    final date = formatShortDate(last, l10n);
    return programText == null
        ? l10n.credentialsUsedOn(date)
        : l10n.credentialsUsedOnWithProgram(date, programText);
  }

  Future<void> _openAdd() async {
    if (controller.pairings.isEmpty) {
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (context) => _CredentialValueDialog(
        controller: controller,
        pairings: controller.pairings,
        existing: null,
      ),
    );
  }

  Future<void> _openReplace(_CredentialEntry entry) async {
    await showDialog<void>(
      context: context,
      builder: (context) => _CredentialValueDialog(
        controller: controller,
        pairings: [entry.pairing],
        existing: entry.credential,
      ),
    );
  }

  Future<void> _openRename(_CredentialEntry entry) async {
    await showDialog<void>(
      context: context,
      builder: (context) => _RenameCredentialDialog(
        controller: controller,
        pairing: entry.pairing,
        credential: entry.credential,
      ),
    );
  }

  Future<void> _openDetail(_CredentialEntry entry) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => CredentialDetailScreen(
          controller: controller,
          mailbox: entry.pairing.mailbox,
          credentialName: entry.credential.name,
        ),
      ),
    );
  }

  Future<void> _openDelete(_CredentialEntry entry) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(
          dialogContext.l10n.credentialsDeleteTitle(
            escapeUntrusted(entry.credential.name),
          ),
        ),
        content: Text(dialogContext.l10n.credentialsDeleteMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(dialogContext.l10n.credentialsCancel),
          ),
          FilledButton(
            key: const ValueKey('confirm-delete-credential-button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(dialogContext.l10n.credentialsDelete),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    await controller.deleteCredential(
      mailbox: entry.pairing.mailbox,
      name: entry.credential.name,
    );
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(context.l10n.credentialsDeleted)));
  }

  Future<void> _openMenu(_CredentialEntry entry) async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: UntrustedText(
          entry.credential.name,
          style: CsType.title.copyWith(color: CsColors.of(context).text),
        ),
        children: [
          SimpleDialogOption(
            key: const ValueKey('credential-rename-option'),
            onPressed: () {
              Navigator.of(dialogContext).pop();
              _openRename(entry);
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: CsSpace.iconTarget),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(dialogContext.l10n.credentialsRename),
              ),
            ),
          ),
          SimpleDialogOption(
            key: const ValueKey('credential-auto-option'),
            onPressed: () {
              Navigator.of(dialogContext).pop();
              _openDetail(entry);
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: CsSpace.iconTarget),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(dialogContext.l10n.credentialsAutoDeliver),
              ),
            ),
          ),
          SimpleDialogOption(
            key: const ValueKey('credential-replace-option'),
            onPressed: () {
              Navigator.of(dialogContext).pop();
              _openReplace(entry);
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: CsSpace.iconTarget),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(dialogContext.l10n.credentialsReplaceValue),
              ),
            ),
          ),
          SimpleDialogOption(
            key: const ValueKey('credential-delete-option'),
            onPressed: () {
              Navigator.of(dialogContext).pop();
              _openDelete(entry);
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: CsSpace.iconTarget),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(dialogContext.l10n.credentialsDelete),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final colors = CsColors.of(context);
        final l10n = context.l10n;
        final entries = _entries();
        final now = controller.nowSeconds();
        return Scaffold(
          appBar: AppBar(title: Text(l10n.credentialsTitle)),
          body: controller.requiresRepair
              ? RepairView(controller: controller)
              : ListView(
                  padding: const EdgeInsets.fromLTRB(
                    CsSpace.screenPadding,
                    CsSpace.s8,
                    CsSpace.screenPadding,
                    CsSpace.s24,
                  ),
                  children: [
                    Text(
                      l10n.credentialsSubtitle,
                      style: CsType.secondary.copyWith(color: colors.secondary),
                    ),
                    if (controller.biometricUnavailable) ...[
                      const SizedBox(height: CsSpace.s12),
                      WarningNotice(
                        icon: Icons.fingerprint,
                        title: l10n.credentialsFingerprintUnavailable,
                        message: l10n.credentialsFingerprintUnavailableMessage,
                      ),
                    ],
                    const SizedBox(height: CsSpace.s12),
                    if (entries.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: CsSpace.s32,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(
                              Icons.key,
                              size: CsSpace.s40,
                              color: colors.text,
                            ),
                            const SizedBox(height: CsSpace.s16),
                            Semantics(
                              header: true,
                              child: Text(
                                l10n.credentialsEmptyTitle,
                                style: CsType.reason.copyWith(
                                  color: colors.text,
                                ),
                              ),
                            ),
                            const SizedBox(height: CsSpace.s8),
                            Text(
                              controller.pairings.isEmpty
                                  ? l10n.credentialsEmptyNoPairing
                                  : l10n.credentialsEmptyHint,
                              style: CsType.body.copyWith(
                                color: colors.secondary,
                              ),
                            ),
                          ],
                        ),
                      )
                    else
                      for (final entry in entries)
                        _CredentialRow(
                          entry: entry,
                          lastUse: _lastUseText(entry.credential, now),
                          onTap: () => _openDetail(entry),
                          onMenu: () => _openMenu(entry),
                        ),
                    if (controller.pairings.isNotEmpty) ...[
                      const SizedBox(height: CsSpace.s20),
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          key: const ValueKey('add-credential-button'),
                          onPressed: _openAdd,
                          icon: const Icon(Icons.add),
                          label: Text(l10n.credentialsAdd),
                        ),
                      ),
                    ],
                  ],
                ),
        );
      },
    );
  }
}

class _CredentialRow extends StatelessWidget {
  const _CredentialRow({
    required this.entry,
    required this.lastUse,
    required this.onTap,
    required this.onMenu,
  });

  final _CredentialEntry entry;
  final String lastUse;
  final VoidCallback onTap;
  final VoidCallback onMenu;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    final credential = entry.credential;
    return Container(
      constraints: const BoxConstraints(minHeight: CsSpace.rowMinHeight),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: colors.line)),
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: ValueKey(
            'credential-row-${entry.pairing.mailbox}-${credential.name}',
          ),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: CsSpace.s12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      UntrustedText(
                        credential.name,
                        style: CsType.body.copyWith(
                          color: colors.text,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: CsSpace.s2),
                      Text(
                        lastUse,
                        style: CsType.secondary.copyWith(
                          color: colors.secondary,
                        ),
                      ),
                      const SizedBox(height: CsSpace.s2),
                      Text(
                        credential.type == inputTypeText
                            ? l10n.credentialsTypeVisible
                            : l10n.credentialsTypeSecret,
                        key: ValueKey(
                          'credential-type-${entry.pairing.mailbox}-${credential.name}',
                        ),
                        style: CsType.secondary.copyWith(
                          color: colors.secondary,
                        ),
                      ),
                      const SizedBox(height: CsSpace.s2),
                      Text(
                        l10n.credentialsSavedOn(
                          formatShortDate(credential.savedAt, l10n),
                        ),
                        style: CsType.secondary.copyWith(
                          color: colors.secondary,
                        ),
                      ),
                      if (_autoRuleLabel(context, credential)
                          case final label?) ...[
                        const SizedBox(height: CsSpace.s4),
                        Row(
                          key: ValueKey(
                            'credential-auto-${entry.pairing.mailbox}-${credential.name}',
                          ),
                          children: [
                            Icon(Icons.bolt, size: 18, color: colors.primary),
                            const SizedBox(width: CsSpace.s4),
                            Flexible(
                              child: Text(
                                label,
                                style: CsType.secondary.copyWith(
                                  color: colors.text,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
                CsIconButton(
                  key: ValueKey(
                    'credential-menu-${entry.pairing.mailbox}-${credential.name}',
                  ),
                  icon: Icons.more_vert,
                  label: l10n.credentialsOptionsFor(
                    escapeUntrusted(credential.name),
                  ),
                  onPressed: onMenu,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

String _credentialErrorMessage(AppLocalizations l10n, String code) {
  return switch (code) {
    'invalidName' => l10n.credentialsErrorInvalidName,
    'duplicateName' => l10n.credentialsErrorDuplicateName,
    'empty' => l10n.credentialsErrorEmpty,
    'tooLong' => l10n.credentialsErrorTooLong,
    'cancelled' => l10n.credentialsErrorCancelled,
    'unavailable' => l10n.credentialsErrorUnavailable,
    'changed' => l10n.credentialsErrorChanged,
    'locked' => l10n.credentialsErrorLocked,
    'missing' => l10n.credentialsErrorMissing,
    'missingPairing' => l10n.credentialsErrorMissingPairing,
    'secureStore' => l10n.credentialsErrorSecureStore,
    'stateUnavailable' => l10n.credentialsErrorStateUnavailable,
    'invalidType' => l10n.credentialsErrorInvalidType,
    'newValueRequired' => l10n.credentialsErrorNewValueRequired,
    'noHardware' => l10n.credentialsErrorNoHardware,
    'invalidDuration' => l10n.credentialsErrorInvalidDuration,
    'keyDeleteFailed' => l10n.credentialsErrorKeyDeleteFailed,
    _ => l10n.credentialsErrorGeneric,
  };
}

class _CredentialValueDialog extends StatefulWidget {
  const _CredentialValueDialog({
    required this.controller,
    required this.pairings,
    required this.existing,
  });

  final AppController controller;
  final List<StoredPairing> pairings;
  final StoredCredential? existing;

  @override
  State<_CredentialValueDialog> createState() => _CredentialValueDialogState();
}

class _CredentialValueDialogState extends State<_CredentialValueDialog> {
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _valueController = TextEditingController();
  late String _selectedMailbox;
  bool _busy = false;
  bool _visible = false;
  String? _error;

  bool get _replace => widget.existing != null;

  @override
  void initState() {
    super.initState();
    _selectedMailbox = widget.pairings.first.mailbox;
    if (_replace) {
      _nameController.text = widget.existing!.name;
      _visible = widget.existing!.type == inputTypeText;
    }
  }

  @override
  void dispose() {
    _nameController.clear();
    _valueController.clear();
    _nameController.dispose();
    _valueController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_busy) {
      return;
    }
    final name = _replace ? widget.existing!.name : _nameController.text.trim();
    final value = _valueController.text;
    final newType = _visible ? inputTypeText : inputTypeSecret;
    if (!_replace && !isValidCredentialName(name)) {
      setState(() {
        _error = _credentialErrorMessage(context.l10n, 'invalidName');
      });
      return;
    }
    final existing = widget.existing;
    final willReplaceValue = value.isNotEmpty;
    if (_replace && !willReplaceValue) {
      if (existing!.type != inputTypeText && newType == inputTypeText) {
        setState(() {
          _error = _credentialErrorMessage(context.l10n, 'newValueRequired');
        });
        return;
      }
      if (existing.type == inputTypeText && newType == inputTypeText) {
        setState(() {
          _error = _credentialErrorMessage(context.l10n, 'empty');
        });
        return;
      }
    }
    if (!_replace && !willReplaceValue) {
      setState(() {
        _error = _credentialErrorMessage(context.l10n, 'empty');
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (_replace) {
        if (willReplaceValue) {
          await widget.controller.replaceCredential(
            mailbox: widget.pairings.first.mailbox,
            name: name,
            value: value,
            type: newType,
          );
        } else {
          // Solo se cambia a secreto sin tocar el valor guardado.
          await widget.controller.setCredentialType(
            mailbox: widget.pairings.first.mailbox,
            name: name,
            type: newType,
          );
        }
      } else {
        await widget.controller.addCredential(
          mailbox: _selectedMailbox,
          name: name,
          value: value,
          type: newType,
        );
      }
      if (!mounted) {
        return;
      }
      _valueController.clear();
      Navigator.of(context).pop();
    } on CredentialException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = _credentialErrorMessage(context.l10n, error.code);
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    return AlertDialog(
      scrollable: true,
      title: Text(
        _replace ? l10n.credentialsReplaceValue : l10n.credentialsAdd,
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!_replace && widget.pairings.length > 1) ...[
            DropdownButtonFormField<String>(
              initialValue: _selectedMailbox,
              decoration: InputDecoration(labelText: l10n.credentialsPcLabel),
              items: [
                for (final pairing in widget.pairings)
                  DropdownMenuItem(
                    value: pairing.mailbox,
                    child: UntrustedText(pairing.pcName),
                  ),
              ],
              onChanged: _busy
                  ? null
                  : (value) {
                      if (value != null) {
                        setState(() {
                          _selectedMailbox = value;
                        });
                      }
                    },
            ),
            const SizedBox(height: CsSpace.s12),
          ],
          if (_replace)
            Text(
              l10n.credentialsExistingName(
                escapeUntrusted(widget.existing!.name),
              ),
              style: CsType.secondary.copyWith(color: colors.secondary),
            )
          else
            TextField(
              key: const ValueKey('credential-name-field'),
              controller: _nameController,
              enabled: !_busy,
              enableSuggestions: false,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: l10n.credentialsNameLabel,
                helperText: l10n.credentialsNameHelper,
              ),
            ),
          const SizedBox(height: CsSpace.s12),
          TextField(
            key: const ValueKey('credential-value-field'),
            controller: _valueController,
            enabled: !_busy,
            obscureText: true,
            enableSuggestions: false,
            autocorrect: false,
            enableIMEPersonalizedLearning: false,
            smartDashesType: SmartDashesType.disabled,
            smartQuotesType: SmartQuotesType.disabled,
            spellCheckConfiguration: const SpellCheckConfiguration.disabled(),
            autofillHints: null,
            decoration: InputDecoration(
              labelText: l10n.credentialsValueLabel,
              helperText: l10n.credentialsValueHelper,
            ),
          ),
          const SizedBox(height: CsSpace.s8),
          Text(
            _visible ? l10n.credentialsTypeVisible : l10n.credentialsTypeSecret,
            key: const ValueKey('credential-type-label'),
            style: CsType.secondary.copyWith(
              color: colors.secondary,
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: CsSpace.s4),
          Semantics(
            toggled: _visible,
            label: l10n.credentialsVisibleLabel,
            child: InkWell(
              key: const ValueKey('credential-visible-toggle'),
              borderRadius: BorderRadius.circular(CsSpace.radiusField),
              onTap: _busy
                  ? null
                  : () {
                      setState(() {
                        _visible = !_visible;
                      });
                    },
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  minHeight: CsSpace.iconTarget,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        l10n.credentialsVisibleLabel,
                        style: CsType.body.copyWith(color: colors.text),
                      ),
                    ),
                    Switch(
                      value: _visible,
                      onChanged: _busy
                          ? null
                          : (value) {
                              setState(() {
                                _visible = value;
                              });
                            },
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (_replace &&
              widget.existing!.type != inputTypeText &&
              _visible) ...[
            const SizedBox(height: CsSpace.s4),
            Text(
              l10n.credentialsNewValueForVisible,
              style: CsType.secondary.copyWith(color: colors.secondary),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: CsSpace.s10),
            Semantics(
              liveRegion: true,
              child: Text(
                _error!,
                style: CsType.secondary.copyWith(color: colors.bad),
              ),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: Text(l10n.credentialsCancel),
        ),
        FilledButton(
          key: const ValueKey('save-credential-button'),
          onPressed: _busy ? null : _save,
          child: Text(
            _replace ? l10n.credentialsReplace : l10n.credentialsSave,
          ),
        ),
      ],
    );
  }
}

class _RenameCredentialDialog extends StatefulWidget {
  const _RenameCredentialDialog({
    required this.controller,
    required this.pairing,
    required this.credential,
  });

  final AppController controller;
  final StoredPairing pairing;
  final StoredCredential credential;

  @override
  State<_RenameCredentialDialog> createState() =>
      _RenameCredentialDialogState();
}

class _RenameCredentialDialogState extends State<_RenameCredentialDialog> {
  late final TextEditingController _nameController;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController(text: widget.credential.name);
  }

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_busy) {
      return;
    }
    final newName = _nameController.text.trim();
    if (!isValidCredentialName(newName)) {
      setState(() {
        _error = _credentialErrorMessage(context.l10n, 'invalidName');
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.controller.renameCredential(
        mailbox: widget.pairing.mailbox,
        oldName: widget.credential.name,
        newName: newName,
      );
      if (!mounted) {
        return;
      }
      Navigator.of(context).pop();
    } on CredentialException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = _credentialErrorMessage(context.l10n, error.code);
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    return AlertDialog(
      scrollable: true,
      title: Text(l10n.credentialsRenameTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            key: const ValueKey('rename-credential-field'),
            controller: _nameController,
            enabled: !_busy,
            enableSuggestions: false,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: l10n.credentialsNewNameLabel,
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: CsSpace.s10),
            Semantics(
              liveRegion: true,
              child: Text(
                _error!,
                style: CsType.secondary.copyWith(color: colors.bad),
              ),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: Text(l10n.credentialsCancel),
        ),
        FilledButton(
          key: const ValueKey('confirm-rename-credential-button'),
          onPressed: _busy ? null : _save,
          child: Text(l10n.credentialsRename),
        ),
      ],
    );
  }
}

/// Texto de la regla automática vigente, o null si no hay.
String? _autoRuleLabel(BuildContext context, StoredCredential credential) {
  final rule = credential.autoRule;
  if (rule == null) {
    return null;
  }
  final expiresAt = rule.expiresAt;
  if (expiresAt == null) {
    return context.l10n.credentialsAutoForever;
  }
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  if (!rule.isActiveAt(now)) {
    return null;
  }
  return context.l10n.credentialsAutoUntil(
    context.formatMoment(DateTime.fromMillisecondsSinceEpoch(expiresAt * 1000)),
  );
}
