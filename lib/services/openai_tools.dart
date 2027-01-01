import 'dart:convert';

import 'think_filter.dart';

typedef JsonObject = Map<String, dynamic>;
typedef ToolTurn = ({String content, List<JsonObject> calls});

Never _invalid() => throw const FormatException('Invalid tool request');
JsonObject _map(dynamic value) => value is JsonObject ? value : _invalid();
String _name(dynamic value) =>
    value is String && RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(value)
        ? value
        : _invalid();

// Simple limits, with the types they apply to. OpenCode's tools use them.
const _limits = {
  'minimum': {'number', 'integer'},
  'maximum': {'number', 'integer'},
  'exclusiveMinimum': {'number', 'integer'},
  'exclusiveMaximum': {'number', 'integer'},
  'minLength': {'string'},
  'maxLength': {'string'},
  'minItems': {'array'},
  'maxItems': {'array'},
};

const _types = {
  'object',
  'array',
  'number',
  'integer',
  'string',
  'boolean',
  'null'
};

// Describe a value without limiting it. `format` is one of them: JSON Schema
// does not require a check, and the bridge applies the formats it knows.
const _notes = {
  'description',
  'title',
  'format',
  'default',
  'examples',
  'deprecated',
  'readOnly',
  'writeOnly',
  r'$schema',
  r'$id',
  r'$comment',
};

const _unions = {'anyOf', 'oneOf'};

// Only accept schema constraints that we can enforce on both sides of the bridge.
void _schema(JsonObject s, {int depth = 0}) {
  if (depth > 16 ||
      s.keys.any((k) => !const {
            'type',
            'properties',
            'required',
            'additionalProperties',
            'items',
            'enum',
            'const',
          }.contains(k) &&
          !_notes.contains(k) &&
          !_unions.contains(k) &&
          !_limits.containsKey(k))) {
    _invalid();
  }
  for (final key in ['description', 'title', 'format']) {
    if (s.containsKey(key) && s[key] is! String) _invalid();
  }
  final union = _unions.where(s.containsKey).firstOrNull;
  if (union != null) {
    final options = s[union];
    // The bridge does not read anything next to the options.
    if (depth == 0 ||
        options is! List ||
        options.isEmpty ||
        s.keys.any((k) => k != union && !_notes.contains(k))) {
      _invalid();
    }
    for (final option in options) {
      _schema(_map(option), depth: depth + 1);
    }
    return;
  }
  // Without a type any value fits.
  final type = s['type'];
  final types = type is List ? type : [if (s.containsKey('type')) type];
  if (type is List && type.isEmpty ||
      !types.every(_types.contains) ||
      types.toSet().length != types.length ||
      depth == 0 && type != 'object') {
    _invalid();
  }
  for (final limit in _limits.entries.where((e) => s.containsKey(e.key))) {
    final value = s[limit.key];
    if (!types.any(limit.value.contains) ||
        value is! num ||
        !value.isFinite ||
        !limit.value.contains('number') && (value is! int || value < 0)) {
      _invalid();
    }
  }
  if (s.containsKey('items')) {
    if (!types.contains('array')) _invalid();
    _schema(_map(s['items']), depth: depth + 1);
  }
  if (types.contains('object')) {
    final props = _map(
        s.containsKey('properties') ? s['properties'] : <String, dynamic>{});
    for (final child in props.values) {
      _schema(_map(child), depth: depth + 1);
    }
    final required = s.containsKey('required') ? s['required'] : [];
    if (required is! List ||
        required.toSet().length != required.length ||
        required.any((key) => !props.containsKey(key))) {
      _invalid();
    }
    final others = s['additionalProperties'];
    if (s.containsKey('additionalProperties') && others is! bool) {
      _schema(_map(others), depth: depth + 1);
    }
  } else if (['properties', 'required', 'additionalProperties']
      .any(s.containsKey)) {
    _invalid();
  }
  final options = s['enum'];
  if (s.containsKey('enum') && (options is! List || options.isEmpty)) {
    _invalid();
  }
  for (final option in [
    ...?(options as List?),
    if (s.containsKey('const')) s['const'],
  ]) {
    if (option is List || option is Map) _invalid();
    _check({if (type != null) 'type': type}, option);
  }
}

bool _fits(JsonObject s, dynamic v) {
  try {
    _check(s, v);
    return true;
  } on FormatException {
    return false;
  }
}

void _check(JsonObject s, dynamic v) {
  if (s.containsKey('enum') && !(s['enum'] as List).contains(v)) _invalid();
  if (s.containsKey('const') && s['const'] != v) _invalid();
  final any = s['anyOf'] as List?;
  if (any != null && !any.any((option) => _fits(option, v))) _invalid();
  final one = s['oneOf'] as List?;
  if (one != null && one.where((option) => _fits(option, v)).length != 1) {
    _invalid();
  }
  final type = s['type'];
  if (type == null) return;
  if (type is List) {
    if (!type.any((t) => _fits({...s, 'type': t}, v))) _invalid();
    return;
  }
  switch (type) {
    case 'object':
      final obj = _map(v);
      final props = s['properties'] as JsonObject? ?? {};
      for (final key in s['required'] ?? []) {
        if (!obj.containsKey(key)) _invalid();
      }
      final others = s['additionalProperties'];
      for (final entry in obj.entries) {
        if (props.containsKey(entry.key)) {
          _check(props[entry.key], entry.value);
        } else if (others == false) {
          _invalid();
        } else if (others is JsonObject) {
          _check(others, entry.value);
        }
      }
    case 'array':
      if (v is! List) _invalid();
      _checkSize(v.length, s['minItems'], s['maxItems']);
      if (s['items'] == null) return;
      for (final item in v) {
        _check(s['items'], item);
      }
    case 'number':
      if (v is! num || !v.isFinite) _invalid();
      _checkRange(s, v);
    case 'integer':
      if (v is! int) _invalid();
      _checkRange(s, v);
    case 'string':
      if (v is! String) _invalid();
      // JSON Schema counts characters, not UTF-16 units.
      _checkSize(v.runes.length, s['minLength'], s['maxLength']);
    case 'boolean':
      if (v is! bool) _invalid();
    case 'null':
      if (v != null) _invalid();
    default:
      _invalid();
  }
}

void _checkRange(JsonObject s, num v) {
  if (s['minimum'] != null && v < s['minimum'] ||
      s['maximum'] != null && v > s['maximum'] ||
      s['exclusiveMinimum'] != null && v <= s['exclusiveMinimum'] ||
      s['exclusiveMaximum'] != null && v >= s['exclusiveMaximum']) {
    _invalid();
  }
}

void _checkSize(int size, int? min, int? max) {
  if (min != null && size < min || max != null && size > max) _invalid();
}

/// Text may arrive as a list of text parts, which is the same to the model.
dynamic _content(dynamic value) {
  if (value is! List) return value;
  return value.map((part) {
    if (part is! Map || part['type'] != 'text' || part['text'] is! String) {
      _invalid();
    }
    return part['text'] as String;
  }).join('\n');
}

class ToolRequest {
  final messages = <JsonObject>[];
  final tools = <JsonObject>[];
  final _schemas = <String, JsonObject>{};
  final _ids = <String>{};
  late final String choice;
  String? _forced;
  late final bool _parallel;

  /// As asked by the client. Without a wish the model always picks its most
  /// likely answer, which is the most reliable for a single call but can make
  /// an agent repeat the same step forever.
  late final double temperature;

  static bool applies(JsonObject body) {
    final msgs = body['messages'];
    return ['tools', 'tool_choice', 'functions', 'function_call']
            .any(body.containsKey) ||
        msgs is List &&
            msgs.any((m) =>
                m is Map &&
                (m['role'] == 'tool' ||
                    ['tool_call_id', 'tool_calls', 'function_call']
                        .any(m.containsKey)));
  }

  ToolRequest(JsonObject body) {
    if (body.containsKey('functions') ||
        body.containsKey('function_call') ||
        body['n'] != null && body['n'] != 1) {
      _invalid();
    }
    if (body.containsKey('parallel_tool_calls') &&
        body['parallel_tool_calls'] is! bool) {
      _invalid();
    }
    _parallel = body['parallel_tool_calls'] ?? true;
    final heat = body['temperature'] ?? 0;
    if (heat is! num || !heat.isFinite || heat < 0 || heat > 2) _invalid();
    temperature = heat.toDouble();
    final specs = body.containsKey('tools') ? body['tools'] : [];
    if (specs is! List || specs.length > 128) _invalid();
    for (final raw in specs) {
      final spec = _map(raw);
      final fn = _map(spec['function']);
      final name = _name(fn['name']);
      if (spec['type'] != 'function' ||
          _schemas.containsKey(name) ||
          fn.containsKey('description') && fn['description'] is! String ||
          fn.containsKey('strict') && fn['strict'] is! bool) {
        _invalid();
      }
      final schema = fn.containsKey('parameters')
          ? _map(fn['parameters'])
          : <String, dynamic>{
              'type': 'object',
              'properties': <String, dynamic>{},
              'additionalProperties': false
            };
      _schema(schema);
      _schemas[name] = schema;
      tools.add({
        'type': 'function',
        'function': {
          'name': name,
          if (fn.containsKey('description')) 'description': fn['description'],
          'parameters': schema
        }
      });
    }
    final selected = body.containsKey('tool_choice')
        ? body['tool_choice']
        : tools.isEmpty
            ? 'none'
            : 'auto';
    if (selected is JsonObject && selected['type'] == 'function') {
      _forced = _name(_map(selected['function'])['name']);
      if (!_schemas.containsKey(_forced)) _invalid();
      tools.removeWhere((t) => t['function']['name'] != _forced);
      choice = 'required';
    } else {
      if (!const {'auto', 'none', 'required'}.contains(selected) ||
          tools.isEmpty && selected != 'none') {
        _invalid();
      }
      choice = selected;
    }
    final history = body['messages'];
    if (history is! List || history.isEmpty) _invalid();
    final pending = <String, String>{};
    for (final raw in history) {
      final m = _map(raw);
      final role = m['role'];
      final content = _content(m['content']);
      if (m.containsKey('function_call') ||
          role != 'assistant' && m.containsKey('tool_calls') ||
          role != 'tool' && m.containsKey('tool_call_id')) {
        _invalid();
      }
      if (role == 'tool') {
        final id = m['tool_call_id'];
        final name = pending.remove(id);
        if (name == null ||
            content is! String ||
            m.containsKey('name') && m['name'] != name) {
          _invalid();
        }
        messages.add({
          'role': 'tool',
          'tool_call_id': id,
          'name': name,
          'content': content
        });
        continue;
      }
      if (pending.isNotEmpty ||
          !const {'system', 'developer', 'user', 'assistant'}.contains(role)) {
        _invalid();
      }
      final calls = m['tool_calls'];
      if (m.containsKey('tool_calls') && calls == null) _invalid();
      if (content is! String && !(content == null && calls != null)) _invalid();
      if (role == 'user' && (content as String).trim().isEmpty) _invalid();
      messages.add({
        'role': role == 'developer' ? 'system' : role,
        'content': content ?? '',
        if (calls != null) 'tool_calls': _calls(calls, pending)
      });
    }
    if (pending.isNotEmpty ||
        !const {'user', 'tool'}.contains(messages.last['role'])) {
      _invalid();
    }
  }

  List<JsonObject> _calls(dynamic list, Map<String, String>? pending) {
    if (list is! List || list.isEmpty || list.length > 128) _invalid();
    if (pending == null && !_parallel && list.length > 1) _invalid();
    final result = <JsonObject>[];
    for (final raw in list) {
      final call = _map(raw);
      final id = call['id'];
      final fn = _map(call['function']);
      final name = _name(fn['name']);
      final args = fn['arguments'];
      if (call['type'] != 'function' ||
          id is! String ||
          !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id) ||
          !_ids.add(id) ||
          args is! String ||
          args.length > 65536) {
        _invalid();
      }
      final values = _map(jsonDecode(args));
      // Re-encode so the client sees precisely the object we validated.
      final arguments = jsonEncode(values);
      final schema = _schemas[name];
      if (schema != null) _check(schema, values);
      if (schema == null && _schemas.isNotEmpty) _invalid();
      if (pending != null) {
        pending[id] = name;
      } else if (schema == null ||
          choice == 'none' ||
          _forced != null && name != _forced) {
        _invalid();
      }
      result.add({
        'id': id,
        'type': 'function',
        'function': {'name': name, 'arguments': arguments}
      });
    }
    return result;
  }

  ToolTurn validate(ToolTurn turn) {
    var content = turn.content.trimLeft();
    while (content.contains('</think>')) {
      content = ThinkFilter.split(content).answer;
    }
    if (content.startsWith('<think>')) _invalid();
    if (content.startsWith('ERROR:') ||
        RegExp(r'<(?:tool_call|function=|parameter=|\|tool_call)')
            .hasMatch(content)) {
      _invalid();
    }
    if (turn.calls.isNotEmpty) {
      return (content: content, calls: _calls(turn.calls, null));
    }
    if (choice == 'required' || content.trim().isEmpty) _invalid();
    return (content: content, calls: <JsonObject>[]);
  }
}
