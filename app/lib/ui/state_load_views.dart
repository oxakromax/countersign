import 'package:flutter/material.dart';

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
        title: const Text('¿Borrar todo y empezar de nuevo?'),
        content: const Text(
          'Se borrarán los emparejamientos, las credenciales guardadas y las '
          'llaves de este teléfono. No se puede deshacer.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            key: const ValueKey('confirm-reset-load-button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Borrar todo'),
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
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No se pudo borrar el estado. Inténtalo de nuevo.'),
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = VbColors.of(context);
    final permanent = controller.stateLoadPermanent;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(VbSpace.screenPadding),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Icon(
                  Icons.error_outline,
                  size: VbSpace.s40,
                  color: colors.text,
                ),
                const SizedBox(height: VbSpace.s16),
                Semantics(
                  header: true,
                  child: Text(
                    'No se pudieron leer los datos guardados',
                    style: VbType.reason.copyWith(color: colors.text),
                  ),
                ),
                const SizedBox(height: VbSpace.s12),
                Text(
                  permanent
                      ? 'No se cambió nada en este teléfono. La llave del '
                            'almacén no está o los datos cifrados no se pueden '
                            'abrir. Puedes reintentar o borrar y empezar de '
                            'nuevo.'
                      : 'No se cambió nada en este teléfono. Inténtalo de '
                            'nuevo. Si sigue igual, reinicia el celular.',
                  style: VbType.body.copyWith(color: colors.secondary),
                ),
                const SizedBox(height: VbSpace.s24),
                FilledButton(
                  key: const ValueKey('retry-load-button'),
                  onPressed: controller.isLoading
                      ? null
                      : () => controller.retryLoadState(),
                  child: const Text('Reintentar'),
                ),
                const SizedBox(height: VbSpace.s12),
                OutlinedButton(
                  key: const ValueKey('reset-load-button'),
                  onPressed: controller.isLoading
                      ? null
                      : () => _confirmReset(context),
                  child: const Text('Borrar y empezar de nuevo'),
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
        title: const Text('¿Borrar todo y empezar de nuevo?'),
        content: const Text(
          'Se borrarán los emparejamientos, las credenciales guardadas y las '
          'llaves de este teléfono. No se puede deshacer.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            key: const ValueKey('confirm-reset-corrupt-button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Borrar todo'),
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
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No se pudo borrar el estado. Inténtalo de nuevo.'),
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = VbColors.of(context);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(VbSpace.screenPadding),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Icon(
                  Icons.warning_amber_rounded,
                  size: VbSpace.s40,
                  color: colors.text,
                ),
                const SizedBox(height: VbSpace.s16),
                Semantics(
                  header: true,
                  child: Text(
                    'Los datos guardados están dañados',
                    style: VbType.reason.copyWith(color: colors.text),
                  ),
                ),
                const SizedBox(height: VbSpace.s12),
                Text(
                  'No se pueden leer los emparejamientos ni las credenciales '
                  'guardadas en este teléfono.',
                  style: VbType.body.copyWith(color: colors.secondary),
                ),
                const SizedBox(height: VbSpace.s24),
                FilledButton(
                  key: const ValueKey('reset-corrupt-button'),
                  onPressed: () => _confirmReset(context),
                  child: const Text('Borrar y empezar de nuevo'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
