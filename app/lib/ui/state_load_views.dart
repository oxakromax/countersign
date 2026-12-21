import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../state/app_controller.dart';
import 'theme.dart';

class StateLoadFailedView extends StatefulWidget {
  const StateLoadFailedView({super.key, required this.controller});

  final AppController controller;

  @override
  State<StateLoadFailedView> createState() => _StateLoadFailedViewState();
}

class _StateLoadFailedViewState extends State<StateLoadFailedView> {
  AppController get controller => widget.controller;

  Future<void> _confirmReset(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(context.l10n.loadResetTitle),
        content: Text(context.l10n.loadResetBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(context.l10n.stateCancel),
          ),
          FilledButton(
            key: const ValueKey('confirm-reset-load-button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(context.l10n.loadResetConfirm),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) {
      return;
    }
    try {
      await controller.resetCorruptState();
    } on CredentialException {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(context.l10n.loadResetFailed)));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final permanent = controller.stateLoadPermanent;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(CsSpace.screenPadding),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Countersign',
                  style: CsType.label.copyWith(color: colors.secondary),
                ),
                const SizedBox(height: CsSpace.s16),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Icon(
                    Icons.error_outline,
                    size: CsSpace.s40,
                    color: colors.text,
                  ),
                ),
                const SizedBox(height: CsSpace.s16),
                Semantics(
                  header: true,
                  child: Text(
                    context.l10n.loadFailedTitle,
                    style: CsType.reason.copyWith(color: colors.text),
                  ),
                ),
                const SizedBox(height: CsSpace.s12),
                Text(
                  permanent
                      ? context.l10n.loadFailedPermanent
                      : context.l10n.loadFailedTemporary,
                  style: CsType.body.copyWith(color: colors.secondary),
                ),
                const SizedBox(height: CsSpace.s24),
                FilledButton(
                  key: const ValueKey('retry-load-button'),
                  onPressed: controller.isLoading
                      ? null
                      : () => controller.retryLoadState(),
                  child: Text(
                    context.l10n.loadRetry,
                    textAlign: TextAlign.center,
                  ),
                ),
                const SizedBox(height: CsSpace.s12),
                OutlinedButton(
                  key: const ValueKey('reset-load-button'),
                  onPressed: controller.isLoading
                      ? null
                      : () => _confirmReset(context),
                  child: Text(
                    context.l10n.loadReset,
                    textAlign: TextAlign.center,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class CorruptStateView extends StatelessWidget {
  const CorruptStateView({super.key, required this.controller});

  final AppController controller;

  Future<void> _confirmReset(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(context.l10n.loadResetTitle),
        content: Text(context.l10n.loadResetBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(context.l10n.stateCancel),
          ),
          FilledButton(
            key: const ValueKey('confirm-reset-corrupt-button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(context.l10n.loadResetConfirm),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) {
      return;
    }
    try {
      await controller.resetCorruptState();
    } on CredentialException {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(context.l10n.loadResetFailed)));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(CsSpace.screenPadding),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Countersign',
                  style: CsType.label.copyWith(color: colors.secondary),
                ),
                const SizedBox(height: CsSpace.s16),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Icon(
                    Icons.warning_amber_rounded,
                    size: CsSpace.s40,
                    color: colors.text,
                  ),
                ),
                const SizedBox(height: CsSpace.s16),
                Semantics(
                  header: true,
                  child: Text(
                    context.l10n.loadCorruptTitle,
                    style: CsType.reason.copyWith(color: colors.text),
                  ),
                ),
                const SizedBox(height: CsSpace.s12),
                Text(
                  context.l10n.loadCorruptBody,
                  style: CsType.body.copyWith(color: colors.secondary),
                ),
                const SizedBox(height: CsSpace.s24),
                FilledButton(
                  key: const ValueKey('reset-corrupt-button'),
                  onPressed: () => _confirmReset(context),
                  child: Text(
                    context.l10n.loadReset,
                    textAlign: TextAlign.center,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
