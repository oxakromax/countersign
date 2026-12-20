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

  Future<void> _confirmRemove(VaultEntry entry) async {
    final colors = CsColors.of(context);
    final safeName = escapeUntrusted(entry.name);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(context.l10n.vaultRemoveTitle(safeName)),
        content: Text(context.l10n.vaultRemoveBody),
        actions: [
          TextButton(
            key: const ValueKey('remove-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(context.l10n.vaultCancel),
          ),
          FilledButton(
            key: const ValueKey('remove-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: colors.bad,
              foregroundColor: colors.surface,
              side: BorderSide(color: colors.bad),
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(context.l10n.vaultRemoveConfirm),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    try {
      await controller.removeEntry(entry.name);
      if (mounted) {
        _showMessage(context.l10n.vaultEntryRemoved);
      }
    } on Object catch (error) {
      if (mounted) {
        _showMessage(agentErrorMessage(error, context.l10n));
      }
    }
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
                    style: CsType.title.copyWith(color: colors.text),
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
                    style: CsType.title.copyWith(color: colors.text),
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
                      CsSpace.s14,
                      CsSpace.s8,
                      CsSpace.s4,
                      CsSpace.s8,
                    ),
                    child: Row(
                      children: [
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
                                entry.isSecret
                                    ? context.l10n.vaultTypeSecret
                                    : context.l10n.vaultTypeText,
                                style: CsType.secondary.copyWith(
                                  color: colors.secondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          key: ValueKey('vault-remove-${entry.name}'),
                          icon: const Icon(Icons.delete_outline),
                          tooltip: context.l10n.vaultRemoveTooltip(
                            escapeUntrusted(entry.name),
                          ),
                          onPressed: () => _confirmRemove(entry),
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
                    style: CsType.cardTitle.copyWith(color: colors.text),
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
