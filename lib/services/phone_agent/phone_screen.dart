/// The Android screen as the phone agent sees it, and its text form.
///
/// The text format is the one the "Private Agent" model was trained on. See
/// docs/PHONE_AGENT.md before changing it.
library;

class ScreenNode {
  const ScreenNode({
    required this.index,
    this.text = '',
    this.description = '',
    this.className = '',
    this.packageName = '',
    this.clickable = false,
    this.editable = false,
    this.scrollable = false,
    this.checkable = false,
    this.checked = false,
    this.password = false,
    this.focused = false,
    this.enabled = true,
    this.left = 0,
    this.top = 0,
    this.right = 0,
    this.bottom = 0,
  });

  factory ScreenNode.fromMap(Map<dynamic, dynamic> map) => ScreenNode(
        index: map['index'] as int,
        text: map['text'] as String? ?? '',
        description: map['description'] as String? ?? '',
        className: map['className'] as String? ?? '',
        packageName: map['packageName'] as String? ?? '',
        clickable: map['clickable'] == true,
        editable: map['editable'] == true,
        scrollable: map['scrollable'] == true,
        checkable: map['checkable'] == true,
        checked: map['checked'] == true,
        password: map['password'] == true,
        focused: map['focused'] == true,
        enabled: map['enabled'] != false,
        left: map['left'] as int? ?? 0,
        top: map['top'] as int? ?? 0,
        right: map['right'] as int? ?? 0,
        bottom: map['bottom'] as int? ?? 0,
      );

  final int index, left, top, right, bottom;
  final String text, description, className, packageName;
  final bool clickable,
      editable,
      scrollable,
      checkable,
      checked,
      password,
      focused,
      enabled;

  String get label => (text.trim().isNotEmpty ? text : description).trim();
  bool get interactive => clickable || editable || scrollable || checkable;
  int get area => (right - left) * (bottom - top);
  int get centerX => (left + right) ~/ 2;
  int get centerY => (top + bottom) ~/ 2;

  bool contains(ScreenNode other) =>
      other.left >= left &&
      other.right <= right &&
      other.top >= top &&
      other.bottom <= bottom;

  String get kind {
    final name = className.toLowerCase();
    bool has(List<String> parts) => parts.any(name.contains);
    if (editable || has(['edittext'])) return 'field';
    if (has(['switch', 'checkbox', 'radio'])) return 'toggle';
    if (has(['image'])) return clickable ? 'icon' : 'image';
    if (has(['button'])) return 'button';
    if (has(['recycler', 'listview', 'scroll'])) return 'list';
    if (has(['tab'])) return 'tab';
    return clickable ? 'item' : 'text';
  }
}

/// One line the model can refer to by number.
class ScreenItem {
  const ScreenItem(this.node, this.labels, this.fullText);

  final ScreenNode node;

  /// The own label, or the texts a clickable row absorbed.
  final List<String> labels;

  /// Everything written on it, not shortened. Decides about permissions.
  final String fullText;

  String get label => labels.join(' · ');

  /// Unnamed icons all have the same text, so those must also be in place.
  bool sameAs(ScreenItem other) =>
      fullText == other.fullText &&
      node.packageName == other.node.packageName &&
      node.className == other.node.className &&
      (fullText.isNotEmpty ||
          (node.left == other.node.left &&
              node.top == other.node.top &&
              node.right == other.node.right &&
              node.bottom == other.node.bottom));

  @override
  String toString() => line();

  /// [states] tells whether a switch is on. The Private Agent model never saw
  /// that in training, so it is only shown to other models.
  String line({bool states = false}) {
    final tags = [
      if (node.editable) 'input',
      if (node.scrollable) 'scroll',
      if (node.checkable) 'toggle',
      if (states && node.checkable) node.checked ? 'on' : 'not on',
      if (!node.enabled) 'off',
    ];
    return '#${node.index} ${node.kind}'
        '${labels.isEmpty ? '' : ' ${labels.map((l) => '"$l"').join(' · ')}'}'
        '${tags.isEmpty ? '' : ' (${tags.join(', ')})'}';
  }
}

class PhoneScreen {
  PhoneScreen(this.nodes) : items = _items(nodes);

  final List<ScreenNode> nodes;
  final List<ScreenItem> items;

  bool get isEmpty => items.isEmpty;
  String get packageName => nodes.isEmpty ? '' : nodes.first.packageName;

  /// Changes whenever something visible changed or moved.
  String get signature => nodes
      .map((n) => '${n.index}|${n.label}|${n.left}|${n.top}|${n.enabled}')
      .join('\n');

  ScreenItem? byNumber(int number) {
    for (final item in items) {
      if (item.node.index == number) return item;
    }
    return null;
  }

  /// The one item with exactly this label; null when missing or ambiguous.
  ScreenItem? byLabel(String label) {
    final wanted = label.trim().toLowerCase();
    if (wanted.isEmpty) return null;
    final found = [
      for (final item in items)
        if (item.node.enabled && item.label.toLowerCase() == wanted) item,
    ];
    final clickable = found.where((i) => i.node.clickable).toList();
    if (clickable.length == 1) return clickable.single;
    return found.length == 1 ? found.single : null;
  }

  /// The one row with this title. Subtitles change: "78% used", last messages.
  ScreenItem? byTitle(String title) {
    final wanted = title.trim().toLowerCase();
    final found = [
      for (final item in items)
        if (item.node.enabled &&
            item.labels.length > 1 &&
            item.labels.first.toLowerCase() == wanted)
          item,
    ];
    return found.length == 1 ? found.single : null;
  }

  /// At most [limit] lines in screen order, preferring what fits the goal.
  String describe(String goal, {int limit = 40, bool states = false}) {
    var kept = items;
    if (items.length > limit) {
      final words = goal
          .toLowerCase()
          .split(RegExp(r'[^\p{L}\p{N}]+', unicode: true))
          .where((word) => word.length > 2)
          .toSet();
      int score(ScreenItem item) {
        final label = item.label.toLowerCase();
        var value = 0;
        for (final word in words) {
          if (label == word) {
            value += 8;
          } else if (label.contains(word)) {
            value += 3;
          }
        }
        final node = item.node;
        if (node.editable) value += 4;
        if (node.scrollable) value += 2;
        if (node.clickable) value += item.labels.isEmpty ? 1 : 3;
        return value;
      }

      kept = ([...items]..sort((a, b) {
              final byScore = score(b).compareTo(score(a));
              return byScore != 0
                  ? byScore
                  : a.node.index.compareTo(b.node.index);
            }))
          .take(limit)
          .toList()
        ..sort((a, b) => a.node.index.compareTo(b.node.index));
    }
    return kept.map((item) => item.line(states: states)).join('\n');
  }

  static String _clip(String text) {
    final clean = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return clean.length <= 40 ? clean : '${clean.substring(0, 39)}…';
  }

  static String _full(ScreenNode node) {
    final other = node.editable || node.description.trim() == node.label
        ? ''
        : node.description.trim();
    return [node.label, if (other.isNotEmpty) other].join(' · ');
  }

  /// Settings-style rows are an unlabelled clickable box around a title and a
  /// subtitle. Both texts become the row's label, so each row is one line.
  static List<ScreenItem> _items(List<ScreenNode> nodes) {
    final rows = <int, List<ScreenNode>>{};
    final absorbed = <int>{};
    final boxes = nodes
        .where((n) => n.clickable && n.label.isEmpty && !n.editable)
        .toList()
      ..sort((a, b) => a.area.compareTo(b.area));
    for (final box in boxes) {
      final inside = [
        for (final node in nodes)
          if (!identical(node, box) &&
              !absorbed.contains(node.index) &&
              node.label.isNotEmpty &&
              !node.interactive &&
              box.contains(node))
            node,
      ];
      // More than title, subtitle and value is a container, not a row.
      if (inside.isEmpty || inside.length > 3) continue;
      rows[box.index] = inside;
      absorbed.addAll(inside.map((node) => node.index));
    }
    return [
      for (final node in nodes)
        if (!absorbed.contains(node.index) &&
            (rows.containsKey(node.index) ||
                node.label.isNotEmpty ||
                node.interactive))
          ScreenItem(
              node,
              [
                for (final part in rows[node.index] ?? [node])
                  if (part.label.isNotEmpty) _clip(part.label),
              ],
              (rows[node.index] ?? [node]).map(_full).join(' · ')),
    ];
  }
}
