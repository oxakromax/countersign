import 'package:flutter/material.dart';

import '../state/app_controller.dart';
import 'common.dart';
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
        title: const Text('¿Borrar emparejamientos y credenciales?'),
        content: const Text(
          'Se borrarán los emparejamientos y las credenciales guardadas de '
          'este teléfono para poder crear llaves nuevas. No se puede deshacer.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            key: const ValueKey('confirm-repair-button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Borrar y continuar'),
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
            ? 'No se pudo borrar el estado guardado. No se cambió nada.'
            : 'No se pudieron borrar las llaves del teléfono. Inténtalo de nuevo.';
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
    final colors = VbColors.of(context);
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
                    missingKey
                        ? 'No encontramos la llave de este celular'
                        : 'Cambiaron las huellas de este celular',
                    style: VbType.reason.copyWith(color: colors.text),
                  ),
                ),
                const SizedBox(height: VbSpace.s12),
                Text(
                  missingKey
                      ? 'Android no encontró la llave protegida que usan tus '
                            'PCs emparejados. Antes de borrar nada, reinicia el '
                            'celular y vuelve a intentarlo. Si sigue igual, hay '
                            'que emparejar de nuevo y crear llaves nuevas.'
                      : 'Por seguridad, Android anuló las llaves de la app. '
                            'Para seguir hay que emparejar de nuevo y crear '
                            'llaves nuevas.',
                  style: VbType.body.copyWith(color: colors.secondary),
                ),
                const SizedBox(height: VbSpace.s12),
                Text(
                  active.isEmpty && pending.isEmpty
                      ? 'No hay emparejamientos guardados para borrar.'
                      : 'Al continuar se borrará de este teléfono:',
                  style: VbType.body.copyWith(color: colors.secondary),
                ),
                if (active.isNotEmpty || pending.isNotEmpty) ...[
                  const SizedBox(height: VbSpace.s8),
                  for (final pairing in active)
                    Padding(
                      padding: const EdgeInsets.only(bottom: VbSpace.s4),
                      child: Text(
                        '• ${escapeUntrusted(pairing.pcName)} '
                        '(${pairing.credentials.length} '
                        '${pairing.credentials.length == 1 ? 'credencial' : 'credenciales'})',
                        style: VbType.body.copyWith(color: colors.text),
                      ),
                    ),
                  for (final pairing in pending)
                    Padding(
                      padding: const EdgeInsets.only(bottom: VbSpace.s4),
                      child: Text(
                        '• ${escapeUntrusted(pairing.pcName)} '
                        '(emparejamiento sin confirmar)',
                        style: VbType.body.copyWith(color: colors.text),
                      ),
                    ),
                  const SizedBox(height: VbSpace.s8),
                  Text(
                    active.isEmpty
                        ? 'No hay credenciales guardadas.'
                        : switch (credentials) {
                            0 => 'No hay credenciales guardadas.',
                            1 => 'También se borrará la credencial guardada.',
                            _ =>
                              'También se borrarán las $credentials '
                                  'credenciales guardadas.',
                          },
                    style: VbType.body.copyWith(color: colors.secondary),
                  ),
                ],
                if (!missingKey) ...[
                  const SizedBox(height: VbSpace.s12),
                  Text(
                    'Si no agregaste una huella, revisa los ajustes de Android '
                    'antes de seguir.',
                    style: VbType.body.copyWith(color: colors.secondary),
                  ),
                ],
                if (_error != null) ...[
                  const SizedBox(height: VbSpace.s12),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      _error!,
                      key: const ValueKey('repair-error'),
                      style: VbType.secondary.copyWith(color: colors.bad),
                    ),
                  ),
                ],
                if (widget.showBack) ...[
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
                onPressed: _busy ? null : _confirmAndPair,
                child: const Text('Emparejar de nuevo'),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
