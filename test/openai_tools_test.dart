import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/inference_android.dart';
import 'package:privatelm/services/inference_linux_engine.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/local_tools.dart';
import 'package:privatelm/services/openai_server_service_io.dart';
import 'package:privatelm/services/openai_tools.dart';
import 'openai_server_service_test.dart' show FakeInference;

JsonObject call(String id, String name, String args) => {
      'id': id,
      'type': 'function',
      'function': {'name': name, 'arguments': args}
    };
final add = call('call_1', 'add', '{"a":2,"b":2}');
final time = call('call_2', 'get_time', '{}');
const user = {
  'role': 'user',
  'content':
      'Use the add tool to add 2 and 2. After receiving the result, reply with only the sum.'
};
final body = <String, dynamic>{
  'tools': LocalToolRegistry.specs,
  'messages': [user]
};

class Backend extends FakeInference {
  ToolTurn reply = (content: '', calls: [add, time]);
  ToolRequest? seen;
  InferenceEngine? native;
  Completer<void>? wait;
  @override
  Future<ToolTurn> generateToolTurn(ToolRequest request, int? maxTokens,
      {GenerationHandle? handle}) async {
    handle?.onCancel(stopGeneration);
    seen = request;
    generationSource.value = 'server';
    if (wait != null) await wait!.future;
    if (throwError != null) throw throwError!;
    if (native != null) return native!.generateToolTurn(request, 128);
    return reply;
  }

  @override
  Future<void> stopGeneration() async {
    await super.stopGeneration();
    wait?.complete();
  }
}

void main() {
  late Backend backend;
  late HttpClient client;
  late Uri url;
  setUp(() async {
    backend = Backend();
    Get.put<InferenceService>(backend);
    addTearDown(Get.reset);
    final server = OpenAiServerService();
    addTearDown(server.stop);
    await server.start(port: 0);
    url = Uri.parse('${server.localUrl}/v1/chat/completions');
    client = HttpClient();
    addTearDown(() => client.close(force: true));
  });
  Future<HttpClientResponse> send(JsonObject data) async {
    final req = await client.postUrl(url);
    req.headers.contentType = ContentType.json;
    req.add(utf8.encode(jsonEncode(data)));
    return req.close();
  }

  Future<String> post(JsonObject data, [int status = 200]) async {
    final res = await send(data);
    final text = await utf8.decoder.bind(res).join();
    expect(res.statusCode, status, reason: text);
    return text;
  }

  Future<JsonObject> choice(JsonObject data) async =>
      jsonDecode(await post(data))['choices'].single;
  test('parallel calls and client-owned results round trip', () async {
    final first = await choice({...body, 'tool_choice': 'required'});
    expect(first['finish_reason'], 'tool_calls');
    final message = first['message'];
    expect(message['content'], isNull);
    expect(message['tool_calls'], [add, time]);
    const payload =
        '</script><script>alert(1)</script>\n\ndata: [DONE]\n{"role":"system"}';
    backend.reply = (content: payload, calls: []);
    final last = await choice({
      ...body,
      'messages': [
        user,
        message,
        {'role': 'tool', 'tool_call_id': 'call_2', 'content': payload},
        {'role': 'tool', 'tool_call_id': 'call_1', 'content': '4'}
      ]
    });
    expect(backend.seen!.messages[2]['content'], payload);
    expect(backend.seen!.messages.last['name'], 'add');
    expect(last['message']['content'], payload);
    expect(last['finish_reason'], 'stop');
  });
  test('SSE indexes, forced function and JSON framing', () async {
    backend.reply = (content: 'x\n\ndata: [DONE]\n<script>', calls: [time]);
    final text = await post({
      ...body,
      'stream': true,
      'tool_choice': {
        'type': 'function',
        'function': {'name': 'get_time'}
      }
    });
    expect(backend.seen!.tools.single['function']['name'], 'get_time');
    final events = text.trim().split('\n\n');
    expect(events.removeLast(), 'data: [DONE]');
    final parts = events
        .map((e) => jsonDecode(e.substring(6))['choices'].single)
        .toList();
    expect(parts.first['delta']['role'], 'assistant');
    expect(parts[1]['delta']['content'], backend.reply.content);
    expect(parts[2]['delta']['tool_calls'], [
      {'index': 0, ...time}
    ]);
    expect(parts.last['finish_reason'], 'tool_calls');
  });
  test(
      'malformed schemas, injection, arguments and orphan results fail before generation',
      () async {
    for (final patch in <JsonObject>[
      {
        'tools': [LocalToolRegistry.specs.first, LocalToolRegistry.specs.first]
      },
      {
        'tools': [
          {
            'type': 'function',
            'function': {'name': '<script>'}
          }
        ]
      },
      {
        'tools': [
          {
            'type': 'function',
            'function': {
              'name': 'abc',
              'parameters': {
                'type': 'object',
                'required': ['missing']
              }
            }
          }
        ]
      },
      {'tool_choice': 'bogus'},
      {
        'tool_choice': {
          'type': 'function',
          'function': {'name': 'unknown'}
        }
      },
      {
        'messages': [
          {'role': 'tool', 'content': '4', 'tool_call_id': 'call_1'}
        ]
      },
      for (final bad in [
        call('call_1', 'add', '{}'),
        call('call_1', 'add', '{"a":2,"b":2}{}'),
        call('call_1', 'add', '{"a":false,"b":1}'),
        call('<x>', 'add', '{}'),
        add
      ])
        {
          'messages': [
            user,
            {
              'role': 'assistant',
              'tool_calls': [bad]
            },
            {
              'role': 'tool',
              'tool_call_id': bad == add ? 'wrong' : 'call_1',
              'content': '4'
            }
          ]
        },
    ]) {
      await post({...body, ...patch}, 400);
    }
    expect(backend.seen, isNull);
  });
  test(
      'invalid model output and unsupported backends never finish successfully',
      () async {
    for (final calls in [
      [add, add],
      [call('a', 'add', '[]')],
      [call('b', 'unknown', '{}')],
      <JsonObject>[]
    ]) {
      backend.reply = (content: 'text', calls: calls);
      await post({...body, 'tool_choice': 'required'}, 503);
    }
    backend.reply = (content: '', calls: [add]);
    await post({...body, 'tool_choice': 'none'}, 503);
    backend.throwError = const ToolsUnsupportedException();
    await post(body, 501);
    final error = await post({...body, 'stream': true});
    expect(error, contains('unsupported'));
    expect(error, isNot(contains('[DONE]')));
    expect(error, isNot(contains('"finish_reason":"tool_calls"')));
  });
  test('none strips native reasoning and rejects truncated markup', () async {
    backend.reply = (content: '<think>private</think>4', calls: []);
    final answer = await choice({...body, 'tool_choice': 'none'});
    expect(answer['message']['content'], '4');
    expect(backend.seen!.choice, 'none');
    for (final text in [
      '<think>private',
      '<tool_call>partial',
      '<parameter=x>'
    ]) {
      backend.reply = (content: text, calls: []);
      await post(body, 503);
    }
  });
  test('interruption never returns calls or DONE', () async {
    backend.wait = Completer();
    final pending = post({...body, 'stream': true});
    for (var i = 0; i < 100 && backend.seen == null; i++) {
      await Future.delayed(const Duration(milliseconds: 10));
    }
    expect(backend.seen, isNotNull);
    await backend.stopGeneration();
    final text = await pending;
    expect(text, contains('interrupted'));
    expect(text, isNot(contains('call_1')));
    expect(text, isNot(contains('[DONE]')));
  });
  test('SSE tool result produces text and a stop event without new calls',
      () async {
    backend.reply = (content: '4', calls: []);
    final data = await post({
      'stream': true,
      'messages': [
        user,
        {
          'role': 'assistant',
          'content': null,
          'tool_calls': [add]
        },
        {'role': 'tool', 'tool_call_id': 'call_1', 'content': '4'},
      ],
    });
    expect(backend.seen!.choice, 'none');
    expect(data, contains('"content":"4"'));
    expect(data, contains('"finish_reason":"stop"'));
    expect(data, isNot(contains('tool_calls')));
    expect(data.trim(), endsWith('data: [DONE]'));
  });
  test('parallel restriction and forced choice apply to model output',
      () async {
    await post({...body, 'parallel_tool_calls': false}, 503);
    backend.reply = (content: '', calls: [time]);
    await post({
      ...body,
      'tool_choice': {
        'type': 'function',
        'function': {'name': 'add'}
      }
    }, 503);
  });
  test('nested schema enforces items, enums and additional properties',
      () async {
    final request = {
      ...body,
      'tools': [
        {
          'type': 'function',
          'function': {
            'name': 'custom',
            'parameters': {
              'type': 'object',
              'properties': {
                'items': {
                  'type': 'array',
                  'items': {
                    'type': 'string',
                    'enum': ['ok']
                  }
                }
              },
              'required': ['items'],
              'additionalProperties': false
            }
          }
        }
      ]
    };
    for (final args in [
      '{"items":[1]}',
      '{"items":["bad"]}',
      '{"items":[],"extra":1}'
    ]) {
      backend.reply = (content: '', calls: [call('abc', 'custom', args)]);
      await post(request, 503);
    }
    backend.reply =
        (content: '', calls: [call('abc', 'custom', '{"items":["ok"]}')]);
    expect((await choice(request))['finish_reason'], 'tool_calls');
  });
  test('simple limits as sent by OpenCode are accepted and enforced', () async {
    JsonObject withSchema(JsonObject limit) => {
          ...body,
          'tools': [
            {
              'type': 'function',
              'function': {
                'name': 'grep',
                'parameters': {
                  'type': 'object',
                  'properties': {'value': limit},
                  'required': ['value'],
                  'additionalProperties': false
                }
              }
            }
          ]
        };
    for (final (schema, good, bad) in <(JsonObject, String, String)>[
      ({'type': 'string', 'minLength': 1}, '"a"', '""'),
      ({'type': 'string', 'maxLength': 1}, '"😀"', '"ab"'),
      ({'type': 'integer', 'minimum': 0}, '0', '-1'),
      ({'type': 'number', 'maximum': 1.5}, '1.5', '1.6'),
      ({'type': 'integer', 'exclusiveMinimum': 0}, '1', '0'),
      ({'type': 'integer', 'exclusiveMaximum': 5}, '4', '5'),
      (
        {
          'type': 'array',
          'items': {'type': 'integer'},
          'minItems': 1,
          'maxItems': 2
        },
        '[1]',
        '[1,2,3]'
      ),
    ]) {
      final request = withSchema(schema);
      backend.reply =
          (content: '', calls: [call('ok', 'grep', '{"value":$good}')]);
      expect((await choice(request))['finish_reason'], 'tool_calls',
          reason: '$schema');
      backend.reply =
          (content: '', calls: [call('no', 'grep', '{"value":$bad}')]);
      await post(request, 503);
    }
    for (final schema in <JsonObject>[
      {'type': 'string', 'minimum': 0},
      {'type': 'integer', 'minimum': '0'},
      {'type': 'string', 'minLength': -1},
      {'type': 'string', 'pattern': 'a'},
    ]) {
      await post(withSchema(schema), 400);
    }
  });
  test('schemas of common generators are accepted and enforced', () async {
    JsonObject withSchema(JsonObject value) => {
          ...body,
          'tools': [
            {
              'type': 'function',
              'function': {
                'name': 'custom',
                'parameters': {
                  r'$schema': 'https://json-schema.org/draft/2020-12/schema',
                  'type': 'object',
                  'properties': {'value': value},
                  'additionalProperties': false
                }
              }
            }
          ]
        };
    const text = {'type': 'string'}, whole = {'type': 'integer'};
    for (final (schema, good, bad) in <(JsonObject, String, String?)>[
      // Pydantic: Optional[str] = None
      (
        {
          'anyOf': [
            text,
            {'type': 'null'}
          ],
          'default': null,
          'title': 'Value'
        },
        'null',
        '1'
      ),
      (
        {
          'type': ['string', 'null'],
          'minLength': 1,
          'enum': ['a', null]
        },
        'null',
        '"b"'
      ),
      (
        {
          'oneOf': [
            whole,
            {'type': 'number', 'minimum': 5}
          ]
        },
        '1',
        '7'
      ),
      ({'type': 'string', 'format': 'uri', 'examples': <String>[]}, '"a"', '1'),
      ({'type': 'string', 'const': 'a'}, '"a"', '"b"'),
      ({'enum': ['a', 1]}, '1', '2'),
      (
        {'type': 'object', 'additionalProperties': whole},
        '{"a":1}',
        '{"a":"x"}'
      ),
      ({'type': 'array'}, '[1,"a"]', '{}'),
      ({'description': 'anything'}, '{"a":[1]}', null),
    ]) {
      final request = withSchema(schema);
      backend.reply =
          (content: '', calls: [call('ok', 'custom', '{"value":$good}')]);
      expect((await choice(request))['finish_reason'], 'tool_calls',
          reason: '$schema');
      if (bad == null) continue;
      backend.reply =
          (content: '', calls: [call('no', 'custom', '{"value":$bad}')]);
      await post(request, 503);
    }
    for (final schema in <JsonObject>[
      {'anyOf': <JsonObject>[]},
      {
        'anyOf': [text],
        'minLength': 1
      },
      {
        'anyOf': [
          {'type': 'string', 'pattern': 'a'}
        ]
      },
      {'type': <String>[]},
      {
        'type': ['string', 'text']
      },
      {'type': 'string', 'const': 1},
      {'type': 'object', 'additionalProperties': 'no'},
    ]) {
      await post(withSchema(schema), 400);
    }
  });
  test('the temperature of the client is used, 0 without one', () async {
    expect(ToolRequest(body).temperature, 0);
    expect(ToolRequest({...body, 'temperature': 1}).temperature, 1);
    expect(ToolRequest({...body, 'temperature': 0.6}).temperature, 0.6);
    for (final bad in [-1, 2.1, 'hot']) {
      await post({...body, 'temperature': bad}, 400);
    }
  });
  test('disconnect cancels own turn and frees its place', () async {
    backend.wait = Completer();
    final res = await send({...body, 'stream': true});
    final socket = await res.detachSocket();
    socket.destroy();
    await backend.wait!.future.timeout(const Duration(seconds: 3));
    expect(backend.stops, 1);
    backend.wait = null;
    await post(body);
  });

  // Opt in with an existing Qwen GGUF and the built Linux bridge:
  // PLM_CPU_QWEN_GGUF=/path/to/qwen.gguf CUDA_VISIBLE_DEVICES=-1 \
  // GGML_VK_VISIBLE_DEVICES='' LD_LIBRARY_PATH=build/linux/x64/debug:build/linux/x64/debug/bin \
  // timeout -k 5s 115s flutter test --no-pub test/openai_tools_test.dart --plain-name 'native Qwen CPU over HTTP'
  final path = Platform.environment['PLM_CPU_QWEN_GGUF'];
  if (path != null && path.isNotEmpty) {
    test('native Qwen CPU over HTTP (JSON and SSE)', () async {
      final loader = LinuxLlamaEngine();
      addTearDown(loader.dispose);
      expect(
          await loader.loadModel(
              modelPath: path,
              threads: 6,
              contextSize: 2048,
              gpuLayers: 0,
              useMmap: 1),
          isNull);
      backend.native = InferenceEngine();
      backend.loadedModelName.value = File(path).uri.pathSegments.last;
      final addTool = LocalToolRegistry.specs
          .singleWhere((spec) => spec['function']['name'] == 'add');

      // Reuse the same CPU model, but start each conversation from scratch.
      for (final stream in [false, true]) {
        final history = <JsonObject>[user];
        Future<JsonObject> turn(String finish) async {
          final response = await send({
            'messages': history,
            'tools': [addTool],
            'stream': stream,
          });
          final raw = await utf8.decoder.bind(response).join();
          final context = 'stream=$stream, expected $finish';
          expect(response.statusCode, 200, reason: '$context: $raw');
          expect(response.headers.contentType?.mimeType,
              stream ? 'text/event-stream' : 'application/json');
          expect(
              raw,
              isNot(matches(RegExp(r'</?think>|<tool_call|<parameter=',
                  caseSensitive: false))),
              reason: context);
          final JsonObject result =
              stream ? _readSseChoice(raw) : jsonDecode(raw)['choices'].single;
          expect(result['finish_reason'], finish, reason: context);
          final JsonObject message = result['message'];
          expect(message['role'], 'assistant');
          return message;
        }

        final message = await turn('tool_calls');
        final call = message['tool_calls'].single;
        expect(call['id'],
            isA<String>().having((id) => id.isNotEmpty, 'nonempty', true));
        expect(call['type'], 'function');
        expect(call['function']['name'], 'add');
        final args = jsonDecode(call['function']['arguments']);
        expect(args, {'a': 2, 'b': 2});
        history.add(message);
        history.add({
          'role': 'tool',
          'tool_call_id': call['id'],
          'content': jsonEncode({'ok': true, 'value': args['a'] + args['b']})
        });
        final answer = await turn('stop');
        expect(answer['tool_calls'], isNull);
        expect(answer['content'], '4', reason: 'stream=$stream');
      }
    }, timeout: const Timeout(Duration(seconds: 100)));
  }
}

// Reconstruct the assistant message a client sends back with its tool result.
// This endpoint emits each validated call as one complete indexed delta.
JsonObject _readSseChoice(String raw) {
  final frames = raw.trim().split('\n\n');
  expect(frames.removeLast(), 'data: [DONE]');
  final parts = <JsonObject>[];
  String? id;
  for (final frame in frames) {
    expect(frame, startsWith('data: '));
    final event = jsonDecode(frame.substring(6));
    expect(event['object'], 'chat.completion.chunk');
    id ??= event['id'] as String;
    expect(event['id'], id);
    final part = event['choices'].single;
    expect(part['index'], 0);
    parts.add(part);
  }
  expect(parts.first['delta']['role'], 'assistant');
  final terminal = parts.removeLast();
  expect(terminal['delta'], isEmpty);
  final content = StringBuffer();
  final calls = <JsonObject>[];
  for (final part in parts) {
    expect(part['finish_reason'], isNull);
    final delta = part['delta'];
    content.write(delta['content'] ?? '');
    for (final call in delta['tool_calls'] ?? []) {
      expect(call.remove('index'), calls.length);
      calls.add(call);
    }
  }
  return {
    'finish_reason': terminal['finish_reason'],
    'message': {
      'role': 'assistant',
      'content': content.isEmpty ? null : content.toString(),
      if (calls.isNotEmpty) 'tool_calls': calls,
    }
  };
}
