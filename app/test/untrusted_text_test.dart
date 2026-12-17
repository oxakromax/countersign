import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vistobueno/text/untrusted.dart';
import 'package:vistobueno/ui/common.dart';

void main() {
  test('escapa controles, bidi y formatos invisibles', () {
    final raw =
        'a\u0000b\u0007c\t\n\u007f\u009f'
        '\u061c\u200b\u200e\u200f\u202a\u202e\u2066\u2069\u2028\u2029'
        '\ufeff\u00ad\u034f\ufeff\u2060';
    final visible = escapeUntrusted(raw);
    expect(visible, contains('[U+0000]'));
    expect(visible, contains('[U+0007]'));
    expect(visible, contains('[U+0009]'));
    expect(visible, contains('[U+000A]'));
    expect(visible, contains('[U+007F]'));
    expect(visible, contains('[U+009F]'));
    expect(visible, contains('[U+061C]'));
    expect(visible, contains('[U+200B]'));
    expect(visible, contains('[U+200E]'));
    expect(visible, contains('[U+200F]'));
    expect(visible, contains('[U+202A]'));
    expect(visible, contains('[U+202E]'));
    expect(visible, contains('[U+2066]'));
    expect(visible, contains('[U+2069]'));
    expect(visible, contains('[U+2028]'));
    expect(visible, contains('[U+2029]'));
    expect(visible, contains('[U+FEFF]'));
    expect(visible, contains('[U+00AD]'));
    expect(visible, contains('[U+034F]'));
    expect(visible, contains('[U+2060]'));
    for (final rune in raw.runes) {
      if (needsVisibleEscape(rune)) {
        expect(visible.contains(String.fromCharCode(rune)), isFalse);
      }
    }
    expect(escapeUntrusted('ñandú 😀 normal'), 'ñandú 😀 normal');
  });

  testWidgets('UntrustedText muestra el escape en LTR', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: UntrustedText('uno\u202Edos'))),
    );
    final text = tester.widget<Text>(find.text('uno[U+202E]dos'));
    expect(text.textDirection, TextDirection.ltr);
    expect(text.softWrap, isTrue);
    expect(tester.takeException(), isNull);
  });
}
