import 'package:flutter/material.dart';

import '../agent/models.dart';
import '../l10n/l10n.dart';
import '../state/csign_controller.dart';
import 'common.dart';
import 'pairing_dialog.dart';
import 'request_screen.dart';
import 'theme.dart';

/// Sección «Solicitudes»: lo que está por responder, lo más reciente arriba.
class RequestsView extends StatelessWidget {
  const RequestsView({
    super.key,
    required this.controller,
    this.wide = false,
    this.detailKey,
  });

  final CsignController controller;

  /// Con ancho suficiente: lista a la izquierda y la solicitud elegida a la
  /// derecha. Elegir una fila solo la muestra; nunca la aprueba.
  final bool wide;

  /// Para que la ventana alcance al detalle con los atajos de teclado.
  final GlobalKey<RequestScreenState>? detailKey;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    final pending = controller.pendingRequests;
    final active = controller.activeRequest;
    if (wide && (pending.isNotEmpty || active != null)) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: CsSpace.masterWidth,
            child: _masterList(context, pending, active?.id),
          ),
          VerticalDivider(width: 1, color: colors.line),
          Expanded(
            child: active == null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(CsSpace.screenPadding),
                      child: EmptyState(
                        icon: Icons.touch_app_outlined,
                        title: l10n.requestsChoose,
                        titleKey: const ValueKey('choose-request'),
                        detail: l10n.requestsChooseDetail,
                      ),
                    ),
                  )
                : RequestScreen(
                    key: detailKey ?? ValueKey('request-${active.id}'),
                    controller: controller,
                    request: active,
                    embedded: true,
                  ),
          ),
        ],
      );
    }
    if (pending.isEmpty) {
      final unpaired =
          controller.agentOnline && controller.status.paired == false;
      return ReadingList(
        children: [
          EmptyState(
            icon: Icons.inbox_outlined,
            title: l10n.homeNoPending,
            titleKey: const ValueKey('no-pending'),
            detail: l10n.requestsEmptyDetail,
            action: unpaired
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.requestsPairInvite,
                        style: CsType.secondary.copyWith(
                          color: colors.secondary,
                        ),
                      ),
                      const SizedBox(height: CsSpace.s12),
                      OutlinedButton(
                        key: const ValueKey('pair-open-empty'),
                        onPressed: () => showPairingDialog(context, controller),
                        child: Text(l10n.thisPcPairButton),
                      ),
                    ],
                  )
                : null,
          ),
        ],
      );
    }
    return ReadingList(
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: CsSpace.s8),
          child: Text(
            l10n.requestsPendingCount(pending.length),
            style: CsType.sectionTitle.copyWith(color: colors.secondary),
          ),
        ),
        for (final request in pending)
          Padding(
            padding: const EdgeInsets.only(bottom: CsSpace.s10),
            child: PendingCard(
              request: request,
              onTap: () => controller.openRequest(request.id),
            ),
          ),
      ],
    );
  }
}

extension on RequestsView {
  Widget _masterList(
    BuildContext context,
    List<PendingRequest> pending,
    String? selectedId,
  ) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        CsSpace.s16,
        CsSpace.s8,
        CsSpace.s16,
        CsSpace.s24,
      ),
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: CsSpace.s8),
          child: Text(
            pending.isEmpty
                ? l10n.homeNoPending
                : l10n.requestsPendingCount(pending.length),
            style: CsType.sectionTitle.copyWith(color: colors.secondary),
          ),
        ),
        for (final request in pending)
          Padding(
            padding: const EdgeInsets.only(bottom: CsSpace.s8),
            child: PendingCard(
              request: request,
              selected: request.id == selectedId,
              showChevron: false,
              onTap: () => controller.openRequest(request.id),
            ),
          ),
      ],
    );
  }
}

class PendingCard extends StatelessWidget {
  const PendingCard({
    super.key,
    required this.request,
    required this.onTap,
    this.selected = false,
    this.showChevron = true,
  });

  final PendingRequest request;
  final VoidCallback onTap;

  /// La fila que se ve en el detalle (maestro-detalle): va en `selection`.
  final bool selected;

  /// El chevron, igual en todas las filas; en maestro-detalle no se pone.
  final bool showChevron;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    final remaining = request.expires.difference(csNow()).inSeconds;
    final remainingText = remaining <= 0
        ? l10n.homeExpired
        : l10n.homeExpiresIn(formatRemaining(remaining));
    final requester = request.requester.isEmpty
        ? l10n.requestUnnamed
        : escapeUntrusted(request.requester);
    final meta = request.inputs.isEmpty
        ? requester
        : '$requester · ${l10n.requestsAsksInputs(request.inputs.length)}';
    final command = request.command.map(escapeUntrusted).join(' ');
    return Material(
      color: selected ? colors.selection : colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(CsSpace.radiusCard),
        side: BorderSide(color: selected ? colors.primary : colors.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey('pending-${request.id}'),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(CsSpace.s16),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _MetaLine(
                      meta: meta,
                      time: remainingText,
                      timeKey: ValueKey('pending-time-${request.id}'),
                      metaStyle: CsType.secondary.copyWith(
                        color: colors.secondary,
                      ),
                      timeStyle: CsType.countdownFor(colors, remaining),
                    ),
                    const SizedBox(height: CsSpace.s4),
                    UntrustedText(
                      request.reason,
                      key: ValueKey('pending-reason-${request.id}'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: CsType.cardHeading.copyWith(color: colors.text),
                    ),
                    const SizedBox(height: CsSpace.s6),
                    if (request.command.isEmpty)
                      Text(
                        l10n.requestsAsksPermission,
                        style: CsType.secondary.copyWith(
                          color: colors.secondary,
                        ),
                      )
                    else
                      Text(
                        command,
                        key: ValueKey('pending-command-${request.id}'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: CsType.monoSmall.copyWith(
                          color: colors.secondary,
                        ),
                      ),
                  ],
                ),
              ),
              if (showChevron) ...[
                const SizedBox(width: CsSpace.s8),
                Icon(Icons.chevron_right, color: colors.secondary),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Nombre a la izquierda y cuenta regresiva a la derecha; si no caben en una
/// línea, la cuenta baja a la suya.
class _MetaLine extends StatelessWidget {
  const _MetaLine({
    required this.meta,
    required this.time,
    required this.timeKey,
    required this.metaStyle,
    required this.timeStyle,
  });

  final String meta;
  final String time;
  final Key timeKey;
  final TextStyle metaStyle;
  final TextStyle timeStyle;

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    double measure(String text, TextStyle style) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: direction,
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      final width = painter.width;
      painter.dispose();
      return width;
    }

    final timeText = Text(time, key: timeKey, style: timeStyle);
    return LayoutBuilder(
      builder: (context, constraints) {
        // El nombre puede recortarse, pero no más de la mitad de la línea.
        final needed =
            measure(meta, metaStyle).clamp(0, constraints.maxWidth / 2) +
            CsSpace.s8 +
            measure(time, timeStyle);
        final fits = needed <= constraints.maxWidth;
        final metaText = Text(
          meta,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: metaStyle,
        );
        if (!fits) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [metaText, timeText],
          );
        }
        return Row(
          children: [
            Expanded(child: metaText),
            const SizedBox(width: CsSpace.s8),
            timeText,
          ],
        );
      },
    );
  }
}
