import 'package:flutter/material.dart';

import '../agent/models.dart';
import '../state/vb_controller.dart';
import 'common.dart';
import 'theme.dart';

class VaultView extends StatefulWidget {
  const VaultView({
    super.key,
    required this.controller,
    required this.onGoHome,
  });

  final VbController controller;
  final VoidCallback onGoHome;

  @override
  State<VaultView> createState() => _VaultViewState();
}

class _VaultViewState extends State<VaultView> {
  static final RegExp _namePattern = RegExp(r'^[a-z0-9][a-z0-9._-]{0,63}$');

  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _valueController = TextEditingController();
  String _type = inputTypeSecret;
  String? _nameError;
  String? _error;
  bool _busy = false;

  VbController get controller => widget.controller;

  @override
  void dispose() {
    _nameController.clear();
    _valueController.clear();
    _nameController.dispose();
    _valueController.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    try {
      await controller.refreshVault();
    } on Object catch (error) {
      if (mounted) {
        _showMessage(agentErrorMessage(error));
      }
    }
  }

  Future<void> _add() async {
    if (_busy) {
      return;
    }
    final name = _nameController.text.trim();
    final value = _valueController.text;
    final nameValid = _namePattern.hasMatch(name);
    if (!nameValid || value.isEmpty) {
      setState(() {
        _nameError = nameValid
            ? null
            : 'Usa minúsculas, números, puntos, guiones o guion bajo. '
                  'Empieza con letra o número (máx. 64).';
        _error = value.isEmpty ? 'Escribe el valor.' : null;
      });
      return;
    }
    // El valor no se conserva en el campo después de enviarlo.
    _valueController.clear();
    setState(() {
      _busy = true;
      _nameError = null;
      _error = null;
    });
    try {
      await controller.addEntry(name: name, type: _type, value: value);
      if (mounted) {
        _nameController.clear();
        _valueController.clear();
        setState(() {
          _busy = false;
        });
        _showMessage('Entrada agregada a la bóveda.');
      }
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = agentErrorMessage(error);
        });
      }
    }
  }

  Future<void> _confirmRemove(VaultEntry entry) async {
    final colors = VbColors.of(context);
    final safeName = escapeUntrusted(entry.name);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('¿Quitar «$safeName» de la bóveda?'),
        content: const Text(
          'La entrada se borrará de la bóveda. No se puede deshacer.',
        ),
        actions: [
          TextButton(
            key: const ValueKey('remove-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            key: const ValueKey('remove-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: colors.bad,
              foregroundColor: colors.surface,
              side: BorderSide(color: colors.bad),
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Quitar'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    try {
      await controller.removeEntry(entry.name);
      if (mounted) {
        _showMessage('Entrada quitada de la bóveda.');
      }
    } on Object catch (error) {
      if (mounted) {
        _showMessage(agentErrorMessage(error));
      }
    }
  }

  void _showMessage(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final colors = VbColors.of(context);
        if (!controller.vaultOpen) {
          return Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(VbSpace.screenPadding),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.lock_outline, size: 48, color: colors.secondary),
                  const SizedBox(height: VbSpace.s16),
                  Text(
                    'La bóveda está cerrada',
                    style: VbType.title.copyWith(color: colors.text),
                  ),
                  const SizedBox(height: VbSpace.s8),
                  Text(
                    'Ábrela desde Inicio para ver y administrar sus entradas.',
                    textAlign: TextAlign.center,
                    style: VbType.body.copyWith(color: colors.secondary),
                  ),
                  const SizedBox(height: VbSpace.s20),
                  OutlinedButton(
                    key: const ValueKey('vault-go-home'),
                    onPressed: widget.onGoHome,
                    child: const Text('Ir a Inicio'),
                  ),
                ],
              ),
            ),
          );
        }
        final entries = controller.entries;
        return ListView(
          padding: const EdgeInsets.fromLTRB(
            VbSpace.screenPadding,
            VbSpace.s12,
            VbSpace.screenPadding,
            VbSpace.s24,
          ),
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Entradas de la bóveda',
                    style: VbType.title.copyWith(color: colors.text),
                  ),
                ),
                IconButton(
                  key: const ValueKey('vault-refresh'),
                  icon: const Icon(Icons.refresh),
                  tooltip: 'Actualizar',
                  onPressed: controller.vaultBusy ? null : _refresh,
                ),
              ],
            ),
            const SizedBox(height: VbSpace.s8),
            if (entries.isEmpty)
              const VbCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('La bóveda no tiene entradas.'),
                    SizedBox(height: VbSpace.s4),
                    Text(
                      'Agrega una abajo para usarla en las solicitudes.',
                      style: VbType.secondary,
                    ),
                  ],
                ),
              )
            else
              for (final entry in entries)
                Padding(
                  padding: const EdgeInsets.only(bottom: VbSpace.s10),
                  child: VbCard(
                    key: ValueKey('vault-entry-${entry.name}'),
                    padding: const EdgeInsets.fromLTRB(
                      VbSpace.s14,
                      VbSpace.s8,
                      VbSpace.s4,
                      VbSpace.s8,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          entry.isSecret
                              ? Icons.key_outlined
                              : Icons.notes_outlined,
                          size: 20,
                          color: colors.primary,
                        ),
                        const SizedBox(width: VbSpace.s10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              UntrustedText(
                                entry.name,
                                style: VbType.monoBody.copyWith(
                                  color: colors.text,
                                ),
                              ),
                              Text(
                                entry.isSecret ? 'Secreto' : 'Texto',
                                style: VbType.secondary.copyWith(
                                  color: colors.secondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          key: ValueKey('vault-remove-${entry.name}'),
                          icon: const Icon(Icons.delete_outline),
                          tooltip: 'Quitar ${escapeUntrusted(entry.name)}',
                          onPressed: () => _confirmRemove(entry),
                        ),
                      ],
                    ),
                  ),
                ),
            const SizedBox(height: VbSpace.s18),
            VbCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'Agregar a la bóveda',
                    style: VbType.cardTitle.copyWith(color: colors.text),
                  ),
                  const SizedBox(height: VbSpace.s12),
                  TextField(
                    key: const ValueKey('vault-name'),
                    controller: _nameController,
                    enabled: !_busy,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: 'Nombre',
                      helperText:
                          'Minúsculas, números, puntos, guiones y '
                          'guion bajo.',
                      errorText: _nameError,
                    ),
                  ),
                  const SizedBox(height: VbSpace.s14),
                  Text(
                    'Tipo',
                    style: VbType.label.copyWith(color: colors.secondary),
                  ),
                  const SizedBox(height: VbSpace.s6),
                  SegmentedButton<String>(
                    key: const ValueKey('vault-type'),
                    segments: const <ButtonSegment<String>>[
                      ButtonSegment<String>(
                        value: inputTypeSecret,
                        label: Text('Secreto'),
                        icon: Icon(Icons.key_outlined),
                      ),
                      ButtonSegment<String>(
                        value: inputTypeText,
                        label: Text('Texto'),
                        icon: Icon(Icons.notes_outlined),
                      ),
                    ],
                    selected: <String>{_type},
                    onSelectionChanged: _busy
                        ? null
                        : (selection) {
                            if (selection.isNotEmpty) {
                              setState(() {
                                _type = selection.first;
                              });
                            }
                          },
                  ),
                  const SizedBox(height: VbSpace.s14),
                  TextField(
                    key: const ValueKey('vault-value'),
                    controller: _valueController,
                    obscureText: true,
                    enabled: !_busy,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: const InputDecoration(
                      labelText: 'Valor',
                      helperText: 'No se mostrará después de guardarlo.',
                    ),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: VbSpace.s10),
                    Text(
                      _error!,
                      key: const ValueKey('vault-error'),
                      style: VbType.secondary.copyWith(color: colors.bad),
                    ),
                  ],
                  const SizedBox(height: VbSpace.s16),
                  FilledButton(
                    key: const ValueKey('vault-add'),
                    onPressed: _busy ? null : _add,
                    child: Text(_busy ? 'Agregando…' : 'Agregar'),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}
