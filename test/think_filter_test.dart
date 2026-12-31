import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/think_filter.dart';

void main() {
  test('splits the same way wherever the pieces are cut', () {
    for (final (text, thought, answer) in [
      ('<think>\na < b </thin k</think>\n\nHi <think>x</think>',
          '\na < b </thin k', 'Hi <think>x</think>'),
      ('plain <b>', '', 'plain <b>'),
      ('  <thin', '', '  <thin'),
      ('<think>never</thi', 'never</thi', ''),
      ('<think></think>', '', ''),
      ('', '', ''),
    ]) {
      for (var size = 1; size <= 9; size++) {
        final filter = ThinkFilter();
        var gotThought = '', gotAnswer = '';
        void take(({String thought, String answer}) part) {
          gotThought += part.thought;
          gotAnswer += part.answer;
        }

        for (var i = 0; i < text.length; i += size) {
          take(filter.add(text.substring(
              i, i + size > text.length ? text.length : i + size)));
        }
        take(filter.add('', end: true));
        expect((gotThought, gotAnswer), (thought, answer), reason: '$size');
      }
    }
  });

  test('an orphan end tag closes a block opened in the prompt', () {
    expect(ThinkFilter.split('why</think>\nyes'),
        (thought: 'why', answer: 'yes'));
  });
}
