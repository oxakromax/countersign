import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../protocol/protocol.dart' show inputTypeText;
import '../state/app_controller.dart';
import '../state/stored_state.dart';
import 'common.dart';
import 'credential_actions.dart';
import 'state_views.dart';
import 'theme.dart';

class _RuleDuration {
  const _RuleDuration(this.seconds);

  final int? seconds;
}

const List<_RuleDuration> _ruleDurations = <_RuleDuration>[
  _RuleDuration(3600),
  _RuleDuration(28800),
  _RuleDuration(86400),
  _RuleDuration(604800),
  _RuleDuration(null),
];

String _ruleDurationLabel(AppLocalizations l10n, _RuleDuration duration) {
  return switch (duration.seconds) {
    3600 => l10n.credentialDetailDuration1h,
    28800 => l10n.credentialDetailDuration8h,
    86400 => l10n.credentialDetailDuration24h,
    604800 => l10n.credentialDetailDuration7Days,
    _ => l10n.credentialDetailDurationForever,
  };
}

String _formatRuleRemaining(AppLocalizations l10n, int seconds) {
  if (seconds <= 0) {
    return l10n.credentialDetailRemainingLessThanMinute;
  }
  final days = seconds ~/ 86400;
  final hours = (seconds % 86400) ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  if (days > 0) {
    return l10n.credentialDetailRemainingDays(days);
  }
  if (hours > 0) {
    if (minutes > 0) {
      return l10n.credentialDetailRemainingHoursMinutes(hours, minutes);
    }
    return l10n.credentialDetailRemainingHours(hours);
  }
  if (minutes > 0) {
    return l10n.credentialDetailRemainingMinutes(minutes);
  }
  return l10n.credentialDetailRemainingLessThanMinute;
}

enum _DetailAction { rename, replace, delete }

class CredentialDetailScreen extends StatefulWidget {
  const CredentialDetailScreen({
    super.key,
    required this.controller,
    required this.mailbox,
    required this.credentialName,
  });

  final AppController controller;
  final String mailbox;
  final String credentialName;

  @override
  State<CredentialDetailScreen> createState() => _CredentialDetailScreenState();
}

class _CredentialDetailScreenState extends State<CredentialDetailScreen> {
  int _selectedDuration = 0;
  bool _busy = false;
  String? _error;

  /// Nombre actual: cambia si se renombra desde el menú.
  late String _name = widget.credentialName;

  /// Mientras el diálogo de renombrar está abierto, el nombre viejo deja de
  /// existir antes de que esta pantalla conozca el nuevo.
  bool _renaming = false;

  AppController get controller => widget.controller;

  Future<void> _enable() async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await controller.enableAutoRule(
        mailbox: widget.mailbox,
        name: _name,
        durationSeconds: _ruleDurations[_selectedDuration].seconds,
      );
      if (!mounted) {
        return;
      }
      final seconds = _ruleDurations[_selectedDuration].seconds;
      final ready =
          controller
              .pairingForMailbox(widget.mailbox)
              ?.activeDeliveredAutoKey !=
          null;
      final l10n = context.l10n;
      final name = _name;
      final String message;
      if (seconds == null) {
        message = ready
            ? l10n.credentialDetailAutoEnabledForever(name)
            : l10n.credentialDetailAutoEnabledForeverPending(name);
      } else {
        final moment = context.formatMoment(
          DateTime.now().add(Duration(seconds: seconds)),
        );
        message = ready
            ? l10n.credentialDetailAutoEnabledUntil(name, moment)
            : l10n.credentialDetailAutoEnabledUntilPending(name, moment);
      }
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(
          SnackBar(
            content: Text(message),
            duration: const Duration(seconds: 6),
          ),
        );
      Navigator.of(context).maybePop();
    } on CredentialException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = credentialErrorMessage(context.l10n, error.code);
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = credentialErrorMessage(context.l10n, 'error');
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Future<void> _remove() async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await controller.removeAutoRule(mailbox: widget.mailbox, name: _name);
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(
          SnackBar(
            content: Text(context.l10n.credentialDetailRuleRemoved(_name)),
          ),
        );
      Navigator.of(context).maybePop();
    } on CredentialException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = credentialErrorMessage(context.l10n, error.code);
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = credentialErrorMessage(context.l10n, 'error');
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Future<void> _share() async {
    final pairing = controller.pairingForMailbox(widget.mailbox);
    if (_busy || pairing == null) {
      return;
    }
    setState(() => _busy = true);
    final done = await runCredentialAction(
      context,
      () =>
          controller.shareCredentials(mailbox: widget.mailbox, names: {_name}),
    );
    if (!mounted) {
      return;
    }
    setState(() => _busy = false);
    if (done) {
      showMessage(
        context,
        context.l10n.credentialDetailShared(
          escapeUntrusted(_name),
          escapeUntrusted(pairing.pcName),
        ),
      );
    }
  }

  Future<void> _unshare(StoredPairing pairing) async {
    final l10n = context.l10n;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(
          l10n.credentialDetailUnshareTitle(escapeUntrusted(pairing.pcName)),
        ),
        content: Text(l10n.credentialDetailUnshareMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.credentialsCancel),
          ),
          FilledButton(
            key: const ValueKey('confirm-unshare'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.credentialDetailUnshare),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || _busy) {
      return;
    }
    setState(() => _busy = true);
    await runCredentialAction(
      context,
      () => controller.unshareCredential(mailbox: widget.mailbox, name: _name),
    );
    if (mounted) {
      setState(() => _busy = false);
    }
  }

  Future<void> _menuAction(
    _DetailAction action,
    StoredPairing pairing,
    StoredCredential credential,
  ) async {
    if (_busy) {
      return;
    }
    final entry = CredentialEntry(pairing: pairing, credential: credential);
    switch (action) {
      case _DetailAction.rename:
        setState(() => _renaming = true);
        final newName = await showRenameCredential(context, controller, entry);
        if (mounted) {
          setState(() {
            _renaming = false;
            if (newName != null) {
              _name = newName;
            }
          });
        }
      case _DetailAction.replace:
        await showReplaceCredential(context, controller, entry);
      case _DetailAction.delete:
        final deleted = await confirmDeleteCredentials(context, controller, [
          entry,
        ]);
        if (deleted && mounted) {
          await Navigator.of(context).maybePop();
        }
    }
  }

  List<Widget> _shareSection(
    BuildContext context,
    StoredPairing pairing,
    StoredCredential credential,
  ) {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    final pc = escapeUntrusted(pairing.pcName);
    final active = pairing.sync.active;
    return [
      SwitchListTile(
        key: const ValueKey('share-switch'),
        contentPadding: EdgeInsets.zero,
        value: credential.isShared,
        onChanged: _busy || !active
            ? null
            : (value) => value ? _share() : _unshare(pairing),
        title: Text(
          l10n.credentialDetailShare,
          style: CsType.cardHeading.copyWith(color: colors.text),
        ),
        subtitle: Text(
          active
              ? l10n.credentialDetailShareHint(pc)
              : l10n.credentialDetailShareInactive(pc),
          style: CsType.secondary.copyWith(color: colors.secondary),
        ),
      ),
      if (credential.share == CredentialShare.outdated) ...[
        const SizedBox(height: CsSpace.s8),
        WarningNotice(
          icon: Icons.sync_problem,
          message: l10n.credentialDetailShareOutdated(pc),
          action: FilledButton.icon(
            key: const ValueKey('share-update'),
            onPressed: _busy ? null : _share,
            icon: const Icon(Icons.fingerprint),
            label: Text(l10n.credentialDetailShareUpdate),
          ),
        ),
      ],
    ];
  }

  String _expiryText(AutoRule rule, int now) {
    final l10n = context.l10n;
    final expiresAt = rule.expiresAt;
    if (expiresAt == null) {
      return l10n.credentialDetailExpiresNever;
    }
    final remaining = expiresAt - now;
    if (remaining <= 0) {
      return l10n.credentialDetailExpired;
    }
    final moment = context.formatMoment(
      DateTime.fromMillisecondsSinceEpoch(expiresAt * 1000),
    );
    return l10n.credentialDetailExpiresAtMoment(
      moment,
      _formatRuleRemaining(l10n, remaining),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final colors = CsColors.of(context);
        final l10n = context.l10n;
        final pairing = controller.pairingForMailbox(widget.mailbox);
        final credential = pairing?.credentialByName(_name);
        if (controller.requiresRepair) {
          return Scaffold(
            appBar: AppBar(title: Text(l10n.credentialDetailTitle)),
            body: RepairView(controller: controller),
          );
        }
        if (_renaming && (pairing == null || credential == null)) {
          return Scaffold(
            appBar: AppBar(title: Text(l10n.credentialDetailTitle)),
          );
        }
        if (pairing == null || credential == null) {
          return Scaffold(
            appBar: AppBar(title: Text(l10n.credentialDetailTitle)),
            body: Center(
              child: Padding(
                padding: const EdgeInsets.all(CsSpace.screenPadding),
                child: Text(
                  l10n.credentialDetailNotFound,
                  style: CsType.body.copyWith(color: colors.secondary),
                ),
              ),
            ),
          );
        }
        final now = controller.nowSeconds();
        final rule = credential.autoRule;
        final active = rule != null && rule.isActiveAt(now);
        return Scaffold(
          appBar: AppBar(
            title: Text(l10n.credentialDetailTitle),
            actions: [
              PopupMenuButton<_DetailAction>(
                key: const ValueKey('credential-detail-menu'),
                tooltip: l10n.credentialsOptionsFor(escapeUntrusted(_name)),
                icon: const Icon(Icons.more_vert),
                iconSize: CsSpace.iconSize,
                style: IconButton.styleFrom(
                  minimumSize: const Size.square(CsSpace.iconTarget),
                ),
                color: colors.surface,
                surfaceTintColor: Colors.transparent,
                onSelected: (action) =>
                    unawaited(_menuAction(action, pairing, credential)),
                itemBuilder: (context) => [
                  PopupMenuItem(
                    key: const ValueKey('detail-rename'),
                    value: _DetailAction.rename,
                    height: CsSpace.optionMinHeight,
                    child: Text(l10n.credentialsRename),
                  ),
                  PopupMenuItem(
                    key: const ValueKey('detail-replace'),
                    value: _DetailAction.replace,
                    height: CsSpace.optionMinHeight,
                    child: Text(l10n.credentialsReplaceValue),
                  ),
                  PopupMenuItem(
                    key: const ValueKey('detail-delete'),
                    value: _DetailAction.delete,
                    height: CsSpace.optionMinHeight,
                    child: Text(
                      l10n.credentialsDelete,
                      style: CsType.body.copyWith(color: colors.bad),
                    ),
                  ),
                ],
              ),
              const SizedBox(width: CsSpace.s8),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(
              CsSpace.screenPadding,
              CsSpace.s8,
              CsSpace.screenPadding,
              CsSpace.s24,
            ),
            children: [
              UntrustedText(
                credential.name,
                key: const ValueKey('credential-detail-name'),
                style: CsType.reason.copyWith(color: colors.text),
              ),
              const SizedBox(height: CsSpace.s4),
              Text(
                credential.type == inputTypeText
                    ? l10n.credentialsTypeVisible
                    : l10n.credentialsTypeSecret,
                style: CsType.secondary.copyWith(color: colors.secondary),
              ),
              const SizedBox(height: CsSpace.s4),
              Text(
                l10n.credentialsSavedOn(
                  formatShortDate(credential.savedAt, l10n),
                ),
                style: CsType.secondary.copyWith(color: colors.secondary),
              ),
              const SizedBox(height: CsSpace.s12),
              ..._shareSection(context, pairing, credential),
              const SizedBox(height: CsSpace.s20),
              Text(
                l10n.credentialsAutoDeliver,
                key: const ValueKey('auto-rule-title'),
                style: CsType.cardHeading.copyWith(color: colors.text),
              ),
              const SizedBox(height: CsSpace.s6),
              Text(
                l10n.credentialDetailRisk,
                key: const ValueKey('auto-rule-risk'),
                style: CsType.body.copyWith(color: colors.text),
              ),
              const SizedBox(height: CsSpace.s12),
              if (active) ...[
                Text(
                  l10n.credentialDetailActive,
                  key: const ValueKey('auto-rule-active'),
                  style: CsType.sectionTitle.copyWith(color: colors.text),
                ),
                const SizedBox(height: CsSpace.s4),
                Text(
                  _expiryText(rule, now),
                  key: const ValueKey('auto-rule-expiry'),
                  style: CsType.body.copyWith(color: colors.secondary),
                ),
                const SizedBox(height: CsSpace.s16),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    key: const ValueKey('remove-auto-rule-button'),
                    onPressed: _busy ? null : _remove,
                    icon: const Icon(Icons.block),
                    label: Text(l10n.credentialDetailRemoveRule),
                  ),
                ),
              ] else ...[
                CsSectionLabel(l10n.credentialDetailDuration),
                for (var i = 0; i < _ruleDurations.length; i++)
                  _DurationOption(
                    key: ValueKey(
                      'auto-rule-duration-${_ruleDurations[i].seconds ?? 'forever'}',
                    ),
                    selected: _selectedDuration == i,
                    label: _ruleDurationLabel(l10n, _ruleDurations[i]),
                    enabled: !_busy,
                    onTap: () {
                      if (_busy) {
                        return;
                      }
                      setState(() {
                        _selectedDuration = i;
                      });
                    },
                  ),
                const SizedBox(height: CsSpace.s8),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    key: const ValueKey('enable-auto-rule-button'),
                    onPressed: _busy ? null : _enable,
                    icon: const Icon(Icons.fingerprint),
                    label: Text(l10n.credentialDetailEnable),
                  ),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: CsSpace.s12),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    _error!,
                    style: CsType.secondary.copyWith(color: colors.bad),
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _DurationOption extends StatelessWidget {
  const _DurationOption({
    super.key,
    required this.selected,
    required this.label,
    required this.enabled,
    required this.onTap,
  });

  final bool selected;
  final String label;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: CsSpace.s8),
      child: Semantics(
        button: true,
        selected: selected,
        enabled: enabled,
        label: label,
        child: Material(
          color: selected ? colors.selection : colors.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(CsSpace.radiusField),
            side: BorderSide(
              color: selected ? colors.primary : colors.controlBorder,
              width: selected ? CsSpace.borderSelected : CsSpace.border,
            ),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(CsSpace.radiusField),
            onTap: enabled ? onTap : null,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minHeight: CsSpace.optionMinHeight,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: CsSpace.s14,
                  vertical: CsSpace.s8,
                ),
                child: Row(
                  children: [
                    ExcludeSemantics(
                      child: Container(
                        width: CsSpace.radioOuter,
                        height: CsSpace.radioOuter,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: selected ? colors.primary : Colors.transparent,
                          border: Border.all(
                            color: selected
                                ? colors.primary
                                : colors.controlBorder,
                            width: CsSpace.borderSelected,
                          ),
                        ),
                        child: selected
                            ? Center(
                                child: Container(
                                  width: CsSpace.radioInner,
                                  height: CsSpace.radioInner,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: colors.onPrimary,
                                  ),
                                ),
                              )
                            : null,
                      ),
                    ),
                    const SizedBox(width: CsSpace.s12),
                    Expanded(
                      child: Text(
                        label,
                        style: CsType.body.copyWith(color: colors.text),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
