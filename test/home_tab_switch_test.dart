import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/controllers/home_controller.dart';

void main() {
  testWidgets('switching tabs dismisses the keyboard and keeps the draft',
      (tester) async {
    final home = HomeController();
    await tester
        .pumpWidget(const MaterialApp(home: Scaffold(body: TextField())));
    await tester.enterText(find.byType(TextField), 'draft');
    home.changeTab(1);
    await tester.pump();
    expect(tester.testTextInput.isVisible, isFalse);
    expect(find.text('draft'), findsOneWidget);
  });
}
