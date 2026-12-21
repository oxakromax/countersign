import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../services/push_service.dart';
import 'common.dart';
import 'theme.dart';

/// Pide permitir los avisos a pantalla completa. Por defecto es una tarjeta que
/// solo aparece cuando el sistema los tiene bloqueados; con [alwaysVisible]
/// es una fila fija (la de Ajustes) que dice si están permitidos. Se vuelve a
/// revisar al volver a la app (el ajuste se cambia fuera de ella).
class FullScreenNoticeCard extends StatefulWidget {
  const FullScreenNoticeCard({
    super.key,
    required this.push,
    this.alwaysVisible = false,
  });

  final PushService push;
  final bool alwaysVisible;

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
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    if (widget.alwaysVisible) {
      return CsCard(
        key: const ValueKey('full-screen-row'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.fullScreenNotificationsTitle,
              style: CsType.rowTitle.copyWith(color: colors.text),
            ),
            const SizedBox(height: CsSpace.s4),
            Text(
              _allowed
                  ? l10n.fullScreenStatusAllowed
                  : l10n.fullScreenNotificationsMessage,
              key: const ValueKey('full-screen-status'),
              style: CsType.secondary.copyWith(color: colors.secondary),
            ),
            if (!_allowed) ...[
              const SizedBox(height: CsSpace.s12),
              OutlinedButton(
                key: const ValueKey('full-screen-allow'),
                onPressed: _busy ? null : _request,
                child: Text(l10n.fullScreenAllowButton),
              ),
            ],
          ],
        ),
      );
    }
    if (_allowed) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: CsSpace.s16),
      child: CsCard(
        key: const ValueKey('full-screen-card'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.fullScreenNotificationsTitle,
              style: CsType.sectionTitle.copyWith(color: colors.text),
            ),
            const SizedBox(height: CsSpace.s8),
            Text(
              l10n.fullScreenNotificationsMessage,
              style: CsType.secondary.copyWith(color: colors.secondary),
            ),
            const SizedBox(height: CsSpace.s12),
            OutlinedButton(
              key: const ValueKey('full-screen-allow'),
              onPressed: _busy ? null : _request,
              child: Text(l10n.fullScreenAllowButton),
            ),
          ],
        ),
      ),
    );
  }
}
