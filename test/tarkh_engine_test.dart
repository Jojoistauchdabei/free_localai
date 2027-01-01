import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/runtimes/engines/tarkh_engine.dart';

void main() {
  late HttpServer server;
  late String baseUrl;
  final requests = <String>[];
  late bool loaded;
  late bool jsonReply;
  late bool keepOpen;
  late Completer<void> firstChunk;
  late List<String> modelIds;
  Map<String, dynamic>? chatBody;

  setUp(() async {
    requests.clear();
    loaded = true;
    jsonReply = false;
    keepOpen = false;
    firstChunk = Completer<void>();
    modelIds = ['m1', 'm2'];
    chatBody = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      requests.add('${req.method} ${req.uri.path}');
      final response = req.response;
      response.headers.contentType = ContentType.json;
      switch (req.uri.path) {
        case '/health':
          response.write(
            jsonEncode({
              'status': 'ok',
              'loaded': loaded,
              'model': 'test-model',
            }),
          );
        case '/v1/models':
          response.write(
            jsonEncode({
              'object': 'list',
              'data': [
                for (final id in modelIds) {'id': id},
              ],
            }),
          );
        case '/v1/chat/completions':
          final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
          chatBody = Map<String, dynamic>.from(body);
          if (body['stream'] == true && !jsonReply) {
            response.headers.contentType = ContentType.parse(
              'text/event-stream',
            );
            for (final piece in ['Hal', 'lo', '!']) {
              response.write(
                'data: ${jsonEncode({
                      'choices': [
                        {
                          'delta': {'content': piece},
                        },
                      ],
                    })}\n\n',
              );
            }
            if (keepOpen) {
              await response.flush();
              firstChunk.complete();
              // The client must close this stalled response; do not write
              // again after the test has shut down the server.
              return;
            }
            response.write('data: [DONE]\n\n');
          } else {
            response.write(
              jsonEncode({
                'choices': [
                  {
                    'message': {'role': 'assistant', 'content': 'Hallo!'},
                  },
                ],
                'usage': {'prompt_tokens': 3, 'completion_tokens': 8},
              }),
            );
          }
        default:
          response.statusCode = 404;
          response.write(jsonEncode({'error': 'not found'}));
      }
      await response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
  });

  test('unconfigured engine is unavailable without a network call', () async {
    final engine = TarkhEngine();
    final availability = await engine.checkAvailability();
    expect(availability.available, isFalse);
    expect(availability.reason, contains('No Tarkh server configured'));
    expect(requests, isEmpty);
  });

  test('health and models are read from the server', () async {
    final engine = TarkhEngine(baseUrl: baseUrl);
    final availability = await engine.checkAvailability();
    expect(availability.available, isTrue);
    expect(await engine.models(), ['m1', 'm2']);
    final traffic = await engine.getTraffic();
    expect(traffic.bytesReceived, greaterThan(0));
  });

  test(
    'benchmark uses chat completions and reports tokens per second',
    () async {
      final engine = TarkhEngine(baseUrl: baseUrl);
      final result = await engine.benchmark(prompt: 'Hallo', maxTokens: 8);
      expect(result.success, isTrue);
      expect(result.outputTokens, 8);
      expect(result.tokensPerSecond, greaterThan(0));
      expect(requests, contains('POST /v1/chat/completions'));
    },
  );

  test('chat streams SSE tokens', () async {
    final engine = TarkhEngine(baseUrl: baseUrl);
    final tokens = <String>[];
    final reply = await engine.chat(
      prompt: 'Hallo',
      modelId: 'm2',
      history: const [
        {'role': 'user', 'content': 'Previous'},
        {'role': 'assistant', 'content': 'Previous answer'},
      ],
      systemPrompt: 'Sei kurz.',
      maxTokens: 8,
      onToken: tokens.add,
    );
    expect(reply, 'Hallo!');
    expect(tokens, ['Hal', 'lo', '!']);
    expect(chatBody?['model'], 'm2');
    final messages = chatBody?['messages'] as List;
    expect(
      messages.where((message) => message['content'] == 'Hallo'),
      hasLength(1),
    );
  });

  test('trailing /v1 and slash do not duplicate API paths', () async {
    final engine = TarkhEngine(baseUrl: '$baseUrl/v1///');
    expect(engine.baseUrl, baseUrl);
    expect((await engine.checkAvailability()).available, isTrue);
    expect(await engine.models(), ['m1', 'm2']);
    expect(requests, contains('GET /health'));
    expect(requests, contains('GET /v1/models'));
  });

  test(
    'explicit loaded:false is not marked available despite status ok',
    () async {
      loaded = false;
      final engine = TarkhEngine(baseUrl: baseUrl);
      expect((await engine.checkAvailability()).available, isFalse);
    },
  );

  test(
    'no arbitrary model selected when server exposes multiple models',
    () async {
      final engine = TarkhEngine(baseUrl: baseUrl);
      await expectLater(engine.chat(prompt: 'Hallo'), throwsStateError);
      expect(requests, isNot(contains('POST /v1/chat/completions')));
    },
  );

  test('a JSON completion works when the server does not stream', () async {
    jsonReply = true;
    final engine = TarkhEngine(baseUrl: baseUrl);
    final tokens = <String>[];
    expect(
      await engine.chat(prompt: 'Hallo', modelId: 'm1', onToken: tokens.add),
      'Hallo!',
    );
    expect(tokens, ['Hallo!']);
  });

  test('cancel closes active SSE request without reporting a crashed host',
      () async {
    keepOpen = true;
    final engine = TarkhEngine(baseUrl: baseUrl);
    final pending = engine.chat(prompt: 'Hallo', modelId: 'm1');
    // Attach the exception handler before closing to avoid an unhandled Future.
    final completion = expectLater(pending, throwsA(anything));
    await firstChunk.future.timeout(const Duration(seconds: 2));
    engine.cancel();
    await completion.timeout(const Duration(seconds: 2));
    expect((await engine.getTraffic()).activeConnections, 0);
    expect(await engine.getCrashedHosts(), isEmpty);
  });

  test('chats overlap, wait for a busy server and stop one by one', () async {
    var answering = 0;
    var rejected = 0;
    final release = Completer<void>();
    final single = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => single.close(force: true));
    single.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final response = request.response;
      if (body.contains('drei')) {
        // Third chat: the server only takes two at a time.
        if (answering > 0 && rejected++ == 0) {
          response.statusCode = HttpStatus.tooManyRequests;
          return response.close();
        }
      }
      answering++;
      response.bufferOutput = false;
      response.headers.contentType = ContentType('text', 'event-stream');
      void send(String text) => response.write('data: ${jsonEncode({
                'choices': [
                  {'delta': {'content': text}}
                ]
              })}\n\n');
      send('Hallo');
      if (!body.contains('drei')) await release.future;
      send('!');
      response.write('data: [DONE]\n\n');
      await response.close();
    });
    final engine = TarkhEngine(baseUrl: 'http://127.0.0.1:${single.port}');
    final first = <String>[], second = <String>[];
    final stop = GenerationHandle();
    final a = engine.chat(
        prompt: 'eins', modelId: 'm', onToken: first.add, handle: stop);
    final stopped = expectLater(a, throwsA(anything));
    final b = engine.chat(prompt: 'zwei', modelId: 'm', onToken: second.add);
    for (var i = 0; i < 100 && (first.isEmpty || second.isEmpty); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect([first, second], [
      ['Hallo'],
      ['Hallo'],
    ]);
    expect(await engine.chat(prompt: 'drei', modelId: 'm'), 'Hallo!');
    expect(rejected, greaterThan(0));

    stop.cancel();
    await stopped;
    release.complete();
    expect(await b, 'Hallo!');
  });

  Future<HttpServer> serve(FutureOr<void> Function(HttpRequest) answer) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen(answer);
    return server;
  }

  void startStream(HttpResponse response) => response
    ..bufferOutput = false
    ..headers.contentType = ContentType('text', 'event-stream')
    ..write('data: {"choices":[{"delta":{"content":"a"}}]}\n\n');

  for (final (name, answer) in <(String, void Function(HttpRequest))>[
    ('silent', (_) {}),
    ('busy', (r) => (r.response..statusCode = 503).close()),
    ('stalled', (r) => startStream(r.response)),
  ]) {
    test('parallel chats give up on a $name server', () async {
      final server = await serve(answer);
      final engine = TarkhEngine(
        baseUrl: 'http://127.0.0.1:${server.port}',
        generationTimeout: const Duration(milliseconds: 400),
      );
      await Future.wait([
        for (var i = 0; i < 2; i++)
          expectLater(
              engine.chat(prompt: 'x', modelId: 'm'), throwsA(anything)),
      ]).timeout(const Duration(seconds: 5));
      expect(engine.isGenerating, isFalse);
    });
  }

  for (final json in [false, true]) {
    test('an answer cut off at the token limit says so (json: $json)',
        () async {
      final server = await serve((request) async {
        await request.drain<void>();
        final choice = jsonEncode({
          'choices': [
            {
              json ? 'message' : 'delta': {'content': 'partial'},
              'finish_reason': 'length',
            }
          ]
        });
        request.response.headers.contentType = json
            ? ContentType.json
            : ContentType('text', 'event-stream', charset: 'utf-8');
        request.response
            .write(json ? choice : 'data: $choice\n\ndata: [DONE]\n\n');
        await request.response.close();
      });
      final engine = TarkhEngine(baseUrl: 'http://127.0.0.1:${server.port}');
      final handle = GenerationHandle();
      final reply =
          await engine.chat(prompt: 'x', modelId: 'm', handle: handle);
      expect(reply, startsWith('partial\n\n⚠️'));
      expect(reply, contains('token limit'));
      expect(handle.truncated, isTrue);
    });
  }

  test('a queued chat gets the full timeout for its own turn', () async {
    var turn = Future<void>.value();
    final server = await serve((request) {
      turn = turn.then((_) async {
        await Future<void>.delayed(const Duration(milliseconds: 600));
        startStream(request.response);
        request.response.write('data: [DONE]\n\n');
        await request.response.close();
      });
    });
    final engine = TarkhEngine(
      baseUrl: 'http://127.0.0.1:${server.port}',
      generationTimeout: const Duration(seconds: 1),
    );
    final answers = await Future.wait([
      for (var i = 0; i < 3; i++) engine.chat(prompt: 'x', modelId: 'm'),
    ]);
    expect(answers, ['a', 'a', 'a']);
  });

  test(
    'unreachable server is unavailable and reported as crashed host',
    () async {
      final engine = TarkhEngine(baseUrl: 'http://127.0.0.1:1');
      final availability = await engine.checkAvailability();
      expect(availability.available, isFalse);
      final hosts = await engine.getCrashedHosts();
      expect(hosts, isNotEmpty);
      expect(hosts.first.name, 'Tarkh');
    },
  );
}
