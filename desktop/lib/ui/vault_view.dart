import 'package:flutter/material.dart';

import '../agent/models.dart';
import '../l10n/l10n.dart';
import '../state/csign_controller.dart';
import 'common.dart';
import 'theme.dart';

class VaultView extends StatefulWidget {
  const VaultView({
    super.key,
    required this.controller,
    required this.onGoHome,
  });

  final CsignController controller;
  final VoidCallback onGoHome;

  @override
  State<VaultView> createState() => _VaultViewState();
}

class _VaultViewState extends State<VaultView> {
  static final RegExp _namePattern = RegExp(r'^[a-z0-9][a-z0-9._-]{0,63}$');

  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _valueController = TextEditingController();
  String _type = inputTypeSecret;
  String? _nameError;
  String? _error;
  bool _busy = false;
  final Set<String> _selected = <String>{};

  CsignController get controller => widget.controller;

  @override
  void dispose() {
    _nameController.clear();
    _valueController.clear();
    _nameController.dispose();
    _valueController.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    try {
      await controller.refreshVault();
    } on Object catch (error) {
      if (mounted) {
        _showMessage(agentErrorMessage(error, context.l10n));
      }
    }
  }

  Future<void> _add() async {
    if (_busy) {
      return;
    }
    final name = _nameController.text.trim();
    final value = _valueController.text;
    final nameValid = _namePattern.hasMatch(name);
    if (!nameValid || value.isEmpty) {
      setState(() {
        _nameError = nameValid ? null : context.l10n.vaultNameError;
        _error = value.isEmpty ? context.l10n.vaultValueEmpty : null;
      });
      return;
    }
    // El valor no se conserva en el campo después de enviarlo.
    _valueController.clear();
    setState(() {
      _busy = true;
      _nameError = null;
      _error = null;
    });
    try {
      await controller.addEntry(name: name, type: _type, value: value);
      if (mounted) {
        _nameController.clear();
        _valueController.clear();
        setState(() {
          _busy = false;
        });
        _showMessage(context.l10n.vaultEntryAdded);
      }
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = agentErrorMessage(error, context.l10n);
        });
      }
    }
  }

  Future<void> _confirmRemove(List<VaultEntry> chosen) async {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    final onPhone = (controller.status.sync?.active ?? false)
        ? chosen.where((entry) => entry.onPhone)
        : const <VaultEntry>[];
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(
          chosen.length == 1
              ? l10n.vaultRemoveTitle(escapeUntrusted(chosen.single.name))
              : l10n.vaultRemoveManyTitle(chosen.length),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (chosen.length > 1) ...[
              Text(
                chosen.map((entry) => escapeUntrusted(entry.name)).join(', '),
                style: CsType.monoBody,
              ),
              const SizedBox(height: CsSpace.s12),
            ],
            Text(l10n.vaultRemoveBody),
            if (onPhone.isNotEmpty) ...[
              const SizedBox(height: CsSpace.s12),
              Text(
                l10n.vaultRemoveOnPhone(
                  onPhone
                      .map((entry) => escapeUntrusted(entry.name))
                      .join(', '),
                ),
                key: const ValueKey('remove-on-phone'),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            key: const ValueKey('remove-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.vaultCancel),
          ),
          FilledButton(
            key: const ValueKey('remove-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: colors.bad,
              foregroundColor: colors.surface,
              side: BorderSide(color: colors.bad),
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.vaultRemoveConfirm),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    final names = chosen.map((entry) => entry.name).toList();
    await _run(
      () => controller.removeEntries(names),
      names.length == 1
          ? l10n.vaultEntryRemoved
          : l10n.vaultEntriesRemoved(names.length),
    );
  }

  Future<void> _send(List<VaultEntry> chosen) {
    final names = chosen.map((entry) => entry.name).toList();
    return _run(
      () => controller.sendEntries(names),
      context.l10n.vaultSent(names.length),
    );
  }

  /// Ejecuta la orden, avisa y deja la selección vacía si resultó.
  Future<void> _run(Future<void> Function() action, [String? done]) async {
    try {
      await action();
      if (mounted && done != null) {
        setState(_selected.clear);
        _showMessage(done);
      }
    } on Object catch (error) {
      if (mounted) {
        _showMessage(agentErrorMessage(error, context.l10n));
      }
    }
  }

  Widget _syncLine(BuildContext context, SyncStatus sync) {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    final syncing = sync.state == SyncStatus.syncing;
    final (icon, text) = switch (sync) {
      SyncStatus(state: SyncStatus.waiting) => (
        Icons.phonelink_lock,
        l10n.vaultSyncWaiting,
      ),
      SyncStatus(state: SyncStatus.syncing) => (Icons.sync, l10n.vaultSyncing),
      SyncStatus(state: SyncStatus.error) => (
        Icons.sync_problem,
        l10n.vaultSyncError,
      ),
      SyncStatus(:final pending) when pending > 0 => (
        Icons.sync,
        l10n.vaultSyncPending(pending),
      ),
      _ => (Icons.check, l10n.vaultSyncOk),
    };
    return Row(
      key: const ValueKey('vault-sync'),
      children: [
        Icon(
          icon,
          size: 20,
          color: sync.state == SyncStatus.error ? colors.bad : colors.secondary,
        ),
        const SizedBox(width: CsSpace.s8),
        Expanded(
          child: Text(
            text,
            style: CsType.secondary.copyWith(color: colors.secondary),
          ),
        ),
        TextButton(
          key: const ValueKey('vault-sync-now'),
          onPressed: syncing ? null : () => _run(controller.syncNow),
          child: Text(l10n.vaultSyncNow),
        ),
      ],
    );
  }

  Widget _selectionBar(BuildContext context, List<VaultEntry> chosen) {
    final l10n = context.l10n;
    final sendable = chosen.where((entry) => entry.canSend).toList();
    return Wrap(
      key: const ValueKey('vault-selection'),
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: CsSpace.s8,
      children: [
        IconButton(
          key: const ValueKey('vault-selection-clear'),
          icon: const Icon(Icons.close),
          tooltip: l10n.vaultSelectionClear,
          onPressed: () => setState(_selected.clear),
        ),
        Text(l10n.vaultSelected(chosen.length)),
        if (controller.status.sync != null)
          TextButton.icon(
            key: const ValueKey('vault-send-selected'),
            onPressed: sendable.isEmpty ? null : () => _send(sendable),
            icon: const Icon(Icons.send_to_mobile),
            label: Text(l10n.vaultSend),
          ),
        TextButton.icon(
          key: const ValueKey('vault-remove-selected'),
          onPressed: () => _confirmRemove(chosen),
          icon: const Icon(Icons.delete_outline),
          label: Text(l10n.vaultRemoveConfirm),
        ),
      ],
    );
  }

  String _entryDetail(BuildContext context, VaultEntry entry) {
    final l10n = context.l10n;
    final type = entry.isSecret ? l10n.vaultTypeSecret : l10n.vaultTypeText;
    if (!(controller.status.sync?.active ?? false)) {
      return type;
    }
    final state = entry.onPhone
        ? l10n.vaultEntryOnPhone
        : entry.canSend
        ? l10n.vaultEntryPending
        : l10n.vaultEntryTooLong;
    return '$type · $state';
  }

  void _showMessage(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final colors = CsColors.of(context);
        if (!controller.vaultOpen) {
          return Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(CsSpace.screenPadding),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.lock_outline, size: 48, color: colors.secondary),
                  const SizedBox(height: CsSpace.s16),
                  Text(
                    context.l10n.vaultClosedTitle,
                    style: CsType.cardHeading.copyWith(color: colors.text),
                  ),
                  const SizedBox(height: CsSpace.s8),
                  Text(
                    context.l10n.vaultClosedDetail,
                    textAlign: TextAlign.center,
                    style: CsType.body.copyWith(color: colors.secondary),
                  ),
                  const SizedBox(height: CsSpace.s20),
                  OutlinedButton(
                    key: const ValueKey('vault-go-home'),
                    onPressed: widget.onGoHome,
                    child: Text(context.l10n.vaultGoHome),
                  ),
                ],
              ),
            ),
          );
        }
        final entries = controller.entries;
        final sync = controller.status.sync;
        final chosen = entries
            .where((entry) => _selected.contains(entry.name))
            .toList(growable: false);
        return ListView(
          padding: const EdgeInsets.fromLTRB(
            CsSpace.screenPadding,
            CsSpace.s12,
            CsSpace.screenPadding,
            CsSpace.s24,
          ),
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    context.l10n.vaultEntriesTitle,
                    style: CsType.cardHeading.copyWith(color: colors.text),
                  ),
                ),
                IconButton(
                  key: const ValueKey('vault-refresh'),
                  icon: const Icon(Icons.refresh),
                  tooltip: context.l10n.vaultRefreshTooltip,
                  onPressed: controller.vaultBusy ? null : _refresh,
                ),
              ],
            ),
            if (sync != null) _syncLine(context, sync),
            if (chosen.isNotEmpty) _selectionBar(context, chosen),
            const SizedBox(height: CsSpace.s8),
            if (entries.isEmpty)
              CsCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(context.l10n.vaultEmptyTitle),
                    const SizedBox(height: CsSpace.s4),
                    Text(
                      context.l10n.vaultEmptyDetail,
                      style: CsType.secondary,
                    ),
                  ],
                ),
              )
            else
              for (final entry in entries)
                Padding(
                  padding: const EdgeInsets.only(bottom: CsSpace.s10),
                  child: CsCard(
                    key: ValueKey('vault-entry-${entry.name}'),
                    padding: const EdgeInsets.fromLTRB(
                      CsSpace.s4,
                      CsSpace.s8,
                      CsSpace.s4,
                      CsSpace.s8,
                    ),
                    child: Row(
                      children: [
                        Checkbox(
                          key: ValueKey('vault-select-${entry.name}'),
                          value: _selected.contains(entry.name),
                          semanticLabel: context.l10n.vaultSelectTooltip(
                            escapeUntrusted(entry.name),
                          ),
                          onChanged: (value) => setState(() {
                            if (value ?? false) {
                              _selected.add(entry.name);
                            } else {
                              _selected.remove(entry.name);
                            }
                          }),
                        ),
                        Icon(
                          entry.isSecret
                              ? Icons.key_outlined
                              : Icons.notes_outlined,
                          size: 20,
                          color: colors.primary,
                        ),
                        const SizedBox(width: CsSpace.s10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              UntrustedText(
                                entry.name,
                                style: CsType.monoBody.copyWith(
                                  color: colors.text,
                                ),
                              ),
                              Text(
                                _entryDetail(context, entry),
                                style: CsType.secondary.copyWith(
                                  color: colors.secondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (sync != null && entry.canSend)
                          IconButton(
                            key: ValueKey('vault-send-${entry.name}'),
                            icon: const Icon(Icons.send_to_mobile),
                            tooltip: context.l10n.vaultSend,
                            onPressed: () => _send([entry]),
                          ),
                        IconButton(
                          key: ValueKey('vault-remove-${entry.name}'),
                          icon: const Icon(Icons.delete_outline),
                          tooltip: context.l10n.vaultRemoveTooltip(
                            escapeUntrusted(entry.name),
                          ),
                          onPressed: () => _confirmRemove([entry]),
                        ),
                      ],
                    ),
                  ),
                ),
            const SizedBox(height: CsSpace.s18),
            CsCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    context.l10n.vaultAddTitle,
                    style: CsType.cardHeading.copyWith(color: colors.text),
                  ),
                  const SizedBox(height: CsSpace.s12),
                  TextField(
                    key: const ValueKey('vault-name'),
                    controller: _nameController,
                    enabled: !_busy,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: context.l10n.vaultNameLabel,
                      helperText: context.l10n.vaultNameHelper,
                      errorText: _nameError,
                    ),
                  ),
                  const SizedBox(height: CsSpace.s14),
                  Text(
                    context.l10n.vaultTypeLabel,
                    style: CsType.label.copyWith(color: colors.secondary),
                  ),
                  const SizedBox(height: CsSpace.s6),
                  SegmentedButton<String>(
                    key: const ValueKey('vault-type'),
                    segments: <ButtonSegment<String>>[
                      ButtonSegment<String>(
                        value: inputTypeSecret,
                        label: Text(context.l10n.vaultTypeSecret),
                        icon: const Icon(Icons.key_outlined),
                      ),
                      ButtonSegment<String>(
                        value: inputTypeText,
                        label: Text(context.l10n.vaultTypeText),
                        icon: const Icon(Icons.notes_outlined),
                      ),
                    ],
                    selected: <String>{_type},
                    onSelectionChanged: _busy
                        ? null
                        : (selection) {
                            if (selection.isNotEmpty) {
                              setState(() {
                                _type = selection.first;
                              });
                            }
                          },
                  ),
                  const SizedBox(height: CsSpace.s14),
                  TextField(
                    key: const ValueKey('vault-value'),
                    controller: _valueController,
                    obscureText: true,
                    enabled: !_busy,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: context.l10n.vaultValueLabel,
                      helperText: context.l10n.vaultValueHelper,
                    ),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: CsSpace.s10),
                    Text(
                      _error!,
                      key: const ValueKey('vault-error'),
                      style: CsType.secondary.copyWith(color: colors.bad),
                    ),
                  ],
                  const SizedBox(height: CsSpace.s16),
                  FilledButton(
                    key: const ValueKey('vault-add'),
                    onPressed: _busy ? null : _add,
                    child: Text(
                      _busy
                          ? context.l10n.vaultAdding
                          : context.l10n.vaultAddButton,
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}
