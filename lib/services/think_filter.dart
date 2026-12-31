/// Separates a leading <think> block from the answer, piece by piece.
class ThinkFilter {
  static const _open = '<think>', _close = '</think>';
  int _state = 0; // 0 undecided, 1 thinking, 2 before answer, 3 answer
  String _held = '';

  ({String thought, String answer}) add(String text, {bool end = false}) {
    _held += text;
    var thought = '';
    if (_state == 0) {
      final start = _held.trimLeft();
      if (start.startsWith(_open)) {
        _state = 1;
        _held = start.substring(_open.length);
      } else if (!end && _open.startsWith(start)) {
        return (thought: '', answer: '');
      } else {
        _state = 3;
      }
    }
    if (_state == 1) {
      final close = _held.indexOf(_close);
      if (close < 0) {
        var keep = end ? 0 : _close.length - 1;
        while (keep > 0 &&
            (keep > _held.length ||
                !_held.endsWith(_close.substring(0, keep)))) {
          keep--;
        }
        final cut = _held.length - keep;
        thought = _held.substring(0, cut);
        _held = _held.substring(cut);
        return (thought: thought, answer: '');
      }
      thought = _held.substring(0, close);
      _held = _held.substring(close + _close.length);
      _state = 2;
    }
    if (_state == 2) {
      _held = _held.trimLeft();
      if (_held.isEmpty) return (thought: thought, answer: '');
      _state = 3;
    }
    final answer = _held;
    _held = '';
    return (thought: thought, answer: answer);
  }

  /// Whole answers. An orphan </think> means the template had already opened
  /// the block inside the prompt.
  static ({String thought, String answer}) split(String text) =>
      ThinkFilter().add(
          !text.trimLeft().startsWith(_open) && text.contains(_close)
              ? '$_open$text'
              : text,
          end: true);
}
