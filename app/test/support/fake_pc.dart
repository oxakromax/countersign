import 'dart:typed_data';

import 'package:countersign/protocol/protocol.dart';
import 'package:countersign/services/security_service.dart';
import 'package:countersign/state/app_controller.dart';
import 'package:countersign/state/stored_state.dart';
import 'package:cryptography/cryptography.dart' show Ed25519;

import 'fakes.dart';

/// Bóveda del PC para pruebas: arma mensajes como el agente y abre los del
/// celular.
class FakePcVault {
  FakePcVault(this.key);

  static Future<FakePcVault> create() async =>
      FakePcVault(await newSyncKeyPair());

  final SyncKeyPair key;
  Uint8List phoneKey = Uint8List(0);
  int _seq = 1000;

  /// Último mensaje del celular que ya recibió.
  int seen = 0;

  Future<SyncMessage> send(
    List<SyncChange> changes, {
    Uint8List? to,
    String? pcSeed,
  }) async {
    final prepared = await prepareSync(
      mailbox: testMailbox,
      seq: ++_seq,
      seen: seen,
      key: key.publicKey,
      to: to ?? phoneKey,
      changes: changes,
      direction: syncFromPc,
    );
    final ed = Ed25519();
    final signature = await ed.sign(
      prepared.signingMessage,
      keyPair: await ed.newKeyPairFromSeed(b64Decode(pcSeed ?? testPcSeed)),
    );
    return prepared.seal(
      await testKeys(),
      signature: Uint8List.fromList(signature.bytes),
    );
  }

  Future<SyncMessage> greeting() => send(const <SyncChange>[]);

  Future<SyncMessage> set(String name, String value) =>
      send([SyncChange.set(name, inputTypeSecret, value)]);

  Future<SyncBatch> open(SyncMessage message) async => openSyncFromPhone(
    keys: await testKeys(),
    phoneSpki: b64Decode(testPhSpki),
    mailbox: testMailbox,
    message: message,
  );

  Future<Map<String, String>> values(SyncMessage message) async =>
      (await open(message)).openValues(key.privateKey);

  /// Emparejamiento que ya aceptó esta bóveda.
  Future<StoredPairing> activePairing({
    List<StoredCredential> credentials = const <StoredCredential>[],
    List<DeletedCredential> deleted = const <DeletedCredential>[],
    String pcName = 'PC de prueba',
  }) async {
    final own = await newSyncKeyPair();
    phoneKey = own.publicKey;
    return testStoredPairing(credentials: credentials, pcName: pcName).copyWith(
      deleted: deleted,
      sync: PairingSync(
        pcKey: b64Encode(key.publicKey),
        phoneKey: b64Encode(own.publicKey),
        phoneKeyCipher: fakeEncode(own.privateKey, syncKeyAad(testMailbox)),
      ),
    );
  }
}

/// La clave del celular firma de verdad, para que el PC de prueba verifique.
FakeSecurityService signingSecurity() =>
    FakeSecurityService()
      ..onComplete = (data) async =>
          SignOutcome.success(await signWithVectorPhoneKey(data));

StoredCredential testCredential(
  String name, {
  String value = 'valor',
  CredentialShare share = CredentialShare.none,
  AutoRule? autoRule,
}) => StoredCredential(
  name: name,
  cipher: fakeCipherFor(testMailbox, name, value),
  savedAt: 1800000000,
  share: share,
  autoRule: autoRule,
);
