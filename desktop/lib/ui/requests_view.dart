import 'package:flutter/material.dart';

import '../agent/models.dart';
import '../l10n/l10n.dart';
import '../state/csign_controller.dart';
import 'common.dart';
import 'pairing_dialog.dart';
import 'theme.dart';

/// Sección «Solicitudes»: lo que está por responder, lo más reciente arriba.
class RequestsView extends StatelessWidget {
  const RequestsView({super.key, required this.controller});

  final CsignController controller;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    final pending = controller.pendingRequests;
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

class PendingCard extends StatelessWidget {
  const PendingCard({super.key, required this.request, required this.onTap});

  final PendingRequest request;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final remaining = request.expires.difference(csNow()).inSeconds;
    final remainingText = remaining <= 0
        ? context.l10n.homeExpired
        : context.l10n.homeExpiresIn(formatRemaining(remaining));
    return Material(
      color: colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(CsSpace.radiusCard),
        side: BorderSide(color: colors.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey('pending-${request.id}'),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(CsSpace.s16),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    UntrustedText(
                      request.reason,
                      key: ValueKey('pending-reason-${request.id}'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: CsType.cardHeading.copyWith(color: colors.text),
                    ),
                    const SizedBox(height: CsSpace.s4),
                    Text(
                      request.requester.isEmpty
                          ? context.l10n.homeRequestedByUnknown
                          : context.l10n.homeRequestedBy(
                              escapeUntrusted(request.requester),
                            ),
                      style: CsType.secondary.copyWith(color: colors.secondary),
                    ),
                    const SizedBox(height: CsSpace.s4),
                    Text(
                      remainingText,
                      key: ValueKey('pending-time-${request.id}'),
                      style: CsType.countdownFor(colors, remaining),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: CsSpace.s8),
              Icon(Icons.chevron_right, color: colors.secondary),
            ],
          ),
        ),
      ),
    );
  }
}
