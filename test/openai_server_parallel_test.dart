import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/local_image_service.dart';
import 'package:privatelm/services/local_tools.dart';
import 'package:privatelm/services/mesh/mesh_logic.dart';
import 'package:privatelm/services/mesh_service.dart';
import 'package:privatelm/services/openai_server_service_io.dart';
import 'package:privatelm/services/openai_tools.dart';
import 'package:privatelm/services/server_monitor.dart';

import 'openai_server_service_test.dart'
    show FakeImage, FakeInference, FakeMesh;

/// Admits requests like the real service and answers when [answer] completes.
class Engine extends FakeInference {
  Engine(this.gate);
  final GenerationGate gate;
  var answer = Completer<void>();
  List<String> pieces = ['ok'];
  ToolTurn turn = (content: 'tool answer', calls: []);
  int peak = 0, prompts = 0;
  bool truncated = false;
  int? promptTokens = 7;
  ToolRequest? seen;
  GenerationHandle? last;

  /// Like the real service: every request is cancelled through its handle.
  @override
  Future<void> stopGeneration() async {
    stops++;
    last?.cancel();
  }

  Future<T> _run<T>(GenerationHandle? handle, T stopped, T Function() reply) async {
    prompts++;
    final request = last = handle ?? GenerationHandle();
    return await gate.run(request, () async {
          if (gate.active > peak) peak = gate.active;
          final cancelled = Completer<void>();
          request.onCancel(cancelled.complete);
          await Future.any([answer.future, cancelled.future]);
          request
            ..promptTokens = promptTokens
            ..completionTokens = 3
            ..truncated = truncated;
          return request.isCancelled ? stopped : reply();
        }) ??
        stopped;
  }

  @override
  Future<String> generate({
    required String prompt,
    String? systemPrompt,
    List<Map<String, String>>? conversationHistory,
    String source = 'chat',
    String? imagePath,
    String? audioPath,
    int? maxTokens,
    double? temperature,
    Map<String, dynamic>? jsonSchema,
    List<String> stopSequences = const [],
    void Function(String token)? onToken,
    String? conversationId,
    GenerationHandle? handle,
  }) =>
      _run(handle, '', () {
        for (final piece in pieces) {
          onToken?.call(piece);
        }
        return pieces.join();
      });

  @override
  Future<ToolTurn> generateToolTurn(ToolRequest request, int? maxTokens,
      {GenerationHandle? handle}) {
    seen = request;
    return _run(handle, (content: '', calls: []), () => turn);
  }
}

class SlowMesh extends FakeMesh {
  SlowMesh(super.models);
  final cancelled = Completer<void>();

  @override
  Future<String> generateRemoteTo({
    required String nodeId,
    required bool systemMode,
    String? modelName,
    required String prompt,
    String? systemPrompt,
    List<Map<String, String>>? conversationHistory,
    int? maxTokens,
    void Function(String token)? onToken,
    GenerationHandle? handle,
  }) async {
    handle!.onCancel(cancelled.complete);
    await cancelled.future;
    return 'partial';
  }
}

void main() {
  late OpenAiServerService server;
  late Engine engine;
  late HttpClient client;
  late int port;
  const chat = '/v1/chat/completions';
  const messages = [
    {'role': 'user', 'content': 'hi'}
  ];

  Future<void> start(int parallel) async {
    HttpOverrides.global = null;
    engine = Engine(GenerationGate(parallel));
    Get.put<InferenceService>(engine);
    server = OpenAiServerService();
    client = HttpClient();
    await server.start(port: 0);
    port = Uri.parse(server.localUrl!).port;
  }

  tearDown(() async {
    client.close(force: true);
    await server.stop();
    Get.reset();
  });

  Future<(int, String)> post(String path, Map<String, dynamic> body) async {
    final req = await client.postUrl(Uri.parse('http://127.0.0.1:$port$path'));
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode(body));
    final res = await req.close();
    return (
      res.statusCode,
      await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 5))
    );
  }

  Future<Socket> raw(String path, String body, {int? length}) async {
    final socket = await Socket.connect('127.0.0.1', port);
    socket.write('POST $path HTTP/1.1\r\nHost: localhost\r\n'
        'Content-Type: application/json\r\n'
        'Content-Length: ${length ?? body.length}\r\n\r\n$body');
    await socket.flush();
    return socket;
  }

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future.delayed(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue);
  }

  List<Map> events(String sse) => [
        for (final line in sse.split('\n'))
          if (line.startsWith('data: {')) jsonDecode(line.substring(6)) as Map
      ];
  String joined(String sse, String key) => events(sse)
      .expand((e) => e['choices'] as List)
      .map((c) => c['delta'][key] ?? '')
      .join();

  for (final parallel in [1, 4]) {
    test("OpenCode's title and agent requests both succeed ($parallel slots)",
        () async {
      await start(parallel);
      final agent = post(chat, {
        'messages': messages,
        'tools': LocalToolRegistry.specs,
        'stream': true,
        'stream_options': {'include_usage': true},
      });
      final title = post(chat, {'messages': messages, 'stream': true});
      await until(() => engine.prompts == 2);
      if (parallel == 1) {
        final phases = server.monitor.active.map((r) => r.phase).toSet();
        expect(phases,
            {ServerRequestPhase.processing, ServerRequestPhase.waiting});
      }
      engine.answer.complete();
      final replies = await Future.wait([agent, title]);
      expect(joined(replies[0].$2, 'content'), 'tool answer');
      expect(joined(replies[1].$2, 'content'), 'ok');
      for (final (status, body) in replies) {
        expect(status, 200);
        expect(body.trimRight(), endsWith('data: [DONE]'));
      }
      expect(engine.peak, parallel == 1 ? 1 : 2);
      expect(server.monitor.active, isEmpty);
    });
  }

  test('the line is bounded and every place is given back', () async {
    await start(1);
    const max = OpenAiServerService.maxLocalRequests;
    final waiting = [
      for (var i = 0; i < max; i++) post(chat, {'messages': messages})
    ];
    await until(() => engine.prompts == max);
    expect((await post(chat, {'messages': messages})).$1, 429);
    engine.answer.complete();
    expect((await Future.wait(waiting)).map((r) => r.$1).toSet(), {200});
    for (var i = 0; i < max + 1; i++) {
      expect((await post('/v1/completions', {'prompt': 'x'})).$1, 200);
    }
  });

  test('hanging up while waiting frees the place, the other goes on', () async {
    await start(1);
    final first = post(chat, {'messages': messages});
    await until(() => engine.prompts == 1);
    final socket =
        await raw(chat, jsonEncode({'messages': messages, 'stream': true}));
    await until(() => engine.gate.waiting == 1);
    socket.destroy();
    await until(() => engine.gate.waiting == 0);
    engine.answer.complete();
    expect((await first).$1, 200);
  });

  test('a stop in the app answers clients that are still connected', () async {
    await start(1);
    for (final (path, body) in [
      (chat, {'messages': messages}),
      ('/v1/completions', {'prompt': 'hi'}),
      (chat, {'messages': messages, 'tools': LocalToolRegistry.specs}),
    ]) {
      final prompts = engine.prompts;
      final pending = post(path, body);
      await until(() => engine.prompts > prompts);
      await engine.stopGeneration();
      final (status, text) = await pending;
      expect(status, 503);
      expect(text, contains('interrupted'));
    }
    final prompts = engine.prompts;
    final pending = post(chat, {
      'messages': messages,
      'tools': LocalToolRegistry.specs,
      'stream': true
    });
    await until(() => engine.prompts > prompts);
    await engine.stopGeneration();
    final (_, text) = await pending;
    expect(text, contains('"type":"interrupted"'));
    expect(text, isNot(contains('[DONE]')));
  });

  test('stopping the server ends running and waiting requests', () async {
    await start(1);
    for (final stream in [true, false]) {
      final socket =
          await raw(chat, jsonEncode({'messages': messages, 'stream': stream}));
      socket.listen((_) {}, onError: (_) {});
    }
    await until(() => engine.prompts == 2);
    await server.stop();
    await until(() => engine.gate.isIdle && server.activeRequests == 0);
  });

  test('completions: stalled upload blocks nobody, hangup stops', () async {
    await start(1);
    final stalled = await raw('/v1/completions', '{', length: 500);
    await until(() => server.activeRequests == 1);
    final socket = await raw('/v1/completions', '{"prompt":"hi"}');
    await until(() => engine.gate.active == 1);
    socket.destroy();
    await until(() => engine.gate.isIdle);
    stalled.destroy();
  });

  test('a slow image reader does not block text requests', () async {
    await start(1);
    engine.answer.complete();
    final image = FakeImage()..result.complete(Uint8List(12 << 20));
    Get.put<LocalImageService>(image);
    final socket = await raw('/v1/images/generations', '{"prompt":"x"}');
    final reading = socket.listen((_) {}, onError: (_) {})..pause();
    await until(() => image.calls == 1);
    await Future.delayed(const Duration(milliseconds: 100));
    expect((await post(chat, {'messages': messages})).$1, 200);
    await reading.cancel();
    socket.destroy();
  });

  test('hanging up stops the answer on the mesh device', () async {
    await start(1);
    for (final stream in [true, false]) {
      final mesh = SlowMesh(const [
        MeshHostedModel(nodeId: 'n', nodeName: 'pc', modelName: 'm')
      ]);
      await Get.delete<MeshClusterService>(force: true);
      Get.put<MeshClusterService>(mesh);
      final socket = await raw(
          chat,
          jsonEncode({
            'messages': messages,
            'model': 'mesh:gguf:m',
            'stream': stream
          }));
      await Future.delayed(const Duration(milliseconds: 100));
      expect(mesh.cancelled.isCompleted, isFalse);
      socket.destroy();
      await mesh.cancelled.future.timeout(const Duration(seconds: 3));
      await until(() => server.activeRequests == 0);
    }
  });

  test('reasoning never reaches the answer text', () async {
    await start(1);
    engine.answer.complete();
    engine.pieces = ['<th', 'ink>why', ' so</thi', 'nk>', '\n\n', 'yes'];
    final sse = (await post(chat, {'messages': messages, 'stream': true})).$2;
    expect(joined(sse, 'content'), 'yes');
    expect(joined(sse, 'reasoning_content'), 'why so');
    // The template may open the block inside the prompt.
    for (final pieces in [
      ['<think>why</think>yes'],
      ['why</think>\nyes']
    ]) {
      engine.pieces = pieces;
      final body = jsonDecode((await post(chat, {'messages': messages})).$2);
      expect(body['choices'][0]['message'],
          {'role': 'assistant', 'content': 'yes', 'reasoning_content': 'why'});
      final text =
          jsonDecode((await post('/v1/completions', {'prompt': 'x'})).$2);
      expect(text['choices'][0]['text'], 'yes');
    }
    engine.turn = (content: 'why</think>\nyes', calls: []);
    final tools = jsonDecode((await post(chat, {
      'messages': messages,
      'tools': LocalToolRegistry.specs,
    })).$2);
    expect(tools['choices'][0]['message']['content'], 'yes');
  });

  test('usage is exact, on request in streams, absent when unknown', () async {
    await start(1);
    engine.answer.complete();
    const usage = {
      'prompt_tokens': 7,
      'completion_tokens': 3,
      'total_tokens': 10
    };
    for (final tools in [false, true]) {
      final body = {
        'messages': messages,
        if (tools) 'tools': LocalToolRegistry.specs
      };
      expect(jsonDecode((await post(chat, body)).$2)['usage'], usage);
      var sse = (await post(chat, {
        ...body,
        'stream': true,
        'stream_options': {'include_usage': true}
      }))
          .$2;
      expect(events(sse).last['usage'], usage);
      expect(events(sse).last['choices'], isEmpty);
      sse = (await post(chat, {...body, 'stream': true})).$2;
      expect(sse, isNot(contains('usage')));
    }
    engine.promptTokens = null;
    final (status, body) = await post(chat, {'messages': messages});
    expect(status, 200);
    expect(body, isNot(contains('usage')));
  });

  test('an answer cut off at the token limit is kept', () async {
    await start(1);
    engine.answer.complete();
    engine.truncated = true;
    engine.turn = (content: '<think>a</think>half an ans', calls: []);
    for (final tools in [false, true]) {
      final body = {
        'messages': messages,
        if (tools) 'tools': LocalToolRegistry.specs,
        if (tools) 'tool_choice': 'required',
      };
      final (status, text) = await post(chat, body);
      expect(status, 200);
      final choice = jsonDecode(text)['choices'][0];
      expect(choice['finish_reason'], 'length');
      expect(choice['message']['content'], tools ? 'half an ans' : 'ok');
      final sse = (await post(chat, {...body, 'stream': true})).$2;
      expect(events(sse).last['choices'][0]['finish_reason'], 'length');
    }
  });

  test('tool requests accept text parts and nothing else', () async {
    await start(1);
    engine.answer.complete();
    Future<int> ask(List parts) async => (await post(chat, {
          'tools': LocalToolRegistry.specs,
          'messages': [
            {'role': 'user', 'content': parts}
          ],
        }))
            .$1;
    const a = {'type': 'text', 'text': 'a'};
    expect(await ask([a, {'type': 'text', 'text': 'b'}]), 200);
    expect(engine.seen!.messages.single['content'], 'a\nb');
    expect(await ask([a, {'type': 'image_url', 'image_url': {}}]), 400);
    expect(await ask([]), 400);
  });
}
