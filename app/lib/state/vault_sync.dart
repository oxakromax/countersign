part of 'app_controller.dart';

/// Cuánto se guarda una credencial borrada desde el PC por si fue un error.
const Duration deletedCredentialLifetime = Duration(days: 30);

/// Con más texto que esto en una entrega, pueden quedar mensajes en el Worker:
/// cada página llega hasta 48 KiB y una caja hasta unos 40.
const int _syncPageHint = 8 * 1024;

/// Espera para reintentar un envío que el Worker rechazó: se duplica cada vez.
const Duration _syncRetryFirst = Duration(seconds: 30);
const Duration _syncRetryMax = Duration(minutes: 15);

/// AAD local de la clave privada con que el PC cifra sus credenciales.
Uint8List syncKeyAad(String mailbox) =>
    lp([utf8Bytes('${protocolPrefix}sync-key'), utf8Bytes(mailbox)]);

/// Lo que la persona todavía no ha visto o decidido de la bóveda de un PC.
class VaultNews {
  VaultNews(this.pairing);

  final StoredPairing pairing;

  bool get offer => pairing.sync.hasOffer && !pairing.sync.offerDismissed;

  /// La oferta viene de una bóveda distinta de la que ya se había aceptado.
  bool get changedVault => offer && pairing.sync.active;
  List<SyncOp> get incoming => pairing.sync.pending;
  List<DeletedCredential> get deleted =>
      pairing.deleted.where((item) => !item.seen).toList(growable: false);

  bool get isEmpty => !offer && incoming.isEmpty && deleted.isEmpty;
}

class _SyncDraft {
  const _SyncDraft({
    required this.key,
    required this.to,
    required this.changes,
  });

  final Uint8List key;
  final Uint8List to;
  final List<SyncChange> changes;
}

/// Sincronización con la bóveda del PC (docs/PROTOCOLO.md, Sincronización).
extension VaultSyncController on AppController {
  List<VaultNews> get vaultNews => _pairings
      .map(VaultNews.new)
      .where((news) => !news.isEmpty)
      .toList(growable: false);

  /// Buzones cuya revisión hay que abrir porque se tocó un aviso.
  Stream<String> get openVaults => _openVaultController.stream;

  /// Otros PC emparejados que tienen alguna credencial con esos nombres.
  List<StoredPairing> otherPairingsWith(String mailbox, Set<String> names) =>
      _pairings
          .where(
            (pairing) =>
                pairing.mailbox != mailbox &&
                pairing.credentials.any((item) => names.contains(item.name)),
          )
          .toList(growable: false);

  StoredPairing _requirePairing(String mailbox) {
    if (storageBlocked) {
      throw const CredentialException('stateUnavailable');
    }
    final pairing = pairingForMailbox(mailbox);
    if (pairing == null) {
      throw const CredentialException('missingPairing');
    }
    return pairing;
  }

  // ---------------------------------------------------------------- Aceptar

  /// Acepta con la huella la clave que ofrece la bóveda del PC. Es el único
  /// momento en que se fija una clave; lo compartido con una bóveda anterior
  /// deja de estarlo, para no mandárselo a otra sin pedirlo.
  Future<void> activateVaultSync(String mailbox) async {
    final offered = _requirePairing(mailbox).sync.offeredKey;
    if (offered.isEmpty) {
      throw const CredentialException('missing');
    }
    var phoneKey = '';
    var cipher = '';
    await _signedSync(
      mailbox: mailbox,
      title: deviceL10n.promptSyncActivate,
      prepare: (pairing) async {
        final own = await newSyncKeyPair();
        try {
          cipher = await security.encryptCredential(
            value: own.privateKey,
            aad: syncKeyAad(mailbox),
            prompt: deviceL10n.promptSyncActivate,
            createIfMissing: _canCreateCredentialKey,
          );
        } finally {
          zeroBytes(own.privateKey);
        }
        phoneKey = b64Encode(own.publicKey);
        return _SyncDraft(
          key: own.publicKey,
          to: b64Decode(offered),
          changes: const <SyncChange>[],
        );
      },
      apply: (pairing) {
        if (pairing.sync.offeredKey != offered) {
          throw const CredentialException('error');
        }
        return pairing.copyWith(
          credentials: List<StoredCredential>.unmodifiable(
            pairing.credentials.map(
              (item) => item.copyWith(share: CredentialShare.none),
            ),
          ),
          sync: PairingSync(
            pcKey: offered,
            phoneKey: phoneKey,
            phoneKeyCipher: cipher,
            seq: pairing.sync.seq,
            ack: pairing.sync.ack,
          ),
        );
      },
    );
  }

  /// «Ahora no»: deja de avisar, pero se puede activar más tarde.
  Future<void> dismissVaultOffer(String mailbox) => _storeCredentialUpdate(
    mailbox,
    (pairing) =>
        pairing.copyWith(sync: pairing.sync.copyWith(offerDismissed: true)),
  );

  /// Guarda con la huella las credenciales [accepted] que mandó el PC y
  /// descarta las demás de [shown]. Las que llegaron después siguen esperando.
  Future<void> resolveIncoming({
    required String mailbox,
    required Set<String> shown,
    required Set<String> accepted,
  }) async {
    final pairing = _requirePairing(mailbox);
    if (_approvalInProgress) {
      throw const CredentialException('error');
    }
    final stored = <String, StoredCredential>{};
    final seqs = <String, int>{};
    if (accepted.isNotEmpty) {
      final prompt = deviceL10n.promptSyncReceive;
      Uint8List? privateKey;
      _approvalInProgress = true;
      try {
        final auth = await security.confirmBiometric(prompt: prompt);
        if (!auth.succeeded) {
          throw SecurityException(auth.errorCode ?? 'error');
        }
        privateKey = await security.decryptCredential(
          ciphertext: pairing.sync.phoneKeyCipher,
          aad: syncKeyAad(mailbox),
          prompt: prompt,
        );
        final keys = await pairing.deriveKeys();
        for (final item in pairing.sync.incoming) {
          final wanted = item.pending.where((op) => accepted.contains(op.name));
          if (wanted.isEmpty) {
            continue;
          }
          final batch = await openSyncFromPc(
            keys: keys,
            pcSigPub: pairing.pcSigPubBytes,
            mailbox: mailbox,
            message: item.message,
          );
          final values = await batch.openValues(privateKey);
          for (final op in wanted) {
            final bytes = utf8Bytes(values[op.name]!);
            try {
              stored[op.name] = StoredCredential(
                name: op.name,
                cipher: await security.encryptCredential(
                  value: bytes,
                  aad: credentialAad(mailbox, op.name),
                  prompt: prompt,
                  createIfMissing: false,
                ),
                savedAt: nowSeconds(),
                type: op.type,
                share: CredentialShare.shared,
              );
              seqs[op.name] = item.message.seq;
            } finally {
              zeroBytes(bytes);
            }
          }
        }
      } on SecurityException catch (error) {
        throw _credentialError(error.code);
      } on ProtocolException {
        throw const CredentialException('error');
      } finally {
        zeroBytes(privateKey);
        _approvalInProgress = false;
      }
    }
    await _updateDroppingRules(mailbox, (current) {
      // Con la huella abierta pudo llegar un valor más nuevo o un borrado: se
      // guarda solo lo que sigue siendo lo mismo que se mostró.
      final waiting = <String, int>{
        for (final item in current.sync.incoming)
          for (final op in item.pending) op.name: item.message.seq,
      };
      final before = <String, int>{
        for (final item in pairing.sync.incoming)
          for (final op in item.pending) op.name: item.message.seq,
      };
      final resolved = shown
          .where((name) => waiting[name] == before[name])
          .toSet();
      final credentials = List<StoredCredential>.of(current.credentials);
      for (final name in resolved) {
        final record = stored[name];
        final index = credentials.indexWhere((item) => item.name == name);
        if (record == null || waiting[name] != seqs[name]) {
          if (index >= 0 && credentials[index].isShared) {
            // Se queda con la suya: el PC tiene otra y se puede actualizar.
            credentials[index] = credentials[index].copyWith(
              share: CredentialShare.outdated,
            );
          }
          continue;
        }
        if (index < 0) {
          credentials.add(record);
        } else {
          credentials[index] = record;
        }
      }
      return current.copyWith(
        credentials: List<StoredCredential>.unmodifiable(credentials),
        sync: current.sync.withoutIncoming(resolved),
      );
    });
  }

  // ---------------------------------------------------------------- Enviar

  /// «Tener también en este PC»: manda los valores a su bóveda con la huella.
  Future<void> shareCredentials({
    required String mailbox,
    required Set<String> names,
  }) async {
    if (names.isEmpty) {
      return;
    }
    await _signedSync(
      mailbox: mailbox,
      names: names,
      title: deviceL10n.promptSyncSend,
      prepare: (pairing) async {
        final changes = <SyncChange>[];
        for (final name in names) {
          final credential = pairing.credentialByName(name);
          if (credential == null) {
            throw const CredentialException('missing');
          }
          changes.add(await _changeFor(mailbox, credential));
        }
        return _draft(pairing, changes);
      },
      apply: (pairing) => pairing.copyWith(
        credentials: _mapCredentials(
          pairing,
          names,
          (item) => item.copyWith(share: CredentialShare.shared),
        ),
      ),
    );
  }

  /// El PC mandó otra con el mismo nombre y nadie la ha visto: mandar la de
  /// aquí la borraría sin avisar.
  void _rejectIncomingConflict(StoredPairing pairing, Set<String> names) {
    if (pairing.sync.pending.any((op) => names.contains(op.name))) {
      throw const CredentialException('incomingConflict');
    }
  }

  /// Deja la credencial solo en el celular y la borra de la bóveda del PC.
  Future<void> unshareCredential({
    required String mailbox,
    required String name,
  }) async {
    final pairing = _requirePairing(mailbox);
    final messages = await _deleteMessages(pairing, {name});
    await _storeCredentialUpdate(mailbox, (current) {
      final queued = _queue(current, pairing, messages);
      return queued.copyWith(
        credentials: _mapCredentials(current, {
          name,
        }, (item) => item.copyWith(share: CredentialShare.none)),
        sync: queued.sync.withoutIncoming({name}, upTo: pairing.sync.ack),
      );
    });
    unawaited(_runSync(mailbox));
  }

  /// Borra una o varias credenciales y, de las compartidas, también la copia de
  /// la bóveda del PC. Con [everywhere], las del mismo nombre en los demás PC.
  Future<void> deleteCredentials({
    required String mailbox,
    required Set<String> names,
    bool everywhere = false,
  }) async {
    if (storageBlocked) {
      throw const CredentialException('stateUnavailable');
    }
    await pruneExpiredAutoRules();
    final now = nowSeconds();
    final origin = <String, StoredPairing>{};
    final messages = <String, List<SyncMessage>>{};
    for (final pairing in _pairings) {
      final present = pairing.credentials
          .where((item) => names.contains(item.name))
          .toList(growable: false);
      if (present.isEmpty || (pairing.mailbox != mailbox && !everywhere)) {
        continue;
      }
      origin[pairing.mailbox] = pairing;
      messages[pairing.mailbox] = await _deleteMessages(
        pairing,
        present.where((item) => item.isShared).map((i) => i.name).toSet(),
      );
    }
    if (origin.isEmpty) {
      return;
    }
    await _exclusive(() async {
      final orphanKeys = <String>[];
      final previous = _pairings;
      final next = <StoredPairing>[];
      for (final current in _pairings) {
        final before = origin[current.mailbox];
        if (before == null) {
          next.add(current);
          continue;
        }
        final shared = current.credentials
            .where((item) => names.contains(item.name) && item.isShared)
            .map((item) => item.name)
            .toSet();
        final queued = _queue(current, before, messages[current.mailbox]!);
        var updated = queued.copyWith(
          credentials: List<StoredCredential>.unmodifiable(
            current.credentials.where((item) => !names.contains(item.name)),
          ),
          sync: queued.sync.withoutIncoming(shared, upTo: before.sync.ack),
        );
        if (_leavesRuleKeyOrphan(current, updated, now)) {
          updated = updated.copyWith(clearDeliveredAutoKey: true);
          orphanKeys.add(current.mailbox);
        }
        next.add(updated);
      }
      _pairings = next;
      try {
        await _persist();
      } catch (_) {
        _pairings = previous;
        throw const CredentialException('secureStore');
      }
      for (final item in orphanKeys) {
        try {
          await security.deleteAutoKey(mailbox: item);
        } catch (_) {
          _pairings = previous;
          try {
            await _persist();
          } catch (_) {
            // Se conserva en memoria el estado restaurado.
          }
          _notify();
          throw const CredentialException('keyDeleteFailed');
        }
      }
      _notify();
    });
    for (final item in origin.keys) {
      unawaited(_runSync(item));
    }
  }

  // -------------------------------------------------------------- Papelera

  /// Recupera una credencial borrada desde el PC. Vuelve solo al celular.
  Future<void> restoreDeleted({
    required String mailbox,
    required String name,
  }) async {
    final pairing = _requirePairing(mailbox);
    final item = pairing.deleted.where((item) => item.name == name).firstOrNull;
    if (item == null) {
      throw const CredentialException('missing');
    }
    if (pairing.credentialByName(name) != null) {
      throw const CredentialException('duplicateName');
    }
    await _storeCredentialUpdate(
      mailbox,
      (current) => current.copyWith(
        credentials: List<StoredCredential>.unmodifiable([
          ...current.credentials,
          StoredCredential(
            name: item.name,
            cipher: item.cipher,
            savedAt: nowSeconds(),
            type: item.type,
          ),
        ]),
        deleted: _without(current.deleted, name),
      ),
    );
  }

  Future<void> purgeDeleted({required String mailbox, required String name}) =>
      _storeCredentialUpdate(
        mailbox,
        (current) => current.copyWith(deleted: _without(current.deleted, name)),
      );

  Future<void> markDeletedSeen(String mailbox) async {
    final pairing = pairingForMailbox(mailbox);
    if (pairing == null || pairing.deleted.every((item) => item.seen)) {
      return;
    }
    await _storeCredentialUpdate(
      mailbox,
      (current) => current.copyWith(
        deleted: List<DeletedCredential>.unmodifiable(
          current.deleted.map((item) => item.asSeen()),
        ),
      ),
    );
  }

  List<DeletedCredential> _without(
    List<DeletedCredential> deleted,
    String name,
  ) => List<DeletedCredential>.unmodifiable(
    deleted.where((item) => item.name != name),
  );

  Future<void> _pruneDeleted() async {
    final limit = nowSeconds() - deletedCredentialLifetime.inSeconds;
    bool expired(DeletedCredential item) => item.deletedAt <= limit;
    for (final pairing in List<StoredPairing>.of(_pairings)) {
      if (!pairing.deleted.any(expired)) {
        continue;
      }
      try {
        await _storeCredentialUpdate(
          pairing.mailbox,
          (current) => current.copyWith(
            deleted: List<DeletedCredential>.unmodifiable(
              current.deleted.where((item) => !expired(item)),
            ),
          ),
        );
      } on CredentialException {
        // Se reintenta en la próxima consulta.
      }
    }
  }

  // --------------------------------------------------------------- Piezas

  List<StoredCredential> _mapCredentials(
    StoredPairing pairing,
    Set<String> names,
    StoredCredential Function(StoredCredential item) update,
  ) => List<StoredCredential>.unmodifiable(
    pairing.credentials.map(
      (item) => names.contains(item.name) ? update(item) : item,
    ),
  );

  CredentialException _credentialError(String? code) {
    final error = SecurityException(code ?? 'error');
    if (error.code == 'changed') {
      _flagRepair();
    }
    return CredentialException(_mappedSecurityError(error));
  }

  bool _leavesRuleKeyOrphan(
    StoredPairing before,
    StoredPairing after,
    int now,
  ) =>
      before.credentials.any((item) => item.autoRule != null) &&
      !after.credentials.any((item) => _isRuleActive(item, now));

  /// Como [_storeCredentialUpdate], pero si el cambio quita la última regla de
  /// entrega automática también borra su clave.
  Future<void> _updateDroppingRules(
    String mailbox,
    StoredPairing Function(StoredPairing current) update,
  ) async {
    var orphan = false;
    await _storeCredentialUpdate(mailbox, (current) {
      final updated = update(current);
      orphan = _leavesRuleKeyOrphan(current, updated, nowSeconds());
      return orphan ? updated.copyWith(clearDeliveredAutoKey: true) : updated;
    });
    if (orphan) {
      try {
        await security.deleteAutoKey(mailbox: mailbox);
      } catch (_) {
        // Sin reglas vigentes no hay respuesta automática posible.
      }
    }
  }

  _SyncDraft _draft(StoredPairing pairing, List<SyncChange> changes) {
    if (!pairing.sync.active) {
      throw const CredentialException('syncInactive');
    }
    return _SyncDraft(
      key: b64Decode(pairing.sync.phoneKey),
      to: b64Decode(pairing.sync.pcKey),
      changes: changes,
    );
  }

  /// El cambio que manda el valor guardado. Solo dentro de la ventana de la
  /// huella, justo después de autorizar.
  Future<SyncChange> _changeFor(
    String mailbox,
    StoredCredential credential,
  ) async {
    final bytes = await security.decryptCredential(
      ciphertext: credential.cipher,
      aad: credentialAad(mailbox, credential.name),
      prompt: deviceL10n.promptSyncSend,
    );
    try {
      return _setChange(credential.name, credential.type, _decodeUtf8(bytes));
    } finally {
      zeroBytes(bytes);
    }
  }

  SyncChange _setChange(String name, String type, String? value) {
    if (value == null || !canSyncValue(value)) {
      throw const CredentialException('tooLong');
    }
    return SyncChange.set(name, type, value);
  }

  int _nextSyncSeq(int last) {
    final now = _clock().millisecondsSinceEpoch;
    return now > last ? now : last + 1;
  }

  /// Los borrados no llevan secretos: van sin huella, autenticados con la clave
  /// del emparejamiento y la clave que el PC ya tiene fijada.
  Future<List<SyncMessage>> _deleteMessages(
    StoredPairing pairing,
    Set<String> names,
  ) async {
    if (names.isEmpty || !pairing.sync.active) {
      return const <SyncMessage>[];
    }
    final keys = await pairing.deriveKeys();
    final draft = _draft(pairing, names.map(SyncChange.delete).toList());
    final messages = <SyncMessage>[];
    var seq = pairing.sync.seq;
    for (final batch in splitSyncChanges(draft.changes)) {
      seq = _nextSyncSeq(seq);
      final prepared = await prepareSync(
        mailbox: pairing.mailbox,
        seq: seq,
        seen: pairing.sync.ack,
        key: draft.key,
        to: draft.to,
        changes: batch,
      );
      messages.add(await prepared.seal(keys));
    }
    return messages;
  }

  /// Deja [messages] en la cola, si el estado no cambió desde que se armaron.
  StoredPairing _queue(
    StoredPairing current,
    StoredPairing from,
    List<SyncMessage> messages,
  ) {
    if (messages.isEmpty) {
      return current;
    }
    if (current.sync.seq != from.sync.seq) {
      throw const CredentialException('error');
    }
    return current.copyWith(
      sync: current.sync.copyWith(
        seq: messages.last.seq,
        outbox: List<SyncMessage>.unmodifiable([
          ...current.sync.outbox,
          ...messages,
        ]),
      ),
    );
  }

  Future<void> _authorizeSync(String title, StoredPairing pairing) async {
    final auth = await security.authorizeApproval(
      title: title,
      subtitle: escapeUntrusted(pairing.pcName),
      description: '',
    );
    if (!auth.succeeded) {
      throw SecurityException(auth.errorCode ?? 'error');
    }
  }

  /// Pide la huella, arma los mensajes con [prepare], los firma y guarda todo
  /// junto con [apply]: o queda el cambio y su envío en cola, o nada. Falla si
  /// el PC mandó otro valor de [names], aunque llegue con la huella abierta.
  Future<void> _signedSync({
    required String mailbox,
    required String title,
    Set<String> names = const <String>{},
    required Future<_SyncDraft> Function(StoredPairing pairing) prepare,
    required StoredPairing Function(StoredPairing pairing) apply,
  }) async {
    final pairing = _requirePairing(mailbox);
    if (_requiresRepair || _approvalInProgress) {
      throw CredentialException(_requiresRepair ? 'changed' : 'error');
    }
    _rejectIncomingConflict(pairing, names);
    _approvalInProgress = true;
    var unusedSignature = false;
    try {
      await _authorizeSync(title, pairing);
      unusedSignature = true;
      final keys = await pairing.deriveKeys();
      final draft = await prepare(pairing);
      final batches = draft.changes.isEmpty
          ? const <List<SyncChange>>[<SyncChange>[]]
          : splitSyncChanges(draft.changes);
      final messages = <SyncMessage>[];
      var seq = pairing.sync.seq;
      for (final batch in batches) {
        if (!unusedSignature) {
          // Cada firma necesita su huella: solo pasa con grupos muy grandes.
          await _authorizeSync(title, pairing);
          unusedSignature = true;
        }
        seq = _nextSyncSeq(seq);
        final prepared = await prepareSync(
          mailbox: mailbox,
          seq: seq,
          seen: pairing.sync.ack,
          key: draft.key,
          to: draft.to,
          changes: batch,
        );
        final signed = await security.completeApproval(
          data: prepared.signingMessage,
        );
        unusedSignature = false;
        if (!signed.succeeded) {
          throw SecurityException(signed.errorCode ?? 'error');
        }
        messages.add(await prepared.seal(keys, signature: signed.signature));
      }
      await _updateDroppingRules(mailbox, (current) {
        _rejectIncomingConflict(current, names);
        return _queue(apply(current), pairing, messages);
      });
    } on SecurityException catch (error) {
      throw _credentialError(error.code);
    } on ProtocolException {
      throw const CredentialException('error');
    } finally {
      if (unusedSignature) {
        try {
          await security.cancelApproval();
        } catch (_) {
          // No había firma pendiente.
        }
      }
      _approvalInProgress = false;
    }
    unawaited(_runSync(mailbox));
  }

  // ------------------------------------------------------------- Transporte

  /// Llega un aviso con la app a la vista. Si trae el cambio, no hace falta
  /// llamar al Worker: se confirma en la próxima consulta de solicitudes.
  Future<void> _handleSyncPush(SyncPush push) async {
    final pairing = pairingForMailbox(push.mailbox);
    if (!syncVaults || storageBlocked || pairing == null) {
      return;
    }
    final message = push.message;
    if (message == null) {
      await _runSync(push.mailbox, pull: true);
      return;
    }
    try {
      await _receiveSync(push.mailbox, await pairing.deriveKeys(), [message]);
    } on Exception {
      // El mensaje sigue en el Worker: llega con la próxima consulta.
    }
  }

  /// Procesa lo que vino junto con las solicitudes y reintenta lo pendiente.
  Future<void> _syncAfterRequests(
    String mailbox,
    Keys keys,
    List<SyncMessage> messages,
  ) async {
    var more = false;
    try {
      more = await _receiveSync(mailbox, keys, messages);
    } on CredentialException {
      return; // No se pudo guardar: no se confirma y vuelve a llegar.
    }
    final pairing = pairingForMailbox(mailbox);
    final retry = _syncRetries[mailbox];
    final queued =
        pairing != null &&
        pairing.sync.outbox.isNotEmpty &&
        (retry == null || !_clock().isBefore(retry.at));
    if (more || queued) {
      unawaited(_runSync(mailbox, pull: more));
    }
  }

  /// Envía la cola y, con [pull], trae lo que espera. Nunca dos a la vez por
  /// buzón: el que ya corre recoge lo nuevo.
  Future<void> _runSync(String mailbox, {bool pull = false}) {
    if (pull) {
      _syncPulls.add(mailbox);
    }
    return _syncRuns[mailbox] ??= _drainSync(mailbox);
  }

  Future<void> _drainSync(String mailbox) async {
    try {
      final first = pairingForMailbox(mailbox);
      if (first == null) {
        return;
      }
      final keys = await first.deriveKeys();
      while (!_disposed) {
        await _settled();
        final pairing = pairingForMailbox(mailbox);
        final pull = _syncPulls.remove(mailbox);
        final message = pairing?.sync.outbox.firstOrNull;
        if (pairing == null || (message == null && !pull)) {
          return;
        }
        var received = const <SyncMessage>[];
        try {
          received = await worker.sync(
            baseUrl: pairing.baseUrl,
            mailbox: mailbox,
            token: keys.phoneToken,
            ack: pairing.sync.ack,
            message: message,
          );
        } on WorkerException catch (error) {
          // 409: el Worker ya lo tenía y se perdió su respuesta. 400 y 413:
          // nunca lo va a aceptar. En lo demás se reintenta más tarde.
          final settled =
              error.kind == WorkerErrorKind.conflict ||
              error.statusCode == 400 ||
              error.statusCode == 413;
          if (message == null || !settled) {
            if (error.kind != WorkerErrorKind.offline) {
              _delaySyncRetry(mailbox);
            }
            return;
          }
        }
        _syncRetries.remove(mailbox);
        if (await _receiveSync(
          mailbox,
          keys,
          received,
          delivered: message?.seq,
        )) {
          _syncPulls.add(mailbox);
        }
      }
    } on Exception {
      // Queda en la cola; se reintenta con la próxima consulta.
    } finally {
      unawaited(_syncRuns.remove(mailbox));
    }
  }

  void _delaySyncRetry(String mailbox) {
    final last = _syncRetries[mailbox]?.wait;
    var wait = last == null ? _syncRetryFirst : last * 2;
    if (wait > _syncRetryMax) {
      wait = _syncRetryMax;
    }
    _syncRetries[mailbox] = (at: _clock().add(wait), wait: wait);
  }

  /// Verifica y guarda los mensajes del PC. Los que no se pueden verificar se
  /// saltan sin confirmar nada. Devuelve si conviene pedir más.
  Future<bool> _receiveSync(
    String mailbox,
    Keys keys,
    List<SyncMessage> messages, {
    int? delivered,
  }) async {
    final pairing = pairingForMailbox(mailbox);
    if (pairing == null) {
      return false;
    }
    final batches = <(SyncMessage, SyncBatch)>[];
    for (final message in messages) {
      if (message.seq <= pairing.sync.ack) {
        continue;
      }
      try {
        final batch = await openSyncFromPc(
          keys: keys,
          pcSigPub: pairing.pcSigPubBytes,
          mailbox: mailbox,
          message: message,
        );
        batches.add((message, batch));
      } on ProtocolException {
        // Sin verificar, ni su número de orden es de fiar.
      }
    }
    if (batches.isEmpty && delivered == null) {
      return false;
    }
    batches.sort((a, b) => a.$1.seq.compareTo(b.$1.seq));
    final now = nowSeconds();
    await _updateDroppingRules(mailbox, (current) {
      var next = current;
      for (final (message, batch) in batches) {
        if (message.seq > next.sync.ack) {
          next = _applyPcBatch(next, message, batch, now);
        }
      }
      if (delivered != null) {
        next = next.copyWith(
          sync: next.sync.copyWith(
            outbox: List<SyncMessage>.unmodifiable(
              next.sync.outbox.where((item) => item.seq != delivered),
            ),
          ),
        );
      }
      return next;
    });
    final size = messages.fold<int>(0, (sum, item) => sum + item.box.length);
    return batches.isNotEmpty && size > _syncPageHint;
  }

  StoredPairing _applyPcBatch(
    StoredPairing pairing,
    SyncMessage message,
    SyncBatch batch,
    int now,
  ) {
    final sync = pairing.sync.copyWith(ack: message.seq);
    final key = b64Encode(batch.key);
    if (key != sync.pcKey) {
      // Solo la huella fija una clave. Lo que mande antes no se guarda: al
      // aceptarla, el PC vuelve a enviar todo.
      return pairing.copyWith(
        sync: key == sync.offeredKey
            ? sync
            : sync.copyWith(offeredKey: key, offerDismissed: false),
      );
    }
    if (batch.ops.isEmpty || b64Encode(batch.to) != sync.phoneKey) {
      return pairing.copyWith(sync: sync);
    }
    // El último cambio de cada nombre reemplaza a los que esperaban.
    final names = batch.ops.map((op) => op.name).toSet();
    final sets = batch.ops.where((op) => op.isSet).toList(growable: false);
    final removed = pairing.credentials
        .where(
          (item) =>
              item.isShared &&
              batch.ops.any((op) => !op.isSet && op.name == item.name),
        )
        .toList(growable: false);
    final removedNames = removed.map((item) => item.name).toSet();
    final waiting = sync.withoutIncoming(names);
    return pairing.copyWith(
      sync: waiting.copyWith(
        incoming: List<IncomingSync>.unmodifiable([
          ...waiting.incoming,
          if (sets.isNotEmpty) IncomingSync(message: message, pending: sets),
        ]),
      ),
      credentials: List<StoredCredential>.unmodifiable(
        pairing.credentials.where((item) => !removedNames.contains(item.name)),
      ),
      deleted: List<DeletedCredential>.unmodifiable([
        ...pairing.deleted.where((item) => !removedNames.contains(item.name)),
        for (final item in removed)
          DeletedCredential(
            name: item.name,
            cipher: item.cipher,
            type: item.type,
            deletedAt: now,
          ),
      ]),
    );
  }
}
