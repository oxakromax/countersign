/// Convierte caracteres de control y bidireccionales en texto visible para que
/// no puedan ocultar ni reordenar lo que se muestra.
bool needsVisibleEscape(int rune) {
  if (rune <= 0x1f || (rune >= 0x7f && rune <= 0x9f)) {
    return true;
  }
  if (rune >= 0xd800 && rune <= 0xdfff) {
    return true;
  }
  if (rune == 0x00ad ||
      (rune >= 0x0334 && rune <= 0x0338) ||
      rune == 0x034f ||
      rune == 0x061c) {
    return true;
  }
  if (rune == 0xfffd) {
    return true;
  }
  if (rune == 0x17b4 || rune == 0x17b5) {
    return true;
  }
  if (rune == 0x115f || rune == 0x1160) {
    return true;
  }
  if (rune == 0x2800 || rune == 0x3164 || rune == 0xffa0) {
    return true;
  }
  if (rune == 0x2044 || rune == 0x2215 || rune == 0x29f8 || rune == 0xff0f) {
    return true;
  }
  if (rune >= 0x180b && rune <= 0x180f) {
    return true;
  }
  if (rune >= 0x13430 && rune <= 0x1343f) {
    return true;
  }
  if (rune >= 0x1bca0 && rune <= 0x1bca3) {
    return true;
  }
  if (rune == 0x1d159) {
    return true;
  }
  if (rune >= 0x1d173 && rune <= 0x1d17a) {
    return true;
  }
  if (rune == 0x200e || rune == 0x200f) {
    return true;
  }
  if (rune >= 0x200b && rune <= 0x200f) {
    return true;
  }
  if (rune == 0x2028 || rune == 0x2029) {
    return true;
  }
  if (rune >= 0x202a && rune <= 0x202e) {
    return true;
  }
  if (rune >= 0x2060 && rune <= 0x206f) {
    return true;
  }
  if (rune >= 0xfe00 && rune <= 0xfe0f) {
    return true;
  }
  if (rune == 0xfeff) {
    return true;
  }
  if (rune >= 0xfff0 && rune <= 0xfffb) {
    return true;
  }
  if (rune >= 0xe0000 && rune <= 0xe0fff) {
    return true;
  }
  // Espacios que no son el espacio ASCII U+0020.
  if (rune == 0x00a0 ||
      rune == 0x1680 ||
      (rune >= 0x2000 && rune <= 0x200a) ||
      rune == 0x202f ||
      rune == 0x205f ||
      rune == 0x3000) {
    return true;
  }
  return false;
}

// El análisis no reconoce esta propiedad Unicode; el motor de Dart sí.
final RegExp _pictographPattern = RegExp(
  // ignore: valid_regexps
  r'^\p{Extended_Pictographic}$',
  unicode: true,
);

bool _isPictograph(int rune) =>
    _pictographPattern.hasMatch(String.fromCharCode(rune));

/// Igual que [escapeUntrusted], pero deja pasar los invisibles que forman parte
/// de un emoji común (variación U+FE0F y unión U+200D entre dos emojis). Solo
/// para el motivo: en comandos, carpetas y nombres siempre se marcan.
String escapeUntrustedReason(String input) {
  final runes = input.runes.toList(growable: false);
  final out = StringBuffer();
  var afterEmoji = false;
  for (var i = 0; i < runes.length; i++) {
    final rune = runes[i];
    final joinsEmoji =
        rune == 0x200d &&
        afterEmoji &&
        i + 1 < runes.length &&
        _isPictograph(runes[i + 1]);
    final stylesEmoji = rune == 0xfe0f && i > 0 && _isPictograph(runes[i - 1]);
    if (joinsEmoji || stylesEmoji) {
      out.writeCharCode(rune);
      continue;
    }
    out.write(escapeUntrusted(String.fromCharCode(rune)));
    final isSkinTone = rune >= 0x1f3fb && rune <= 0x1f3ff;
    afterEmoji = _isPictograph(rune) || (isSkinTone && afterEmoji);
  }
  return out.toString();
}

String escapeUntrusted(String input) {
  final out = StringBuffer();
  for (final rune in input.runes) {
    if (needsVisibleEscape(rune)) {
      final hex = rune.toRadixString(16).toUpperCase().padLeft(4, '0');
      out.write('[U+$hex]');
    } else {
      out.writeCharCode(rune);
    }
  }
  return out.toString();
}

final RegExp _letterPattern = RegExp(r'\p{L}', unicode: true);

bool _isCommonLetter(int rune) {
  return (rune >= 0x41 && rune <= 0x5a) ||
      (rune >= 0x61 && rune <= 0x7a) ||
      (rune >= 0x00c0 && rune <= 0x017f);
}

/// Avisa si hay letras poco comunes: solo ASCII y U+00C0–U+017F cuentan como
/// comunes. Las tildes, la ñ y los emojis no cuentan.
bool hasNonLatinLetters(String input) {
  for (final rune in input.runes) {
    final char = String.fromCharCode(rune);
    if (_letterPattern.hasMatch(char) && !_isCommonLetter(rune)) {
      return true;
    }
  }
  return false;
}
