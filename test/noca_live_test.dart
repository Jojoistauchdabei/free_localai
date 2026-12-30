import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/noca_installer.dart';
import 'package:privatelm/widgets/noca_button.dart';

void main() {
  testWidgets('download NOCA from the chat and run the installed binary',
      (tester) async {
    final draft = TextEditingController();
    addTearDown(draft.dispose);
    expect(File(NocaInstaller.path!).existsSync(), isFalse);
    await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: NocaButton(draft: draft))));
    await tester.tap(find.byTooltip('NVIDIA NOCA'));
    await tester.pumpAndSettle();
    for (final label in [
      'Install CLI ${NocaInstaller.version}',
      'Check version'
    ]) {
      await tester.runAsync(() async {
        await tester.tap(find.text(label));
        final deadline = DateTime.now().add(const Duration(seconds: 140));
        do {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await tester.pump();
        } while (find.byType(LinearProgressIndicator).evaluate().isNotEmpty &&
            DateTime.now().isBefore(deadline));
      });
      await tester.pumpAndSettle();
      expect(NocaInstaller.executable, NocaInstaller.path);
      expect(
          find.textContaining('noca ${NocaInstaller.version}'), findsOneWidget);
    }
  }, skip: Platform.environment['NOCA_LIVE_TEST'] != '1');
}
