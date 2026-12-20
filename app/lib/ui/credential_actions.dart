import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../state/app_controller.dart';
import '../state/stored_state.dart';
import 'common.dart';
import 'theme.dart';

class CredentialEntry {
  const CredentialEntry({required this.pairing, required this.credential});

  final StoredPairing pairing;
  final StoredCredential credential;

  String get key => '${pairing.mailbox}/${credential.name}';
}

String credentialErrorMessage(AppLocalizations l10n, String code) {
  return switch (code) {
    'invalidName' => l10n.credentialsErrorInvalidName,
    'duplicateName' => l10n.credentialsErrorDuplicateName,
    'empty' => l10n.credentialsErrorEmpty,
    'tooLong' => l10n.credentialsErrorTooLong,
    'cancelled' => l10n.credentialsErrorCancelled,
    'unavailable' => l10n.credentialsErrorUnavailable,
    'changed' => l10n.credentialsErrorChanged,
    'locked' => l10n.credentialsErrorLocked,
    'missing' => l10n.credentialsErrorMissing,
    'missingPairing' => l10n.credentialsErrorMissingPairing,
    'secureStore' => l10n.credentialsErrorSecureStore,
    'stateUnavailable' => l10n.credentialsErrorStateUnavailable,
    'invalidType' => l10n.credentialsErrorInvalidType,
    'newValueRequired' => l10n.credentialsErrorNewValueRequired,
    'noHardware' => l10n.credentialsErrorNoHardware,
    'invalidDuration' => l10n.credentialsErrorInvalidDuration,
    'keyDeleteFailed' => l10n.credentialsErrorKeyDeleteFailed,
    'syncInactive' => l10n.credentialsErrorSyncInactive,
    'incomingConflict' => l10n.credentialsErrorIncomingConflict,
    _ => l10n.credentialsErrorGeneric,
  };
}

void showMessage(BuildContext context, String message) {
  ScaffoldMessenger.of(context)
    ..clearSnackBars()
    ..showSnackBar(SnackBar(content: Text(message)));
}

/// Ejecuta una acción del controlador y muestra su error, si falla.
Future<bool> runCredentialAction(
  BuildContext context,
  Future<void> Function() action,
) async {
  var code = 'error';
  try {
    await action();
    return true;
  } on CredentialException catch (error) {
    code = error.code;
  } catch (_) {
    // El código genérico.
  }
  if (context.mounted) {
    showMessage(context, credentialErrorMessage(context.l10n, code));
  }
  return false;
}

/// Confirma una sola vez y borra una o varias credenciales. Devuelve si se
/// borraron.
Future<bool> confirmDeleteCredentials(
  BuildContext context,
  AppController controller,
  List<CredentialEntry> entries,
) async {
  final byMailbox = <String, Set<String>>{};
  for (final entry in entries) {
    (byMailbox[entry.pairing.mailbox] ??= <String>{}).add(
      entry.credential.name,
    );
  }
  // Las del mismo nombre en otros PC, sin las que ya se eligieron.
  final others = <CredentialEntry>[];
  final seen = entries.map((entry) => entry.key).toSet();
  for (final MapEntry(key: mailbox, value: names) in byMailbox.entries) {
    for (final pairing in controller.otherPairingsWith(mailbox, names)) {
      for (final credential in pairing.credentials) {
        final other = CredentialEntry(pairing: pairing, credential: credential);
        if (names.contains(credential.name) && seen.add(other.key)) {
          others.add(other);
        }
      }
    }
  }
  final everywhere = await showDialog<bool>(
    context: context,
    builder: (_) => _DeleteDialog(entries: entries, others: others),
  );
  if (everywhere == null || !context.mounted) {
    return false;
  }
  final done = await runCredentialAction(context, () async {
    for (final MapEntry(key: mailbox, value: names) in byMailbox.entries) {
      await controller.deleteCredentials(
        mailbox: mailbox,
        names: names,
        everywhere: everywhere,
      );
    }
  });
  if (done && context.mounted) {
    showMessage(
      context,
      entries.length == 1
          ? context.l10n.credentialsDeleted
          : context.l10n.credentialsDeletedMany(entries.length),
    );
  }
  return done;
}

class _DeleteDialog extends StatefulWidget {
  const _DeleteDialog({required this.entries, required this.others});

  final List<CredentialEntry> entries;
  final List<CredentialEntry> others;

  @override
  State<_DeleteDialog> createState() => _DeleteDialogState();
}

class _DeleteDialogState extends State<_DeleteDialog> {
  bool _everywhere = false;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colors = CsColors.of(context);
    final shared = [
      ...widget.entries,
      if (_everywhere) ...widget.others,
    ].where((entry) => entry.credential.isShared).toList(growable: false);
    final pcs = shared
        .map((entry) => escapeUntrusted(entry.pairing.pcName))
        .toSet()
        .join(', ');
    final names = shared
        .map((entry) => escapeUntrusted(entry.credential.name))
        .toSet()
        .join(', ');
    final otherPcs = widget.others
        .map((entry) => escapeUntrusted(entry.pairing.pcName))
        .toSet()
        .join(', ');
    return AlertDialog(
      scrollable: true,
      title: Text(
        widget.entries.length == 1
            ? l10n.credentialsDeleteTitle(
                escapeUntrusted(widget.entries.single.credential.name),
              )
            : l10n.credentialsDeleteMany(widget.entries.length),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l10n.credentialsDeleteMessage),
          if (shared.isNotEmpty) ...[
            const SizedBox(height: CsSpace.s12),
            Text(
              l10n.credentialsDeleteShared(pcs, names),
              key: const ValueKey('delete-shared-note'),
              style: CsType.body.copyWith(
                color: colors.text,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
          if (widget.others.isNotEmpty)
            CheckboxListTile(
              key: const ValueKey('delete-everywhere'),
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: _everywhere,
              onChanged: (value) =>
                  setState(() => _everywhere = value ?? false),
              title: Text(l10n.credentialsDeleteEverywhere(otherPcs)),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.credentialsCancel),
        ),
        FilledButton(
          key: const ValueKey('confirm-delete-credential-button'),
          onPressed: () => Navigator.of(context).pop(_everywhere),
          child: Text(l10n.credentialsDelete),
        ),
      ],
    );
  }
}
