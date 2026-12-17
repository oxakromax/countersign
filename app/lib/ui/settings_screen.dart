import 'package:flutter/material.dart';

import '../state/app_controller.dart';
import '../state/stored_state.dart';
import 'common.dart';
import 'pair_screen.dart';
import 'state_views.dart';
import 'theme.dart';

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
        builder: (_) => PairScreen(controller: controller),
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
            'Se borrarán los datos de emparejamiento y las credenciales '
            'guardadas de este PC en este teléfono. Tendrás que volver a '
            'escanear el QR para usar este PC.',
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
        final colors = VbColors.of(context);
        return Scaffold(
          appBar: AppBar(
            title: Text(
              controller.requiresRepair ? 'Vuelve a emparejar' : 'PC',
            ),
          ),
          body: controller.requiresRepair
              ? RepairView(controller: controller)
              : ListView(
                  padding: const EdgeInsets.all(VbSpace.screenPadding),
                  children: [
                    Text(
                      'Los datos de cada emparejamiento y sus credenciales '
                      'viven solo en este celular.',
                      style: VbType.secondary.copyWith(color: colors.secondary),
                    ),
                    const SizedBox(height: VbSpace.s16),
                    if (controller.pairings.isEmpty)
                      VbCard(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.computer, color: colors.text),
                                const SizedBox(width: VbSpace.s12),
                                Expanded(
                                  child: Text(
                                    'No hay PCs emparejados',
                                    style: VbType.title.copyWith(
                                      color: colors.text,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: VbSpace.s8),
                            Text(
                              'Empareja un PC escaneando su código QR.',
                              style: VbType.body.copyWith(
                                color: colors.secondary,
                              ),
                            ),
                            const SizedBox(height: VbSpace.s16),
                            FilledButton.icon(
                              onPressed: _openPairing,
                              icon: const Icon(Icons.qr_code_scanner),
                              label: const Text('Emparejar PC'),
                            ),
                          ],
                        ),
                      )
                    else ...[
                      for (final pairing in controller.pairings)
                        Padding(
                          key: ValueKey('pairing-${pairing.mailbox}'),
                          padding: const EdgeInsets.only(bottom: VbSpace.s12),
                          child: VbCard(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(Icons.computer, color: colors.text),
                                    const SizedBox(width: VbSpace.s12),
                                    Expanded(
                                      child: UntrustedText(
                                        pairing.pcName,
                                        style: VbType.title.copyWith(
                                          color: colors.text,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: VbSpace.s4),
                                UntrustedText(
                                  Uri.tryParse(pairing.workerUrl)?.host ?? '',
                                  style: VbType.secondary.copyWith(
                                    color: colors.secondary,
                                  ),
                                ),
                                const SizedBox(height: VbSpace.s12),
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
                      const SizedBox(height: VbSpace.s8),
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
