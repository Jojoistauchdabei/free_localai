import 'dart:convert';

/// One action chosen by the model, or replayed from a remembered task.
class PhoneStep {
  const PhoneStep(this.action,
      {this.params = const {}, this.reason = '', this.complete = false});

  static const actions = {
    'click_text',
    'type_text',
    'press_enter',
    'scroll',
    'press_back',
    'press_home',
    'open_app',
    'wait',
    'done',
  };

  /// Names other models use for the same actions.
  static const _aliases = {
    'click': 'click_text',
    'tap': 'click_text',
    'touch': 'click_text',
    'press': 'click_text',
    'type': 'type_text',
    'input': 'type_text',
    'input_text': 'type_text',
    'set_text': 'type_text',
    'enter': 'press_enter',
    'swipe': 'scroll',
    'back': 'press_back',
    'home': 'press_home',
    'open': 'open_app',
    'launch': 'open_app',
    'launch_app': 'open_app',
    'finish': 'done',
    'complete': 'done',
  };

  final String action, reason;
  final Map<String, dynamic> params;
  final bool complete;

  String param(String name) => '${params[name] ?? ''}'.trim();

  /// The element number in "#12", "[12]" or "12".
  int? get target {
    final match =
        RegExp(r'^[#\[]?(\d+)\]?(?=\s|$)').firstMatch(param('text'));
    return match == null ? null : int.parse(match[1]!);
  }

  String get signature => '$action ${jsonEncode(params)}';

  Map<String, dynamic> toJson() => {
        'action': action,
        'params': params,
        'reasoning': reason,
        'is_complete': complete,
      };

  /// Reads the first JSON object with an "action". Prose is never turned into
  /// an action: guessing could tap something nobody asked for.
  static PhoneStep parse(String reply) {
    final text =
        reply.replaceAll(RegExp(r'<think>[\s\S]*?</think>'), '').trim();
    for (var start = text.indexOf('{');
        start >= 0;
        start = text.indexOf('{', start + 1)) {
      final end = _objectEnd(text, start);
      if (end < 0) continue;
      Object? value;
      try {
        value = jsonDecode(text.substring(start, end));
      } on FormatException {
        continue;
      }
      if (value is Map && value['action'] is String) return fromJson(value);
    }
    throw const FormatException('no JSON action found');
  }

  static PhoneStep fromJson(Map<dynamic, dynamic> json) {
    final raw = '${json['action']}'.trim().toLowerCase();
    final action = _aliases[raw] ?? raw;
    if (!actions.contains(action)) {
      throw FormatException('unknown action "$raw"');
    }
    final params = <String, dynamic>{
      if (json['params'] case final Map<dynamic, dynamic> given)
        for (final entry in given.entries) '${entry.key}': entry.value,
    };
    void need(String name, List<String> others) {
      for (final other in others) {
        params[name] ??= params[other];
      }
      if ('${params[name] ?? ''}'.trim().isEmpty) {
        throw FormatException('$action needs "$name"');
      }
    }

    switch (action) {
      case 'click_text':
        need('text', ['target', 'label', 'index']);
      case 'type_text':
        need('text', ['value', 'input']);
      case 'open_app':
        need('app', ['name', 'app_name', 'package']);
      case 'scroll':
        final direction = '${params['direction'] ?? 'down'}'.toLowerCase();
        if (!const {'up', 'down', 'left', 'right'}.contains(direction)) {
          throw FormatException('unknown direction "$direction"');
        }
        params['direction'] = direction;
    }
    return PhoneStep(action,
        params: params,
        reason: '${json['reasoning'] ?? ''}'.trim(),
        complete: action == 'done' || json['is_complete'] == true);
  }

  static int _objectEnd(String text, int start) {
    var depth = 0;
    var quoted = false;
    for (var i = start; i < text.length; i++) {
      final char = text[i];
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
        return i + 1;
      }
    }
    return -1;
  }
}
