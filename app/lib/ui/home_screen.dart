import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../protocol/protocol.dart' show inputTypeSecret;
import '../services/connectivity_service.dart';
import '../state/app_controller.dart';
import '../state/update_controller.dart';
import '../text/untrusted.dart' show escapeUntrustedReason;
import 'common.dart';
import 'full_screen_card.dart';
import 'pair_screen.dart';
import 'request_screen.dart';
import 'state_views.dart';
import 'update_widgets.dart';
import 'theme.dart';
import 'vault_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.controller,
    this.updates,
    this.onOpenPc,
    this.connectivity,
  });

  final AppController controller;
  final UpdateController? updates;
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

  String _inputSummary(AppLocalizations l10n, PendingRequest pending) {
    final payload = pending.payload;
    if (payload.inputs.isEmpty) {
      return payload.command.isEmpty
          ? l10n.homeAskPermissionNoCommand
          : l10n.homeAskPermission;
    }
    final count = payload.inputs.length;
    final allSecret = payload.inputs.every(
      (input) => input.type == inputTypeSecret,
    );
    if (allSecret) {
      return l10n.homeAskSecrets(count);
    }
    return l10n.homeAskData(count);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final colors = CsColors.of(context);
        final l10n = context.l10n;
        final now = controller.nowSeconds();
        final visiblePending = controller.visiblePending;
        final vaultNews = controller.vaultNews;
        return Scaffold(
          appBar: AppBar(
            title: Text(l10n.homeRequestsTitle),
            actions: [
              if (!controller.requiresRepair)
                CsIconButton(
                  key: const ValueKey('home-refresh'),
                  icon: Icons.refresh,
                  label: l10n.homeRefresh,
                  onPressed: () => unawaited(controller.refresh()),
                ),
              const SizedBox(width: CsSpace.s8),
            ],
          ),
          body: controller.requiresRepair
              ? RepairView(controller: controller)
              : Column(
                  children: [
                    if (controller.offline)
                      WarningNotice(
                        icon: Icons.cloud_off,
                        message: l10n.homeOfflineRetrying,
                        fullBleed: true,
                        liveRegion: true,
                      )
                    else if (controller.hasSyncError)
                      WarningNotice(
                        icon: Icons.error_outline,
                        message: l10n.homeSyncError,
                        fullBleed: true,
                        liveRegion: true,
                      ),
                    Expanded(
                      child: RefreshIndicator(
                        onRefresh: controller.refresh,
                        child: ListView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          padding: const EdgeInsets.fromLTRB(
                            CsSpace.screenPadding,
                            CsSpace.s8,
                            CsSpace.screenPadding,
                            CsSpace.s24,
                          ),
                          children: [
                            if (controller.pairings.isEmpty &&
                                controller.pendingPairings.isEmpty)
                              _EmptyHome(
                                icon: Icons.computer,
                                title: l10n.homePairYourPc,
                                message: l10n.homePairYourPcMessage,
                                action: FilledButton(
                                  key: const ValueKey('empty-pair-button'),
                                  onPressed: _openPairing,
                                  child: Text(l10n.homePairPcButton),
                                ),
                              )
                            else if (controller.pairings.isEmpty)
                              _EmptyHome(
                                icon: Icons.hourglass_top,
                                title: l10n.homePendingPairingTitle,
                                message: l10n.homePendingPairingEmptyMessage,
                                action: widget.onOpenPc == null
                                    ? null
                                    : OutlinedButton(
                                        key: const ValueKey(
                                          'empty-pending-pair-button',
                                        ),
                                        onPressed: widget.onOpenPc,
                                        child: Text(l10n.homeReviewInPc),
                                      ),
                              )
                            else if (visiblePending.isEmpty &&
                                (controller.offline || controller.hasSyncError))
                              _EmptyHome(
                                icon: Icons.cloud_off,
                                title: l10n.homeCheckFailedTitle,
                                message: l10n.homeCheckFailedMessage,
                              )
                            else if (visiblePending.isEmpty)
                              _EmptyHome(
                                icon: Icons.check_circle_outline,
                                title: l10n.homeNothingToAnswerTitle,
                                message: l10n.homeNothingToAnswerMessage(
                                  escapeUntrusted(
                                    controller.pairings
                                        .map((p) => p.pcName)
                                        .join(', '),
                                  ),
                                ),
                              )
                            else ...[
                              CsSectionLabel(
                                l10n.homePendingCount(visiblePending.length),
                              ),
                              for (final pending in visiblePending) ...[
                                _PendingCard(
                                  pending: pending,
                                  nowSeconds: now,
                                  summary: _inputSummary(l10n, pending),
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
                            ],
                            if (controller.biometricUnavailable)
                              Padding(
                                padding: const EdgeInsets.only(
                                  bottom: CsSpace.s12,
                                ),
                                child: WarningNotice(
                                  icon: Icons.fingerprint,
                                  title: l10n.homeFingerprintUnavailableTitle,
                                  message:
                                      l10n.homeFingerprintUnavailableMessage,
                                ),
                              ),
                            if (controller.pendingPairings.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(
                                  bottom: CsSpace.s12,
                                ),
                                child: WarningNotice(
                                  key: const ValueKey('home-pending-pairing'),
                                  icon: Icons.hourglass_top,
                                  title: l10n.homePendingPairingTitle,
                                  message: l10n.homePendingPairingMessage(
                                    escapeUntrusted(
                                      controller.pendingPairings
                                          .map((p) => p.pcName)
                                          .join(', '),
                                    ),
                                  ),
                                  action: widget.onOpenPc == null
                                      ? null
                                      : TextButton(
                                          key: const ValueKey(
                                            'open-pc-pending',
                                          ),
                                          onPressed: widget.onOpenPc,
                                          child: Text(l10n.homeGoToPc),
                                        ),
                                  liveRegion: true,
                                ),
                              ),
                            if (widget.updates != null)
                              UpdateBanner(updates: widget.updates!),
                            for (final news in vaultNews)
                              VaultCard(
                                controller: controller,
                                pairing: news.pairing,
                              ),
                            if (controller.pairings.isNotEmpty)
                              FullScreenNoticeCard(push: controller.push),
                            if (controller.pairings.isNotEmpty) ...[
                              const SizedBox(height: CsSpace.s8),
                              Text(
                                l10n.homeLastConnection(
                                  formatLastConnection(
                                    controller.lastConnectedAt,
                                    now,
                                    l10n,
                                  ),
                                ),
                                key: const ValueKey('home-last-connection'),
                                style: CsType.secondary.copyWith(
                                  color: colors.secondary,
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
    this.action,
  });

  final IconData icon;
  final String title;
  final String message;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: CsSpace.s32),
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
    final l10n = context.l10n;
    final payload = pending.payload;
    final remaining = pending.expiresAt - nowSeconds;
    final command = payload.command.map(escapeUntrusted).join(' ');
    final pcName = escapeUntrusted(pending.pairing.pcName);
    final requester = escapeUntrusted(payload.requester);
    final largeText = MediaQuery.textScalerOf(context).scale(14) > 18;
    final who = Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: pcName,
            style: CsType.label.copyWith(color: colors.text),
          ),
          TextSpan(
            text: ' · ${l10n.requestClaimsToBe} ',
            style: CsType.secondary.copyWith(color: colors.secondary),
          ),
          TextSpan(
            text: requester,
            style: CsType.label.copyWith(color: colors.text),
          ),
        ],
      ),
    );
    final Widget timer = unconfirmed
        ? Text(
            l10n.homeUnconfirmed,
            key: ValueKey('unconfirmed-${pending.id}'),
            style: CsType.sectionTitle.copyWith(color: colors.warningText),
          )
        : Semantics(
            label: l10n.homeTimeRemainingSemantic(
              spokenRemaining(remaining, l10n),
            ),
            child: ExcludeSemantics(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.schedule,
                    size: 16,
                    color: remaining < 60 ? colors.bad : colors.secondary,
                  ),
                  const SizedBox(width: CsSpace.s4),
                  Flexible(
                    child: Text(
                      l10n.homeExpiresIn(formatRemaining(remaining)),
                      key: ValueKey('countdown-${pending.id}'),
                      style: CsType.countdownFor(colors, remaining),
                    ),
                  ),
                ],
              ),
            ),
          );
    return CsCard(
      onTap: onTap,
      semanticLabel: unconfirmed
          ? l10n.homeUnconfirmedRequestSemantic(
              requester,
              escapeUntrustedReason(payload.reason),
            )
          : l10n.homeOpenRequestSemantic(
              requester,
              pcName,
              escapeUntrustedReason(payload.reason),
            ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (largeText) ...[
                  who,
                  const SizedBox(height: CsSpace.s4),
                  timer,
                ] else
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(child: who),
                      const SizedBox(width: CsSpace.s8),
                      timer,
                    ],
                  ),
                const SizedBox(height: CsSpace.s8),
                Text(
                  payload.reason.isEmpty
                      ? l10n.homeNoReason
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
                    l10n.homeHostMismatch(
                      escapeUntrusted(payload.host),
                      pcName,
                    ),
                    key: ValueKey('card-host-mismatch-${pending.id}'),
                    style: CsType.secondary.copyWith(color: colors.warningText),
                  ),
                ],
                const SizedBox(height: CsSpace.s8),
                Text(
                  unconfirmed ? l10n.homeResponseUncertain : summary,
                  style: CsType.secondary.copyWith(color: colors.secondary),
                ),
              ],
            ),
          ),
          const SizedBox(width: CsSpace.s8),
          ExcludeSemantics(
            child: Icon(Icons.chevron_right, color: colors.secondary),
          ),
        ],
      ),
    );
  }
}
