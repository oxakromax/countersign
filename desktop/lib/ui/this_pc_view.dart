import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../state/csign_controller.dart';
import 'common.dart';
import 'pairing_dialog.dart';
import 'theme.dart';

/// Sección «Este PC»: estado del agente, del celular y de la bóveda, y lo que
/// se hace con ellos (emparejar, bloquear, olvidar lo recordado).
class ThisPcView extends StatefulWidget {
  const ThisPcView({
    super.key,
    required this.controller,
    required this.onLock,
    required this.onOpenVault,
    required this.onMessage,
  });

  final CsignController controller;
  final Future<void> Function() onLock;
  final VoidCallback onOpenVault;
  final void Function(String text) onMessage;

  @override
  State<ThisPcView> createState() => _ThisPcViewState();
}

class _ThisPcViewState extends State<ThisPcView> {
  bool _forgetting = false;

  CsignController get controller => widget.controller;

  Future<void> _forget() async {
    if (_forgetting) {
      return;
    }
    final l10n = context.l10n;
    setState(() {
      _forgetting = true;
    });
    try {
      await controller.forget();
      widget.onMessage(l10n.homeForgotten);
    } on Object catch (error) {
      widget.onMessage(agentErrorMessage(error, l10n));
    } finally {
      if (mounted) {
        setState(() {
          _forgetting = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    final status = controller.status;
    final online = controller.agentOnline;
    final remembered = controller.remembered;
    final paired = status.paired;
    return ReadingList(
      children: [
        CsCard(
          padding: EdgeInsets.zero,
          child: Column(
            children: [
              _Row(
                icon: Icon(
                  Icons.circle,
                  size: scaledIcon(context, 12),
                  color: online ? colors.primary : colors.bad,
                ),
                title: online ? l10n.homeAgentRunning : l10n.homeAgentStopped,
                titleKey: const ValueKey('agent-status'),
              ),
              if (paired != null) ...[
                Divider(color: colors.line),
                _Row(
                  icon: Icon(
                    Icons.smartphone_outlined,
                    size: scaledIcon(context, 20),
                    color: paired ? colors.primary : colors.secondary,
                  ),
                  title: l10n.thisPcPhoneTitle,
                  detail: paired
                      ? (status.phone.isEmpty
                            ? l10n.homePairedNoPhone
                            : l10n.homePairedWithPhone(
                                escapeUntrusted(status.phone),
                              ))
                      : l10n.thisPcNoPhone,
                  detailKey: paired
                      ? const ValueKey('paired-status')
                      : const ValueKey('no-phone-status'),
                  extra: paired
                      ? null
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              l10n.pairingInstallHint,
                              style: CsType.secondary.copyWith(
                                color: colors.secondary,
                              ),
                            ),
                            SelectableText(
                              installPage,
                              key: const ValueKey('install-page'),
                              style: CsType.monoSmall.copyWith(
                                color: colors.text,
                              ),
                            ),
                          ],
                        ),
                  trailing: paired || !online
                      ? null
                      : OutlinedButton(
                          key: const ValueKey('pair-open'),
                          onPressed: () =>
                              showPairingDialog(context, controller),
                          child: Text(l10n.thisPcPairButton),
                        ),
                ),
              ],
              Divider(color: colors.line),
              _Row(
                icon: Icon(
                  controller.vaultOpen
                      ? Icons.lock_open_outlined
                      : Icons.lock_outline,
                  size: scaledIcon(context, 20),
                  color: controller.vaultOpen
                      ? colors.primary
                      : colors.secondary,
                ),
                title: controller.vaultOpen
                    ? l10n.homeVaultOpenStatus
                    : l10n.homeVaultClosedStatus,
                titleKey: const ValueKey('vault-status'),
                trailing: controller.vaultOpen
                    ? OutlinedButton.icon(
                        key: const ValueKey('lock-button'),
                        onPressed: widget.onLock,
                        icon: const Icon(Icons.lock_outline),
                        label: Text(l10n.homeLockVault),
                      )
                    : OutlinedButton(
                        key: const ValueKey('open-vault-button'),
                        onPressed: widget.onOpenVault,
                        child: Text(l10n.homeUnlockButton),
                      ),
              ),
              Divider(color: colors.line),
              _Row(
                icon: Icon(
                  Icons.history_toggle_off,
                  size: scaledIcon(context, 20),
                  color: colors.secondary,
                ),
                title: l10n.homeRememberedStatus(remembered),
                titleKey: const ValueKey('remembered-status'),
                trailing: PopupMenuButton<String>(
                  key: const ValueKey('remembered-menu'),
                  tooltip: l10n.thisPcMoreTooltip,
                  icon: const Icon(Icons.more_vert),
                  onSelected: (_) => _forget(),
                  itemBuilder: (context) => [
                    PopupMenuItem<String>(
                      key: const ValueKey('forget-button'),
                      value: 'forget',
                      enabled: online && remembered > 0 && !_forgetting,
                      child: Text(
                        _forgetting
                            ? l10n.homeForgetting
                            : l10n.homeForgetRemembered,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({
    required this.icon,
    required this.title,
    this.titleKey,
    this.detail,
    this.detailKey,
    this.extra,
    this.trailing,
  });

  final Widget icon;
  final String title;
  final Key? titleKey;
  final String? detail;
  final Key? detailKey;
  final Widget? extra;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          key: titleKey,
          style: CsType.rowTitle.copyWith(color: colors.text),
        ),
        if (detail != null)
          Text(
            detail!,
            key: detailKey,
            style: CsType.secondary.copyWith(color: colors.secondary),
          ),
        if (extra != null) ...[const SizedBox(height: CsSpace.s4), extra!],
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        // Con poco ancho o texto grande, el botón baja bajo el texto.
        final scale = MediaQuery.textScalerOf(context).scale(1);
        final stacked = trailing != null && constraints.maxWidth < 440 * scale;
        return Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: CsSpace.s16,
            vertical: CsSpace.s12,
          ),
          child: stacked
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(width: 24, child: Center(child: icon)),
                        const SizedBox(width: CsSpace.s12),
                        Expanded(child: text),
                      ],
                    ),
                    Padding(
                      padding: const EdgeInsets.only(
                        left: 24 + CsSpace.s12,
                        top: CsSpace.s8,
                      ),
                      child: trailing,
                    ),
                  ],
                )
              : Row(
                  children: [
                    SizedBox(width: 24, child: Center(child: icon)),
                    const SizedBox(width: CsSpace.s12),
                    Expanded(child: text),
                    if (trailing != null) ...[
                      const SizedBox(width: CsSpace.s12),
                      trailing!,
                    ],
                  ],
                ),
        );
      },
    );
  }
}
