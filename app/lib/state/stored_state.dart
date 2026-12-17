import 'dart:convert';
import 'dart:typed_data';

import '../protocol/protocol.dart';

class StoredPairing {
  const StoredPairing({
    required this.mailbox,
    required this.workerUrl,
    required this.pcName,
    required this.pcSigPub,
    required this.pairSecret,
  });

  final String mailbox;
  final String workerUrl;
  final String pcName;
  final String pcSigPub;
  final String pairSecret;

  Uri get baseUrl => Uri.parse(workerUrl);

  Uint8List get pcSigPubBytes => b64Decode(pcSigPub);

  Future<Keys> deriveKeys() {
    return deriveKeysFromSecret(b64Decode(pairSecret), mailbox);
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'mailbox': mailbox,
    'workerUrl': workerUrl,
    'pcName': pcName,
    'pcSigPub': pcSigPub,
    'pairSecret': pairSecret,
  };

  static StoredPairing fromJson(Map<String, dynamic> map) {
    final mailbox = map['mailbox'];
    final workerUrl = map['workerUrl'];
    final pcName = map['pcName'];
    final pcSigPub = map['pcSigPub'];
    final pairSecret = map['pairSecret'];
    if (mailbox is! String ||
        workerUrl is! String ||
        pcName is! String ||
        pcSigPub is! String ||
        pairSecret is! String) {
      throw const ProtocolException();
    }
    if (b64Decode(mailbox).length != 16 ||
        b64Decode(pcSigPub).length != 32 ||
        b64Decode(pairSecret).length != 32) {
      throw const ProtocolException();
    }
    final uri = Uri.tryParse(workerUrl);
    if (uri == null || uri.host.isEmpty) {
      throw const ProtocolException();
    }
    return StoredPairing(
      mailbox: mailbox,
      workerUrl: workerUrl,
      pcName: pcName,
      pcSigPub: pcSigPub,
      pairSecret: pairSecret,
    );
  }
}

/// Alias con nombre explícito para no chocar con el método de instancia.
Future<Keys> deriveKeysFromSecret(Uint8List pairSecret, String mailbox) {
  return deriveKeys(pairSecret, mailbox);
}

class StoredState {
  StoredState({required this.pairings, required this.answered});

  final List<StoredPairing> pairings;
  final AnsweredIds answered;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'v': 1,
    'pairings': pairings.map((pairing) => pairing.toJson()).toList(),
    'answered': answered.toJson(),
  };

  static StoredState empty() =>
      StoredState(pairings: <StoredPairing>[], answered: AnsweredIds());

  static StoredState decode(String? raw, {required int nowSeconds}) {
    if (raw == null || raw.isEmpty) {
      return empty();
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        throw const ProtocolException();
      }
      final map = <String, dynamic>{};
      for (final entry in decoded.entries) {
        if (entry.key is! String) {
          throw const ProtocolException();
        }
        map[entry.key as String] = entry.value;
      }
      if (map['v'] != 1) {
        throw const ProtocolException();
      }
      final rawPairings = map['pairings'];
      final rawAnswered = map['answered'];
      if (rawPairings is! List || rawAnswered is! Map) {
        throw const ProtocolException();
      }
      final pairings = <StoredPairing>[];
      final seen = <String>{};
      for (final item in rawPairings) {
        if (item is! Map) {
          throw const ProtocolException();
        }
        final itemMap = <String, dynamic>{};
        for (final entry in item.entries) {
          if (entry.key is! String) {
            throw const ProtocolException();
          }
          itemMap[entry.key as String] = entry.value;
        }
        final pairing = StoredPairing.fromJson(itemMap);
        if (!seen.add(pairing.mailbox)) {
          throw const ProtocolException();
        }
        pairings.add(pairing);
      }
      final answeredMap = <String, dynamic>{};
      for (final entry in rawAnswered.entries) {
        if (entry.key is! String) {
          throw const ProtocolException();
        }
        answeredMap[entry.key as String] = entry.value;
      }
      final answered = AnsweredIds.fromJson(answeredMap)..prune(nowSeconds);
      return StoredState(pairings: pairings, answered: answered);
    } catch (_) {
      // Estado corrupto o indescifrable: se falla cerrado y se empieza vacío.
      return empty();
    }
  }
}

String encodeStoredState(StoredState state) => jsonEncode(state.toJson());
