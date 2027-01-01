import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/local_image_service.dart';
import 'package:privatelm/services/mesh/mesh_logic.dart';
import 'package:privatelm/services/mesh_service.dart';
import 'package:privatelm/services/openai_server_service_io.dart';
import 'package:privatelm/services/server_monitor.dart';
import 'package:privatelm/services/system_ai_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // flutter_test installs a global override that turns every HttpClient into
  // an empty-400 mock. The suite talks to its own in-process server, so put
  // real sockets back before anything else runs.
  setUp(() {
    HttpOverrides.global = null;
  });
  late OpenAiServerService server;
  late HttpClient client;
  int port() => Uri.parse(server.localUrl!).port;

  setUp(() {
    server = OpenAiServerService();
    client = HttpClient();
  });

  tearDown(() async {
    client.close(force: true);
    await server.stop();
  });

  Future<HttpClientResponse> send(
    String method,
    String path, {
    Map<String, String> headers = const {},
    String? body,
  }) async {
    final req = await client.openUrl(
        method, Uri.parse('http://127.0.0.1:${port()}$path'));
    req.persistentConnection = false;
    headers.forEach(req.headers.set);
    if (body != null) req.write(body);
    final res = await req.close();
    await res.drain<void>();
    return res;
  }

  test('binds to loopback only by default', () async {
    await server.start(port: 0);
    expect(server.localUrl, 'http://127.0.0.1:${port()}');
  });

  test('network mode refuses to start without an API key', () async {
    expect(
      () => server.start(port: 0, allowNetwork: true),
      throwsArgumentError,
    );
    expect(server.isRunning, isFalse);
  });

  test('enforces the API key and applies key changes live', () async {
    await server.start(port: 0, apiKey: 'first');

    expect((await send('GET', '/v1/models')).statusCode, 401);
    expect(
      (await send('GET', '/health')).statusCode,
      200,
      reason: 'health check stays public',
    );

    server.updateApiKey('second');
    expect(
      (await send('GET', '/v1/server/capabilities',
              headers: {'Authorization': 'Bearer first'}))
          .statusCode,
      401,
    );
  });

  test('LAN listener never becomes unauthenticated when clearing its key',
      () async {
    await server.start(port: 0, allowNetwork: true, apiKey: 'first');
    server.updateApiKey(null);
    expect((await send('GET', '/v1/models')).statusCode, 401);
    server.updateApiKey('  ');
    expect((await send('GET', '/v1/models')).statusCode, 401);
    await server.stop();
    await server.start(port: 0); // loopback is allowed to be keyless
    final res = await send('GET', '/v1/unknown');
    expect(res.statusCode, 404);
  });

  test('malformed JSON and invalid API parameter types return 400', () async {
    await server.start(port: 0);
    for (final body in ['{', '[]', '{"model":7}', '{"stream":"yes"}']) {
      final res = await send('POST', '/v1/chat/completions',
          headers: {'Content-Type': 'application/json'}, body: body);
      expect(res.statusCode, HttpStatus.badRequest, reason: body);
    }
  });

  test('rejects oversized declared request bodies before reading them', () async {
    await server.start(port: 0);
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, port());
    try {
      socket.write('POST /v1/chat/completions HTTP/1.1\r\n'
          'Host: localhost\r\nContent-Type: application/json\r\n'
          'Content-Length: ${OpenAiServerService.maxBodyBytes + 1}\r\n'
          'Connection: close\r\n\r\n');
      await socket.flush();
      final reply = await socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .first
          .timeout(const Duration(seconds: 3));
      expect(reply, contains('413'));
    } finally {
      socket.destroy();
    }
  });

  test('rejects POST bodies that are not JSON', () async {
    await server.start(port: 0);
    final res = await send('POST', '/v1/chat/completions',
        headers: {'Content-Type': 'text/plain'},
        body: jsonEncode({'messages': []}));
    expect(res.statusCode, HttpStatus.unsupportedMediaType);
  });

  test('only sends CORS headers when a key is required', () async {
    await server.start(port: 0);
    var res = await send('GET', '/health');
    expect(res.headers.value('access-control-allow-origin'), isNull);
    await server.stop();

    await server.start(port: 0, apiKey: 'k');
    res = await send('GET', '/health');
    expect(res.headers.value('access-control-allow-origin'), '*');
  });

  test('serves the bundled web chat client at the root', () async {
    await server.start(port: 0);
    for (final path in ['/', '/index.html', '/web']) {
      final req = await client
          .openUrl('GET', Uri.parse('http://127.0.0.1:${port()}$path'));
      final res = await req.close();
      final body = await res.transform(utf8.decoder).join();
      expect(res.statusCode, 200, reason: path);
      expect(res.headers.contentType?.mimeType, 'text/html', reason: path);
      expect(body, contains('PrivateLM'), reason: path);
      expect(body, contains('/v1/chat/completions'), reason: path);
    }
  });

  test('web client page stays public while the API keeps its key', () async {
    await server.start(port: 0, apiKey: 'k');
    final req =
        await client.openUrl('GET', Uri.parse('http://127.0.0.1:${port()}/'));
    final res = await req.close();
    await res.drain<void>();
    expect(res.statusCode, 200, reason: 'the page is a client, not output');
    expect((await send('GET', '/v1/models')).statusCode, 401);
  });

  group('generation', () {
    late FakeInference fake;
    const json = {'Content-Type': 'application/json'};
    String chatBody({bool stream = false, int? maxTokens}) => jsonEncode({
          'messages': [
            {'role': 'user', 'content': 'hi'}
          ],
          if (stream) 'stream': true,
          if (maxTokens != null) 'max_tokens': maxTokens,
        });

    setUp(() async {
      fake = FakeInference();
      Get.put<InferenceService>(fake);
      await server.start(port: 0);
    });

    tearDown(Get.reset);

    Future<(int, String)> post(String path, Map<String, dynamic> body) async {
      final req = await client.openUrl(
          'POST', Uri.parse('http://127.0.0.1:${port()}$path'));
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
      final res = await req.close();
      return (res.statusCode, await res.transform(utf8.decoder).join()
          .timeout(const Duration(seconds: 5)));
    }

    const images = '/v1/images/generations';
    test('image-only servers advertise generation separately from vision', () async {
      fake.isModelLoaded.value = false;
      Get.put<LocalImageService>(FakeImage());
      Future<Map> getJson(String path) async {
        final req = await client.getUrl(Uri.parse('http://127.0.0.1:${port()}$path'));
        final res = await req.close();
        return jsonDecode(await res.transform(utf8.decoder).join()) as Map;
      }

      final models = await getJson('/v1/models');
      expect(models['data'].single['type'], 'image_generation');
      expect(models['data'].single['id'], 'sd');
      final info = await getJson('/v1/server/capabilities');
      expect(info['capabilities']['image_generation'], isTrue);
      expect(info['capabilities']['image'], isFalse);
      expect(info['capabilities']['text'], isFalse);
    });

    test('image requests enforce authorization and validate options', () async {
      server.updateApiKey('secret');
      expect((await post(images, {'prompt': 'sky'})).$1, 401);
      server.updateApiKey(null);
      expect((await post(images, {'prompt': 'sky'})).$1, 503);
      final image = FakeImage();
      Get.put<LocalImageService>(image);
      for (final invalid in [
        {'prompt': '  '},
        {'prompt': 'bad\x00prompt'},
        {'n': 2},
        {'size': '512x256'},
        {'response_format': 'url'},
        {'stream': true},
      ]) {
        expect((await post(images, {'prompt': 'sky', ...invalid})).$1, 400);
      }
      expect((await post(images, {'prompt': 'sky', 'model': 'other'})).$1, 404);
      expect(image.calls, 0);
    });

    test('image generation shares the server lease and recovers after failure', () async {
      final image = FakeImage();
      Get.put<LocalImageService>(image);
      final pending = post(images, {'prompt': ' sky ', 'size': '512x512'});
      await image.started.future.timeout(const Duration(seconds: 5));
      expect(image.size, 512);
      expect(image.prompt, 'sky');
      expect((await post(images, {'prompt': 'second'})).$1, 429);
      image.result.complete(null);
      expect((await pending).$1, 500);
      image.result = Completer()..complete(Uint8List.fromList([1, 2, 3]));
      final (status, body) = await post(images, {'prompt': 'sky', 'model': 'sd'});
      expect(status, 200);
      expect(jsonDecode(body)['data'][0]['b64_json'], 'AQID');
    });

    test('invalid max tokens and a non-user final message return 400', () async {
      final (badTokens, _) = await post('/v1/chat/completions', {
        'messages': [{'role': 'user', 'content': 'hi'}],
        'max_tokens': 1.5,
      });
      expect(badTokens, 400);
      final (badRole, _) = await post('/v1/chat/completions', {
        'messages': [{'role': 'assistant', 'content': 'hi'}],
      });
      expect(badRole, 400);
    });

    test('developer role is accepted as a system instruction', () async {
      final (status, _) = await post('/v1/chat/completions', {
        'messages': [
          {'role': 'developer', 'content': 'Be brief'},
          {'role': 'user', 'content': 'hi'},
        ],
      });
      expect(status, 200);
      expect(fake.lastSystemPrompt, 'Be brief');
    });

    test('local ERROR results become failures for both endpoints', () async {
      fake.tokensToEmit = 0;
      fake.resultOverride = 'ERROR: engine failed';
      for (final (path, body) in [
        ('/v1/chat/completions', {'messages': [{'role': 'user', 'content': 'hi'}]}),
        ('/v1/completions', {'prompt': 'hi'}),
      ]) {
        final (status, response) = await post(path, body);
        expect(status, 503);
        expect(response, contains('engine failed'));
      }
    });

    test('chat SSE sends assistant role, finish_reason, then DONE', () async {
      final (status, response) = await post('/v1/chat/completions', {
        'messages': [{'role': 'user', 'content': 'hi'}],
        'stream': true,
      });
      expect(status, 200);
      final events = response.split('\n')
          .where((line) => line.startsWith('data: {'))
          .map((line) => jsonDecode(line.substring(6)) as Map)
          .toList();
      expect(events.first['choices'][0]['delta']['role'], 'assistant');
      expect(events.last['choices'][0]['finish_reason'], 'stop');
      expect(response.trimRight(), endsWith('data: [DONE]'));
      expect(events.map((e) => e['id']).toSet(), hasLength(1));
    });

    test('streaming failures close socket without a successful DONE', () async {
      fake.tokensToEmit = 0;
      fake.throwError = StateError('engine failed');
      final (status, response) = await post('/v1/chat/completions', {
        'messages': [{'role': 'user', 'content': 'hi'}],
        'stream': true,
      });
      expect(status, 200); // SSE headers have already been sent
      expect(response, contains('model_error'));
      expect(response, isNot(contains('[DONE]')));
      fake.throwError = null;
      final (next, _) = await post('/v1/completions', {'prompt': 'retry'});
      expect(next, 200, reason: 'generation lease released after failure');
    });

    group('live monitor', () {
      test('follows a streamed request under the id the client sees',
          () async {
        fake.loadedModelRuntime.value = 'llama';
        final phases = <ServerRequestPhase>[];
        server.monitor.addListener(() {
          for (final r in [
            ...server.monitor.active,
            ...server.monitor.finished
          ]) {
            if (phases.isEmpty || phases.last != r.phase) phases.add(r.phase);
          }
        });
        final (_, body) = await post('/v1/chat/completions', {
          'model': 'other',
          'messages': [{'role': 'user', 'content': 'hi'}],
          'stream': true,
          'max_tokens': 9,
        });
        expect(phases, [
          ServerRequestPhase.receiving,
          ServerRequestPhase.waiting,
          ServerRequestPhase.processing,
          ServerRequestPhase.generating,
          ServerRequestPhase.completed,
        ]);
        final r = server.monitor.finished.single;
        expect(body, contains('"id":"${r.id}"'));
        expect(r.outputTokens, 3);
        expect(r.model, 'fake-model');
        expect(r.requestedModel, 'other');
        expect(r.requestedMaxTokens, 9);
        expect(r.fromThisDevice, isTrue);
        expect(r.promptPreview, isNull, reason: 'content is opt-in');
      });

      test('single-piece answers are measured and previewed on request',
          () async {
        server.monitor.captureContent = true;
        for (final (path, request) in [
          ('/v1/chat/completions',
              {'messages': [{'role': 'user', 'content': 'hi'}]}),
          ('/v1/completions', {'prompt': 'hi'}),
        ]) {
          final (status, body) = await post(path, request);
          expect(status, 200);
          final r = server.monitor.finished.first;
          expect(jsonDecode(body)['id'], r.id);
          expect(r.phase, ServerRequestPhase.completed);
          expect(r.timeToFirstOutput, isNotNull);
          expect(r.promptPreview, 'hi');
          expect(r.outputPreview, 't0 t1 t2 ');
        }
      });

      test('failures, rejections and cancellations are told apart', () async {
        final monitor = server.monitor;
        await send('POST', '/v1/chat/completions', headers: json, body: '{');
        expect(monitor.finished.first.httpStatus, 400);

        fake.tokensToEmit = 0;
        fake.resultOverride = 'ERROR: engine failed';
        for (final stream in [true, false]) {
          await send('POST', '/v1/chat/completions',
              headers: json, body: chatBody(stream: stream));
          expect(monitor.finished.first.phase, ServerRequestPhase.failed);
          expect(monitor.finished.first.reason, 'engine failed');
        }
        fake.resultOverride = null;

        fake.tokensToEmit = 50;
        final pending = send('POST', '/v1/chat/completions',
            headers: json, body: chatBody());
        await Future.delayed(const Duration(milliseconds: 100));
        await fake.stopGeneration();
        await pending;
        expect(monitor.finished.first.phase, ServerRequestPhase.cancelled);
        expect(monitor.active, isEmpty);
      });

      test('stopping the server ends the running requests', () async {
        fake.tokensToEmit = 100;
        final pending = send('POST', '/v1/chat/completions',
                headers: json, body: chatBody(stream: true))
            .then<void>((_) {}, onError: (_) {});
        await Future.delayed(const Duration(milliseconds: 100));
        expect(server.monitor.active, hasLength(1));
        await server.stop();
        await pending;
        expect(server.monitor.active, isEmpty);
        expect(server.monitor.finished.single.reason, 'Server stopped');
      });

      test('an answer that began with previews off stays unrecorded',
          () async {
        fake.tokensToEmit = 10;
        final pending = post('/v1/chat/completions', {
          'messages': [{'role': 'user', 'content': 'synthetic private'}],
        });
        await Future.delayed(const Duration(milliseconds: 80));
        server.monitor.captureContent = true;
        expect((await pending).$1, 200);
        final r = server.monitor.finished.single;
        expect(r.outputChars, greaterThan(0));
        expect(r.promptPreview, isNull);
        expect(r.outputPreview, isNull);
      });

      test('forwarded requests are not treated as own', () async {
        server.monitor.captureContent = true;
        for (final extra in [
          {'X-Forwarded-For': '203.0.113.5'},
          {'Forwarded': 'for=203.0.113.5'},
          {'Host': 'chat.example.org'},
        ]) {
          final res = await send('POST', '/v1/chat/completions',
              headers: {...json, ...extra}, body: chatBody());
          expect(res.statusCode, 200, reason: 'only the preview is affected');
          final r = server.monitor.finished.first;
          expect(r.fromThisDevice, isFalse, reason: '$extra');
          expect(r.outputPreview, isNull);
        }
      });

      test('requests without a valid key leave no trace', () async {
        server.updateApiKey('k');
        final res = await send('POST', '/v1/chat/completions',
            headers: json, body: chatBody());
        expect(res.statusCode, 401);
        expect(server.monitor.active, isEmpty);
        expect(server.monitor.finished, isEmpty);
      });
    });

    test('passes max_tokens through to the model', () async {
      final res = await send('POST', '/v1/chat/completions',
          headers: json, body: chatBody(maxTokens: 7));
      expect(res.statusCode, 200);
      expect(fake.lastMaxTokens, 7);
    });

    test('passes OpenAI stop (string or list) through to the model',
        () async {
      var res = await send('POST', '/v1/chat/completions',
          headers: json,
          body: jsonEncode({
            'messages': [
              {'role': 'user', 'content': 'hi'}
            ],
            'stop': '###',
          }));
      expect(res.statusCode, 200);
      expect(fake.lastStop, ['###']);
      res = await send('POST', '/v1/completions',
          headers: json,
          body: jsonEncode({
            'prompt': 'hi',
            'stop': ['a', 'b', 7, 'c', 'd', 'e'],
          }));
      expect(res.statusCode, 200);
      expect(fake.lastStop, ['a', 'b', 'c', 'd'],
          reason: 'non-strings dropped, at most 4 like OpenAI');
    });

    test('temperature and response format reach the model', () async {
      const schema = {
        'type': 'object',
        'properties': {
          'a': {'type': 'string'}
        }
      };
      Future<int> ask(String path, Map<String, dynamic> extra) async =>
          (await send('POST', path,
                  headers: json,
                  body: jsonEncode({
                    if (path.contains('chat'))
                      'messages': [
                        {'role': 'user', 'content': 'hi'}
                      ]
                    else
                      'prompt': 'hi',
                    ...extra,
                  })))
              .statusCode;
      const chat = '/v1/chat/completions';
      for (final stream in [false, true]) {
        for (final path in [chat, '/v1/completions']) {
          expect(await ask(path, {'temperature': 0, 'stream': stream}), 200);
          expect(fake.lastTemperature, 0);
          expect(await ask(path, {'stream': stream}), 200);
          expect(fake.lastTemperature, isNull, reason: 'the app decides');
        }
        expect(
            await ask(chat, {
              'stream': stream,
              'response_format': {
                'type': 'json_schema',
                'json_schema': {'name': 'x', 'schema': schema}
              }
            }),
            200);
        expect(fake.lastSchema, schema);
        expect(
            await ask(chat, {
              'stream': stream,
              'response_format': {'type': 'json_object'}
            }),
            200);
        expect(fake.lastSchema, {'type': 'object'});
      }
      expect(
          await ask(chat, {
            'response_format': {'type': 'text'}
          }),
          200);
      expect(fake.lastSchema, isNull);
      for (final bad in [
        {'temperature': 'hot'},
        {'temperature': 3},
        {
          'response_format': {'type': 'xml'}
        },
        {
          'response_format': {'type': 'json_schema'}
        },
      ]) {
        expect(await ask(chat, bad), 400);
      }
      fake.supportsJsonSchema = false;
      expect(
          await ask(chat, {
            'response_format': {'type': 'json_object'}
          }),
          HttpStatus.notImplemented);
    });

    test('waits in line while the app is generating', () async {
      fake.isGenerating.value = true;
      final res = await send('POST', '/v1/chat/completions',
          headers: json, body: chatBody());
      expect(res.statusCode, 200);
    });

    test('runs a repeated web client attempt only once', () async {
      Future<int> post(String? id) async => (await send(
              'POST', '/v1/chat/completions',
              headers: {...json, if (id != null) 'X-PrivateLM-Attempt': id},
              body: chatBody()))
          .statusCode;
      expect(await post('a'), 200);
      fake.lastSystemPrompt = null;
      expect(await post('a'), HttpStatus.conflict);
      expect(fake.lastSystemPrompt, isNull, reason: 'the model was not asked');
      expect(await post('b'), 200, reason: 'a deliberate retry has a new id');
      expect(await post(null), 200);
      expect(await post(null), 200, reason: 'other clients are unaffected');
    });

    test('reports 503 when the generation is interrupted', () async {
      fake.tokensToEmit = 50;
      final pending = send('POST', '/v1/chat/completions',
          headers: json, body: chatBody());
      await Future.delayed(const Duration(milliseconds: 100));
      await fake.stopGeneration(); // e.g. the user started a chat reply
      expect((await pending).statusCode, HttpStatus.serviceUnavailable);
    });

    test('streams live and stops the model when the client disconnects',
        () async {
      fake.tokensToEmit = 1000;
      final req = await client.openUrl(
          'POST', Uri.parse('http://127.0.0.1:${port()}/v1/chat/completions'));
      req.headers.contentType = ContentType.json;
      req.write(chatBody(stream: true));
      final res = await req.close();
      final firstChunk = Completer<void>();
      final sub = res.listen((_) {
        if (!firstChunk.isCompleted) firstChunk.complete();
      });
      await firstChunk.future.timeout(const Duration(seconds: 2));
      await sub.cancel();
      client.close(force: true);
      client = HttpClient();

      // The server must notice, stop the model, and free itself up.
      for (var i = 0; i < 40 && fake.stops == 0; i++) {
        await Future.delayed(const Duration(milliseconds: 50));
      }
      expect(fake.stops, 1);
      await Future.delayed(const Duration(milliseconds: 100));
      fake.tokensToEmit = 1;
      final next = await send('POST', '/v1/chat/completions',
          headers: json, body: chatBody());
      expect(next.statusCode, 200, reason: 'server must not stay busy');
    });

    test('a plain JSON hangup stops the model and frees the server', () async {
      fake.tokensToEmit = 1000;
      final socket = await Socket.connect('127.0.0.1', port());
      final body = chatBody();
      socket.write('POST /v1/chat/completions HTTP/1.1\r\nHost: x\r\n'
          'Content-Type: application/json\r\n'
          'Content-Length: ${utf8.encode(body).length}\r\n\r\n$body');
      await socket.flush();
      await Future.delayed(const Duration(milliseconds: 200));
      expect(fake.stops, 0);
      socket.destroy();
      for (var i = 0; i < 40 && fake.stops == 0; i++) {
        await Future.delayed(const Duration(milliseconds: 50));
      }
      expect(fake.stops, 1);
      await Future.delayed(const Duration(milliseconds: 100));
      fake.tokensToEmit = 1;
      final next = await send('POST', '/v1/chat/completions',
          headers: json, body: chatBody());
      expect(next.statusCode, 200);
    });
  });

  group('system AI (Gemini Nano / Apple Intelligence)', () {
    const channel = MethodChannel('com.orailnoor.privatelm/system_ai');
    late FakeInference fake;
    late SystemAiService system;

    void mockChannel({required bool available, String reply = 'Hallo!'}) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'availability':
            return {
              'available': available,
              'downloadable': !available,
              'engineName': 'Gemini Nano',
              'status': available ? 'available' : 'unavailable',
            };
          case 'generate':
            return reply;
        }
        return null;
      });
    }

    Future<(int, String)> postChat(String body) async {
      final req = await client.openUrl(
          'POST', Uri.parse('http://127.0.0.1:${port()}/v1/chat/completions'));
      req.headers.contentType = ContentType.json;
      req.write(body);
      final res = await req.close();
      final text = await res.transform(utf8.decoder).join();
      return (res.statusCode, text);
    }

    Future<String> getBody(String path) async {
      final req =
          await client.openUrl('GET', Uri.parse('http://127.0.0.1:${port()}$path'));
      final res = await req.close();
      return res.transform(utf8.decoder).join();
    }

    setUp(() async {
      mockChannel(available: true);
      fake = FakeInference();
      fake.isModelLoaded.value = false;
      Get.put<InferenceService>(fake);
      system = Get.put(SystemAiService());
      await server.start(port: 0);
      // Let the fire-and-forget availability check finish.
      await Future.delayed(const Duration(milliseconds: 50));
    });

    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      Get.reset();
    });

    test('capabilities include text and streaming for a system-only device',
        () async {
      final body = jsonDecode(await getBody('/v1/server/capabilities')) as Map;
      expect(body['capabilities']['text'], isTrue);
      expect(body['capabilities']['streaming'], isTrue);
    });

    test('system model honors OpenAI stop sequences', () async {
      mockChannel(available: true, reply: 'answer STOP omitted');
      final (status, body) = await postChat(jsonEncode({
        'model': 'gemini-nano',
        'messages': [{'role': 'user', 'content': 'hi'}],
        'stop': 'STOP',
      }));
      expect(status, 200);
      expect(jsonDecode(body)['choices'][0]['message']['content'], 'answer ');
    });

    test('lists the system model in /v1/models', () async {
      final body = jsonDecode(await getBody('/v1/models')) as Map;
      final ids = [for (final m in body['data'] as List) (m as Map)['id']];
      expect(ids, contains('gemini-nano'));
    });

    test('serves chat completions with the system model', () async {
      final (status, body) = await postChat(jsonEncode({
        'model': 'gemini-nano',
        'messages': [
          {'role': 'user', 'content': 'Sag Hallo'}
        ],
      }));
      expect(status, 200);
      final decoded = jsonDecode(body) as Map;
      expect(decoded['model'], 'gemini-nano');
      final content =
          ((decoded['choices'] as List).first as Map)['message']['content'];
      expect(content, 'Hallo!');
    });

    test('returns 503 when the system model is unavailable', () async {
      mockChannel(available: false);
      await system.refreshAvailability();
      final (status, body) = await postChat(jsonEncode({
        'model': 'gemini-nano',
        'messages': [
          {'role': 'user', 'content': 'hi'}
        ],
      }));
      expect(status, HttpStatus.serviceUnavailable);
      expect(body, contains('Gemini Nano'));
    });

    test('re-checks a cached "unavailable" before refusing', () async {
      mockChannel(available: false);
      await system.refreshAvailability();
      expect(system.availability.value?.available, isFalse);
      // The model was installed since the cached answer: the request asks
      // the platform again instead of refusing from the cache.
      mockChannel(available: true);
      final (status, _) = await postChat(jsonEncode({
        'model': 'gemini-nano',
        'messages': [
          {'role': 'user', 'content': 'hi'}
        ],
      }));
      expect(status, 200);
    });

    test('an ERROR result becomes an API error, not a reply', () async {
      mockChannel(available: true, reply: 'ERROR: model crashed');
      final (status, body) = await postChat(jsonEncode({
        'model': 'gemini-nano',
        'messages': [
          {'role': 'user', 'content': 'hi'}
        ],
      }));
      expect(status, HttpStatus.serviceUnavailable);
      expect(body, contains('model crashed'));
    });
  });

  group('mesh-hosted system models', () {
    const json = {'Content-Type': 'application/json'};
    late FakeInference fake;
    late FakeMesh mesh;

    setUp(() async {
      fake = FakeInference();
      Get.put<InferenceService>(fake);
      mesh = FakeMesh(const [
        MeshHostedModel(
          nodeId: 'phone',
          nodeName: 'Pixel 8',
          modelName: 'Gemini Nano',
          isSystem: true,
          controlEndpoint: '10.0.0.2:50061',
        ),
      ]);
      Get.put<MeshClusterService>(mesh);
      await server.start(port: 0);
    });

    tearDown(Get.reset);

    Future<Map> getJson(String path) async {
      final req =
          await client.openUrl('GET', Uri.parse('http://127.0.0.1:${port()}$path'));
      final res = await req.close();
      return jsonDecode(await res.transform(utf8.decoder).join()) as Map;
    }

    test('lists a remote system model with a stable id', () async {
      final body = await getJson('/v1/models');
      final ids = [for (final m in body['data'] as List) (m as Map)['id']];
      expect(ids, contains('mesh:system:Gemini Nano'));
    });

    test('mesh SSE emits final tail and honors stop sequences', () async {
      final req = await client.openUrl(
          'POST', Uri.parse('http://127.0.0.1:${port()}/v1/chat/completions'));
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({
        'model': 'mesh:system:Gemini Nano',
        'messages': [{'role': 'user', 'content': 'Hallo'}],
        'stream': true,
        'stop': 'answer',
      }));
      final res = await req.close();
      final response = await res.transform(utf8.decoder).join()
          .timeout(const Duration(seconds: 5));
      expect(res.statusCode, 200);
      final content = response.split('\n')
          .where((line) => line.startsWith('data: {'))
          .map((line) => jsonDecode(line.substring(6)) as Map)
          .map((event) => event['choices'][0]['delta']['content'] ?? '')
          .join();
      expect(content, 'remote ');
      expect(response.trimRight(), endsWith('data: [DONE]'));
    });

    test('routes a mesh:system id to the host in system mode', () async {
      final res = await send('POST', '/v1/chat/completions',
          headers: json,
          body: jsonEncode({
            'model': 'mesh:system:Gemini Nano',
            'messages': [
              {'role': 'user', 'content': 'Hallo'}
            ],
          }));
      expect(res.statusCode, 200);
      expect(mesh.lastNodeId, 'phone');
      expect(mesh.lastSystemMode, isTrue);
      expect(mesh.lastModelName, 'Gemini Nano');
    });
  });

  group('mesh-hosted image models', () {
    late FakeInference fake;
    late FakeMesh mesh;

    setUp(() async {
      fake = FakeInference();
      Get.put<InferenceService>(fake);
      mesh = FakeMesh(const [
        MeshHostedModel(
          nodeId: 'pc',
          nodeName: 'Desktop',
          modelName: 'qwen.gguf',
          controlEndpoint: '10.0.0.2:50061',
        ),
        MeshHostedModel(
          nodeId: 'pc',
          nodeName: 'Desktop',
          modelName: 'sd.safetensors',
          isImage: true,
          controlEndpoint: '10.0.0.2:50061',
        ),
      ]);
      Get.put<MeshClusterService>(mesh);
      await server.start(port: 0);
    });

    tearDown(Get.reset);

    Future<(int, String)> post(String path, Map<String, dynamic> body) async {
      final req = await client
          .openUrl('POST', Uri.parse('http://127.0.0.1:${port()}$path'));
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
      final res = await req.close();
      return (res.statusCode, await res.transform(utf8.decoder).join());
    }

    test('does not advertise an image model as a chat model', () async {
      final req = await client.openUrl(
          'GET', Uri.parse('http://127.0.0.1:${port()}/v1/models'));
      final res = await req.close();
      final body = jsonDecode(await res.transform(utf8.decoder).join()) as Map;
      final ids = [for (final m in body['data'] as List) (m as Map)['id']];
      expect(ids, contains('mesh:gguf:qwen.gguf'));
      expect(ids, isNot(contains('mesh:gguf:sd.safetensors')));
    });

    test('/v1/completions rejects mesh model ids', () async {
      final (status, body) = await post('/v1/completions', {
        'model': 'mesh:gguf:sd.safetensors',
        'prompt': 'hi',
      });
      expect(status, HttpStatus.badRequest);
      expect(body, contains('/v1/chat/completions'));
    });
  });
}

/// Minimal stand-in for InferenceService: tokens are emitted on a timer until
/// stopped, so tests can observe busy/stop/interrupt behaviour.
class FakeInference extends GetxService implements InferenceService {
  @override
  final isModelLoaded = true.obs;
  @override
  final isGenerating = false.obs;
  @override
  final loadedModelName = 'fake-model'.obs;
  @override
  final generationSource = ''.obs;
  @override
  final isVisionLoaded = false.obs;
  @override
  final loadedModelRuntime = 'litert'.obs;

  int? lastMaxTokens;
  double? lastTemperature;
  Map<String, dynamic>? lastSchema;
  @override
  bool supportsJsonSchema = true;
  String? lastSystemPrompt;
  String? resultOverride;
  Object? throwError;
  List<String> lastStop = const [];
  int stops = 0;
  Duration tokenInterval = const Duration(milliseconds: 20);
  int tokensToEmit = 3;
  Completer<void>? _stopped;

  @override
  int get stopCount => stops;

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
  }) async {
    handle?.onCancel(stopGeneration);
    handle?.onWaiting?.call(false);
    lastMaxTokens = maxTokens;
    lastTemperature = temperature;
    lastSchema = jsonSchema;
    lastSystemPrompt = systemPrompt;
    lastStop = stopSequences;
    isGenerating.value = true;
    generationSource.value = source;
    final stopped = _stopped = Completer<void>();
    final out = StringBuffer();
    for (var i = 0; i < tokensToEmit && !stopped.isCompleted; i++) {
      await Future.any([Future.delayed(tokenInterval), stopped.future]);
      if (stopped.isCompleted) break;
      out.write('t$i ');
      onToken?.call('t$i ');
    }
    isGenerating.value = false;
    generationSource.value = '';
    if (throwError != null) throw throwError!;
    return resultOverride ?? out.toString();
  }

  @override
  Future<void> stopGeneration() async {
    stops++;
    isGenerating.value = false;
    generationSource.value = '';
    if (_stopped != null && !_stopped!.isCompleted) _stopped!.complete();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Minimal stand-in for MeshClusterService: advertises remote models and
/// records how the OpenAI server routes a chat request to the mesh.
class FakeMesh extends GetxService implements MeshClusterService {
  @override
  final clusterEnabled = true.obs;

  final List<MeshHostedModel> models;

  FakeMesh(this.models);

  String? lastNodeId;
  bool? lastSystemMode;
  String? lastModelName;

  @override
  List<MeshHostedModel> get hostedModels => models;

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
    lastNodeId = nodeId;
    lastSystemMode = systemMode;
    lastModelName = modelName;
    onToken?.call('remote ');
    return 'remote answer';
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeImage extends GetxService implements LocalImageService {
  @override
  final isModelLoaded = true.obs;
  @override
  final isLoadingModel = false.obs;
  @override
  final loadedModelName = 'sd'.obs;
  @override
  bool get isBusy => false;

  int calls = 0;
  int? size;
  String? prompt;
  final started = Completer<void>();
  var result = Completer<Uint8List?>();

  @override
  Future<Uint8List?> generateImage({
    required String prompt,
    int? size,
    void Function(int, int)? onProgress,
  }) {
    calls++;
    this.prompt = prompt;
    this.size = size;
    if (!started.isCompleted) started.complete();
    return result.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
