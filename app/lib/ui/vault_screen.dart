import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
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

/// Qué hay de nuevo con la bóveda de un PC o, si nada, en qué estado está.
List<String> vaultStatusLines(AppLocalizations l10n, StoredPairing pairing) {
  final news = VaultNews(pairing);
  final lines = <String>[
    if (news.offer)
      news.changedVault ? l10n.vaultOfferChangedTitle : l10n.vaultNewsOffer,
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
  return lines;
}

/// Resumen de la bóveda de un PC con novedades; al tocarlo se abre para
/// revisarla. Sin novedades no se muestra: el acceso fijo está en Ajustes.
class VaultCard extends StatelessWidget {
  const VaultCard({super.key, required this.controller, required this.pairing});

  final AppController controller;
  final StoredPairing pairing;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    final news = VaultNews(pairing);
    final lines = vaultStatusLines(l10n, pairing);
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
                    style: CsType.sectionTitle.copyWith(color: colors.text),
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

/// Todo lo pendiente con la bóveda de un PC: activarla y recuperar lo que se
/// borró o se reemplazó desde el PC.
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
        final colors = CsColors.of(context);
        return Scaffold(
          appBar: AppBar(
            title: Text(l10n.vaultTitle(escapeUntrusted(pairing.pcName))),
          ),
          body: ListView(
            padding: const EdgeInsets.all(CsSpace.screenPadding),
            children: [
              if (sync.hasOffer) ..._offer(context, pairing),
              if (pairing.deleted.isNotEmpty) ..._deleted(context, pairing),
              if (!sync.hasOffer && pairing.deleted.isEmpty)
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
          child: Text(
            title,
            style: CsType.cardHeading.copyWith(color: colors.text),
          ),
        ),
        const SizedBox(height: CsSpace.s4),
        Text(hint, style: CsType.body.copyWith(color: colors.secondary)),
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

  List<Widget> _deleted(BuildContext context, StoredPairing pairing) {
    final l10n = context.l10n;
    final large = MediaQuery.textScalerOf(context).scale(14) > 18;
    return [
      _heading(context, l10n.vaultDeletedTitle, l10n.vaultDeletedHint),
      for (final item in pairing.deleted.reversed)
        Padding(
          key: ValueKey('deleted-${item.name}'),
          padding: const EdgeInsets.only(bottom: CsSpace.s8),
          child: _deletedRow(context, item, large),
        ),
    ];
  }

  Widget _deletedRow(BuildContext context, DeletedCredential item, bool large) {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    final info = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        UntrustedText(
          item.name,
          style: CsType.rowTitle.copyWith(color: colors.text),
        ),
        Text(
          l10n.vaultDeletedOn(formatShortDate(item.deletedAt, l10n)),
          style: CsType.secondary.copyWith(color: colors.secondary),
        ),
      ],
    );
    final restore = TextButton(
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
    );
    final purge = CsIconButton(
      key: ValueKey('purge-${item.name}'),
      icon: Icons.delete_forever,
      color: colors.bad,
      label: l10n.vaultDeletedPurge(escapeUntrusted(item.name)),
      onPressed: _busy ? null : () => _purge(item.name),
    );
    if (large) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          info,
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: CsSpace.s8,
            children: [restore, purge],
          ),
        ],
      );
    }
    return Row(
      children: [
        Expanded(child: info),
        restore,
        purge,
      ],
    );
  }
}
