import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../state/app_controller.dart';
import 'common.dart';
import 'pair_screen.dart';
import 'theme.dart';

/// Tono del ícono de un estado final.
enum TerminalTone { success, warning, neutral }

/// Estados de pantalla completa (aprobada, rechazada, vencida, etc.).
class TerminalStateView extends StatelessWidget {
  const TerminalStateView({
    super.key,
    required this.icon,
    required this.title,
    required this.paragraphs,
    required this.onBack,
    this.backLabel,
    this.tone = TerminalTone.neutral,
  });

  final IconData icon;
  final TerminalTone tone;
  final String title;
  final List<String> paragraphs;
  final VoidCallback onBack;
  final String? backLabel;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final (Color fill, Color border, Color iconColor) = switch (tone) {
      TerminalTone.success => (
        colors.selection,
        colors.selection,
        colors.primary,
      ),
      TerminalTone.warning => (
        colors.warningBackground,
        colors.warningBorder,
        colors.warningText,
      ),
      TerminalTone.neutral => (colors.surface, colors.line, colors.text),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(
              horizontal: CsSpace.screenPadding,
              vertical: CsSpace.s16,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: CsSpace.s40),
                ExcludeSemantics(
                  child: Container(
                    width: 56,
                    height: 56,
                    decoration: BoxDecoration(
                      color: fill,
                      shape: BoxShape.circle,
                      border: Border.all(color: border),
                    ),
                    child: Icon(icon, size: 28, color: iconColor),
                  ),
                ),
                const SizedBox(height: CsSpace.s20),
                Semantics(
                  header: true,
                  child: Text(
                    title,
                    style: CsType.reason.copyWith(color: colors.text),
                  ),
                ),
                const SizedBox(height: CsSpace.s12),
                for (final paragraph in paragraphs) ...[
                  Text(
                    paragraph,
                    style: CsType.body.copyWith(color: colors.secondary),
                  ),
                  const SizedBox(height: CsSpace.s12),
                ],
              ],
            ),
          ),
        ),
        _BottomAction(
          child: SizedBox(
            width: double.infinity,
            child: OutlinedButton(
              key: const ValueKey('state-back-button'),
              onPressed: onBack,
              child: Text(backLabel ?? context.l10n.stateBackToRequests),
            ),
          ),
        ),
      ],
    );
  }
}

class _BottomAction extends StatelessWidget {
  const _BottomAction({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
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
      child: SafeArea(top: false, child: child),
    );
  }
}

class RepairView extends StatefulWidget {
  const RepairView({
    super.key,
    required this.controller,
    this.showBack = false,
  });

  final AppController controller;
  final bool showBack;

  @override
  State<RepairView> createState() => _RepairViewState();
}

class _RepairViewState extends State<RepairView> {
  bool _busy = false;
  String? _error;

  AppController get controller => widget.controller;

  Future<void> _confirmAndPair() async {
    if (_busy) {
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(context.l10n.repairDialogTitle),
        content: Text(context.l10n.repairDialogBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(context.l10n.stateCancel),
          ),
          FilledButton(
            key: const ValueKey('confirm-repair-button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(context.l10n.repairDialogConfirm),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await controller.confirmRepair();
      if (!mounted) {
        return;
      }
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => PairScreen(controller: controller),
        ),
      );
    } on CredentialException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = error.code == 'secureStore'
            ? context.l10n.repairErrorStore
            : context.l10n.repairErrorKeys;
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
    final active = controller.pairings;
    final pending = controller.pendingPairings;
    final missingKey = controller.repairReason == RepairReason.missingKey;
    final credentials = active.fold<int>(
      0,
      (sum, pairing) => sum + pairing.credentials.length,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(
              horizontal: CsSpace.screenPadding,
              vertical: CsSpace.s16,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: CsSpace.s24),
                Icon(
                  Icons.warning_amber_rounded,
                  size: CsSpace.s40,
                  color: colors.text,
                ),
                const SizedBox(height: CsSpace.s16),
                Semantics(
                  header: true,
                  child: Text(
                    missingKey
                        ? context.l10n.repairMissingKeyTitle
                        : context.l10n.repairChangedTitle,
                    style: CsType.reason.copyWith(color: colors.text),
                  ),
                ),
                const SizedBox(height: CsSpace.s12),
                Text(
                  missingKey
                      ? context.l10n.repairMissingKeyBody
                      : context.l10n.repairChangedBody,
                  style: CsType.body.copyWith(color: colors.secondary),
                ),
                const SizedBox(height: CsSpace.s12),
                Text(
                  active.isEmpty && pending.isEmpty
                      ? context.l10n.repairNothingToDelete
                      : context.l10n.repairWillDelete,
                  style: CsType.body.copyWith(color: colors.secondary),
                ),
                if (active.isNotEmpty || pending.isNotEmpty) ...[
                  const SizedBox(height: CsSpace.s8),
                  for (final pairing in active)
                    Padding(
                      padding: const EdgeInsets.only(bottom: CsSpace.s4),
                      child: Text(
                        context.l10n.repairPairingItem(
                          escapeUntrusted(pairing.pcName),
                          pairing.credentials.length,
                        ),
                        style: CsType.body.copyWith(color: colors.text),
                      ),
                    ),
                  for (final pairing in pending)
                    Padding(
                      padding: const EdgeInsets.only(bottom: CsSpace.s4),
                      child: Text(
                        context.l10n.repairPendingItem(
                          escapeUntrusted(pairing.pcName),
                        ),
                        style: CsType.body.copyWith(color: colors.text),
                      ),
                    ),
                  const SizedBox(height: CsSpace.s8),
                  Text(
                    // Sin emparejamientos activos no hay credenciales: da 0.
                    context.l10n.repairCredentials(credentials),
                    style: CsType.body.copyWith(color: colors.secondary),
                  ),
                ],
                if (!missingKey) ...[
                  const SizedBox(height: CsSpace.s12),
                  Text(
                    context.l10n.repairCheckSettings,
                    style: CsType.body.copyWith(color: colors.secondary),
                  ),
                ],
                if (_error != null) ...[
                  const SizedBox(height: CsSpace.s12),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      _error!,
                      key: const ValueKey('repair-error'),
                      style: CsType.secondary.copyWith(color: colors.bad),
                    ),
                  ),
                ],
                if (widget.showBack) ...[
                  const SizedBox(height: CsSpace.s20),
                  OutlinedButton(
                    onPressed: () => Navigator.of(context).maybePop(),
                    child: Text(context.l10n.stateBack),
                  ),
                ],
              ],
            ),
          ),
        ),
        Container(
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
            child: SizedBox(
              width: double.infinity,
              child: FilledButton(
                key: const ValueKey('repair-pair-button'),
                onPressed: _busy ? null : _confirmAndPair,
                child: Text(context.l10n.repairPairAgain),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
