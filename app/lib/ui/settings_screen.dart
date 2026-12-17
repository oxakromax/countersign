import 'package:flutter/material.dart';

import '../state/app_controller.dart';
import '../state/stored_state.dart';
import 'common.dart';
import 'pair_screen.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  AppController get controller => widget.controller;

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
  }

  Future<void> _confirmUnpair(StoredPairing pairing) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          scrollable: true,
          title: const Text('¿Desemparejar este PC?'),
          content: const Text(
            'Se borrarán los datos de emparejamiento en este teléfono y tendrás '
            'que volver a escanear el QR para usar este PC.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancelar'),
            ),
            FilledButton(
              key: const ValueKey('confirm-unpair-button'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Desemparejar'),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) {
      return;
    }
    final remoteOk = await controller.unpair(pairing);
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          remoteOk ? 'PC desemparejado.' : 'Desemparejado en este teléfono; no se pudo avisar al servidor.',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        return Scaffold(
          appBar: AppBar(title: const Text('Ajustes')),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              const MessageCard(
                icon: Icons.shield_outlined,
                title: 'Seguridad',
                message:
                    'Las aprobaciones usan tu huella y una clave guardada '
                    'en el hardware del teléfono. Los secretos no se guardan '
                    'en el teléfono.',
              ),
              const SectionTitle('PC emparejados'),
              if (controller.pairings.isEmpty)
                MessageCard(
                  icon: Icons.computer,
                  title: 'No hay PCs emparejados',
                  message: 'Empareja un PC escaneando su código QR.',
                  action: FilledButton.icon(
                    onPressed: _openPairing,
                    icon: const Icon(Icons.qr_code_scanner),
                    label: const Text('Emparejar PC'),
                  ),
                )
              else
                for (final pairing in controller.pairings)
                  Card(
                    key: ValueKey('pairing-${pairing.mailbox}'),
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const Icon(Icons.computer),
                              const SizedBox(width: 12),
                              Expanded(
                                child: UntrustedText(
                                  pairing.pcName,
                                  style: Theme.of(context)
                                      .textTheme
                                      .titleMedium,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          UntrustedText(
                            Uri.tryParse(pairing.workerUrl)?.host ?? '',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                          const SizedBox(height: 12),
                          OutlinedButton.icon(
                            key: ValueKey('unpair-${pairing.mailbox}'),
                            onPressed: () => _confirmUnpair(pairing),
                            icon: const Icon(Icons.link_off),
                            label: const Text('Desemparejar'),
                          ),
                        ],
                      ),
                    ),
                  ),
              if (controller.pairings.isNotEmpty) ...[
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerLeft,
                  child: FilledButton.tonalIcon(
                    onPressed: _openPairing,
                    icon: const Icon(Icons.add),
                    label: const Text('Emparejar otro PC'),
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
