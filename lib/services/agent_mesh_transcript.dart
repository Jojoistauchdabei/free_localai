import 'dart:math';

/// Turns successive captures of a terminal screen into the text an agent wrote
/// since the message was sent. Lines that scroll off the screen are kept.
class AgentMeshTranscript {
  AgentMeshTranscript(String baseline, this._prompt)
      : _baseline = _lines(baseline) {
    _last = _baseline;
  }

  static const _maxScreenLines = 3000;
  static const _minFullScreen = 10;
  static const _maxHistoryLines = 20000;
  static final _escapes = RegExp(
    '\x1B(?:\\[[0-?]*[ -/]*[@-~]|\\][^\x07\x1B]*(?:\x07|\x1B\\\\)|[@-Z\\\\-_])',
  );
  static final _space = RegExp(r'\s+');
  static final _marker = RegExp(r'^[>❯›»$#%│┃|]+');

  final List<String> _baseline;
  final String _prompt;

  /// Lines that have left the top of the screen.
  final _history = <String>[];
  late List<String> _last;

  static List<String> _lines(String screen) {
    final lines = screen
        .replaceAll(_escapes, '')
        .split('\n')
        .map((line) => line.trimRight())
        .toList();
    while (lines.isNotEmpty && lines.last.isEmpty) {
      lines.removeLast();
    }
    return lines.length > _maxScreenLines
        ? lines.sublist(lines.length - _maxScreenLines)
        : lines;
  }

  /// Adds the current [screen] and returns the answer so far.
  String update(String screen) {
    final current = _lines(screen);
    final scrolled = _scrolledBy(_last, current);
    if (_history.length < _maxHistoryLines) {
      _history.addAll(_last.take(scrolled));
      if (_history.length >= _maxHistoryLines) {
        _history.add('[Output shortened]');
      }
    }
    _last = current;

    final all = [..._history, ...current];
    var start = 0;
    while (start < min(all.length, _baseline.length) &&
        all[start] == _baseline[start]) {
      start++;
    }
    // What stood below the output before (input box, status bar, shell
    // prompt) stands below the answer again.
    var end = all.length;
    var tail = _baseline.length;
    while (end > start && tail > start && all[end - 1] == _baseline[tail - 1]) {
      end--;
      tail--;
    }
    return _withoutEcho(all.sublist(start, end));
  }

  /// How many lines of [before] have left the top of the screen in [now].
  static int _scrolledBy(List<String> before, List<String> now) {
    if (before.isEmpty || now.isEmpty) return 0;
    var best = 0;
    var bestOffset = -1;
    for (var offset = 0; offset < before.length; offset++) {
      final possible = min(before.length - offset, now.length);
      if (possible <= best) break;
      var i = 0;
      var matches = 0;
      while (i < possible && before[offset + i] == now[i]) {
        if (now[i].isNotEmpty) matches++;
        i++;
      }
      if (matches > best) {
        best = matches;
        bestOffset = offset;
      }
    }
    // Redrawn in place, for example a header with a clock: nothing scrolled.
    var unmoved = 0;
    for (var i = 0; i < min(before.length, now.length); i++) {
      if (now[i].isNotEmpty && before[i] == now[i]) unmoved++;
    }
    if (bestOffset >= 0) return unmoved > best ? 0 : bestOffset;
    // Nothing in common. Only a full screen can have scrolled on by a whole
    // page; then everything but the unchanged footer has left it.
    if (now.length < _minFullScreen || now.length < before.length) return 0;
    var footer = 0;
    while (footer < min(before.length, now.length) &&
        before[before.length - 1 - footer] == now[now.length - 1 - footer]) {
      footer++;
    }
    if (unmoved > footer) return 0;
    return before.length - footer;
  }

  /// Removes the echo of the prompt, which the terminal may have wrapped.
  String _withoutEcho(List<String> lines) {
    var first = 0;
    while (first < lines.length && lines[first].trim().isEmpty) {
      first++;
    }
    final want = _prompt.replaceAll(_space, '');
    var rest = first;
    if (want.isNotEmpty && first < lines.length) {
      final line = lines[first].replaceAll(_space, '');
      if (line.endsWith(want)) {
        rest = first + 1;
      } else {
        var seen =
            want.startsWith(line) ? line : line.replaceFirst(_marker, '');
        var next = first + 1;
        while (want.startsWith(seen) && seen.length < want.length) {
          if (next >= lines.length) return ''; // still being typed
          seen += lines[next++].replaceAll(_space, '');
        }
        if (seen == want) rest = next;
      }
    }
    return lines.sublist(rest).join('\n').trim();
  }

  /// The complete lines at the start of [now] that did not change since
  /// [before]; a spinner or a line still being written is not included.
  static String settledPrefix(String before, String now) {
    final limit = min(before.length, now.length);
    var same = 0;
    while (same < limit && before.codeUnitAt(same) == now.codeUnitAt(same)) {
      same++;
    }
    final end = same == 0 ? -1 : now.lastIndexOf('\n', same - 1);
    return end < 0 ? '' : now.substring(0, end + 1);
  }
}
