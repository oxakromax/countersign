import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../protocol/protocol.dart' show inputTypeSecret;
import '../services/connectivity_service.dart';
import '../state/app_controller.dart';
import '../text/untrusted.dart' show escapeUntrustedReason;
import 'common.dart';
import 'full_screen_card.dart';
import 'pair_screen.dart';
import 'request_screen.dart';
import 'state_views.dart';
import 'theme.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.controller,
    this.onOpenPc,
    this.connectivity,
  });

  final AppController controller;
  final VoidCallback? onOpenPc;
  final ConnectivityMonitor? connectivity;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  Timer? _tickTimer;
  Timer? _pollTimer;
  Duration? _scheduledPollInterval;
  StreamSubscription<bool>? _connectivitySubscription;
  bool? _lastConnected;
  bool _appActive = true;

  AppController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    controller.addListener(_handleControllerChanged);
    final connectivity = widget.connectivity ?? createConnectivityMonitor();
    _connectivitySubscription = connectivity.onConnectedChanged.listen(
      _handleConnectivityChanged,
      onError: (Object _) {
        // Sin señal de conectividad seguimos con el respaldo periódico.
      },
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      _syncTimers();
      unawaited(controller.refresh());
    });
  }

  @override
  void dispose() {
    _tickTimer?.cancel();
    _pollTimer?.cancel();
    unawaited(_connectivitySubscription?.cancel());
    controller.removeListener(_handleControllerChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _appActive = true;
        _syncTimers();
        if (mounted) {
          unawaited(
            controller.refresh().whenComplete(controller.resyncNotifications),
          );
          setState(() {});
        }
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        _appActive = false;
        _syncTimers();
    }
  }

  void _handleControllerChanged() {
    _syncTimers();
  }

  void _handleConnectivityChanged(bool connected) {
    final wasConnected = _lastConnected;
    _lastConnected = connected;
    if (connected && wasConnected == false && _appActive && mounted) {
      unawaited(controller.refresh());
    }
  }

  bool _hasVisibleCountdown() {
    final now = controller.nowSeconds();
    for (final pending in controller.pending) {
      if (now >= pending.expiresAt) {
        continue;
      }
      final finalState = controller.finalStateFor(pending.mailbox, pending.id);
      if (finalState != null) {
        continue;
      }
      if (!controller.isAnswered(pending.mailbox, pending.id)) {
        return true;
      }
    }
    return false;
  }

  void _syncTimers() {
    if (!mounted) {
      return;
    }
    if (!_appActive) {
      _pollTimer?.cancel();
      _pollTimer = null;
      _scheduledPollInterval = null;
      _tickTimer?.cancel();
      _tickTimer = null;
      return;
    }
    final interval = controller.effectivePollInterval;
    if (_pollTimer == null || _scheduledPollInterval != interval) {
      _pollTimer?.cancel();
      _scheduledPollInterval = interval;
      _pollTimer = Timer.periodic(interval, (_) {
        if (!mounted || !_appActive) {
          return;
        }
        unawaited(controller.refresh());
      });
    }
    if (_hasVisibleCountdown()) {
      _tickTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) {
          return;
        }
        controller.expireLocally();
        if (mounted) {
          setState(() {});
        }
      });
    } else {
      _tickTimer?.cancel();
      _tickTimer = null;
    }
  }

  Future<void> _openPairing() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => PairScreen(controller: controller),
      ),
    );
    if (mounted) {
      await controller.refresh();
    }
  }

  Future<void> _openRequest(PendingRequest pending) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => RequestScreen(controller: controller, request: pending),
      ),
    );
    if (mounted) {
      await controller.refresh();
    }
  }

  String _countLabel(int count) {
    if (count == 0) {
      return 'Solicitudes';
    }
    return '$count ${count == 1 ? 'solicitud' : 'solicitudes'}';
  }

  String _inputSummary(PendingRequest pending) {
    final payload = pending.payload;
    if (payload.inputs.isEmpty) {
      return payload.command.isEmpty
          ? 'Pide permiso, sin comando'
          : 'Pide permiso';
    }
    final count = payload.inputs.length;
    final allSecret = payload.inputs.every(
      (input) => input.type == inputTypeSecret,
    );
    if (allSecret) {
      return 'Pide $count ${count == 1 ? 'secreto' : 'secretos'}';
    }
    return 'Pide $count ${count == 1 ? 'dato' : 'datos'}';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final colors = CsColors.of(context);
        final now = controller.nowSeconds();
        final visiblePending = controller.pending
            .where((pending) {
              if (now >= pending.expiresAt) {
                return false;
              }
              final finalState = controller.finalStateFor(
                pending.mailbox,
                pending.id,
              );
              if (finalState != null) {
                return finalState == RequestFinalState.unconfirmed;
              }
              return !controller.isAnswered(pending.mailbox, pending.id);
            })
            .toList(growable: false);
        return Scaffold(
          appBar: AppBar(
            title: Text(
              controller.requiresRepair
                  ? 'Solicitudes'
                  : _countLabel(visiblePending.length),
            ),
          ),
          body: controller.requiresRepair
              ? RepairView(controller: controller)
              : Column(
                  children: [
                    if (controller.offline)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(
                          CsSpace.screenPadding,
                          0,
                          CsSpace.screenPadding,
                          CsSpace.s8,
                        ),
                        child: WarningNotice(
                          icon: Icons.cloud_off,
                          message: 'Sin conexión. Reintentando.',
                          rounded: false,
                          liveRegion: true,
                        ),
                      )
                    else if (controller.hasSyncError)
                      const Padding(
                        padding: EdgeInsets.fromLTRB(
                          CsSpace.screenPadding,
                          0,
                          CsSpace.screenPadding,
                          CsSpace.s8,
                        ),
                        child: WarningNotice(
                          icon: Icons.error_outline,
                          message:
                              'Algunos PCs no respondieron. '
                              'Desliza hacia abajo para reintentar.',
                          rounded: false,
                          liveRegion: true,
                        ),
                      ),
                    if (controller.biometricUnavailable)
                      const Padding(
                        padding: EdgeInsets.fromLTRB(
                          CsSpace.screenPadding,
                          0,
                          CsSpace.screenPadding,
                          CsSpace.s8,
                        ),
                        child: WarningNotice(
                          icon: Icons.fingerprint,
                          title: 'Huella no disponible',
                          message:
                              'Puedes rechazar solicitudes, pero para '
                              'aprobar necesitas configurar una huella.',
                        ),
                      ),
                    if (controller.pendingPairings.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(
                          CsSpace.screenPadding,
                          0,
                          CsSpace.screenPadding,
                          CsSpace.s8,
                        ),
                        child: WarningNotice(
                          key: const ValueKey('home-pending-pairing'),
                          icon: Icons.hourglass_top,
                          title: 'Emparejamiento sin confirmar',
                          message:
                              'Con '
                              '${escapeUntrusted(controller.pendingPairings.map((p) => p.pcName).join(', '))} '
                              'falta confirmar el código en el PC. '
                              'Compruébalo o bórralo en la pestaña PC.',
                          action: widget.onOpenPc == null
                              ? null
                              : TextButton(
                                  key: const ValueKey('open-pc-pending'),
                                  onPressed: widget.onOpenPc,
                                  child: const Text('Ir a PC'),
                                ),
                          liveRegion: true,
                        ),
                      ),
                    Expanded(
                      child: RefreshIndicator(
                        onRefresh: controller.refresh,
                        child: ListView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          padding: const EdgeInsets.fromLTRB(
                            CsSpace.screenPadding,
                            CsSpace.s4,
                            CsSpace.screenPadding,
                            CsSpace.s24,
                          ),
                          children: [
                            if (controller.pairings.isNotEmpty)
                              FullScreenNoticeCard(push: controller.push),
                            if (controller.pairings.isEmpty &&
                                controller.pendingPairings.isEmpty)
                              _EmptyHome(
                                icon: Icons.computer,
                                title: 'Empareja tu PC',
                                message:
                                    'Escanea el código QR que muestra tu '
                                    'PC para empezar a recibir solicitudes.',
                                action: FilledButton(
                                  key: const ValueKey('empty-pair-button'),
                                  onPressed: _openPairing,
                                  child: const Text('Emparejar PC'),
                                ),
                              )
                            else if (controller.pairings.isEmpty)
                              _EmptyHome(
                                icon: Icons.hourglass_top,
                                title: 'Emparejamiento sin confirmar',
                                message:
                                    'Todavía no hay un PC emparejado. '
                                    'Comprueba o borra el emparejamiento '
                                    'pendiente en la pestaña PC.',
                                action: widget.onOpenPc == null
                                    ? null
                                    : OutlinedButton(
                                        key: const ValueKey(
                                          'empty-pending-pair-button',
                                        ),
                                        onPressed: widget.onOpenPc,
                                        child: const Text('Revisar en PC'),
                                      ),
                              )
                            else if (visiblePending.isEmpty &&
                                (controller.offline || controller.hasSyncError))
                              _EmptyHome(
                                icon: Icons.cloud_off,
                                title: 'No se pudo comprobar',
                                message:
                                    'No se pudieron consultar las solicitudes. '
                                    'Revisa la conexión y desliza hacia abajo '
                                    'para reintentar.',
                                footer:
                                    'Última conexión: '
                                    '${formatLastConnection(controller.lastConnectedAt, now, context.l10n)}',
                              )
                            else if (visiblePending.isEmpty)
                              _EmptyHome(
                                icon: Icons.check_circle_outline,
                                title: 'Nada por responder',
                                message:
                                    'Cuando un agente en '
                                    '${escapeUntrusted(controller.pairings.map((p) => p.pcName).join(', '))} '
                                    'necesite un dato o un permiso, aparecerá aquí.',
                                footer:
                                    'Última conexión: '
                                    '${formatLastConnection(controller.lastConnectedAt, now, context.l10n)}',
                              )
                            else
                              for (final pending in visiblePending) ...[
                                _PendingCard(
                                  pending: pending,
                                  nowSeconds: now,
                                  summary: _inputSummary(pending),
                                  unconfirmed:
                                      controller.finalStateFor(
                                        pending.mailbox,
                                        pending.id,
                                      ) ==
                                      RequestFinalState.unconfirmed,
                                  onTap: () => _openRequest(pending),
                                ),
                                const SizedBox(height: CsSpace.s12),
                              ],
                            if (controller.pairings.isNotEmpty &&
                                visiblePending.isEmpty) ...[
                              const SizedBox(height: CsSpace.s20),
                              Center(
                                child: Text(
                                  'Desliza hacia abajo para actualizar',
                                  style: CsType.secondary.copyWith(
                                    color: colors.secondary,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
        );
      },
    );
  }
}

class _EmptyHome extends StatelessWidget {
  const _EmptyHome({
    required this.icon,
    required this.title,
    required this.message,
    this.footer,
    this.action,
  });

  final IconData icon;
  final String title;
  final String message;
  final String? footer;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: CsSpace.s8,
        vertical: CsSpace.s32,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: CsSpace.s40, color: colors.text),
          const SizedBox(height: CsSpace.s16),
          Semantics(
            header: true,
            child: Text(
              title,
              style: CsType.reason.copyWith(color: colors.text),
            ),
          ),
          const SizedBox(height: CsSpace.s8),
          Text(message, style: CsType.body.copyWith(color: colors.secondary)),
          if (footer != null) ...[
            const SizedBox(height: CsSpace.s12),
            Text(
              footer!,
              style: CsType.secondary.copyWith(color: colors.secondary),
            ),
          ],
          if (action != null) ...[const SizedBox(height: CsSpace.s20), action!],
        ],
      ),
    );
  }
}

class _PendingCard extends StatelessWidget {
  const _PendingCard({
    required this.pending,
    required this.nowSeconds,
    required this.summary,
    required this.unconfirmed,
    required this.onTap,
  });

  final PendingRequest pending;
  final int nowSeconds;
  final String summary;
  final bool unconfirmed;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final payload = pending.payload;
    final remaining = pending.expiresAt - nowSeconds;
    final command = payload.command.map(escapeUntrusted).join(' ');
    return CsCard(
      onTap: onTap,
      semanticLabel: unconfirmed
          ? 'Solicitud sin confirmar de '
                '${escapeUntrusted(payload.requester)}: '
                '${escapeUntrustedReason(payload.reason)}'
          : 'Abrir solicitud de ${escapeUntrusted(payload.requester)}, '
                'dice ser, desde ${escapeUntrusted(pending.pairing.pcName)}: '
                '${escapeUntrustedReason(payload.reason)}',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: CsSpace.s8,
            runSpacing: CsSpace.s4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: escapeUntrusted(pending.pairing.pcName),
                      style: CsType.secondary.copyWith(
                        color: colors.text,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    TextSpan(
                      text: ' · dice ser ',
                      style: CsType.secondary.copyWith(color: colors.secondary),
                    ),
                    TextSpan(
                      text: escapeUntrusted(payload.requester),
                      style: CsType.secondary.copyWith(
                        color: colors.text,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
              if (unconfirmed)
                Text(
                  'Sin confirmar',
                  key: ValueKey('unconfirmed-${pending.id}'),
                  style: CsType.secondary.copyWith(
                    color: colors.warningText,
                    fontWeight: FontWeight.w700,
                  ),
                )
              else
                Semantics(
                  label:
                      'Tiempo restante: ${spokenRemaining(remaining, context.l10n)}',
                  child: Text(
                    'Vence en ${formatRemaining(remaining)}',
                    key: ValueKey('countdown-${pending.id}'),
                    style: CsType.secondary.copyWith(
                      color: colors.secondary,
                      fontFamily: CsType.mono,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: CsSpace.s4),
          Text(
            payload.reason.isEmpty
                ? '(sin motivo)'
                : escapeUntrustedReason(payload.reason),
            textDirection: TextDirection.ltr,
            style: CsType.cardTitle.copyWith(color: colors.text),
          ),
          if (payload.command.isNotEmpty) ...[
            const SizedBox(height: CsSpace.s4),
            UntrustedText(
              command,
              style: CsType.monoBody.copyWith(color: colors.secondary),
            ),
          ],
          if (payload.host != pending.pairing.pcName) ...[
            const SizedBox(height: CsSpace.s6),
            Text(
              'Dice venir de ${escapeUntrusted(payload.host)}, pero llegó de '
              '${escapeUntrusted(pending.pairing.pcName)}.',
              key: ValueKey('card-host-mismatch-${pending.id}'),
              style: CsType.secondary.copyWith(color: colors.warningText),
            ),
          ],
          const SizedBox(height: CsSpace.s8),
          Text(
            unconfirmed ? 'No sabemos si llegó tu respuesta.' : summary,
            style: CsType.secondary.copyWith(color: colors.secondary),
          ),
        ],
      ),
    );
  }
}
