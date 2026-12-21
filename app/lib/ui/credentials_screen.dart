import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../protocol/protocol.dart' show inputTypeText;
import '../state/app_controller.dart';
import '../state/stored_state.dart';
import 'common.dart';
import 'credential_actions.dart';
import 'credential_detail_screen.dart';
import 'state_views.dart';
import 'theme.dart';
import 'vault_screen.dart';

class CredentialsScreen extends StatefulWidget {
  const CredentialsScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<CredentialsScreen> createState() => _CredentialsScreenState();
}

class _CredentialsScreenState extends State<CredentialsScreen> {
  AppController get controller => widget.controller;

  /// Credenciales elegidas para borrar juntas, o null fuera de la selección.
  Set<String>? _selection;

  void _toggle(CredentialEntry entry) {
    setState(() {
      final selection = _selection ??= <String>{};
      if (!selection.remove(entry.key)) {
        selection.add(entry.key);
      }
      if (selection.isEmpty) {
        _selection = null;
      }
    });
  }

  Future<void> _deleteSelected(List<CredentialEntry> chosen) async {
    if (await confirmDeleteCredentials(context, controller, chosen) &&
        mounted) {
      setState(() => _selection = null);
    }
  }

  List<CredentialEntry> _entries() {
    final out = <CredentialEntry>[];
    for (final pairing in controller.pairings) {
      for (final credential in pairing.credentials) {
        out.add(CredentialEntry(pairing: pairing, credential: credential));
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

  Future<void> _openDetail(CredentialEntry entry) async {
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

  Future<void> _openMenu(CredentialEntry entry) async {
    final action = await showModalBottomSheet<_RowAction>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) {
        final colors = CsColors.of(sheetContext);
        final l10n = sheetContext.l10n;
        Widget option({
          required Key key,
          required IconData icon,
          required String label,
          required _RowAction action,
          Color? color,
        }) {
          return ListTile(
            key: key,
            minTileHeight: CsSpace.optionMinHeight,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: CsSpace.screenPadding,
            ),
            leading: Icon(icon, color: color ?? colors.text),
            title: Text(
              label,
              style: CsType.body.copyWith(color: color ?? colors.text),
            ),
            onTap: () => Navigator.of(sheetContext).pop(action),
          );
        }

        return SafeArea(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    CsSpace.screenPadding,
                    0,
                    CsSpace.screenPadding,
                    CsSpace.s8,
                  ),
                  child: UntrustedText(
                    entry.credential.name,
                    style: CsType.rowTitle.copyWith(color: colors.text),
                  ),
                ),
                option(
                  key: const ValueKey('credential-rename-option'),
                  icon: Icons.drive_file_rename_outline,
                  label: l10n.credentialsRename,
                  action: _RowAction.rename,
                ),
                option(
                  key: const ValueKey('credential-replace-option'),
                  icon: Icons.swap_horiz,
                  label: l10n.credentialsReplaceValue,
                  action: _RowAction.replace,
                ),
                option(
                  key: const ValueKey('credential-select-option'),
                  icon: Icons.checklist,
                  label: l10n.credentialsSelect,
                  action: _RowAction.select,
                ),
                const Divider(height: CsSpace.divider),
                option(
                  key: const ValueKey('credential-delete-option'),
                  icon: Icons.delete_outline,
                  label: l10n.credentialsDelete,
                  action: _RowAction.delete,
                  color: colors.bad,
                ),
                const SizedBox(height: CsSpace.s8),
              ],
            ),
          ),
        );
      },
    );
    if (action == null || !mounted) {
      return;
    }
    switch (action) {
      case _RowAction.rename:
        await showRenameCredential(context, controller, entry);
      case _RowAction.replace:
        await showReplaceCredential(context, controller, entry);
      case _RowAction.select:
        _toggle(entry);
      case _RowAction.delete:
        await confirmDeleteCredentials(context, controller, [entry]);
    }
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
        final selection = _selection;
        final chosen = entries
            .where((entry) => selection?.contains(entry.key) ?? false)
            .toList(growable: false);
        final screen = Scaffold(
          appBar: selection == null
              ? AppBar(
                  title: Text(l10n.credentialsTitle),
                  actions: [
                    if (controller.pairings.isNotEmpty &&
                        !controller.requiresRepair)
                      CsIconButton(
                        key: const ValueKey('add-credential-action'),
                        icon: Icons.add,
                        label: l10n.credentialsAdd,
                        onPressed: () =>
                            unawaited(showAddCredential(context, controller)),
                      ),
                    const SizedBox(width: CsSpace.s8),
                  ],
                )
              : AppBar(
                  leading: CsIconButton(
                    key: const ValueKey('selection-close'),
                    icon: Icons.close,
                    label: l10n.credentialsSelectionClose,
                    onPressed: () => setState(() => _selection = null),
                  ),
                  title: Text(l10n.credentialsSelected(chosen.length)),
                  actions: [
                    CsIconButton(
                      key: const ValueKey('selection-delete'),
                      icon: Icons.delete,
                      label: l10n.credentialsDelete,
                      onPressed: chosen.isEmpty
                          ? null
                          : () => _deleteSelected(chosen),
                    ),
                    const SizedBox(width: CsSpace.s8),
                  ],
                ),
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
                    if (selection == null)
                      for (final news in controller.vaultNews)
                        VaultCard(
                          controller: controller,
                          pairing: news.pairing,
                        ),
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
                            if (controller.pairings.isNotEmpty) ...[
                              const SizedBox(height: CsSpace.s20),
                              FilledButton.icon(
                                key: const ValueKey('add-credential-button'),
                                onPressed: () => unawaited(
                                  showAddCredential(context, controller),
                                ),
                                icon: const Icon(Icons.add),
                                label: Text(l10n.credentialsAdd),
                              ),
                            ],
                          ],
                        ),
                      )
                    else
                      for (final entry in entries)
                        _CredentialRow(
                          entry: entry,
                          lastUse: _lastUseText(entry.credential, now),
                          selected: selection?.contains(entry.key),
                          onTap: () => selection == null
                              ? _openDetail(entry)
                              : _toggle(entry),
                          onLongPress: () => _toggle(entry),
                          onMenu: () => _openMenu(entry),
                        ),
                  ],
                ),
        );
        return PopScope(
          canPop: selection == null,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) {
              setState(() => _selection = null);
            }
          },
          child: screen,
        );
      },
    );
  }
}

enum _RowAction { rename, replace, select, delete }

class _CredentialRow extends StatelessWidget {
  const _CredentialRow({
    required this.entry,
    required this.lastUse,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
    required this.onMenu,
  });

  final CredentialEntry entry;

  /// Cuándo se usó por última vez («Usada hoy con npm»).
  final String lastUse;

  /// null fuera del modo de selección.
  final bool? selected;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final VoidCallback onMenu;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    final credential = entry.credential;
    final secondary = CsType.secondary.copyWith(color: colors.secondary);
    final pc = escapeUntrusted(entry.pairing.pcName);
    final outdated = credential.share == CredentialShare.outdated;
    return Container(
      constraints: const BoxConstraints(minHeight: CsSpace.rowMinHeight),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: colors.line)),
      ),
      child: Material(
        color: selected ?? false ? colors.selection : Colors.transparent,
        child: InkWell(
          onLongPress: onLongPress,
          key: ValueKey(
            'credential-row-${entry.pairing.mailbox}-${credential.name}',
          ),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: CsSpace.s12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (selected != null)
                  Checkbox(value: selected, onChanged: (_) => onTap()),
                Semantics(
                  label: credential.type == inputTypeText
                      ? l10n.credentialsTypeVisible
                      : l10n.credentialsTypeSecret,
                  child: Padding(
                    padding: const EdgeInsets.only(right: CsSpace.s12),
                    child: Icon(
                      credential.type == inputTypeText
                          ? Icons.text_fields
                          : Icons.password,
                      key: ValueKey(
                        'credential-type-${entry.pairing.mailbox}-${credential.name}',
                      ),
                      size: CsSpace.iconSize,
                      color: colors.secondary,
                    ),
                  ),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      UntrustedText(
                        credential.name,
                        style: CsType.rowTitle.copyWith(color: colors.text),
                      ),
                      const SizedBox(height: CsSpace.s2),
                      Text(
                        l10n.credentialsUseAndSaved(
                          lastUse,
                          formatShortDate(credential.savedAt, l10n),
                        ),
                        key: ValueKey(
                          'credential-use-${entry.pairing.mailbox}-${credential.name}',
                        ),
                        style: secondary,
                      ),
                      if (credential.isShared) ...[
                        const SizedBox(height: CsSpace.s2),
                        if (outdated)
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              ExcludeSemantics(
                                child: Icon(
                                  Icons.sync_problem,
                                  size: 16,
                                  color: colors.warningText,
                                ),
                              ),
                              const SizedBox(width: CsSpace.s4),
                              Expanded(
                                child: Text(
                                  l10n.credentialsOutdated(pc),
                                  key: ValueKey(
                                    'credential-share-${entry.pairing.mailbox}-${credential.name}',
                                  ),
                                  style: secondary.copyWith(
                                    color: colors.warningText,
                                  ),
                                ),
                              ),
                            ],
                          )
                        else
                          Text(
                            l10n.credentialsShared(pc),
                            key: ValueKey(
                              'credential-share-${entry.pairing.mailbox}-${credential.name}',
                            ),
                            style: secondary,
                          ),
                      ],
                      if (credential.isSealed) ...[
                        const SizedBox(height: CsSpace.s2),
                        Text(
                          l10n.credentialsSealed,
                          key: ValueKey(
                            'credential-sealed-${entry.pairing.mailbox}-${credential.name}',
                          ),
                          style: secondary,
                        ),
                      ],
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
                                style: CsType.sectionTitle.copyWith(
                                  color: colors.text,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
                if (selected == null)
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
