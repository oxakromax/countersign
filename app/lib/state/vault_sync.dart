part of 'app_controller.dart';

/// Cuánto se guarda una credencial borrada desde el PC por si fue un error.
const Duration deletedCredentialLifetime = Duration(days: 30);

/// Con más texto que esto en una entrega, pueden quedar mensajes en el Worker:
/// cada página llega hasta 48 KiB y una caja hasta unos 40.
const int _syncPageHint = 8 * 1024;

/// Espera para reintentar un envío que el Worker rechazó: se duplica cada vez.
const Duration _syncRetryFirst = Duration(seconds: 30);
const Duration _syncRetryMax = Duration(minutes: 15);

/// Páginas que el proceso de fondo recoge del Worker en un solo aviso.
const int _backgroundSyncPages = 4;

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
  List<DeletedCredential> get deleted =>
      pairing.deleted.where((item) => !item.seen).toList(growable: false);

  bool get isEmpty => !offer && deleted.isEmpty;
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

/// Mensajes del celular ya armados y, si llevan el catálogo, su huella.
class _Outgoing {
  const _Outgoing(this.messages, {this.catalogKey});

  final List<SyncMessage> messages;
  final String? catalogKey;
}

/// Con tantos mensajes sin confirmar, el catálogo espera: se manda cuando se
/// vacíe la cola.
const int _catalogOutboxMax = 16;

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
      // Lo sellado con la clave anterior se abre ahora, mientras la huella
      // está abierta y esa clave todavía existe. Lo que no se pueda abrir se
      // pierde: con la clave nueva ya no habría cómo.
      dropUnopenable: true,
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
            pairing.credentials
                .where((item) => !item.isSealed)
                .map((item) => item.copyWith(share: CredentialShare.none)),
          ),
          deleted: List<DeletedCredential>.unmodifiable(
            pairing.deleted.where((item) => !item.isSealed),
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

  /// El PC cambió o borró alguno de [names] mientras se abría la huella: gana
  /// el del PC, así que no se manda ni se marca nada sobre un valor que ya no
  /// es el que se preparó.
  void _rejectChangedValues(
    StoredPairing before,
    StoredPairing now,
    Set<String> names,
  ) {
    for (final name in names) {
      final was = before.credentialByName(name);
      final is_ = now.credentialByName(name);
      if ((was == null) != (is_ == null) ||
          (was != null && !was.hasSameValue(is_!))) {
        throw const CredentialException('incomingConflict');
      }
    }
  }

  /// Deja la credencial solo en el celular y la borra de la bóveda del PC.
  Future<void> unshareCredential({
    required String mailbox,
    required String name,
  }) async {
    await _withSyncSeq(() async {
      final pairing = _requirePairing(mailbox);
      final outgoing = await _deleteMessages(pairing, {name});
      await _storeCredentialUpdate(mailbox, (current) {
        final queued = _queue(
          current,
          pairing,
          outgoing.messages,
          catalogKey: outgoing.catalogKey,
        );
        return queued.copyWith(
          credentials: _mapCredentials(current, {
            name,
          }, (item) => item.copyWith(share: CredentialShare.none)),
        );
      });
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
    final touched = await _withSyncSeq(
      () => _deleteCredentialsLocked(mailbox, names, everywhere),
    );
    for (final item in touched) {
      unawaited(_runSync(item));
    }
  }

  Future<Iterable<String>> _deleteCredentialsLocked(
    String mailbox,
    Set<String> names,
    bool everywhere,
  ) async {
    final now = nowSeconds();
    final origin = <String, StoredPairing>{};
    final messages = <String, _Outgoing>{};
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
        after: pairing.copyWith(
          credentials: List<StoredCredential>.unmodifiable(
            pairing.credentials.where((item) => !names.contains(item.name)),
          ),
        ),
      );
    }
    if (origin.isEmpty) {
      return const <String>[];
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
        final outgoing = messages[current.mailbox]!;
        final queued = _queue(
          current,
          before,
          outgoing.messages,
          catalogKey: outgoing.catalogKey,
        );
        var updated = queued.copyWith(
          credentials: List<StoredCredential>.unmodifiable(
            current.credentials.where((item) => !names.contains(item.name)),
          ),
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
    return origin.keys;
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
            sealedSeq: item.sealedSeq,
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
    var source = credential;
    if (source.isSealed) {
      // Ya se abrió al pedir la huella: el valor vive ahora en el estado.
      final opened = pairingForMailbox(mailbox)?.credentialByName(source.name);
      if (opened == null || opened.isSealed) {
        throw const CredentialException('error');
      }
      source = opened.copyWith(type: source.type);
    }
    final bytes = await security.decryptCredential(
      ciphertext: source.cipher,
      aad: credentialAad(mailbox, source.name),
      prompt: deviceL10n.promptSyncSend,
    );
    try {
      return _setChange(source.name, source.type, _decodeUtf8(bytes));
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
  /// del emparejamiento y la clave que el PC ya tiene fijada. Llevan el
  /// catálogo que tendrá el celular después de borrar, [after].
  Future<_Outgoing> _deleteMessages(
    StoredPairing pairing,
    Set<String> names, {
    StoredPairing? after,
  }) async {
    if (names.isEmpty || !pairing.sync.active) {
      return const _Outgoing(<SyncMessage>[]);
    }
    final keys = await pairing.deriveKeys();
    final draft = _draft(pairing, names.map(SyncChange.delete).toList());
    final catalog = _catalogFor(after ?? pairing, now: nowSeconds());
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
        catalog: catalog,
      );
      messages.add(await prepared.seal(keys));
    }
    return _Outgoing(
      messages,
      catalogKey: catalog == null ? null : await _catalogKey(after ?? pairing),
    );
  }

  /// Deja [messages] en la cola, si el estado no cambió desde que se armaron.
  StoredPairing _queue(
    StoredPairing current,
    StoredPairing from,
    List<SyncMessage> messages, {
    String? catalogKey,
  }) {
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
        catalogSent: catalogKey,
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
    bool dropUnopenable = false,
    required Future<_SyncDraft> Function(StoredPairing pairing) prepare,
    required StoredPairing Function(StoredPairing pairing) apply,
  }) async {
    // Otra huella abierta, o un estado que pide reparar: se dice de inmediato,
    // sin esperar el turno de los mensajes.
    if (_requiresRepair || _approvalInProgress) {
      throw CredentialException(_requiresRepair ? 'changed' : 'error');
    }
    await _withSyncSeq(
      () => _signedSyncLocked(
        mailbox: mailbox,
        title: title,
        names: names,
        dropUnopenable: dropUnopenable,
        prepare: prepare,
        apply: apply,
      ),
    );
  }

  Future<void> _signedSyncLocked({
    required String mailbox,
    required String title,
    required Set<String> names,
    required bool dropUnopenable,
    required Future<_SyncDraft> Function(StoredPairing pairing) prepare,
    required StoredPairing Function(StoredPairing pairing) apply,
  }) async {
    var pairing = _requirePairing(mailbox);
    if (_requiresRepair || _approvalInProgress) {
      throw CredentialException(_requiresRepair ? 'changed' : 'error');
    }
    _approvalInProgress = true;
    var unusedSignature = false;
    try {
      await _authorizeSync(title, pairing);
      unusedSignature = true;
      // La misma huella abre lo que llegó del PC sin abrir.
      await _unsealRaw(mailbox, title, tolerant: dropUnopenable);
      pairing = _requirePairing(mailbox);
      final keys = await pairing.deriveKeys();
      final draft = await prepare(pairing);
      // El catálogo que tendrá el celular al terminar. Solo va en los mensajes
      // sin valores: con valores la caja podría pasar el límite del Worker.
      List<CatalogEntry>? catalog;
      try {
        catalog = _catalogFor(apply(pairing), now: nowSeconds());
      } on Object {
        catalog = null; // el error, si lo hay, sale al guardar
      }
      var catalogSent = false;
      final batches = draft.changes.isEmpty
          ? const <List<SyncChange>>[<SyncChange>[]]
          : splitSyncChanges(draft.changes);
      final messages = <SyncMessage>[];
      var seq = pairing.sync.seq;
      final localSeqs = <String, int>{};
      for (final batch in batches) {
        if (!unusedSignature) {
          // Cada firma necesita su huella: solo pasa con grupos muy grandes.
          await _authorizeSync(title, pairing);
          unusedSignature = true;
        }
        seq = _nextSyncSeq(seq);
        final withCatalog =
            catalog != null && batch.every((change) => change.value == null);
        catalogSent = catalogSent || withCatalog;
        final prepared = await prepareSync(
          mailbox: mailbox,
          seq: seq,
          seen: pairing.sync.ack,
          key: draft.key,
          to: draft.to,
          changes: batch,
          catalog: withCatalog ? catalog : null,
        );
        final signed = await security.completeApproval(
          data: prepared.signingMessage,
        );
        unusedSignature = false;
        if (!signed.succeeded) {
          throw SecurityException(signed.errorCode ?? 'error');
        }
        messages.add(await prepared.seal(keys, signature: signed.signature));
        for (final change in batch) {
          if (change.value != null) {
            localSeqs[change.name] = seq;
          }
        }
      }
      final prepared = pairing;
      final catalogKey = catalogSent ? await _catalogKey(apply(pairing)) : null;
      await _updateDroppingRules(mailbox, (current) {
        _rejectChangedValues(prepared, current, names);
        final applied = apply(current);
        // Recuerda qué mensaje firmó cada valor, para no perderlo si el PC
        // manda el suyo sin haberlo visto.
        final marked = localSeqs.isEmpty
            ? applied
            : applied.copyWith(
                credentials: List<StoredCredential>.unmodifiable(
                  applied.credentials.map((item) {
                    final mark = localSeqs[item.name];
                    return mark == null || item.isSealed
                        ? item
                        : item.copyWith(localSeq: mark);
                  }),
                ),
              );
        return _queue(marked, prepared, messages, catalogKey: catalogKey);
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

  // -------------------------------------------------------------- Catálogo

  /// Lo que el celular le dice al PC que tiene: nombre y tipo de cada
  /// credencial (compartida o no, sellada o no) y si una regla automática
  /// respondería por ella ahora: vigente en [now] y con la clave ya entregada
  /// al PC. Nunca valores. Null si la sincronización no está activa.
  List<CatalogEntry>? _catalogFor(StoredPairing pairing, {required int now}) {
    if (!pairing.sync.active) {
      return null;
    }
    final delivered = pairing.activeDeliveredAutoKey != null;
    final catalog = <CatalogEntry>[];
    for (final item in pairing.credentials) {
      if (!isValidCredentialName(item.name) ||
          (item.type != inputTypeSecret && item.type != inputTypeText)) {
        continue;
      }
      final rule = item.autoRule;
      final auto = rule != null && delivered && rule.isActiveAt(now)
          ? (rule.expiresAt == null
                ? catalogAutoForever
                : rule.expiresAt! * 1000)
          : catalogAutoNone;
      catalog.add(CatalogEntry(item.name, item.type, auto));
    }
    catalog.sort((a, b) => a.name.compareTo(b.name));
    final limited = List<CatalogEntry>.unmodifiable(catalog.take(maxCatalog));
    // Si algo no cuadra (nombres repetidos), mejor sin catálogo que fallar.
    return validCatalog(limited) ? limited : null;
  }

  /// Huella del catálogo sin contar que una regla venza por el paso del
  /// tiempo: el PC lo sabe con su propio reloj, así que eso no se reenvía.
  Future<String> _catalogKey(StoredPairing pairing) async =>
      catalogDigest(_catalogFor(pairing, now: 0) ?? const <CatalogEntry>[]);

  /// Revisa, tras cada cambio guardado, si el catálogo de algún PC cambió desde
  /// el último que se mandó y, si es así, deja en la cola un mensaje con solo
  /// el catálogo: sin huella, porque no lleva ningún valor.
  void _scheduleCatalogSync() {
    if (_disposed || !syncVaults || !_initialized || storageBlocked) {
      return;
    }
    if (_catalogRunning) {
      _catalogAgain = true;
      return;
    }
    if (!_pairings.any((pairing) => pairing.sync.active)) {
      return;
    }
    _catalogRunning = true;
    unawaited(_syncCatalogs());
  }

  Future<void> _syncCatalogs() async {
    try {
      do {
        _catalogAgain = false;
        for (final pairing in List<StoredPairing>.of(_pairings)) {
          if (_disposed) {
            return;
          }
          try {
            await _queueCatalog(pairing.mailbox);
          } on CredentialException {
            // Cambió el estado mientras tanto: el cambio avisa y se revisa otra vez.
          } on ProtocolException {
            // No se pudo armar: se intenta con el próximo cambio.
          }
        }
      } while (_catalogAgain && !_disposed);
    } on Exception {
      // Se reintenta con el próximo cambio guardado.
    } finally {
      _catalogRunning = false;
    }
  }

  Future<void> _queueCatalog(String mailbox) => _withSyncSeq(() async {
    final pairing = pairingForMailbox(mailbox);
    if (pairing == null ||
        !pairing.sync.active ||
        _requiresRepair ||
        pairing.sync.outbox.length >= _catalogOutboxMax) {
      return;
    }
    final key = await _catalogKey(pairing);
    if (key == pairing.sync.catalogSent) {
      return;
    }
    final catalog = _catalogFor(pairing, now: nowSeconds())!;
    final prepared = await prepareSync(
      mailbox: mailbox,
      seq: _nextSyncSeq(pairing.sync.seq),
      seen: pairing.sync.ack,
      key: b64Decode(pairing.sync.phoneKey),
      to: b64Decode(pairing.sync.pcKey),
      changes: const <SyncChange>[],
      catalog: catalog,
    );
    final message = await prepared.seal(await pairing.deriveKeys());
    await _storeCredentialUpdate(mailbox, (current) {
      if (current.sync.pcKey != pairing.sync.pcKey ||
          current.sync.phoneKey != pairing.sync.phoneKey) {
        throw const CredentialException('error');
      }
      return _queue(current, pairing, [message], catalogKey: key);
    });
    unawaited(_runSync(mailbox));
  });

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
    _scheduleCatalogSync();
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

  /// Verifica los mensajes del PC con la firma del PC y la clave del
  /// emparejamiento. Los que no se pueden verificar se saltan sin confirmar
  /// nada: sin verificar, ni su número de orden es de fiar.
  Future<List<(SyncMessage, SyncBatch)>> _verifyPcMessages(
    StoredPairing pairing,
    Keys keys,
    List<SyncMessage> messages,
  ) async {
    final batches = <(SyncMessage, SyncBatch)>[];
    for (final message in messages) {
      if (message.seq <= pairing.sync.ack) {
        continue;
      }
      try {
        final batch = await openSyncFromPc(
          keys: keys,
          pcSigPub: pairing.pcSigPubBytes,
          mailbox: pairing.mailbox,
          message: message,
        );
        batches.add((message, batch));
      } on ProtocolException {
        // Sin verificar.
      }
    }
    batches.sort((a, b) => a.$1.seq.compareTo(b.$1.seq));
    return batches;
  }

  StoredPairing _applyPcBatches(
    StoredPairing current,
    List<(SyncMessage, SyncBatch)> batches,
    int now,
  ) {
    var next = current;
    for (final (message, batch) in batches) {
      if (message.seq > next.sync.ack) {
        next = _applyPcBatch(next, message, batch, now);
      }
    }
    return next;
  }

  /// Verifica y guarda los mensajes del PC. Devuelve si conviene pedir más.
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
    final batches = await _verifyPcMessages(pairing, keys, messages);
    if (batches.isEmpty && delivered == null) {
      return false;
    }
    final now = nowSeconds();
    await _updateDroppingRules(mailbox, (current) {
      var next = _applyPcBatches(current, batches, now);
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

  /// Un lote del PC verificado: cada valor queda guardado y sellado, sin huella
  /// y sin elegir. El valor sigue cifrado a la clave del celular (solo se abre
  /// con la huella), pero el nombre y el tipo ya se muestran. Gana el PC.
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
    final sets = batch.ops.where((op) => op.isSet).toList(growable: false);
    final removed = pairing.credentials
        .where(
          (item) =>
              item.isShared &&
              batch.ops.any((op) => !op.isSet && op.name == item.name),
        )
        .toList(growable: false);
    final removedNames = removed.map((item) => item.name).toSet();
    return pairing
        .copyWith(
          sync: sync,
          credentials: List<StoredCredential>.unmodifiable(
            pairing.credentials.where(
              (item) => !removedNames.contains(item.name),
            ),
          ),
          deleted: List<DeletedCredential>.unmodifiable([
            ...pairing.deleted.where(
              (item) => !removedNames.contains(item.name),
            ),
            for (final item in removed)
              DeletedCredential(
                name: item.name,
                cipher: item.cipher,
                type: item.type,
                deletedAt: now,
                sealedSeq: item.sealedSeq,
              ),
          ]),
        )
        .withSealed(message, sets, now, seen: batch.seen);
  }

  // ------------------------------------------------------------ Abrir sellado

  /// Con la huella ya abierta, abre los valores que llegaron del PC y siguen
  /// sellados y los cifra con la llave de credenciales, como cualquier otra.
  /// Abre todos, no solo el que se necesita, para que lo sellado dure poco.
  /// Sin nada sellado no hace nada. Con [tolerant], lo que no se puede abrir se
  /// deja como está en vez de fallar (solo al cambiar la clave del celular).
  /// Lanza [SecurityException] o [ProtocolException]; nunca deja valores en
  /// claro más allá de esta llamada.
  Future<void> _unsealRaw(
    String mailbox,
    String prompt, {
    bool tolerant = false,
  }) async {
    final pairing = pairingForMailbox(mailbox);
    if (pairing == null) {
      return;
    }
    final credentials = pairing.credentials
        .where((item) => item.isSealed)
        .toList(growable: false);
    final trashed = pairing.deleted
        .where((item) => item.isSealed)
        .toList(growable: false);
    if (credentials.isEmpty && trashed.isEmpty) {
      return;
    }
    if (pairing.sync.phoneKeyCipher.isEmpty) {
      throw const ProtocolException();
    }
    final opened = <String, String>{};
    final openedTrash = <String, String>{};
    Uint8List? privateKey;
    try {
      privateKey = await security.decryptCredential(
        ciphertext: pairing.sync.phoneKeyCipher,
        aad: syncKeyAad(mailbox),
        prompt: prompt,
      );
      final keys = await pairing.deriveKeys();
      final values = <int, Map<String, String>?>{};
      Future<String?> reseal(int seq, String name) async {
        if (!values.containsKey(seq)) {
          try {
            final message = pairing.sync.sealedMessage(seq);
            if (message == null) {
              throw const ProtocolException();
            }
            final batch = await openSyncFromPc(
              keys: keys,
              pcSigPub: pairing.pcSigPubBytes,
              mailbox: mailbox,
              message: message,
            );
            if (b64Encode(batch.key) != pairing.sync.pcKey) {
              throw const ProtocolException();
            }
            values[seq] = await batch.openValues(privateKey!);
          } on ProtocolException {
            if (!tolerant) {
              rethrow;
            }
            values[seq] = null;
          }
        }
        final value = values[seq]?[name];
        if (value == null) {
          if (tolerant) {
            return null;
          }
          throw const ProtocolException();
        }
        final bytes = utf8Bytes(value);
        try {
          return await security.encryptCredential(
            value: bytes,
            aad: credentialAad(mailbox, name),
            prompt: prompt,
            createIfMissing: false,
          );
        } finally {
          zeroBytes(bytes);
        }
      }

      for (final item in credentials) {
        final cipher = await reseal(item.sealedSeq!, item.name);
        if (cipher != null) {
          opened['${item.sealedSeq}/${item.name}'] = cipher;
        }
      }
      for (final item in trashed) {
        final cipher = await reseal(item.sealedSeq!, item.name);
        if (cipher != null) {
          openedTrash['${item.sealedSeq}/${item.name}'] = cipher;
        }
      }
    } finally {
      zeroBytes(privateKey);
    }
    // Solo lo que sigue igual que cuando se abrió: si el PC mandó otro valor
    // mientras tanto, ese se queda sellado.
    await _storeCredentialUpdate(
      mailbox,
      (current) => current.copyWith(
        credentials: List<StoredCredential>.unmodifiable(
          current.credentials.map((item) {
            final cipher = opened['${item.sealedSeq}/${item.name}'];
            return item.isSealed && cipher != null
                ? item.copyWith(cipher: cipher)
                : item;
          }),
        ),
        deleted: List<DeletedCredential>.unmodifiable(
          current.deleted.map((item) {
            final cipher = openedTrash['${item.sealedSeq}/${item.name}'];
            return item.isSealed && cipher != null
                ? item.unsealed(cipher)
                : item;
          }),
        ),
      ),
    );
  }

  /// [_unsealRaw] para quien responde con [CredentialException].
  Future<void> _unseal(String mailbox, String prompt) async {
    try {
      await _unsealRaw(mailbox, prompt);
    } on SecurityException catch (error) {
      throw _credentialError(error.code);
    } on ProtocolException {
      throw const CredentialException('error');
    }
  }

  // ------------------------------------------------------------------ Fondo

  /// Con la app cerrada llega un aviso de cambios: se verifican, se guardan
  /// sellados y listo, sin huella. Devuelve true si no queda nada que avisar;
  /// con false (un fallo, o una bóveda nueva que la persona debe aceptar) quien
  /// llama muestra el aviso genérico, y lo pendiente se recoge al abrir la app.
  ///
  /// Corre en otro isolate mientras la app puede estar viva con su propia copia
  /// del estado. Por eso [_storeFresh] lee el estado guardado justo antes de
  /// aplicar y escribir, y no confirma al Worker: la confirmación sale con la
  /// próxima consulta, y si un guardado se pisara, el Worker aún tendría el
  /// mensaje.
  Future<bool> receiveSyncInBackground(SyncPush push) async {
    if (!await _loadState() || pairingForMailbox(push.mailbox) == null) {
      return false;
    }
    final first = pairingForMailbox(push.mailbox)!;
    final keys = await first.deriveKeys();
    var inline = push.message;
    var ack = first.sync.ack;
    try {
      for (var page = 0; page < _backgroundSyncPages; page++) {
        final List<SyncMessage> messages;
        if (inline != null) {
          messages = [inline];
          inline = null;
        } else {
          // Sin confirmar nada nuevo: solo con una página llena se confirma
          // lo ya guardado para recibir la siguiente.
          messages = await worker.sync(
            baseUrl: first.baseUrl,
            mailbox: first.mailbox,
            token: keys.phoneToken,
            ack: ack,
          );
        }
        final batches = await _verifyPcMessages(first, keys, messages);
        if (batches.isEmpty) {
          break;
        }
        final now = nowSeconds();
        final saved = await _storeFresh(
          push.mailbox,
          (current) => _applyPcBatches(current, batches, now),
        );
        ack = saved.sync.ack;
        final size = messages.fold<int>(
          0,
          (sum, item) => sum + item.box.length,
        );
        if (size <= _syncPageHint) {
          break;
        }
      }
    } on Exception {
      return false;
    }
    final result = pairingForMailbox(push.mailbox);
    return result != null && !VaultNews(result).offer;
  }

  /// Aplica [update] sobre lo último que hay guardado (no sobre la copia en
  /// memoria), lo escribe y comprueba que quedó; si otro proceso lo pisó,
  /// repite. Solo toca ese emparejamiento: lo demás se conserva tal cual.
  Future<StoredPairing> _storeFresh(
    String mailbox,
    StoredPairing Function(StoredPairing current) update,
  ) => _exclusive(() async {
    for (var attempt = 0; attempt < 3; attempt++) {
      final raw = await security.readSecure(AppController._stateKey);
      if (raw == null) {
        throw const SecurityException('stateUnavailable');
      }
      final StoredState saved;
      try {
        saved = StoredState.decode(raw, nowSeconds: nowSeconds());
      } on StoredStateCorruptException {
        throw const SecurityException('stateUnavailable');
      }
      final index = saved.pairings.indexWhere(
        (item) => item.mailbox == mailbox,
      );
      if (index < 0) {
        throw const CredentialException('missingPairing');
      }
      final before = saved.pairings[index];
      var updated = update(before);
      final orphan = _leavesRuleKeyOrphan(before, updated, nowSeconds());
      if (orphan) {
        updated = updated.copyWith(clearDeliveredAutoKey: true);
      }
      final pairings = List<StoredPairing>.of(saved.pairings)
        ..[index] = updated;
      await security.writeSecure(
        AppController._stateKey,
        encodeStoredState(
          StoredState(
            pairings: pairings,
            pendingPairings: saved.pendingPairings,
            pendingResponses: saved.pendingResponses,
            answered: saved.answered,
          ),
        ),
      );
      final check = await security.readSecure(AppController._stateKey);
      StoredPairing? landed;
      if (check != null) {
        try {
          landed = StoredState.decode(
            check,
            nowSeconds: nowSeconds(),
          ).pairings.where((item) => item.mailbox == mailbox).firstOrNull;
        } on StoredStateCorruptException {
          landed = null;
        }
      }
      if (landed != null && landed.sync.ack >= updated.sync.ack) {
        _pairings = [
          for (final item in _pairings) item.mailbox == mailbox ? landed : item,
        ];
        if (orphan) {
          try {
            await security.deleteAutoKey(mailbox: mailbox);
          } catch (_) {
            // Sin reglas vigentes no hay respuesta automática posible.
          }
        }
        return landed;
      }
    }
    throw const CredentialException('secureStore');
  });

  /// Antes de cada cambio guardado: si otro proceso (el de los avisos) recibió
  /// mensajes del PC desde que esta copia se leyó, esta toma lo suyo en vez de
  /// pisarlo. Solo se adopta lo que ese proceso toca: credenciales, papelera y
  /// estado de sincronización de un emparejamiento cuyo último mensaje
  /// recibido es más nuevo.
  Future<void> _adoptBackgroundSync() async {
    if (storageBlocked || _pairings.isEmpty) {
      return;
    }
    final StoredState saved;
    try {
      final raw = await security.readSecure(AppController._stateKey);
      if (raw == null) {
        return;
      }
      saved = StoredState.decode(raw, nowSeconds: nowSeconds());
    } catch (_) {
      return; // El guardado normal falla o no según su propio camino.
    }
    var changed = false;
    final next = <StoredPairing>[];
    for (final mine in _pairings) {
      final theirs = saved.pairings
          .where((item) => item.mailbox == mine.mailbox)
          .firstOrNull;
      if (theirs != null && theirs.sync.ack > mine.sync.ack) {
        next.add(
          mine.copyWith(
            credentials: theirs.credentials,
            deleted: theirs.deleted,
            sync: theirs.sync,
          ),
        );
        changed = true;
      } else {
        next.add(mine);
      }
    }
    if (changed) {
      _pairings = next;
      _notify();
    }
  }
}
