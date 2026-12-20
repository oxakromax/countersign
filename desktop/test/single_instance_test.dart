import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:countersign_desktop/desktop/single_instance.dart';

void main() {
  late Directory dir;
  late String path;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('csign-instancia-');
    path = '${dir.path}/countersign/escritorio.sock';
  });

  tearDown(() {
    if (dir.existsSync()) {
      dir.deleteSync(recursive: true);
    }
  });

  test('la segunda copia avisa a la primera y no toma el lugar', () async {
    var shown = 0;
    final first = await SingleInstance.acquire(
      path: path,
      show: false,
      onShow: () => shown++,
    );
    expect(first, isNotNull);

    final second = await SingleInstance.acquire(
      path: path,
      show: true,
      onShow: () => fail('la segunda copia no debe escuchar'),
    );
    expect(second, isNull);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(shown, 1);

    // Arrancar oculta (inicio de sesión) con otra copia viva no muestra nada.
    final quiet = await SingleInstance.acquire(
      path: path,
      show: false,
      onShow: () => fail('no debe escuchar'),
    );
    expect(quiet, isNull);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(shown, 1);

    await first!.close();
    expect(File(path).existsSync(), isFalse);
  });

  test('un socket abandonado no impide arrancar', () async {
    Directory(File(path).parent.path).createSync(recursive: true);
    File(path).writeAsStringSync('');
    final instance = await SingleInstance.acquire(
      path: path,
      show: false,
      onShow: () {},
    );
    expect(instance, isNotNull);
    await instance!.close();
  });
}
