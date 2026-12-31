import 'dart:convert';

/// One step chosen by the model. Coordinates are 0..1000 relative to the most
/// recent image, independent of its resolution.
class ComputerAction {
  const ComputerAction(this.name, this.args, {this.thought = ''});

  final String name;
  final Map<String, dynamic> args;
  final String thought;

  static const names = [
    'click', 'double_click', 'right_click', 'move', 'drag', 'scroll', //
    'type', 'key', 'open', 'shell', 'zoom', 'wait', 'done',
  ];

  /// Steps that only look at the screen and never need approval.
  bool get isPassive => const {'zoom', 'wait', 'done'}.contains(name);

  /// Steps that make sense several times in a row: long pages, slow programs.
  bool get mayRepeat => const {'scroll', 'wait'}.contains(name);
  bool get isShell => name == 'shell';

  /// JSON schema for engines with constrained decoding (Ollama `format`).
  static const schema = {
    'type': 'object',
    'properties': {
      'thought': {'type': 'string'},
      'action': {'type': 'string', 'enum': names},
      'x': {'type': 'integer'},
      'y': {'type': 'integer'},
      'x2': {'type': 'integer'},
      'y2': {'type': 'integer'},
      'text': {'type': 'string'},
      'keys': {'type': 'string'},
      'target': {'type': 'string'},
      'command': {'type': 'string'},
      'direction': {
        'type': 'string',
        'enum': ['up', 'down', 'left', 'right'],
      },
      'amount': {'type': 'integer'},
    },
    'required': ['thought', 'action'],
  };

  static ComputerAction parse(String reply) {
    final json = _firstObject(reply);
    if (json == null) {
      throw const FormatException('Reply with exactly one JSON object.');
    }
    final name = json['action']?.toString().trim().toLowerCase() ?? '';
    if (!names.contains(name)) {
      throw FormatException(
          'Unknown action "$name". Use one of: ${names.join(', ')}.');
    }
    final action =
        ComputerAction(name, json, thought: json['thought']?.toString() ?? '');
    action._validate();
    return action;
  }

  static Map<String, dynamic>? _firstObject(String reply) {
    for (var start = reply.indexOf('{');
        start >= 0;
        start = reply.indexOf('{', start + 1)) {
      var depth = 0;
      var quoted = false;
      for (var i = start; i < reply.length; i++) {
        final char = reply[i];
        if (quoted) {
          if (char == r'\') {
            i++;
          } else if (char == '"') {
            quoted = false;
          }
        } else if (char == '"') {
          quoted = true;
        } else if (char == '{') {
          depth++;
        } else if (char == '}' && --depth == 0) {
          try {
            final value = jsonDecode(reply.substring(start, i + 1));
            if (value is Map<String, dynamic> && value.containsKey('action')) {
              return value;
            }
          } on FormatException {
            // Prose in braces; keep looking.
          }
          break;
        }
      }
    }
    return null;
  }

  void _validate() {
    void need(String key) {
      if (string(key).trim().isEmpty) {
        throw FormatException('"$name" needs "$key".');
      }
    }

    switch (name) {
      case 'click' || 'double_click' || 'right_click' || 'move' || 'zoom':
        coordinate('x');
        coordinate('y');
      case 'drag':
        ['x', 'y', 'x2', 'y2'].forEach(coordinate);
      case 'type':
        if (string('text').isEmpty) {
          throw const FormatException('"type" needs "text".');
        }
      case 'key':
        need('keys');
      case 'open':
        need('target');
      case 'shell':
        need('command');
      case 'done':
        need('text');
    }
  }

  String string(String key) => args[key]?.toString() ?? '';

  int integer(String key, int fallback) {
    final value = args[key];
    return value is num
        ? value.round()
        : int.tryParse(value?.toString() ?? '') ?? fallback;
  }

  bool has(String key) => args[key] != null;

  /// The coordinate as a fraction (0..1) of the current image.
  double coordinate(String key) {
    final raw = args[key];
    final value = raw is num ? raw : num.tryParse(raw?.toString() ?? '');
    if (value == null) throw FormatException('"$name" needs "$key" (0-1000).');
    if (value < 0 || value > 1000) {
      throw FormatException('"$key" must be 0-1000, got $value.');
    }
    return value / 1000;
  }

  /// Complete description, shown to the user before they approve a step.
  String get label => switch (name) {
        'click' => 'Click at ${args['x']}, ${args['y']}',
        'double_click' => 'Double-click at ${args['x']}, ${args['y']}',
        'right_click' => 'Right-click at ${args['x']}, ${args['y']}',
        'move' => 'Move to ${args['x']}, ${args['y']}',
        'drag' => 'Drag ${args['x']}, ${args['y']} → '
            '${args['x2']}, ${args['y2']}',
        'scroll' => 'Scroll ${has('direction') ? args['direction'] : 'down'}',
        'type' => 'Type "${string('text')}"',
        'key' => 'Press ${string('keys')}',
        'open' => 'Open ${string('target')}',
        'shell' => '\$ ${string('command')}',
        'zoom' => 'Zoom to ${args['x']}, ${args['y']}',
        'wait' => 'Wait',
        _ => 'Done',
      };
}
