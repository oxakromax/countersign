import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../protocol/protocol.dart' show inputTypeText;
import '../state/app_controller.dart';
import '../state/stored_state.dart';
import 'common.dart';
import 'state_views.dart';
import 'theme.dart';

class _RuleDuration {
  const _RuleDuration(this.seconds, this.label);

  final int? seconds;
  final String label;
}

const List<_RuleDuration> _ruleDurations = <_RuleDuration>[
  _RuleDuration(3600, '1 h'),
  _RuleDuration(28800, '8 h'),
  _RuleDuration(86400, '24 h'),
  _RuleDuration(604800, '7 días'),
  _RuleDuration(null, 'Hasta que la quite'),
];

String _autoRuleErrorMessage(String code) {
  return switch (code) {
    'invalidDuration' => 'Elige una duración válida.',
    'missing' => 'La credencial ya no existe.',
    'missingPairing' => 'El PC ya no está emparejado.',
    'cancelled' => 'Huella cancelada.',
    'unavailable' => 'La huella no está disponible.',
    'changed' => 'Las huellas cambiaron. Vuelve a emparejar tu PC.',
    'locked' => 'Demasiados intentos fallidos. Espera un momento.',
    'keyDeleteFailed' => 'No se pudo borrar la clave automática del teléfono.',
    'noHardware' =>
      'Este teléfono no puede guardar credenciales con protección de hardware.',
    'secureStore' => 'No se pudo guardar en el almacén seguro.',
    'stateUnavailable' =>
      'No se pudieron leer los datos guardados. Reintenta antes de guardar.',
    _ => 'No se pudo completar la operación.',
  };
}

String _formatRuleRemaining(int seconds) {
  if (seconds <= 0) {
    return 'menos de un minuto';
  }
  final days = seconds ~/ 86400;
  final hours = (seconds % 86400) ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  if (days > 0) {
    return '$days ${days == 1 ? 'día' : 'días'}';
  }
  if (hours > 0) {
    final hourText = '$hours ${hours == 1 ? 'hora' : 'horas'}';
    return minutes > 0 ? '$hourText $minutes min' : hourText;
  }
  if (minutes > 0) {
    return '$minutes min';
  }
  return 'menos de un minuto';
}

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
        name: widget.credentialName,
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
      final until = seconds == null
          ? 'hasta que la quites'
          : 'hasta ${context.formatMoment(DateTime.now().add(Duration(seconds: seconds)))}';
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(
          SnackBar(
            content: Text(
              'Entrega automática activada para ${widget.credentialName}, $until.'
              '${ready ? '' : ' Empieza a funcionar después de tu próxima aprobación con huella de ese PC.'}',
            ),
            duration: const Duration(seconds: 6),
          ),
        );
      Navigator.of(context).maybePop();
    } on CredentialException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = _autoRuleErrorMessage(error.code);
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = _autoRuleErrorMessage('error');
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
      await controller.removeAutoRule(
        mailbox: widget.mailbox,
        name: widget.credentialName,
      );
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(
          SnackBar(
            content: Text(
              'Listo: ${widget.credentialName} vuelve a pedir tu huella.',
            ),
          ),
        );
      Navigator.of(context).maybePop();
    } on CredentialException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = _autoRuleErrorMessage(error.code);
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = _autoRuleErrorMessage('error');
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

  String _expiryText(AutoRule rule, int now) {
    final expiresAt = rule.expiresAt;
    if (expiresAt == null) {
      return 'Hasta que la quites';
    }
    final remaining = expiresAt - now;
    if (remaining <= 0) {
      return 'Vencida';
    }
    final moment = context.formatMoment(
      DateTime.fromMillisecondsSinceEpoch(expiresAt * 1000),
    );
    return 'Vence $moment (en ${_formatRuleRemaining(remaining)})';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final colors = CsColors.of(context);
        final pairing = controller.pairingForMailbox(widget.mailbox);
        final credential = pairing?.credentialByName(widget.credentialName);
        if (controller.requiresRepair) {
          return Scaffold(
            appBar: AppBar(title: const Text('Credencial')),
            body: RepairView(controller: controller),
          );
        }
        if (pairing == null || credential == null) {
          return Scaffold(
            appBar: AppBar(title: const Text('Credencial')),
            body: Center(
              child: Padding(
                padding: const EdgeInsets.all(CsSpace.screenPadding),
                child: Text(
                  'La credencial ya no está guardada.',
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
          appBar: AppBar(title: const Text('Credencial')),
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
                    ? 'Tipo: dato visible'
                    : 'Tipo: secreto (oculto)',
                style: CsType.secondary.copyWith(color: colors.secondary),
              ),
              const SizedBox(height: CsSpace.s4),
              Text(
                'Guardada el ${formatShortDate(credential.savedAt, context.l10n)}',
                style: CsType.secondary.copyWith(color: colors.secondary),
              ),
              const SizedBox(height: CsSpace.s20),
              Text(
                'Entregar sin preguntar',
                key: const ValueKey('auto-rule-title'),
                style: CsType.title.copyWith(
                  color: colors.text,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: CsSpace.s6),
              Text(
                'Cualquier comando de este PC podrá recibir esta credencial '
                'sin que la veas antes.',
                key: const ValueKey('auto-rule-risk'),
                style: CsType.body.copyWith(color: colors.text),
              ),
              const SizedBox(height: CsSpace.s12),
              if (active) ...[
                Text(
                  'Entrega automática activa',
                  key: const ValueKey('auto-rule-active'),
                  style: CsType.label.copyWith(
                    color: colors.text,
                    fontWeight: FontWeight.w700,
                  ),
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
                    label: const Text('Quitar regla'),
                  ),
                ),
              ] else ...[
                const CsSectionLabel('Duración'),
                for (var i = 0; i < _ruleDurations.length; i++)
                  _DurationOption(
                    key: ValueKey(
                      'auto-rule-duration-${_ruleDurations[i].label}',
                    ),
                    selected: _selectedDuration == i,
                    label: _ruleDurations[i].label,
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
                    label: const Text('Activar'),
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
