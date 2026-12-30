import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/local_tools.dart';

void main() {
  group('LocalToolRegistry schema', () {
    test('exposes exactly the two controlled tools in OpenAI format', () {
      expect(LocalToolRegistry.supportedToolNames, ['get_time', 'add']);
      final specs = LocalToolRegistry.specs;
      expect(specs, hasLength(2));
      for (final spec in specs) {
        expect(spec['type'], 'function');
        final fn = spec['function'] as Map<String, dynamic>;
        expect(fn['name'], anyOf('get_time', 'add'));
        expect(fn['description'], isA<String>());
        final params = fn['parameters'] as Map<String, dynamic>;
        expect(params['type'], 'object');
        expect(params['additionalProperties'], isFalse);
      }
      // toolsJson round-trips to the same specs.
      expect(jsonDecode(LocalToolRegistry.toolsJson), specs);
    });
  });

  group('LocalToolRegistry dispatch', () {
    test('get_time succeeds without arguments', () {
      final r = LocalToolRegistry.dispatch(
          id: 'call_1', name: 'get_time', argumentsJson: '');
      expect(r.isError, isFalse);
      final payload = jsonDecode(r.content) as Map<String, dynamic>;
      expect(payload['ok'], isTrue);
      // ISO-8601 parseable.
      expect(DateTime.parse(payload['value'] as String), isA<DateTime>());
      expect(r.toMessage()['role'], 'tool');
      expect(r.toMessage()['tool_call_id'], 'call_1');
    });

    test('add sums two numbers', () {
      final r = LocalToolRegistry.dispatch(
          id: 'call_2', name: 'add', argumentsJson: '{"a": 2, "b": 2}');
      expect(r.isError, isFalse);
      expect(jsonDecode(r.content), {'ok': true, 'value': 4});
    });

    test('add accepts decimals', () {
      final r = LocalToolRegistry.dispatch(
          id: 'c3', name: 'add', argumentsJson: '{"a": 1.5, "b": 2.25}');
      expect(r.isError, isFalse);
      expect(jsonDecode(r.content), {'ok': true, 'value': 3.75});
    });

    test('multiple tool calls dispatch independently in sequence', () {
      final calls = [
        {'id': 'c1', 'name': 'add', 'args': '{"a":1,"b":2}'},
        {'id': 'c2', 'name': 'get_time', 'args': ''},
        {'id': 'c3', 'name': 'add', 'args': '{"a":10,"b":32}'},
      ];
      final results = [
        for (final c in calls)
          LocalToolRegistry.dispatch(
              id: c['id']!, name: c['name']!, argumentsJson: c['args']!),
      ];
      expect(results.map((r) => r.isError), [false, false, false]);
      expect(jsonDecode(results[0].content)['value'], 3);
      expect(jsonDecode(results[2].content)['value'], 42);
      expect(results.map((r) => r.id), ['c1', 'c2', 'c3']);
    });

    test('empty arguments object fails schema validation for add', () {
      final r = LocalToolRegistry.dispatch(
          id: 'c1', name: 'add', argumentsJson: '{}');
      expect(r.isError, isTrue);
      expect(jsonDecode(r.content)['error'], contains('missing required'));
      expect(jsonDecode(r.content)['error'], contains('a'));
    });

    test('whitespace-only arguments are treated as {}', () {
      final r = LocalToolRegistry.dispatch(
          id: 'c1', name: 'add', argumentsJson: '   \n  ');
      expect(r.isError, isTrue); // add needs a and b
      final ok = LocalToolRegistry.dispatch(
          id: 'c2', name: 'get_time', argumentsJson: '  ');
      expect(ok.isError, isFalse);
    });

    test('invalid JSON arguments are rejected', () {
      for (final raw in ['{not json', '[1,2]', '"string"', '42']) {
        final r = LocalToolRegistry.dispatch(
            id: 'c1', name: 'add', argumentsJson: raw);
        expect(r.isError, isTrue, reason: 'raw=$raw');
        expect(jsonDecode(r.content)['ok'], isFalse);
      }
    });

    test('wrong types are rejected', () {
      final r = LocalToolRegistry.dispatch(
          id: 'c1', name: 'add', argumentsJson: '{"a": "2", "b": 2}');
      expect(r.isError, isTrue);
      expect(jsonDecode(r.content)['error'], contains('finite number'));
    });

    test('booleans are not numbers', () {
      final r = LocalToolRegistry.dispatch(
          id: 'c1', name: 'add', argumentsJson: '{"a": true, "b": 2}');
      expect(r.isError, isTrue);
    });

    test('non-finite numbers are rejected', () {
      // JSON has no NaN/Infinity literals, but 1e999 overflows to Infinity.
      final r = LocalToolRegistry.dispatch(
          id: 'c1', name: 'add', argumentsJson: '{"a": 1e999, "b": 2}');
      expect(r.isError, isTrue);
      expect(jsonDecode(r.content)['error'], contains('finite number'));
    });

    test('unexpected extra arguments are rejected', () {
      final r = LocalToolRegistry.dispatch(
          id: 'c1',
          name: 'add',
          argumentsJson: '{"a": 1, "b": 2, "cmd": "rm -rf /"}');
      expect(r.isError, isTrue);
      expect(jsonDecode(r.content)['error'], contains('unexpected argument'));
      // get_time rejects arguments too.
      final t = LocalToolRegistry.dispatch(
          id: 'c2', name: 'get_time', argumentsJson: '{"x":1}');
      expect(t.isError, isTrue);
    });

    test('unknown tool names never execute anything', () {
      for (final name in ['run_shell', 'exec', 'GET_TIME', '']) {
        final r = LocalToolRegistry.dispatch(
            id: 'c1', name: name, argumentsJson: '{}');
        expect(r.isError, isTrue, reason: 'name=$name');
        expect(jsonDecode(r.content)['error'], contains('unknown tool'));
      }
    });
  });

  group('tool-calling output hygiene', () {
    test('results are structured JSON, never raw tool-call syntax', () {
      // Built by concatenation: the harness that runs these tools would
      // otherwise choke on the literal closing marker.
      final openMarker = '<' + 'parameter=';
      final closeMarker = '<' + '/' + 'parameter>';
      final results = [
        LocalToolRegistry.dispatch(
            id: 'c1', name: 'add', argumentsJson: '{"a":1,"b":2}'),
        LocalToolRegistry.dispatch(
            id: 'c2', name: 'get_time', argumentsJson: ''),
        LocalToolRegistry.dispatch(id: 'c3', name: 'nope', argumentsJson: ''),
      ];
      for (final r in results) {
        // Must decode as JSON — no plaintext, no template markers.
        expect(() => jsonDecode(r.content), returnsNormally);
        expect(r.content, isNot(contains(openMarker)));
        expect(r.content, isNot(contains(closeMarker)));
        expect(r.content, isNot(contains('tool_calls')));
      }
    });
  });
}
