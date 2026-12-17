/// Convierte caracteres de control y bidireccionales en texto visible para que
/// no puedan ocultar ni reordenar lo que se muestra.
bool needsVisibleEscape(int rune) {
  if (rune <= 0x1f || (rune >= 0x7f && rune <= 0x9f)) {
    return true;
  }
  if (rune == 0x00ad || rune == 0x034f || rune == 0x061c || rune == 0x180e) {
    return true;
  }
  if (rune == 0x200e || rune == 0x200f) {
    return true;
  }
  if (rune >= 0x200b && rune <= 0x200f) {
    return true;
  }
  if (rune >= 0x202a && rune <= 0x202e) {
    return true;
  }
  if (rune == 0x2028 || rune == 0x2029) {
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
  if (rune >= 0xfff9 && rune <= 0xfffb) {
    return true;
  }
  if (rune >= 0xe0000 && rune <= 0xe007f) {
    return true;
  }
  return false;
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
