import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/services/app_log_service.dart';
import 'package:privatelm/services/cloud_service.dart';
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/hive_service.dart';

String _chunk(String token, {String? finish}) => 'data: ${jsonEncode({
          'choices': [
            {
              'delta': {'content': token},
              'finish_reason': finish,
            },
          ],
        })}\n\n';

void main() {
  late Directory dir;
  late HttpServer server;
  late CloudService cloud;
  late HiveService hive;
  String? requestPath;
  String? requestAuthorization;
  Map<String, dynamic>? requestBody;
  // What the fake provider streams back for the next request.
  late Future<void> Function(HttpResponse res) respond;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('cloud_test');
    Hive.init(dir.path);
    hive = await HiveService().init();
    requestPath = null;
    requestAuthorization = null;
    requestBody = null;
    Get.put(hive);
    Get.put(AppLogService());

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      requestPath = req.uri.path;
      requestAuthorization = req.headers.value(HttpHeaders.authorizationHeader);
      requestBody = jsonDecode(
        await utf8.decoder.bind(req).join(),
      ) as Map<String, dynamic>;
      req.response.headers.contentType = ContentType(
        'text',
        'event-stream',
        charset: 'utf-8',
      );
      await respond(req.response);
    });

    await hive.setSetting(AppConstants.keyCloudProvider, 'custom');
    await hive.setSetting(
      AppConstants.keyCustomCloudBaseUrl,
      'http://127.0.0.1:${server.port}',
    );
    await hive.setSetting(AppConstants.keyCustomCloudKey, 'test-key');
    await hive.setSetting(AppConstants.keyCustomCloudModel, 'test-model');
    cloud = CloudService();
  });

  tearDown(() async {
    CloudService.streamIdleTimeout = const Duration(seconds: 60);
    await server.close(force: true);
    Get.reset();
    await Hive.deleteFromDisk();
    await dir.delete(recursive: true);
  });

  Future<String> send(List<String> tokens) => cloud.sendMessage(
        messages: [
          {'role': 'user', 'content': 'hi'},
        ],
        onToken: tokens.add,
      );

  test('declining cloud access makes no HTTP request', () async {
    cloud = CloudService(confirmSharing: (_) async => false);
    expect(await send([]), contains('not approved'));
    expect(requestPath, isNull);
  });

  test('approval is bound to the endpoint and can be revoked', () async {
    final destinations = <String>[];
    cloud = CloudService(confirmSharing: (destination) async {
      destinations.add(destination);
      return true;
    });
    expect(await cloud.requestAccess(), isTrue);
    expect(await cloud.requestAccess(), isTrue);
    expect(destinations, ['http://127.0.0.1:${server.port}']);
    await hive.setSetting(
        AppConstants.keyCustomCloudBaseUrl, 'https://example.org/v1');
    expect(cloud.requiresConsent, isTrue);
    expect(await cloud.requestAccess(), isTrue);
    expect(destinations.last, 'https://example.org/v1');
    cloud.revokeAccess();
    expect(cloud.requiresConsent, isTrue);
  });

  test('changing destination during consent cancels the send', () async {
    cloud = CloudService(confirmSharing: (_) async {
      await hive.setSetting(
          AppConstants.keyCustomCloudBaseUrl, 'https://example.org');
      return true;
    });
    expect(await send([]), contains('not approved'));
    expect(cloud.allowedDestination.value, isNull);
    expect(requestPath, isNull);
  });

  test('a complete stream returns the text', () async {
    respond = (res) async {
      res.write(_chunk('Hello '));
      res.write(_chunk('world', finish: 'stop'));
      res.write('data: [DONE]\n\n');
      await res.close();
    };
    final tokens = <String>[];
    expect(await send(tokens), 'Hello world');
    expect(tokens.join(), 'Hello world');
  });

  test(
    'custom local server needs no API key and accepts a full endpoint',
    () async {
      await hive.setSetting(
        AppConstants.keyCustomCloudBaseUrl,
        'http://127.0.0.1:${server.port}/v1/chat/completions/',
      );
      await hive.setSetting(AppConstants.keyCustomCloudKey, '');
      respond = (res) async {
        res.write(_chunk('Local model', finish: 'stop'));
        res.write('data: [DONE]\n\n');
        await res.close();
      };
      expect(cloud.isConfigured, isTrue);
      expect(await send([]), 'Local model');
      expect(requestPath, '/v1/chat/completions');
      expect(requestAuthorization, isNull);
      expect(requestBody?['model'], 'test-model');
    },
  );

  test(
    'JSON response to stream request is reused without another generation',
    () async {
      var count = 0;
      respond = (res) async {
        count++;
        res.headers.contentType = ContentType.json;
        res.write(
          jsonEncode({
            'choices': [
              {
                'message': {'content': 'One response'},
              },
            ],
          }),
        );
        await res.close();
      };
      final tokens = <String>[];
      expect(await send(tokens), 'One response');
      expect(tokens, ['One response']);
      expect(count, 1);
    },
  );

  test('an error event mid-stream is reported, not shown as a reply', () async {
    respond = (res) async {
      res.write(_chunk('Partial '));
      res.write(
        'data: ${jsonEncode({
              'error': {'message': 'Rate limit exceeded'},
            })}\n\n',
      );
      await res.close();
    };
    final result = await send([]);
    expect(result, startsWith('Partial'));
    expect(result, contains('Rate limit exceeded'));
  });

  test('an error event before any text is an ERROR', () async {
    respond = (res) async {
      res.write('data: ${jsonEncode({'error': 'upstream failed'})}\n\n');
      await res.close();
    };
    expect(await send([]), startsWith('ERROR:'));
  });

  test('a stream that ends without [DONE] is marked as cut off', () async {
    respond = (res) async {
      res.write(_chunk('Half an answer'));
      await res.close();
    };
    final result = await send([]);
    expect(result, startsWith('Half an answer'));
    expect(result, contains('cut off'));
  });

  test('an answer that hit the token limit is marked on the handle', () async {
    respond = (res) async {
      res.write('data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': 'CMD: rm -r build/tem'},
                'finish_reason': 'length'
              }
            ]
          })}\n\ndata: [DONE]\n\n');
      await res.close();
    };
    final handle = GenerationHandle();
    await cloud.sendMessage(messages: [
      {'role': 'user', 'content': 'hi'}
    ], onToken: (_) {}, handle: handle);
    expect(handle.truncated, isTrue);
  });

  test('an empty stream is an ERROR, not a blank reply', () async {
    respond = (res) async {
      res.write('data: [DONE]\n\n');
      await res.close();
    };
    expect(await send([]), startsWith('ERROR:'));
  });

  test('a stalled stream times out instead of hanging', () async {
    CloudService.streamIdleTimeout = const Duration(milliseconds: 300);
    respond = (res) async {
      res.bufferOutput = false;
      res.write(_chunk('Start'));
      await res.flush(); // ...then nothing more
      await Future.delayed(const Duration(seconds: 5));
    };
    final result = await send([]).timeout(const Duration(seconds: 3));
    expect(result, startsWith('Start'));
    expect(result, contains('cut off'));
  });

  test('cancel() aborts the stream in progress', () async {
    respond = (res) async {
      res.bufferOutput = false;
      res.write(_chunk('Start'));
      await res.flush();
      await Future.delayed(const Duration(seconds: 5));
    };
    final pending = send([]);
    await Future.delayed(const Duration(milliseconds: 200));
    cloud.cancel();
    expect(
      await pending.timeout(const Duration(seconds: 2)),
      contains('cut off'),
    );
  });

  test('stopping one chat leaves a parallel one running', () async {
    respond = (res) async {
      res.bufferOutput = false;
      res.write(_chunk('Start'));
      await res.flush();
      await Future.delayed(const Duration(milliseconds: 600));
      res.write(_chunk(' Ende'));
      res.write('data: [DONE]\n\n');
      await res.close();
    };
    Future<String> chat([GenerationHandle? handle]) => cloud.sendMessage(
          messages: [
            {'role': 'user', 'content': 'Hi'}
          ],
          onToken: (_) {},
          handle: handle,
        );
    final handle = GenerationHandle();
    final stopped = chat(handle);
    final kept = chat();
    await Future.delayed(const Duration(milliseconds: 250));
    handle.cancel();
    expect(await stopped.timeout(const Duration(milliseconds: 300)),
        startsWith('ERROR:'));
    expect(await kept, 'Start Ende');
  });

  test('a dropped connection keeps the text that already arrived', () async {
    respond = (res) async {
      final socket = await res.detachSocket(writeHeaders: false);
      socket.write('HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n'
          'content-length: 5000\r\n\r\n${_chunk('Half an answer')}');
      await socket.flush();
      await Future.delayed(const Duration(milliseconds: 100));
      socket.destroy();
    };
    final result = await send([]);
    expect(result, startsWith('Half an answer'));
    expect(result, contains('cut off'));
  });

  test('a handle stops only its own request without streaming', () async {
    final release = Completer<void>();
    respond = (res) async {
      await release.future;
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode({
        'choices': [
          {
            'message': {'content': 'Done'},
          },
        ],
      }));
      await res.close();
    };
    Future<String> ask([GenerationHandle? handle]) => cloud.sendMessage(
          messages: [
            {'role': 'user', 'content': 'Hi'},
          ],
          handle: handle,
        );
    final handle = GenerationHandle();
    final stopped = ask(handle);
    final kept = ask();
    await Future.delayed(const Duration(milliseconds: 150));
    handle.cancel();
    expect(await stopped.timeout(const Duration(seconds: 2)),
        startsWith('ERROR:'));
    release.complete();
    expect(await kept, 'Done');
  });

  test('every provider closes its connection on stop', () async {
    for (final (provider, key) in const [
      ('anthropic', AppConstants.keyAnthropicKey),
      ('google', AppConstants.keyGoogleKey),
      ('stability', AppConstants.keyStabilityKey),
      ('openai', AppConstants.keyOpenaiKey),
      ('nvidia', AppConstants.keyNvidiaKey),
      ('kimi', AppConstants.keyKimiKey),
      ('openrouter', AppConstants.keyOpenRouterKey),
      ('deepseek', AppConstants.keyDeepSeekKey),
    ]) {
      await hive.setSetting(AppConstants.keyCloudProvider, provider);
      await hive.setSetting(key, 'k');
      final client = _HangingClient();
      final service = CloudService(newClient: () => client);
      final handle = GenerationHandle();
      final pending = service.sendMessage(
        messages: [
          {'role': 'user', 'content': 'Hi'},
        ],
        handle: handle,
      );
      await Future.delayed(Duration.zero);
      handle.cancel();
      expect(await pending.timeout(const Duration(seconds: 2)),
          startsWith('ERROR:'),
          reason: provider);
    }
  });

  test('only OpenAI itself gets max_completion_tokens', () async {
    for (final (provider, key, field) in const [
      ('openai', AppConstants.keyOpenaiKey, 'max_completion_tokens'),
      ('nvidia', AppConstants.keyNvidiaKey, 'max_tokens'),
      ('kimi', AppConstants.keyKimiKey, 'max_tokens'),
      ('openrouter', AppConstants.keyOpenRouterKey, 'max_tokens'),
      ('deepseek', AppConstants.keyDeepSeekKey, 'max_tokens'),
      ('custom', AppConstants.keyCustomCloudKey, 'max_tokens'),
    ]) {
      await hive.setSetting(AppConstants.keyCloudProvider, provider);
      await hive.setSetting(key, 'k');
      for (final onToken in [null, (String _) {}]) {
        late Map<String, dynamic> body;
        final service = CloudService(newClient: () => MockClient((r) async {
              body = jsonDecode(r.body) as Map<String, dynamic>;
              return http.Response(
                  '{"choices":[{"message":{"content":"ok"}}]}', 200,
                  headers: {'content-type': 'application/json'});
            }));
        expect(
            await service.sendMessage(messages: [
              {'role': 'user', 'content': 'Hi'},
            ], maxTokens: 77, onToken: onToken),
            'ok');
        expect({
          for (final e in body.entries)
            if (e.key.startsWith('max_')) e.key: e.value
        }, {
          field: 77
        }, reason: '$provider, streaming: ${onToken != null}');
      }
    }
  });

  test('a Gemini reply without text explains the reason', () async {
    await hive.setSetting(AppConstants.keyCloudProvider, 'google');
    await hive.setSetting(AppConstants.keyGoogleKey, 'k');
    cloud = CloudService(
      newClient: () => MockClient((_) async => http.Response(
          '{"candidates":[{"content":{"role":"model"},'
          '"finishReason":"MAX_TOKENS"}]}',
          200)),
    );
    expect(await send([]), contains('token limit'));
  });

  test('requests that wait for the same consent are both sent', () async {
    final answer = Completer<bool>();
    var questions = 0;
    cloud = CloudService(confirmSharing: (_) {
      questions++;
      return answer.future;
    });
    respond = (res) async {
      res.write(_chunk('ok', finish: 'stop'));
      await res.close();
    };
    final both = [send([]), send([])];
    await Future.delayed(Duration.zero);
    answer.complete(true);
    expect(await Future.wait(both), ['ok', 'ok']);
    expect(questions, 1);
  });
}

/// Answers nothing until it is closed.
class _HangingClient extends http.BaseClient {
  final _closed = Completer<http.StreamedResponse>();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _closed.future;

  @override
  void close() {
    if (!_closed.isCompleted) {
      _closed.completeError(http.ClientException('closed'));
    }
  }
}
