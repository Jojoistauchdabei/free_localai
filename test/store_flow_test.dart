import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/views/privacy_view.dart';
import 'package:privatelm/views/store_page.dart';
import 'package:privatelm/controllers/home_controller.dart';

void main() {
  test('store pages require HTTPS without embedded credentials', () {
    expect(storeUrl('https://example.org/privacy')?.path, '/privacy');
    for (final url in [
      '',
      'http://example.org',
      'https://key@example.org',
      'file:///tmp/x'
    ]) {
      expect(storeUrl(url), isNull);
    }
  });

  testWidgets('cloud consent fits a small screen and can be declined',
      (tester) async {
    tester.view.physicalSize = const Size(320, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const GetMaterialApp(home: Scaffold()));
    final decision = confirmCloudSharing('https://example.org/v1');
    await tester.pumpAndSettle();
    expect(find.textContaining('example.org'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await decision, isFalse);
    expect(tester.takeException(), isNull);
  });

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
