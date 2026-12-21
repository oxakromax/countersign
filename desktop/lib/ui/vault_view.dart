import 'package:flutter/material.dart';

import '../agent/models.dart';
import '../l10n/l10n.dart';
import '../state/csign_controller.dart';
import 'common.dart';
import 'theme.dart';
import 'vault_add_dialog.dart';
import 'vault_closed_view.dart';

class VaultView extends StatefulWidget {
  const VaultView({super.key, required this.controller, this.focusTicket = 0});

  final CsignController controller;

  /// Ver [VaultClosedView.focusTicket].
  final int focusTicket;

  @override
  State<VaultView> createState() => VaultViewState();
}

class VaultViewState extends State<VaultView> {
  /// Cuántos nombres lista el diálogo de quitar antes de resumir con «y N más».
  static const int _maxListedNames = 6;

  final Set<String> _selected = <String>{};

  CsignController get controller => widget.controller;

  /// Para los atajos de teclado de la ventana.
  bool get hasSelection => _selected.isNotEmpty;

  void clearSelection() => setState(_selected.clear);

  Future<void> refresh() => _refresh();

  Future<void> openAdd() => _openAdd();

  /// Supr: pide confirmar el borrado de lo elegido; no borra sin confirmar.
  Future<void> removeSelected() {
    final chosen = controller.entries
        .where((entry) => _selected.contains(entry.name))
        .toList(growable: false);
    if (chosen.isEmpty) {
      return Future<void>.value();
    }
    return _confirmRemove(chosen);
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

  Future<void> _openAdd() async {
    final l10n = context.l10n;
    final added = await showAddEntryDialog(context, controller);
    if (added && mounted) {
      _showMessage(l10n.vaultEntryAdded);
    }
  }

  Future<void> _confirmRemove(List<VaultEntry> chosen) async {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    final onPhone = (controller.status.sync?.active ?? false)
        ? chosen.where((entry) => entry.onPhone)
        : const <VaultEntry>[];
    final listed = chosen.take(_maxListedNames).toList();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(
          chosen.length == 1
              ? l10n.vaultRemoveTitle(escapeUntrusted(chosen.single.name))
              : l10n.vaultRemoveManyTitle(chosen.length),
        ),
        content: SizedBox(
          width: CsSpace.dialogWidth,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (chosen.length > 1) ...[
                for (final entry in listed)
                  UntrustedText(
                    entry.name,
                    style: CsType.body.copyWith(color: colors.text),
                  ),
                if (chosen.length > listed.length)
                  Text(
                    l10n.vaultRemoveMore(chosen.length - listed.length),
                    style: CsType.body.copyWith(color: colors.secondary),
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
        ),
        actions: [
          TextButton(
            key: const ValueKey('remove-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.vaultCancel),
          ),
          TextButton(
            key: const ValueKey('remove-confirm'),
            style: TextButton.styleFrom(foregroundColor: colors.bad),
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

  /// Cómo va la sincronización: lo que requiere atención va en franja ámbar y
  /// «Sincronizar ahora» solo aparece si hay algo que sincronizar.
  Widget _syncSection(BuildContext context, SyncStatus sync) {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    final syncing = sync.state == SyncStatus.syncing;
    final needsAttention =
        sync.state == SyncStatus.waiting || sync.state == SyncStatus.error;
    final upToDate = sync.state == SyncStatus.ok && sync.pending == 0;
    final text = switch (sync) {
      SyncStatus(state: SyncStatus.waiting) => l10n.vaultSyncWaiting,
      SyncStatus(state: SyncStatus.syncing) => l10n.vaultSyncing,
      SyncStatus(state: SyncStatus.error) => l10n.vaultSyncError,
      SyncStatus(:final pending) when pending > 0 => l10n.vaultSyncPending(
        pending,
      ),
      _ => l10n.vaultSyncOk,
    };
    final Widget leading = syncing
        ? const SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : Icon(
            switch (sync.state) {
              SyncStatus.waiting => Icons.phonelink_lock,
              SyncStatus.error => Icons.sync_problem,
              _ => upToDate ? Icons.check : Icons.sync,
            },
            size: scaledIcon(context, 20),
            color: needsAttention ? colors.warningText : colors.secondary,
          );
    final button = upToDate
        ? null
        : TextButton(
            key: const ValueKey('vault-sync-now'),
            onPressed: syncing ? null : () => _run(controller.syncNow),
            child: Text(l10n.vaultSyncNow),
          );
    final row = Row(
      key: const ValueKey('vault-sync'),
      children: [
        leading,
        const SizedBox(width: CsSpace.s8),
        Expanded(
          child: Text(
            text,
            style: CsType.secondary.copyWith(
              color: needsAttention ? colors.warningText : colors.secondary,
            ),
          ),
        ),
        ?button,
      ],
    );
    return _ReadingWidth(
      padding: const EdgeInsets.fromLTRB(
        CsSpace.screenPadding,
        0,
        CsSpace.screenPadding,
        CsSpace.s8,
      ),
      child: needsAttention
          ? Container(
              padding: const EdgeInsets.symmetric(
                horizontal: CsSpace.s12,
                vertical: CsSpace.s4,
              ),
              decoration: BoxDecoration(
                color: colors.warningBackground,
                border: Border.all(color: colors.warningBorder),
                borderRadius: BorderRadius.circular(CsSpace.radiusSmall),
              ),
              child: row,
            )
          : row,
    );
  }

  /// La cabecera: título y acciones, o la selección en su lugar.
  Widget _header(BuildContext context, List<VaultEntry> chosen, bool empty) {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    if (chosen.isEmpty) {
      return _ReadingWidth(
        padding: const EdgeInsets.fromLTRB(
          CsSpace.screenPadding,
          CsSpace.s8,
          CsSpace.screenPadding,
          CsSpace.s8,
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                l10n.vaultEntriesTitle,
                style: CsType.cardHeading.copyWith(color: colors.text),
              ),
            ),
            IconButton(
              key: const ValueKey('vault-refresh'),
              icon: const Icon(Icons.refresh),
              tooltip: l10n.vaultRefreshTooltip,
              onPressed: controller.vaultBusy ? null : _refresh,
            ),
            if (!empty) ...[
              const SizedBox(width: CsSpace.s8),
              Tooltip(
                message: l10n.vaultAddTooltip,
                child: FilledButton.icon(
                  key: const ValueKey('vault-add-open'),
                  onPressed: _openAdd,
                  icon: const Icon(Icons.add),
                  label: Text(l10n.vaultAddButton),
                ),
              ),
            ],
          ],
        ),
      );
    }
    final sendable = chosen.where((entry) => entry.canSend).toList();
    return _ReadingWidth(
      key: const ValueKey('vault-selection'),
      padding: const EdgeInsets.fromLTRB(
        CsSpace.s12,
        CsSpace.s8,
        CsSpace.screenPadding,
        CsSpace.s8,
      ),
      child: Row(
        children: [
          IconButton(
            key: const ValueKey('vault-selection-clear'),
            icon: const Icon(Icons.close),
            tooltip: l10n.vaultSelectionClear,
            onPressed: () => setState(_selected.clear),
          ),
          const SizedBox(width: CsSpace.s4),
          Text(
            l10n.vaultSelected(chosen.length),
            style: CsType.cardHeading.copyWith(color: colors.text),
          ),
          const SizedBox(width: CsSpace.s12),
          Expanded(
            child: Wrap(
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: CsSpace.s8,
              children: [
                if (controller.status.sync != null)
                  TextButton.icon(
                    key: const ValueKey('vault-send-selected'),
                    onPressed: sendable.isEmpty ? null : () => _send(sendable),
                    icon: const Icon(Icons.send_to_mobile),
                    label: Text(l10n.vaultSend),
                  ),
                TextButton.icon(
                  key: const ValueKey('vault-remove-selected'),
                  style: TextButton.styleFrom(foregroundColor: colors.bad),
                  onPressed: () => _confirmRemove(chosen),
                  icon: const Icon(Icons.delete_outline),
                  label: Text(l10n.vaultRemoveConfirm),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Segunda línea de la fila: el tipo y, si hay celular, cómo va el envío.
  Widget _entryDetail(BuildContext context, VaultEntry entry) {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    final type = entry.isSecret ? l10n.vaultTypeSecret : l10n.vaultTypeText;
    final secondary = CsType.secondary.copyWith(color: colors.secondary);
    if (!(controller.status.sync?.active ?? false)) {
      return Text(type, style: secondary);
    }
    final Widget state;
    if (entry.onPhone) {
      state = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.check,
            size: scaledIcon(context, 16),
            color: colors.secondary,
          ),
          const SizedBox(width: CsSpace.s4),
          Flexible(child: Text(l10n.vaultEntryOnPhone, style: secondary)),
        ],
      );
    } else if (entry.canSend) {
      state = _Badge(
        text: l10n.vaultEntryPending,
        background: colors.selection,
        foreground: colors.primary,
        border: colors.selection,
      );
    } else {
      state = _Badge(
        text: l10n.vaultEntryTooLong,
        background: colors.warningBackground,
        foreground: colors.warningText,
        border: colors.warningBorder,
      );
    }
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: CsSpace.s8,
      runSpacing: CsSpace.s4,
      children: [
        Text(type, style: secondary),
        state,
      ],
    );
  }

  void _showMessage(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Widget _row(BuildContext context, VaultEntry entry, SyncStatus? sync) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    final iconSize = MediaQuery.textScalerOf(context)
        .clamp(maxScaleFactor: 1.5)
        .scale(20);
    return Padding(
      padding: const EdgeInsets.only(bottom: CsSpace.s8),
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
              semanticLabel: l10n.vaultSelectTooltip(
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
              entry.isSecret ? Icons.key_outlined : Icons.notes_outlined,
              size: iconSize,
              color: colors.primary,
            ),
            const SizedBox(width: CsSpace.s12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  UntrustedText(
                    entry.name,
                    style: CsType.rowTitle.copyWith(color: colors.text),
                  ),
                  _entryDetail(context, entry),
                ],
              ),
            ),
            PopupMenuButton<String>(
              key: ValueKey('vault-menu-${entry.name}'),
              tooltip: l10n.vaultMoreTooltip(escapeUntrusted(entry.name)),
              icon: const Icon(Icons.more_vert),
              onSelected: (action) {
                if (action == 'send') {
                  _send([entry]);
                } else {
                  _confirmRemove([entry]);
                }
              },
              itemBuilder: (context) => [
                if (sync != null && entry.canSend)
                  PopupMenuItem<String>(
                    key: ValueKey('vault-send-${entry.name}'),
                    value: 'send',
                    child: Text(l10n.vaultSend),
                  ),
                PopupMenuItem<String>(
                  key: ValueKey('vault-remove-${entry.name}'),
                  value: 'remove',
                  child: Text(
                    l10n.vaultRemoveConfirm,
                    style: TextStyle(color: colors.bad),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        if (!controller.vaultOpen) {
          return VaultClosedView(
            controller: controller,
            focusTicket: widget.focusTicket,
          );
        }
        final l10n = context.l10n;
        final entries = controller.entries;
        final sync = controller.status.sync;
        // Lo que ya no existe (quitado desde el celular) sale de la selección.
        _selected.retainAll(entries.map((entry) => entry.name));
        final chosen = entries
            .where((entry) => _selected.contains(entry.name))
            .toList(growable: false);
        return Column(
          children: [
            _header(context, chosen, entries.isEmpty),
            if (sync != null) _syncSection(context, sync),
            Expanded(
              child: ReadingList(
                padding: const EdgeInsets.fromLTRB(
                  CsSpace.screenPadding,
                  CsSpace.s4,
                  CsSpace.screenPadding,
                  CsSpace.s24,
                ),
                children: [
                  if (entries.isEmpty)
                    EmptyState(
                      icon: Icons.key_outlined,
                      title: l10n.vaultEmptyTitle,
                      detail: l10n.vaultEmptyDetail,
                      action: FilledButton(
                        key: const ValueKey('vault-add-empty'),
                        onPressed: _openAdd,
                        child: Text(l10n.vaultAddEntryButton),
                      ),
                    )
                  else
                    for (final entry in entries) _row(context, entry, sync),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Etiqueta chica con borde, para el estado de envío de una entrada.
class _Badge extends StatelessWidget {
  const _Badge({
    required this.text,
    required this.background,
    required this.foreground,
    required this.border,
  });

  final String text;
  final Color background;
  final Color foreground;
  final Color border;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: CsSpace.s8,
        vertical: CsSpace.s2,
      ),
      decoration: BoxDecoration(
        color: background,
        border: Border.all(color: border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        text,
        style: CsType.secondary.copyWith(
          fontSize: 12,
          fontWeight: FontWeight.w500,
          color: foreground,
        ),
      ),
    );
  }
}

/// Limita [child] al mismo ancho de lectura que la lista de entradas, a la
/// izquierda, para que los bordes de la cabecera y de las tarjetas coincidan.
class _ReadingWidth extends StatelessWidget {
  const _ReadingWidth({super.key, required this.padding, required this.child});

  final EdgeInsets padding;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.topLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: CsSpace.maxBodyWidth + padding.horizontal,
        ),
        child: Padding(padding: padding, child: child),
      ),
    );
  }
}
