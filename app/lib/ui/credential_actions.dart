import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../protocol/protocol.dart'
    show inputTypeSecret, inputTypeText, isValidCredentialName;
import '../state/app_controller.dart';
import '../state/stored_state.dart';
import 'common.dart';
import 'theme.dart';

class CredentialEntry {
  const CredentialEntry({required this.pairing, required this.credential});

  final StoredPairing pairing;
  final StoredCredential credential;

  String get key => '${pairing.mailbox}/${credential.name}';
}

String credentialErrorMessage(AppLocalizations l10n, String code) {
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
    'syncInactive' => l10n.credentialsErrorSyncInactive,
    'incomingConflict' => l10n.credentialsErrorIncomingConflict,
    _ => l10n.credentialsErrorGeneric,
  };
}

void showMessage(BuildContext context, String message) {
  ScaffoldMessenger.of(context)
    ..clearSnackBars()
    ..showSnackBar(SnackBar(content: Text(message)));
}

/// Ejecuta una acción del controlador y muestra su error, si falla.
Future<bool> runCredentialAction(
  BuildContext context,
  Future<void> Function() action,
) async {
  var code = 'error';
  try {
    await action();
    return true;
  } on CredentialException catch (error) {
    code = error.code;
  } catch (_) {
    // El código genérico.
  }
  if (context.mounted) {
    showMessage(context, credentialErrorMessage(context.l10n, code));
  }
  return false;
}

/// Confirma una sola vez y borra una o varias credenciales. Devuelve si se
/// borraron.
Future<bool> confirmDeleteCredentials(
  BuildContext context,
  AppController controller,
  List<CredentialEntry> entries,
) async {
  final byMailbox = <String, Set<String>>{};
  for (final entry in entries) {
    (byMailbox[entry.pairing.mailbox] ??= <String>{}).add(
      entry.credential.name,
    );
  }
  // Las del mismo nombre en otros PC, sin las que ya se eligieron.
  final others = <CredentialEntry>[];
  final seen = entries.map((entry) => entry.key).toSet();
  for (final MapEntry(key: mailbox, value: names) in byMailbox.entries) {
    for (final pairing in controller.otherPairingsWith(mailbox, names)) {
      for (final credential in pairing.credentials) {
        final other = CredentialEntry(pairing: pairing, credential: credential);
        if (names.contains(credential.name) && seen.add(other.key)) {
          others.add(other);
        }
      }
    }
  }
  final everywhere = await showDialog<bool>(
    context: context,
    builder: (_) => _DeleteDialog(entries: entries, others: others),
  );
  if (everywhere == null || !context.mounted) {
    return false;
  }
  final done = await runCredentialAction(context, () async {
    for (final MapEntry(key: mailbox, value: names) in byMailbox.entries) {
      await controller.deleteCredentials(
        mailbox: mailbox,
        names: names,
        everywhere: everywhere,
      );
    }
  });
  if (done && context.mounted) {
    showMessage(
      context,
      entries.length == 1
          ? context.l10n.credentialsDeleted
          : context.l10n.credentialsDeletedMany(entries.length),
    );
  }
  return done;
}

class _DeleteDialog extends StatefulWidget {
  const _DeleteDialog({required this.entries, required this.others});

  final List<CredentialEntry> entries;
  final List<CredentialEntry> others;

  @override
  State<_DeleteDialog> createState() => _DeleteDialogState();
}

class _DeleteDialogState extends State<_DeleteDialog> {
  bool _everywhere = false;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    final shared = [
      ...widget.entries,
      if (_everywhere) ...widget.others,
    ].where((entry) => entry.credential.isShared).toList(growable: false);
    final pcs = shared
        .map((entry) => escapeUntrusted(entry.pairing.pcName))
        .toSet()
        .join(', ');
    final names = shared
        .map((entry) => escapeUntrusted(entry.credential.name))
        .toSet()
        .join(', ');
    final otherPcs = widget.others
        .map((entry) => escapeUntrusted(entry.pairing.pcName))
        .toSet()
        .join(', ');
    return AlertDialog(
      scrollable: true,
      title: Text(
        widget.entries.length == 1
            ? l10n.credentialsDeleteTitle(
                escapeUntrusted(widget.entries.single.credential.name),
              )
            : l10n.credentialsDeleteMany(widget.entries.length),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l10n.credentialsDeleteMessage),
          if (shared.isNotEmpty) ...[
            const SizedBox(height: CsSpace.s12),
            Text(
              l10n.credentialsDeleteShared(pcs, names),
              key: const ValueKey('delete-shared-note'),
              style: CsType.rowTitle.copyWith(color: colors.text),
            ),
          ],
          if (widget.others.isNotEmpty)
            CheckboxListTile(
              key: const ValueKey('delete-everywhere'),
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: _everywhere,
              onChanged: (value) =>
                  setState(() => _everywhere = value ?? false),
              title: Text(l10n.credentialsDeleteEverywhere(otherPcs)),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.credentialsCancel),
        ),
        FilledButton(
          key: const ValueKey('confirm-delete-credential-button'),
          onPressed: () => Navigator.of(context).pop(_everywhere),
          child: Text(l10n.credentialsDelete),
        ),
      ],
    );
  }
}

/// Diálogo para agregar una credencial nueva. No hace nada sin PC emparejado.
Future<void> showAddCredential(
  BuildContext context,
  AppController controller,
) async {
  if (controller.pairings.isEmpty) {
    return;
  }
  await showDialog<void>(
    context: context,
    builder: (_) => CredentialValueDialog(
      controller: controller,
      pairings: controller.pairings,
      existing: null,
    ),
  );
}

/// Diálogo para reemplazar el valor (o el tipo) de una credencial.
Future<void> showReplaceCredential(
  BuildContext context,
  AppController controller,
  CredentialEntry entry,
) async {
  await showDialog<void>(
    context: context,
    builder: (_) => CredentialValueDialog(
      controller: controller,
      pairings: [entry.pairing],
      existing: entry.credential,
    ),
  );
}

/// Diálogo para renombrar. Devuelve el nombre nuevo, o null si no se cambió.
Future<String?> showRenameCredential(
  BuildContext context,
  AppController controller,
  CredentialEntry entry,
) => showDialog<String>(
  context: context,
  builder: (_) => RenameCredentialDialog(
    controller: controller,
    pairing: entry.pairing,
    credential: entry.credential,
  ),
);

class CredentialValueDialog extends StatefulWidget {
  const CredentialValueDialog({
    super.key,
    required this.controller,
    required this.pairings,
    required this.existing,
  });

  final AppController controller;
  final List<StoredPairing> pairings;
  final StoredCredential? existing;

  @override
  State<CredentialValueDialog> createState() => CredentialValueDialogState();
}

class CredentialValueDialogState extends State<CredentialValueDialog> {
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
        _error = credentialErrorMessage(context.l10n, 'invalidName');
      });
      return;
    }
    final existing = widget.existing;
    final willReplaceValue = value.isNotEmpty;
    if (_replace && !willReplaceValue) {
      if (existing!.type != inputTypeText && newType == inputTypeText) {
        setState(() {
          _error = credentialErrorMessage(context.l10n, 'newValueRequired');
        });
        return;
      }
      if (existing.type == inputTypeText && newType == inputTypeText) {
        setState(() {
          _error = credentialErrorMessage(context.l10n, 'empty');
        });
        return;
      }
    }
    if (!_replace && !willReplaceValue) {
      setState(() {
        _error = credentialErrorMessage(context.l10n, 'empty');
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
        _error = credentialErrorMessage(context.l10n, error.code);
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

class RenameCredentialDialog extends StatefulWidget {
  const RenameCredentialDialog({
    super.key,
    required this.controller,
    required this.pairing,
    required this.credential,
  });

  final AppController controller;
  final StoredPairing pairing;
  final StoredCredential credential;

  @override
  State<RenameCredentialDialog> createState() => RenameCredentialDialogState();
}

class RenameCredentialDialogState extends State<RenameCredentialDialog> {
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
        _error = credentialErrorMessage(context.l10n, 'invalidName');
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
      Navigator.of(context).pop(newName);
    } on CredentialException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = credentialErrorMessage(context.l10n, error.code);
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
