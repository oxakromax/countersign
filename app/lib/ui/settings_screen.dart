import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../state/app_controller.dart';
import '../state/stored_state.dart';
import '../state/update_controller.dart';
import 'common.dart';
import 'pair_screen.dart';
import 'state_views.dart';
import 'update_widgets.dart';
import 'theme.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.controller, this.updates});

  final AppController controller;
  final UpdateController? updates;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  AppController get controller => widget.controller;

  Future<void> _openPairing() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => PairScreen(controller: controller),
      ),
    );
  }

  Future<void> _confirmUnpair(StoredPairing pairing) async {
    final l10n = context.l10n;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          scrollable: true,
          title: Text(l10n.settingsUnpairTitle),
          content: Text(l10n.settingsUnpairMessage),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(l10n.settingsCancel),
            ),
            FilledButton(
              key: const ValueKey('confirm-unpair-button'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(l10n.settingsUnpairButton),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) {
      return;
    }
    try {
      final remoteOk = await controller.unpair(pairing);
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            remoteOk ? l10n.settingsUnpairedOk : l10n.settingsUnpairedLocalOnly,
          ),
        ),
      );
    } on CredentialException catch (error) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(switch (error.code) {
            'stateUnavailable' => l10n.settingsUnpairStateUnavailable,
            'keyDeleteFailed' => l10n.settingsUnpairKeyDeleteFailed,
            _ => l10n.settingsUnpairFailed,
          }),
        ),
      );
    }
  }

  Future<void> _checkPending(PendingPairing pending) async {
    final l10n = context.l10n;
    try {
      final outcome = await controller.checkPendingPairing(pending);
      if (!mounted) {
        return;
      }
      final message = switch (outcome) {
        PairingCheckOutcome.confirmed => l10n.settingsPairingConfirmed,
        PairingCheckOutcome.pending => l10n.settingsPairingStillPending,
        PairingCheckOutcome.offline => l10n.settingsCheckFailedOffline,
        PairingCheckOutcome.gone => l10n.settingsPairingGone,
        PairingCheckOutcome.expired => l10n.settingsPairingExpired,
        PairingCheckOutcome.failed => l10n.settingsCheckPairingFailed,
      };
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    } on PairingException catch (error) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            error.code == 'secureStore'
                ? l10n.settingsSavePairingFailed
                : l10n.settingsCheckPairingFailed,
          ),
        ),
      );
    }
  }

  Future<void> _confirmDeletePending(PendingPairing pending) async {
    final l10n = context.l10n;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(l10n.settingsDeletePendingTitle),
        content: Text(
          l10n.settingsDeletePendingMessage(escapeUntrusted(pending.pcName)),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.settingsCancel),
          ),
          FilledButton(
            key: const ValueKey('confirm-delete-pending-pairing-button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.settingsDelete),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    try {
      final remoteOk = await controller.unpairPending(pending);
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(
          SnackBar(
            content: Text(
              remoteOk
                  ? l10n.settingsPendingDeleted
                  : l10n.settingsPendingDeletedLocalOnly,
            ),
          ),
        );
    } on CredentialException catch (error) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(switch (error.code) {
            'stateUnavailable' => l10n.settingsDeleteStateUnavailable,
            'keyDeleteFailed' => l10n.settingsDeleteKeyDeleteFailed,
            _ => l10n.settingsDeleteFailed,
          }),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final colors = CsColors.of(context);
        final l10n = context.l10n;
        return Scaffold(
          appBar: AppBar(
            title: Text(
              controller.requiresRepair
                  ? l10n.settingsPairAgain
                  : l10n.settingsTitlePc,
            ),
          ),
          body: controller.requiresRepair
              ? RepairView(controller: controller)
              : ListView(
                  padding: const EdgeInsets.all(CsSpace.screenPadding),
                  children: [
                    Text(
                      l10n.settingsIntro,
                      style: CsType.secondary.copyWith(color: colors.secondary),
                    ),
                    const SizedBox(height: CsSpace.s16),
                    if (controller.pendingPairings.isNotEmpty) ...[
                      Text(
                        l10n.settingsPendingPairingsTitle,
                        style: CsType.label.copyWith(
                          color: colors.text,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: CsSpace.s8),
                      for (final pending in controller.pendingPairings)
                        Padding(
                          key: ValueKey('pending-pairing-${pending.mailbox}'),
                          padding: const EdgeInsets.only(bottom: CsSpace.s12),
                          child: CsCard(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(
                                      Icons.hourglass_top,
                                      color: colors.warningText,
                                    ),
                                    const SizedBox(width: CsSpace.s12),
                                    Expanded(
                                      child: UntrustedText(
                                        pending.pcName,
                                        style: CsType.title.copyWith(
                                          color: colors.text,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: CsSpace.s4),
                                Text(
                                  l10n.settingsPendingPairingHint,
                                  style: CsType.secondary.copyWith(
                                    color: colors.secondary,
                                  ),
                                ),
                                const SizedBox(height: CsSpace.s4),
                                UntrustedText(
                                  Uri.tryParse(pending.workerUrl)?.host ?? '',
                                  style: CsType.secondary.copyWith(
                                    color: colors.secondary,
                                  ),
                                ),
                                const SizedBox(height: CsSpace.s12),
                                Wrap(
                                  spacing: CsSpace.s12,
                                  runSpacing: CsSpace.s8,
                                  children: [
                                    FilledButton(
                                      key: ValueKey(
                                        'check-pending-${pending.mailbox}',
                                      ),
                                      onPressed: () => _checkPending(pending),
                                      child: Text(l10n.settingsCheckButton),
                                    ),
                                    OutlinedButton(
                                      key: ValueKey(
                                        'delete-pending-${pending.mailbox}',
                                      ),
                                      onPressed: () =>
                                          _confirmDeletePending(pending),
                                      child: Text(l10n.settingsDelete),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                    if (controller.pairings.isEmpty)
                      CsCard(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.computer, color: colors.text),
                                const SizedBox(width: CsSpace.s12),
                                Expanded(
                                  child: Text(
                                    l10n.settingsNoPairedPcs,
                                    style: CsType.title.copyWith(
                                      color: colors.text,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: CsSpace.s8),
                            Text(
                              l10n.settingsPairPcHint,
                              style: CsType.body.copyWith(
                                color: colors.secondary,
                              ),
                            ),
                            const SizedBox(height: CsSpace.s16),
                            FilledButton.icon(
                              onPressed: _openPairing,
                              icon: const Icon(Icons.qr_code_scanner),
                              label: Text(l10n.settingsPairPcButton),
                            ),
                          ],
                        ),
                      )
                    else ...[
                      for (final pairing in controller.pairings)
                        Padding(
                          key: ValueKey('pairing-${pairing.mailbox}'),
                          padding: const EdgeInsets.only(bottom: CsSpace.s12),
                          child: CsCard(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(Icons.computer, color: colors.text),
                                    const SizedBox(width: CsSpace.s12),
                                    Expanded(
                                      child: UntrustedText(
                                        pairing.pcName,
                                        style: CsType.title.copyWith(
                                          color: colors.text,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: CsSpace.s4),
                                UntrustedText(
                                  Uri.tryParse(pairing.workerUrl)?.host ?? '',
                                  style: CsType.secondary.copyWith(
                                    color: colors.secondary,
                                  ),
                                ),
                                const SizedBox(height: CsSpace.s12),
                                OutlinedButton.icon(
                                  key: ValueKey('unpair-${pairing.mailbox}'),
                                  onPressed: () => _confirmUnpair(pairing),
                                  icon: const Icon(Icons.link_off),
                                  label: Text(l10n.settingsUnpairButton),
                                ),
                              ],
                            ),
                          ),
                        ),
                      const SizedBox(height: CsSpace.s8),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: FilledButton.tonalIcon(
                          onPressed: _openPairing,
                          icon: const Icon(Icons.add),
                          label: Text(l10n.settingsPairAnotherPc),
                        ),
                      ),
                    ],
                    if (widget.updates != null)
                      UpdateSettingsSection(updates: widget.updates!),
                  ],
                ),
        );
      },
    );
  }
}
