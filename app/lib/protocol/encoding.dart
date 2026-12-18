import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

/// Único error del protocolo. Nunca dice qué comprobación falló.
class ProtocolException implements Exception {
  const ProtocolException();

  @override
  String toString() => 'ProtocolException';
}

const int protocolVersion = 1;
const int requestVersionV1 = 1;
const int requestVersionV2 = 2;
const String inputTypeSecret = 'secret';
const String inputTypeText = 'text';
const int maxInputs = 8;
const String decisionApprove = 'approve';
const String decisionDeny = 'deny';
const String algES256 = 'ES256';
const String algES256A = 'ES256A';
const String algHS256 = 'HS256';
const int maxRememberSeconds = 28800;
const int maxValuesBytes = 16384;
const int maxSecretBytes = maxValuesBytes;
const int padBlock = 256;
const String protocolPrefix = 'vistobueno/v1/';

/// Base64url sin relleno, como exige el protocolo.
String b64Encode(List<int> bytes) {
  final encoded = base64Url.encode(bytes);
  final end = encoded.endsWith('==')
      ? encoded.length - 2
      : encoded.endsWith('=')
      ? encoded.length - 1
      : encoded.length;
  return encoded.substring(0, end);
}

final RegExp _b64UrlPattern = RegExp(r'^[A-Za-z0-9_-]+$');

/// Decodificación estricta: sin relleno, sin caracteres raros y canónica.
Uint8List b64Decode(String value) {
  if (value.isEmpty) {
    return Uint8List(0);
  }
  if (!_b64UrlPattern.hasMatch(value) || value.length % 4 == 1) {
    throw const ProtocolException();
  }
  final padded = value.padRight((value.length + 3) & ~3, '=');
  late final List<int> decoded;
  try {
    decoded = base64Url.decode(padded);
  } catch (_) {
    throw const ProtocolException();
  }
  if (b64Encode(decoded) != value) {
    throw const ProtocolException();
  }
  return Uint8List.fromList(decoded);
}

Uint8List utf8Bytes(String value) => Uint8List.fromList(utf8.encode(value));

/// Codificación LP: uint32 big-endian con el largo y luego los bytes.
Uint8List lp(List<List<int>> fields) {
  final total = fields.fold<int>(0, (sum, field) => sum + 4 + field.length);
  final out = Uint8List(total);
  final data = ByteData.sublistView(out);
  var offset = 0;
  for (final field in fields) {
    data.setUint32(offset, field.length, Endian.big);
    offset += 4;
    out.setAll(offset, field);
    offset += field.length;
  }
  return out;
}

/// Sobrescribe con ceros. Nunca falla: una vista de solo lectura se deja igual.
void zeroBytes(Uint8List? bytes) {
  if (bytes == null) {
    return;
  }
  try {
    bytes.fillRange(0, bytes.length, 0);
  } on UnsupportedError {
    // Vista inmutable del canal nativo; no hay copia propia que borrar.
  }
}

bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) {
    return false;
  }
  var difference = 0;
  for (var i = 0; i < a.length; i++) {
    difference |= a[i] ^ b[i];
  }
  return difference == 0;
}

final Random _secureRandom = Random.secure();

Uint8List randomBytes(int length) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = _secureRandom.nextInt(256);
  }
  return out;
}

/// Relleno del secreto: largo uint32be || secreto || ceros hasta múltiplo de 256.
Uint8List padSecret(Uint8List secret) {
  if (secret.length > maxSecretBytes) {
    throw const ProtocolException();
  }
  final blocks = (4 + secret.length + padBlock - 1) ~/ padBlock;
  final out = Uint8List(blocks * padBlock);
  ByteData.sublistView(out).setUint32(0, secret.length, Endian.big);
  out.setAll(4, secret);
  return out;
}

Uint8List unpadSecret(Uint8List padded) {
  if (padded.length < padBlock || padded.length % padBlock != 0) {
    throw const ProtocolException();
  }
  final length = ByteData.sublistView(padded).getUint32(0, Endian.big);
  if (length > maxSecretBytes || length > padded.length - 4) {
    throw const ProtocolException();
  }
  for (var i = 4 + length; i < padded.length; i++) {
    if (padded[i] != 0) {
      throw const ProtocolException();
    }
  }
  return Uint8List.fromList(padded.sublist(4, 4 + length));
}

/// Decodifica UTF-8 estricto y falla cerrado.
String decodeUtf8Strict(List<int> bytes) {
  try {
    return utf8.decode(bytes, allowMalformed: false);
  } catch (_) {
    throw const ProtocolException();
  }
}

/// Detecta surrogates UTF-16 sueltos que no forman un carácter válido.
bool hasLoneSurrogate(String value) {
  for (var i = 0; i < value.length; i++) {
    final unit = value.codeUnitAt(i);
    if (unit >= 0xd800 && unit <= 0xdbff) {
      if (i + 1 >= value.length) {
        return true;
      }
      final next = value.codeUnitAt(i + 1);
      if (next < 0xdc00 || next > 0xdfff) {
        return true;
      }
      i++;
    } else if (unit >= 0xdc00 && unit <= 0xdfff) {
      return true;
    }
  }
  return false;
}

bool hasValidUnicode(String value) => !hasLoneSurrogate(value);

bool _containsLoneSurrogate(dynamic value) {
  if (value is String) {
    return hasLoneSurrogate(value);
  }
  if (value is List) {
    for (final item in value) {
      if (_containsLoneSurrogate(item)) {
        return true;
      }
    }
    return false;
  }
  if (value is Map) {
    for (final entry in value.entries) {
      if (entry.key is! String ||
          hasLoneSurrogate(entry.key as String) ||
          _containsLoneSurrogate(entry.value)) {
        return true;
      }
    }
  }
  return false;
}

dynamic decodeJsonStrict(List<int> bytes) {
  try {
    final decoded = jsonDecode(decodeUtf8Strict(bytes));
    if (_containsLoneSurrogate(decoded)) {
      throw const ProtocolException();
    }
    return decoded;
  } catch (error) {
    if (error is ProtocolException) {
      rethrow;
    }
    throw const ProtocolException();
  }
}
