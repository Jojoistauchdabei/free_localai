import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/utils/thought_parser.dart';
import 'package:privatelm/widgets/markdown_blocks.dart';

void main() {
  test('splits at blank lines, never inside code or lists', () {
    expect(splitMarkdownBlocks('# A\n\ntext\nmore\n\n\nend\n'),
        ['# A', 'text\nmore', 'end\n']);
    const code = '```dart\na\n\nb\n```';
    expect(splitMarkdownBlocks('x\n\n$code\n\ny'), ['x', code, 'y']);
    expect(splitMarkdownBlocks('x\n\n```\nopen\n\nstill open'),
        ['x', '```\nopen\n\nstill open']);
    const list = '1. a\n\n   more\n\n2. b';
    expect(splitMarkdownBlocks('$list\n\ny'), [list, 'y']);
    const link = 'see [a]\n\n[a]: http://x';
    expect(splitMarkdownBlocks(link), [link]);
    expect(splitMarkdownBlocks(' \n\n'), isEmpty);
  });

  testWidgets('a new token leaves finished blocks alone', (tester) async {
    final style = MarkdownStyleSheet();
    Widget app(String data) => MaterialApp(
        home: Material(child: MarkdownBlocks(data: data, styleSheet: style)));
    await tester.pumpWidget(app('one\n\ntwo\n\nthr'));
    List<Widget> bodies() =>
        tester.widgetList(find.byType(MarkdownBody)).toList();
    final before = bodies();
    await tester.pumpWidget(app('one\n\ntwo\n\nthree\n\nfour'));
    final after = bodies();
    expect(after, hasLength(4));
    expect(identical(before[0], after[0]), isTrue);
    expect(identical(before[1], after[1]), isTrue);
    expect(find.text('three'), findsOneWidget);
  });

  test('a thought that was opened in the prompt is still a thought', () {
    final parts = splitThoughtTags('hmm\n</think>\n\nanswer');
    expect(parts.thought.trim(), 'hmm');
    expect(parts.answer, 'answer');
    expect(splitThoughtTags('the `</think>` tag').hasThought, isFalse);
  });
}
