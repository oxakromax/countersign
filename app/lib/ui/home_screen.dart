import 'dart:async';

import 'package:flutter/material.dart';

import '../protocol/protocol.dart';
import '../state/app_controller.dart';
import '../text/untrusted.dart';
import 'common.dart';
import 'pair_screen.dart';
import 'request_screen.dart';
import 'settings_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  Timer? _tickTimer;
  Timer? _pollTimer;

  AppController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _tickTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) {
        return;
      }
      controller.expireLocally();
      setState(() {});
    });
    _pollTimer = Timer.periodic(controller.pollInterval, (_) {
      if (!mounted) {
        return;
      }
      unawaited(controller.refresh());
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(controller.refresh());
      }
    });
  }

  @override
  void dispose() {
    _tickTimer?.cancel();
    _pollTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      unawaited(controller.refresh());
      setState(() {});
    }
  }

  Future<void> _openPairing() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => PairScreen(
          controller: controller,
          requiresRepairMessage: controller.requiresRepair
              ? 'La huella de este teléfono cambió. Por seguridad se borraron los '
                    'emparejamientos; vuelve a emparejar tu PC.'
              : null,
        ),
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

  Future<void> _openSettings() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => SettingsScreen(controller: controller),
      ),
    );
    if (mounted) {
      await controller.refresh();
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final now = controller.nowSeconds();
        final visiblePending = controller.pending
            .where(
              (pending) =>
                  now < pending.expiresAt &&
                  !controller.isAnswered(pending.mailbox, pending.id),
            )
            .toList(growable: false);
        return Scaffold(
          appBar: AppBar(
            title: const Text('Inicio'),
            actions: [
              IconButton(
                icon: const Icon(Icons.settings),
                tooltip: 'Ajustes',
                onPressed: _openSettings,
              ),
            ],
          ),
          body: RefreshIndicator(
            onRefresh: controller.refresh,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.all(16),
              children: [
                if (controller.requiresRepair)
                  MessageCard(
                    icon: Icons.warning_amber_rounded,
                    title: 'Vuelve a emparejar',
                    message:
                        'La huella de este teléfono cambió. Por seguridad se '
                        'borraron los emparejamientos; vuelve a emparejar tu PC.',
                    tone: Theme.of(context).colorScheme.error,
                    action: FilledButton.icon(
                      key: const ValueKey('repair-pair-button'),
                      onPressed: _openPairing,
                      icon: const Icon(Icons.qr_code_scanner),
                      label: const Text('Emparejar de nuevo'),
                    ),
                  )
                else if (controller.biometricUnavailable)
                  MessageCard(
                    icon: Icons.fingerprint,
                    title: 'Huella no disponible',
                    message:
                        'Puedes rechazar solicitudes, pero para aprobar '
                        'necesitas configurar una huella en el teléfono.',
                    tone: Theme.of(context).colorScheme.tertiary,
                  ),
                if (controller.offline) ...[
                  const SizedBox(height: 8),
                  const MessageCard(
                    icon: Icons.cloud_off,
                    title: 'Sin conexión',
                    message:
                        'No se pudieron consultar las solicitudes. '
                        'Desliza hacia abajo para reintentar.',
                  ),
                ] else if (controller.hasSyncError) ...[
                  const SizedBox(height: 8),
                  const MessageCard(
                    icon: Icons.error_outline,
                    title: 'No se pudo actualizar',
                    message:
                        'Algunos PCs no respondieron. Desliza hacia abajo '
                        'para reintentar.',
                  ),
                ],
                const SectionTitle('PC emparejados'),
                if (controller.pairings.isEmpty)
                  MessageCard(
                    icon: Icons.computer,
                    title: 'Aún no hay ningún PC emparejado',
                    message:
                        'Escanea el código QR que muestra tu PC para '
                        'empezar a recibir solicitudes.',
                    action: FilledButton.icon(
                      key: const ValueKey('empty-pair-button'),
                      onPressed: _openPairing,
                      icon: const Icon(Icons.qr_code_scanner),
                      label: const Text('Emparejar PC'),
                    ),
                  )
                else ...[
                  for (final pairing in controller.pairings)
                    Card(
                      child: ListTile(
                        leading: const Icon(Icons.computer),
                        title: UntrustedText(pairing.pcName),
                        subtitle: const Text('Emparejado con este teléfono'),
                      ),
                    ),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      onPressed: _openPairing,
                      icon: const Icon(Icons.add),
                      label: const Text('Emparejar otro PC'),
                    ),
                  ),
                ],
                const SectionTitle('Solicitudes pendientes'),
                if (visiblePending.isEmpty)
                  MessageCard(
                    icon: Icons.check_circle_outline,
                    title: 'No hay solicitudes pendientes',
                    message: controller.pairings.isEmpty
                        ? 'Cuando emparejes un PC, aquí aparecerán sus solicitudes.'
                        : 'Las solicitudes nuevas aparecerán aquí automáticamente.',
                  )
                else
                  for (final pending in visiblePending) ...[
                    _PendingCard(
                      pending: pending,
                      nowSeconds: now,
                      onTap: () => _openRequest(pending),
                    ),
                    const SizedBox(height: 8),
                  ],
                const SizedBox(height: 24),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _PendingCard extends StatelessWidget {
  const _PendingCard({
    required this.pending,
    required this.nowSeconds,
    required this.onTap,
  });

  final PendingRequest pending;
  final int nowSeconds;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final payload = pending.payload;
    final remaining = pending.expiresAt - nowSeconds;
    final scheme = Theme.of(context).colorScheme;
    final title = payload.kind == kindSecret
        ? 'Secreto${payload.label.isEmpty ? '' : ': ${escapeUntrusted(payload.label)}'}'
        : 'Aprobación de comando';
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: Theme.of(context).textTheme.titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  Text('Pide: ', style: Theme.of(context).textTheme.labelLarge),
                  UntrustedText(payload.requester),
                  Text(
                    ' · Equipo: ',
                    style: Theme.of(context).textTheme.labelLarge,
                  ),
                  UntrustedText(payload.host),
                ],
              ),
              if (payload.reason.isNotEmpty) ...[
                const SizedBox(height: 4),
                UntrustedText(
                  payload.reason,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ],
              const SizedBox(height: 8),
              Semantics(
                label: 'Tiempo restante: ${spokenRemaining(remaining)}',
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.timer_outlined,
                      size: 18,
                      color: remaining <= 60 ? scheme.error : scheme.primary,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '${formatRemaining(remaining)} restantes',
                      key: ValueKey('countdown-${pending.id}'),
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: remaining <= 60 ? scheme.error : scheme.primary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
