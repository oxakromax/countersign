import 'package:flutter/services.dart';

enum BiometricAvailability { available, unavailable, changed }

class SecurityStatus {
  const SecurityStatus({required this.biometric, required this.hasKey});

  final BiometricAvailability biometric;
  final bool hasKey;
}

class PhoneKey {
  const PhoneKey({required this.spki, required this.securityLevel});

  final Uint8List spki;
  final String securityLevel;

  bool get isHardwareBacked =>
      securityLevel == 'strongbox' || securityLevel == 'tee';
}

class SecurityException implements Exception {
  const SecurityException(this.code);

  final String code;

  @override
  String toString() => 'SecurityException($code)';
}

class SignOutcome {
  const SignOutcome.success(Uint8List this.signature) : errorCode = null;
  const SignOutcome.failure(String this.errorCode) : signature = null;

  final Uint8List? signature;
  final String? errorCode;

  bool get succeeded => signature != null;
}

class AuthOutcome {
  const AuthOutcome.success() : errorCode = null;
  const AuthOutcome.failure(String this.errorCode);

  final String? errorCode;

  bool get succeeded => errorCode == null;
}

/// Interfaz del canal Kotlin de seguridad. En pruebas se sustituye por una
/// implementación falsa; la app real nunca aprueba sin pasar por aquí.
abstract class SecurityService {
  Future<SecurityStatus> status();

  /// Con [createIfMissing] en false, una llave ausente es «unavailable»: nunca
  /// se crea otra que reemplace la que usan los emparejamientos guardados.
  Future<PhoneKey> ensurePhoneKey({required bool createIfMissing});
  Future<void> deletePhoneKey();
  Future<String> deviceName();

  Future<AuthOutcome> authorizeApproval({
    required String title,
    required String subtitle,
    required String description,
  });
  Future<SignOutcome> completeApproval({required Uint8List data});
  Future<void> cancelApproval();

  /// Confirmación biométrica explícita, sin firma, para activar una regla.
  Future<AuthOutcome> confirmBiometric({required String prompt});

  /// SPKI de `phAuto` para el emparejamiento, o null si no existe.
  Future<Uint8List?> getAutoKeySpki({required String mailbox});
  Future<Uint8List> ensureAutoKey({required String mailbox});
  Future<void> deleteAutoKey({required String mailbox});
  Future<SignOutcome> signWithAutoKey({
    required String mailbox,
    required Uint8List data,
  });

  Future<String> encryptAutoRule({
    required Uint8List value,
    required Uint8List aad,
  });
  Future<Uint8List> decryptAutoRule({
    required String ciphertext,
    required Uint8List aad,
  });
  Future<String> reencryptAutoRule({
    required String ciphertext,
    required Uint8List oldAad,
    required Uint8List newAad,
  });

  Future<String> encryptCredential({
    required Uint8List value,
    required Uint8List aad,
    required String prompt,
    required bool createIfMissing,
  });
  Future<Uint8List> decryptCredential({
    required String ciphertext,
    required Uint8List aad,
    required String prompt,
  });
  Future<String> reencryptCredential({
    required String ciphertext,
    required Uint8List oldAad,
    required Uint8List newAad,
    required String prompt,
  });

  Future<String?> readSecure(String key);
  Future<void> writeSecure(String key, String value);
  Future<void> deleteSecure(String key);
}

class MethodChannelSecurityService implements SecurityService {
  MethodChannelSecurityService({MethodChannel? channel})
    : _channel =
          channel ?? const MethodChannel('dev.oxakromax.vistobueno/security');

  final MethodChannel _channel;

  @override
  Future<SecurityStatus> status() async {
    try {
      final raw = await _channel.invokeMethod<Object?>('securityStatus');
      final map = _asMap(raw);
      final biometric = map['biometric'];
      final hasKey = map['hasKey'];
      if (biometric is! String || hasKey is! bool) {
        throw const SecurityException('badResponse');
      }
      final availability = switch (biometric) {
        'available' => BiometricAvailability.available,
        'unavailable' => BiometricAvailability.unavailable,
        'changed' => BiometricAvailability.changed,
        _ => throw const SecurityException('badResponse'),
      };
      return SecurityStatus(biometric: availability, hasKey: hasKey);
    } on PlatformException {
      throw const SecurityException('unavailable');
    }
  }

  @override
  Future<PhoneKey> ensurePhoneKey({required bool createIfMissing}) async {
    try {
      final raw = await _channel.invokeMethod<Object?>('ensurePhoneKey', {
        'createIfMissing': createIfMissing,
      });
      final map = _asMap(raw);
      final spkiRaw = map['spki'];
      final level = map['level'];
      if (spkiRaw is! Uint8List && spkiRaw is! List) {
        throw const SecurityException('badResponse');
      }
      final spki = spkiRaw is Uint8List
          ? spkiRaw
          : Uint8List.fromList((spkiRaw as List).cast<int>());
      if (level is! String || spki.isEmpty) {
        throw const SecurityException('badResponse');
      }
      final key = PhoneKey(spki: spki, securityLevel: level);
      // Nunca se acepta una clave que no sea de hardware.
      if (!key.isHardwareBacked) {
        throw const SecurityException('noHardware');
      }
      return key;
    } on PlatformException catch (error) {
      throw SecurityException(error.code);
    }
  }

  @override
  Future<void> deletePhoneKey() async {
    try {
      await _channel.invokeMethod<void>('deletePhoneKey');
    } on PlatformException {
      throw const SecurityException('keyDeleteFailed');
    }
  }

  @override
  Future<AuthOutcome> authorizeApproval({
    required String title,
    required String subtitle,
    required String description,
  }) async {
    try {
      final raw = await _channel.invokeMethod<Object?>('beginApproval', {
        'title': title,
        'subtitle': subtitle,
        'description': description,
      });
      final map = _asMap(raw);
      if (map['ok'] == true) {
        return const AuthOutcome.success();
      }
      final code = map['code'];
      return AuthOutcome.failure(code is String ? code : 'error');
    } on PlatformException catch (error) {
      return AuthOutcome.failure(error.code);
    }
  }

  @override
  Future<SignOutcome> completeApproval({required Uint8List data}) async {
    try {
      final raw = await _channel.invokeMethod<Object?>('completeApproval', {
        'data': data,
      });
      final map = _asMap(raw);
      if (map['ok'] == true) {
        final sigRaw = map['signature'];
        if (sigRaw is! Uint8List && sigRaw is! List) {
          return const SignOutcome.failure('error');
        }
        final sig = sigRaw is Uint8List
            ? sigRaw
            : Uint8List.fromList((sigRaw as List).cast<int>());
        if (sig.isEmpty) {
          return const SignOutcome.failure('error');
        }
        return SignOutcome.success(sig);
      }
      final code = map['code'];
      return SignOutcome.failure(code is String ? code : 'error');
    } on PlatformException catch (error) {
      return SignOutcome.failure(error.code);
    }
  }

  @override
  Future<void> cancelApproval() async {
    try {
      await _channel.invokeMethod<void>('cancelApproval');
    } on PlatformException {
      // La firma pendiente ya no existe.
    }
  }

  @override
  Future<AuthOutcome> confirmBiometric({required String prompt}) async {
    try {
      final raw = await _channel.invokeMethod<Object?>('confirmBiometric', {
        'prompt': prompt,
      });
      final map = _asMap(raw);
      if (map['ok'] == true) {
        return const AuthOutcome.success();
      }
      final code = map['code'];
      return AuthOutcome.failure(code is String ? code : 'error');
    } on PlatformException catch (error) {
      return AuthOutcome.failure(error.code);
    }
  }

  Uint8List _asBytes(Object? raw) {
    // El canal entrega vistas de solo lectura: se copian para poder borrarlas.
    if (raw is Uint8List) {
      return Uint8List.fromList(raw);
    }
    if (raw is List) {
      return Uint8List.fromList(raw.cast<int>());
    }
    throw const SecurityException('badResponse');
  }

  @override
  Future<Uint8List?> getAutoKeySpki({required String mailbox}) async {
    try {
      final raw = await _channel.invokeMethod<Object?>('getAutoKeySpki', {
        'mailbox': mailbox,
      });
      if (raw == null) {
        return null;
      }
      final bytes = _asBytes(raw);
      if (bytes.isEmpty) {
        throw const SecurityException('badResponse');
      }
      return bytes;
    } on PlatformException catch (error) {
      throw SecurityException(error.code);
    }
  }

  @override
  Future<Uint8List> ensureAutoKey({required String mailbox}) async {
    try {
      final raw = await _channel.invokeMethod<Object?>('ensureAutoKey', {
        'mailbox': mailbox,
      });
      final bytes = _asBytes(raw);
      if (bytes.isEmpty) {
        throw const SecurityException('badResponse');
      }
      return bytes;
    } on PlatformException catch (error) {
      throw SecurityException(error.code);
    }
  }

  @override
  Future<void> deleteAutoKey({required String mailbox}) async {
    try {
      await _channel.invokeMethod<void>('deleteAutoKey', {'mailbox': mailbox});
    } on PlatformException {
      throw const SecurityException('keyDeleteFailed');
    }
  }

  @override
  Future<SignOutcome> signWithAutoKey({
    required String mailbox,
    required Uint8List data,
  }) async {
    try {
      final raw = await _channel.invokeMethod<Object?>('signWithAutoKey', {
        'mailbox': mailbox,
        'data': data,
      });
      if (raw == null) {
        return const SignOutcome.failure('unavailable');
      }
      final signature = _asBytes(raw);
      if (signature.isEmpty) {
        return const SignOutcome.failure('error');
      }
      return SignOutcome.success(signature);
    } on PlatformException catch (error) {
      return SignOutcome.failure(error.code);
    }
  }

  @override
  Future<String> encryptAutoRule({
    required Uint8List value,
    required Uint8List aad,
  }) async {
    try {
      final raw = await _channel.invokeMethod<Object?>('encryptAutoRule', {
        'value': value,
        'aad': aad,
      });
      if (raw is! String || raw.isEmpty) {
        throw const SecurityException('badResponse');
      }
      return raw;
    } on PlatformException catch (error) {
      throw SecurityException(
        error.code == 'noHardware' ? 'noHardware' : 'error',
      );
    }
  }

  @override
  Future<Uint8List> decryptAutoRule({
    required String ciphertext,
    required Uint8List aad,
  }) async {
    try {
      final raw = await _channel.invokeMethod<Object?>('decryptAutoRule', {
        'ciphertext': ciphertext,
        'aad': aad,
      });
      return _asBytes(raw);
    } on PlatformException catch (error) {
      throw SecurityException(error.code);
    }
  }

  @override
  Future<String> reencryptAutoRule({
    required String ciphertext,
    required Uint8List oldAad,
    required Uint8List newAad,
  }) async {
    try {
      final raw = await _channel.invokeMethod<Object?>('reencryptAutoRule', {
        'ciphertext': ciphertext,
        'oldAad': oldAad,
        'newAad': newAad,
      });
      if (raw is! String || raw.isEmpty) {
        throw const SecurityException('badResponse');
      }
      return raw;
    } on PlatformException catch (error) {
      throw SecurityException(error.code);
    }
  }

  @override
  Future<String> encryptCredential({
    required Uint8List value,
    required Uint8List aad,
    required String prompt,
    required bool createIfMissing,
  }) async {
    try {
      final raw = await _channel.invokeMethod<Object?>('encryptCredential', {
        'value': value,
        'aad': aad,
        'prompt': prompt,
        'createIfMissing': createIfMissing,
      });
      if (raw is! String || raw.isEmpty) {
        throw const SecurityException('badResponse');
      }
      return raw;
    } on PlatformException catch (error) {
      throw SecurityException(error.code);
    }
  }

  @override
  Future<Uint8List> decryptCredential({
    required String ciphertext,
    required Uint8List aad,
    required String prompt,
  }) async {
    try {
      final raw = await _channel.invokeMethod<Object?>('decryptCredential', {
        'ciphertext': ciphertext,
        'aad': aad,
        'prompt': prompt,
      });
      if (raw is Uint8List) {
        return Uint8List.fromList(raw);
      }
      if (raw is List) {
        return Uint8List.fromList(raw.cast<int>());
      }
      throw const SecurityException('badResponse');
    } on PlatformException catch (error) {
      throw SecurityException(error.code);
    }
  }

  @override
  Future<String> reencryptCredential({
    required String ciphertext,
    required Uint8List oldAad,
    required Uint8List newAad,
    required String prompt,
  }) async {
    try {
      final raw = await _channel.invokeMethod<Object?>('reencryptCredential', {
        'ciphertext': ciphertext,
        'oldAad': oldAad,
        'newAad': newAad,
        'prompt': prompt,
      });
      if (raw is! String || raw.isEmpty) {
        throw const SecurityException('badResponse');
      }
      return raw;
    } on PlatformException catch (error) {
      throw SecurityException(error.code);
    }
  }

  @override
  Future<String> deviceName() async {
    try {
      final name = await _channel.invokeMethod<String>('deviceName');
      if (name != null && name.trim().isNotEmpty) {
        return name;
      }
    } on PlatformException {
      // Se usa un nombre genérico.
    }
    return 'Celular Android';
  }

  @override
  Future<String?> readSecure(String key) async {
    try {
      return await _channel.invokeMethod<String>('secureRead', {'key': key});
    } on PlatformException catch (error) {
      throw SecurityException(
        error.code == 'secureStorePermanent'
            ? 'secureStorePermanent'
            : 'secureStore',
      );
    }
  }

  @override
  Future<void> writeSecure(String key, String value) async {
    try {
      await _channel.invokeMethod<void>('secureWrite', {
        'key': key,
        'value': value,
      });
    } on PlatformException {
      throw const SecurityException('secureStore');
    }
  }

  @override
  Future<void> deleteSecure(String key) async {
    try {
      await _channel.invokeMethod<void>('secureDelete', {'key': key});
    } on PlatformException {
      throw const SecurityException('secureStore');
    }
  }

  Map<Object?, Object?> _asMap(Object? raw) {
    if (raw is! Map) {
      throw const SecurityException('badResponse');
    }
    return raw;
  }
}
