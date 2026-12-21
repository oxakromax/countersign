import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Toca una sección en el riel (ventana ancha) o en la barra inferior.
Future<void> goToSection(WidgetTester tester, String label) async {
  final nav = find.byType(NavigationRail).evaluate().isNotEmpty
      ? find.byType(NavigationRail)
      : find.byType(NavigationBar);
  await tester.tap(find.descendant(of: nav, matching: find.text(label)));
  await tester.pump();
  await tester.pump();
}
