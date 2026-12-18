import 'package:flutter/material.dart';

import '../services/push_service.dart';
import 'common.dart';
import 'theme.dart';

/// Tarjeta que pide permitir los avisos a pantalla completa. Solo aparece
/// cuando el sistema los tiene bloqueados, y se vuelve a revisar al volver
/// a la app (el ajuste se cambia fuera de ella).
class FullScreenNoticeCard extends StatefulWidget {
  const FullScreenNoticeCard({super.key, required this.push});

  final PushService push;

  @override
  State<FullScreenNoticeCard> createState() => _FullScreenNoticeCardState();
}

class _FullScreenNoticeCardState extends State<FullScreenNoticeCard>
    with WidgetsBindingObserver {
  bool _allowed = true;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refresh();
    }
  }

  Future<void> _refresh() async {
    final allowed = await widget.push.fullScreenAllowed();
    if (mounted && allowed != _allowed) {
      setState(() => _allowed = allowed);
    }
  }

  Future<void> _request() async {
    setState(() => _busy = true);
    final allowed = await widget.push.requestFullScreen();
    if (mounted) {
      setState(() {
        _busy = false;
        _allowed = allowed;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_allowed) {
      return const SizedBox.shrink();
    }
    final colors = VbColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: VbSpace.s16),
      child: VbCard(
        key: const ValueKey('full-screen-card'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Avisos a pantalla completa',
              style: VbType.label.copyWith(
                color: colors.text,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: VbSpace.s8),
            Text(
              'Con el celular bloqueado, una solicitud nueva enciende la '
              'pantalla y se abre sola. Android pide que lo permitas aparte.',
              style: VbType.secondary.copyWith(color: colors.secondary),
            ),
            const SizedBox(height: VbSpace.s12),
            FilledButton.tonal(
              onPressed: _busy ? null : _request,
              child: const Text('Permitir'),
            ),
          ],
        ),
      ),
    );
  }
}
