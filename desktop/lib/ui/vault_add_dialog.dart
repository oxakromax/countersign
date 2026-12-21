import 'package:flutter/material.dart';

import '../agent/models.dart';
import '../l10n/l10n.dart';
import '../state/csign_controller.dart';
import 'common.dart';
import 'theme.dart';

/// Abre el diálogo para agregar una entrada. Devuelve `true` si se agregó.
Future<bool> showAddEntryDialog(
  BuildContext context,
  CsignController controller,
) async {
  final added = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => AddEntryDialog(controller: controller),
  );
  return added ?? false;
}

/// Nombre, tipo y valor de una entrada nueva. El valor va oculto y se borra al
/// cerrar el diálogo, por cualquier camino.
class AddEntryDialog extends StatefulWidget {
  const AddEntryDialog({super.key, required this.controller});

  final CsignController controller;

  @override
  State<AddEntryDialog> createState() => _AddEntryDialogState();
}

class _AddEntryDialogState extends State<AddEntryDialog> {
  static final RegExp _namePattern = RegExp(r'^[a-z0-9][a-z0-9._-]{0,63}$');

  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _valueController = TextEditingController();
  String _type = inputTypeSecret;
  String? _nameError;
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _nameController.clear();
    _valueController.clear();
    _nameController.dispose();
    _valueController.dispose();
    super.dispose();
  }

  void _cancel() {
    _valueController.clear();
    _nameController.clear();
    Navigator.of(context).pop(false);
  }

  Future<void> _add() async {
    if (_busy) {
      return;
    }
    final l10n = context.l10n;
    final name = _nameController.text.trim();
    final value = _valueController.text;
    final nameValid = _namePattern.hasMatch(name);
    if (!nameValid || value.isEmpty) {
      setState(() {
        _nameError = nameValid ? null : l10n.vaultNameError;
        _error = value.isEmpty ? l10n.vaultValueEmpty : null;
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
      await widget.controller.addEntry(name: name, type: _type, value: value);
      if (mounted) {
        _nameController.clear();
        Navigator.of(context).pop(true);
      }
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = agentErrorMessage(error, l10n);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    return AlertDialog(
      scrollable: true,
      title: Text(l10n.vaultAddTitle),
      content: SizedBox(
        width: CsSpace.dialogWidth,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('vault-name'),
              controller: _nameController,
              enabled: !_busy,
              autofocus: true,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: l10n.vaultNameLabel,
                helperText: l10n.vaultNameHelper,
                helperMaxLines: 2,
                errorText: _nameError,
                errorMaxLines: 3,
              ),
            ),
            const SizedBox(height: CsSpace.s14),
            Text(
              l10n.vaultTypeLabel,
              style: CsType.label.copyWith(color: colors.secondary),
            ),
            const SizedBox(height: CsSpace.s6),
            SegmentedButton<String>(
              key: const ValueKey('vault-type'),
              segments: <ButtonSegment<String>>[
                ButtonSegment<String>(
                  value: inputTypeSecret,
                  label: Text(l10n.vaultTypeSecret),
                  icon: const Icon(Icons.key_outlined),
                ),
                ButtonSegment<String>(
                  value: inputTypeText,
                  label: Text(l10n.vaultTypeText),
                  icon: const Icon(Icons.notes_outlined),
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
            const SizedBox(height: CsSpace.s14),
            TextField(
              key: const ValueKey('vault-value'),
              controller: _valueController,
              obscureText: true,
              enabled: !_busy,
              autocorrect: false,
              enableSuggestions: false,
              onSubmitted: (_) => _add(),
              decoration: InputDecoration(
                labelText: l10n.vaultValueLabel,
                helperText: l10n.vaultValueHelper,
                helperMaxLines: 2,
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: CsSpace.s10),
              Text(
                _error!,
                key: const ValueKey('vault-error'),
                style: CsType.secondary.copyWith(color: colors.bad),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('vault-add-cancel'),
          onPressed: _busy ? null : _cancel,
          child: Text(l10n.vaultCancel),
        ),
        FilledButton(
          key: const ValueKey('vault-add'),
          onPressed: _busy ? null : _add,
          child: Text(_busy ? l10n.vaultAdding : l10n.vaultAddButton),
        ),
      ],
    );
  }
}
