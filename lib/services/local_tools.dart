import 'dart:convert';

/// Thrown when the loaded engine/bridge has no native tool-calling support.
/// Callers must fall back to plain text generation — never fake tool calls.
class ToolsUnsupportedException implements Exception {
  const ToolsUnsupportedException();

  @override
  String toString() => 'TOOLS_UNSUPPORTED: no native tool-calling support';
}

/// Outcome of dispatching exactly one tool call.
class ToolDispatchResult {
  final String id;
  final String name;

  /// JSON payload handed back to the model: `{"ok":true,"value":...}` on
  /// success, `{"ok":false,"error":"..."}` on any validation/dispatch
  /// failure. Never throws: the model must see failures as tool results.
  final String content;
  final bool isError;

  const ToolDispatchResult({
    required this.id,
    required this.name,
    required this.content,
    required this.isError,
  });

  /// Tool message in OpenAI chat format, ready to append to the turns.
  Map<String, String> toMessage() => {
        'role': 'tool',
        'tool_call_id': id,
        'name': name,
        'content': content,
      };
}

/// Strictly validated, purely local test tools for the agent's native
/// tool-calling path.
///
/// Safety contract:
///  * only the tools declared in [specs] can ever execute — unknown names
///    return an error result and run nothing;
///  * arguments are validated against the fixed schema (exact keys, exact
///    types, finite numbers) before any computation happens;
///  * execution is pure Dart in-process: no shell, no files, no network,
///    no dynamic code. There is intentionally no generic "run tool" escape
///    hatch.
class LocalToolRegistry {
  LocalToolRegistry._();

  static const Map<String, dynamic> _getTimeSpec = {
    'type': 'function',
    'function': {
      'name': 'get_time',
      'description':
          'Returns the current local date and time as an ISO-8601 string. '
              'Takes no arguments.',
      'parameters': {
        'type': 'object',
        'properties': <String, Object?>{},
        'additionalProperties': false,
      },
    },
  };

  static const Map<String, dynamic> _addSpec = {
    'type': 'function',
    'function': {
      'name': 'add',
      'description': 'Adds two numbers a and b and returns their sum.',
      'parameters': {
        'type': 'object',
        'properties': {
          'a': {'type': 'number'},
          'b': {'type': 'number'},
        },
        'required': ['a', 'b'],
        'additionalProperties': false,
      },
    },
  };

  /// The OpenAI-format tool list sent to the model.
  static const List<Map<String, dynamic>> specs = [_getTimeSpec, _addSpec];

  static List<String> get supportedToolNames =>
      const ['get_time', 'add'];

  static String get toolsJson => jsonEncode(specs);

  /// Validates and runs one tool call. Every failure path returns an
  /// [ToolDispatchResult] with `isError: true` — never an exception, never
  /// a partially executed tool.
  static ToolDispatchResult dispatch({
    required String id,
    required String name,
    required String argumentsJson,
  }) {
    try {
      final args = _parseArguments(argumentsJson);
      if (args == null) {
        return _error(id, name, 'arguments must be a JSON object');
      }
      switch (name) {
        case 'get_time':
          return _getTime(id, args);
        case 'add':
          return _add(id, args);
        default:
          // Unknown tool: nothing is executed.
          return _error(id, name, 'unknown tool: $name');
      }
    } on FormatException catch (e) {
      return _error(id, name, 'invalid arguments JSON: ${e.message}');
    } catch (e) {
      return _error(id, name, 'tool failed: $e');
    }
  }

  /// Empty/whitespace arguments count as `{}` (models often emit "" for a
  /// no-argument call); anything else must decode to a JSON object.
  static Map<String, dynamic>? _parseArguments(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return <String, dynamic>{};
    final decoded = jsonDecode(trimmed);
    if (decoded is! Map<String, dynamic>) return null;
    return decoded;
  }

  static ToolDispatchResult _getTime(
      String id, Map<String, dynamic> args) {
    if (args.isNotEmpty) {
      return _error(id, 'get_time',
          'unexpected argument: ${args.keys.first} (get_time takes no arguments)');
    }
    final now = DateTime.now();
    final value = now.toIso8601String();
    return ToolDispatchResult(
      id: id,
      name: 'get_time',
      content: jsonEncode({'ok': true, 'value': value}),
      isError: false,
    );
  }

  static ToolDispatchResult _add(String id, Map<String, dynamic> args) {
    const allowed = {'a', 'b'};
    for (final key in args.keys) {
      if (!allowed.contains(key)) {
        return _error(id, 'add', 'unexpected argument: $key');
      }
    }
    final missing = allowed.where((k) => !args.containsKey(k)).toList()
      ..sort();
    if (missing.isNotEmpty) {
      return _error(id, 'add', 'missing required argument: ${missing.first}');
    }
    final a = args['a'];
    final b = args['b'];
    if (a is! num || a.isNaN || !a.isFinite) {
      return _error(id, 'add', 'argument "a" must be a finite number');
    }
    if (b is! num || b.isNaN || !b.isFinite) {
      return _error(id, 'add', 'argument "b" must be a finite number');
    }
    final sum = a + b;
    // Keep integer results integral so the model sees "4", not "4.0".
    final value = (a is int && b is int) ? a + b : sum;
    return ToolDispatchResult(
      id: id,
      name: 'add',
      content: jsonEncode({'ok': true, 'value': value}),
      isError: false,
    );
  }

  static ToolDispatchResult _error(String id, String name, String message) {
    return ToolDispatchResult(
      id: id,
      name: name,
      content: jsonEncode({'ok': false, 'error': message}),
      isError: true,
    );
  }
}
