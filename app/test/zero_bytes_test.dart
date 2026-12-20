import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:countersign/protocol/protocol.dart';

void main() {
  test('zeroBytes borra una copia propia', () {
    final b = Uint8List.fromList([1, 2, 3]);
    zeroBytes(b);
    expect(b, [0, 0, 0]);
  });

  test('zeroBytes no falla con una vista de solo lectura del canal', () {
    final view = Uint8List.fromList([1, 2, 3]).asUnmodifiableView();
    expect(() => zeroBytes(view), returnsNormally);
    zeroBytes(null);
  });
}
