import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../protocol/protocol.dart';
import '../state/app_controller.dart';
import '../state/stored_state.dart';
import 'common.dart';
import 'credential_actions.dart';
import 'state_views.dart';
import 'theme.dart';

Future<void> openVault(
  BuildContext context,
  AppController controller,
  String mailbox,
) => Navigator.of(context).push<void>(
  MaterialPageRoute<void>(
    builder: (_) => VaultScreen(controller: controller, mailbox: mailbox),
  ),
);

/// Resumen de la bóveda de un PC; al tocarlo se abre para revisarla.
class VaultCard extends StatelessWidget {
  const VaultCard({super.key, required this.controller, required this.pairing});

  final AppController controller;
  final StoredPairing pairing;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    final news = VaultNews(pairing);
    final lines = <String>[
      if (news.offer)
        news.changedVault ? l10n.vaultOfferChangedTitle : l10n.vaultNewsOffer,
      if (news.incoming.isNotEmpty)
        l10n.vaultNewsIncoming(news.incoming.length),
      if (news.deleted.isNotEmpty) l10n.vaultNewsDeleted(news.deleted.length),
    ];
    if (lines.isEmpty) {
      lines.add(
        !pairing.sync.active
            ? l10n.vaultStatusInactive
            : pairing.sync.outbox.isNotEmpty
            ? l10n.vaultStatusSending
            : l10n.vaultStatusActive,
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: CsSpace.s12),
      child: CsCard(
        key: ValueKey('vault-card-${pairing.mailbox}'),
        onTap: () => unawaited(openVault(context, controller, pairing.mailbox)),
        child: Row(
          children: [
            Icon(
              news.isEmpty ? Icons.sync : Icons.sync_problem,
              color: news.isEmpty ? colors.secondary : colors.primary,
            ),
            const SizedBox(width: CsSpace.s12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.vaultTitle(escapeUntrusted(pairing.pcName)),
                    style: CsType.label.copyWith(
                      color: colors.text,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  for (final line in lines)
                    Text(
                      line,
                      style: CsType.secondary.copyWith(color: colors.secondary),
                    ),
                ],
              ),
            ),
            Icon(Icons.chevron_right, color: colors.secondary),
          ],
        ),
      ),
    );
  }
}

/// Todo lo pendiente con la bóveda de un PC: activarla, aceptar lo que mandó y
/// recuperar lo que borró.
class VaultScreen extends StatefulWidget {
  const VaultScreen({
    super.key,
    required this.controller,
    required this.mailbox,
  });

  final AppController controller;
  final String mailbox;

  @override
  State<VaultScreen> createState() => _VaultScreenState();
}

class _VaultScreenState extends State<VaultScreen> {
  /// Lo que la persona desmarcó. Lo nuevo aparece marcado.
  final Set<String> _declined = <String>{};
  bool _busy = false;

  AppController get controller => widget.controller;

  @override
  void dispose() {
    // Al salir ya se vieron los borrados.
    unawaited(
      controller.markDeletedSeen(widget.mailbox).catchError((Object _) {}),
    );
    super.dispose();
  }

  Future<bool> _run(Future<void> Function() action, [String? done]) async {
    if (_busy) {
      return false;
    }
    setState(() => _busy = true);
    final succeeded = await runCredentialAction(context, action);
    if (!mounted) {
      return succeeded;
    }
    setState(() => _busy = false);
    if (succeeded && done != null) {
      showMessage(context, done);
    }
    return succeeded;
  }

  Future<void> _resolve(Set<String> shown, Set<String> accepted) async {
    final resolved = await _run(
      () => controller.resolveIncoming(
        mailbox: widget.mailbox,
        shown: shown,
        accepted: accepted,
      ),
      accepted.isEmpty
          ? null
          : context.l10n.vaultIncomingSaved(accepted.length),
    );
    if (resolved) {
      // Si el PC vuelve a mandar una descartada, aparece marcada.
      _declined.removeAll(shown);
    }
  }

  Future<void> _purge(String name) async {
    final l10n = context.l10n;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(l10n.credentialsDeleteTitle(escapeUntrusted(name))),
        content: Text(l10n.credentialsDeleteMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.credentialsCancel),
          ),
          FilledButton(
            key: const ValueKey('confirm-purge'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.credentialsDelete),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await _run(
        () => controller.purgeDeleted(mailbox: widget.mailbox, name: name),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final l10n = context.l10n;
        final pairing = controller.pairingForMailbox(widget.mailbox);
        if (controller.requiresRepair || pairing == null) {
          return Scaffold(
            appBar: AppBar(),
            body: controller.requiresRepair
                ? RepairView(controller: controller)
                : Center(child: Text(l10n.credentialsErrorMissingPairing)),
          );
        }
        final sync = pairing.sync;
        final pending = sync.pending;
        final colors = CsColors.of(context);
        return Scaffold(
          appBar: AppBar(
            title: Text(l10n.vaultTitle(escapeUntrusted(pairing.pcName))),
          ),
          body: ListView(
            padding: const EdgeInsets.all(CsSpace.screenPadding),
            children: [
              if (sync.hasOffer) ..._offer(context, pairing),
              if (pending.isNotEmpty) ..._incoming(context, pairing, pending),
              if (pairing.deleted.isNotEmpty) ..._deleted(context, pairing),
              if (!sync.hasOffer && pending.isEmpty && pairing.deleted.isEmpty)
                Text(
                  sync.active ? l10n.vaultUpToDate : l10n.vaultInactiveHint,
                  key: const ValueKey('vault-empty'),
                  style: CsType.body.copyWith(color: colors.secondary),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _heading(BuildContext context, String title, String hint) {
    final colors = CsColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          header: true,
          child: Text(title, style: CsType.title.copyWith(color: colors.text)),
        ),
        const SizedBox(height: CsSpace.s4),
        Text(hint, style: CsType.secondary.copyWith(color: colors.secondary)),
        const SizedBox(height: CsSpace.s12),
      ],
    );
  }

  List<Widget> _offer(BuildContext context, StoredPairing pairing) {
    final l10n = context.l10n;
    final changed = pairing.sync.active;
    return [
      _heading(context, l10n.vaultOfferTitle, l10n.vaultOfferBody),
      if (changed) ...[
        WarningNotice(
          key: const ValueKey('vault-changed'),
          icon: Icons.warning_amber,
          title: l10n.vaultOfferChangedTitle,
          message: l10n.vaultOfferChangedBody,
        ),
        const SizedBox(height: CsSpace.s12),
      ],
      FilledButton.icon(
        key: const ValueKey('vault-activate'),
        onPressed: _busy
            ? null
            : () => _run(
                () => controller.activateVaultSync(widget.mailbox),
                l10n.vaultOfferDone,
              ),
        icon: const Icon(Icons.fingerprint),
        label: Text(l10n.vaultOfferAccept),
      ),
      if (!pairing.sync.offerDismissed) ...[
        const SizedBox(height: CsSpace.s8),
        TextButton(
          key: const ValueKey('vault-dismiss'),
          onPressed: _busy
              ? null
              : () => _run(() => controller.dismissVaultOffer(widget.mailbox)),
          child: Text(l10n.vaultOfferLater),
        ),
      ],
      const SizedBox(height: CsSpace.s24),
    ];
  }

  List<Widget> _incoming(
    BuildContext context,
    StoredPairing pairing,
    List<SyncOp> pending,
  ) {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    final shown = pending.map((op) => op.name).toSet();
    final accepted = shown.difference(_declined);
    return [
      _heading(context, l10n.vaultIncomingTitle, l10n.vaultIncomingHint),
      for (final op in pending)
        CheckboxListTile(
          key: ValueKey('incoming-${op.name}'),
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: !_declined.contains(op.name),
          onChanged: _busy
              ? null
              : (value) => setState(() {
                  if (value ?? false) {
                    _declined.remove(op.name);
                  } else {
                    _declined.add(op.name);
                  }
                }),
          title: UntrustedText(
            op.name,
            style: CsType.body.copyWith(
              color: colors.text,
              fontWeight: FontWeight.w700,
            ),
          ),
          subtitle: Text(switch (pairing.credentialByName(op.name)) {
            null => l10n.vaultIncomingNew,
            StoredCredential(autoRule: null) => l10n.vaultIncomingReplaces,
            _ => l10n.vaultIncomingReplacesRule,
          }),
        ),
      const SizedBox(height: CsSpace.s12),
      if (accepted.isEmpty)
        OutlinedButton(
          key: const ValueKey('vault-discard'),
          onPressed: _busy ? null : () => _resolve(shown, accepted),
          child: Text(l10n.vaultIncomingDiscard),
        )
      else
        FilledButton.icon(
          key: const ValueKey('vault-save'),
          onPressed: _busy ? null : () => _resolve(shown, accepted),
          icon: const Icon(Icons.fingerprint),
          label: Text(l10n.vaultIncomingSave(accepted.length)),
        ),
      const SizedBox(height: CsSpace.s24),
    ];
  }

  List<Widget> _deleted(BuildContext context, StoredPairing pairing) {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    return [
      _heading(context, l10n.vaultDeletedTitle, l10n.vaultDeletedHint),
      for (final item in pairing.deleted.reversed)
        Padding(
          key: ValueKey('deleted-${item.name}'),
          padding: const EdgeInsets.only(bottom: CsSpace.s8),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    UntrustedText(
                      item.name,
                      style: CsType.body.copyWith(
                        color: colors.text,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      l10n.vaultDeletedOn(
                        formatShortDate(item.deletedAt, l10n),
                      ),
                      style: CsType.secondary.copyWith(color: colors.secondary),
                    ),
                  ],
                ),
              ),
              TextButton(
                key: ValueKey('restore-${item.name}'),
                onPressed: _busy
                    ? null
                    : () => _run(
                        () => controller.restoreDeleted(
                          mailbox: widget.mailbox,
                          name: item.name,
                        ),
                        l10n.vaultDeletedRestored(escapeUntrusted(item.name)),
                      ),
                child: Text(l10n.vaultDeletedRestore),
              ),
              CsIconButton(
                key: ValueKey('purge-${item.name}'),
                icon: Icons.delete_forever,
                label: l10n.vaultDeletedPurge(escapeUntrusted(item.name)),
                onPressed: _busy ? null : () => _purge(item.name),
              ),
            ],
          ),
        ),
    ];
  }
}
