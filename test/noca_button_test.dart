import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/widgets/noca_button.dart';

void main() {
  testWidgets('installer reports failures and allows retry', (tester) async {
    final draft = TextEditingController();
    addTearDown(draft.dispose);
    int count = 0;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: NocaButton(
                draft: draft,
                install: () async {
                  if (++count == 1) throw Exception('checksum mismatch');
                  return 'Installed successfully';
                }))));
    await tester.tap(find.byTooltip('NVIDIA NOCA'));
    await tester.pumpAndSettle();
    for (final message in ['checksum mismatch', 'Installed successfully']) {
      await tester.tap(find.textContaining('Install CLI '));
      await tester.pumpAndSettle();
      expect(find.textContaining(message), findsOneWidget);
    }
  });

  testWidgets('NOCA sends only the edited query and keeps task identity',
      (tester) async {
    final calls = <List<String>>[];
    final draft = TextEditingController(text: 'draft');
    addTearDown(draft.dispose);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: NocaButton(
                draft: draft,
                run: (args) async {
                  calls.add(args);
                  return 'OK';
                }))));
    Future<void> tap(Finder f) async {
      await tester.ensureVisible(f);
      await tester.tap(f);
      await tester.pumpAndSettle();
    }

    await tap(find.byTooltip('NVIDIA NOCA'));
    await tap(find.text('Start on VM'));
    expect(calls, isEmpty);
    await tester.enterText(find.byType(TextField).first, 'demo');
    await tester.enterText(find.byType(TextField).last, 'open "A & B"');
    await tap(find.text('Start on VM'));
    final id = calls.single[4];
    expect(calls.single,
        ['task', 'start', 'demo', '--task-id', id, '--query', 'open "A & B"']);
    expect(draft.text, 'draft');
    await tap(find.text('Close'));
    await tap(find.byTooltip('NVIDIA NOCA'));
    await tap(find.text('Status'));
    expect(calls.last, ['task', 'status', 'demo', '--task-id', id]);
    await tester.enterText(find.byType(TextField), 'r1');
    await tap(find.text('Deny'));
    expect(calls.last, [
      'task',
      'respond',
      'demo',
      '--task-id',
      id,
      '--request-id',
      'r1',
      '--decision',
      'deny'
    ]);
    await tap(find.text('Resume'));
    expect(calls.last, ['task', 'start', 'demo', '--task-id', id]);
    await tap(find.text('Close'));
  });
}
