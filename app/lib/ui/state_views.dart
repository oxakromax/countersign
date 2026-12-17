import 'package:flutter/material.dart';

import '../state/app_controller.dart';
import 'pair_screen.dart';
import 'theme.dart';

/// Estados de pantalla completa (aprobada, rechazada, vencida, etc.).
class TerminalStateView extends StatelessWidget {
  const TerminalStateView({
    super.key,
    required this.icon,
    required this.title,
    required this.paragraphs,
    required this.onBack,
    this.backLabel = 'Volver a solicitudes',
  });

  final IconData icon;
  final String title;
  final List<String> paragraphs;
  final VoidCallback onBack;
  final String backLabel;

  @override
  Widget build(BuildContext context) {
    final colors = VbColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(
              horizontal: VbSpace.s28,
              vertical: VbSpace.s16,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: VbSpace.s24),
                Icon(icon, size: VbSpace.s40, color: colors.text),
                const SizedBox(height: VbSpace.s16),
                Semantics(
                  header: true,
                  child: Text(
                    title,
                    style: VbType.reason.copyWith(color: colors.text),
                  ),
                ),
                const SizedBox(height: VbSpace.s12),
                for (final paragraph in paragraphs) ...[
                  Text(
                    paragraph,
                    style: VbType.body.copyWith(color: colors.secondary),
                  ),
                  const SizedBox(height: VbSpace.s12),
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
              child: Text(backLabel),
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
    final colors = VbColors.of(context);
    return Container(
      decoration: BoxDecoration(
        color: colors.background,
        border: Border(top: BorderSide(color: colors.line)),
      ),
      padding: const EdgeInsets.fromLTRB(
        VbSpace.screenPadding,
        VbSpace.s12,
        VbSpace.screenPadding,
        VbSpace.s28,
      ),
      child: SafeArea(top: false, child: child),
    );
  }
}

class RepairView extends StatelessWidget {
  const RepairView({
    super.key,
    required this.controller,
    this.showBack = false,
  });

  final AppController controller;
  final bool showBack;

  Future<void> _openPairing(BuildContext context) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => PairScreen(controller: controller),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = VbColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(
              horizontal: VbSpace.s28,
              vertical: VbSpace.s16,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: VbSpace.s24),
                Icon(
                  Icons.warning_amber_rounded,
                  size: VbSpace.s40,
                  color: colors.text,
                ),
                const SizedBox(height: VbSpace.s16),
                Semantics(
                  header: true,
                  child: Text(
                    'Cambiaron las huellas de este celular',
                    style: VbType.reason.copyWith(color: colors.text),
                  ),
                ),
                const SizedBox(height: VbSpace.s12),
                Text(
                  'Por seguridad, Android anuló las llaves de la app. Tus '
                  'credenciales guardadas ya no se pueden abrir y hay que '
                  'agregarlas de nuevo.',
                  style: VbType.body.copyWith(color: colors.secondary),
                ),
                const SizedBox(height: VbSpace.s12),
                Text(
                  'Si no agregaste una huella, revisa los ajustes de Android '
                  'antes de seguir.',
                  style: VbType.body.copyWith(color: colors.secondary),
                ),
                if (showBack) ...[
                  const SizedBox(height: VbSpace.s20),
                  OutlinedButton(
                    onPressed: () => Navigator.of(context).maybePop(),
                    child: const Text('Volver'),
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
            VbSpace.screenPadding,
            VbSpace.s12,
            VbSpace.screenPadding,
            VbSpace.s28,
          ),
          child: SafeArea(
            top: false,
            child: SizedBox(
              width: double.infinity,
              child: FilledButton(
                key: const ValueKey('repair-pair-button'),
                onPressed: () {
                  _openPairing(context);
                },
                child: const Text('Emparejar de nuevo'),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
