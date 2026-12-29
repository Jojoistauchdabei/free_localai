import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:privatelm_sdk/privatelm_sdk.dart';
import 'package:test/test.dart';

void main() {
  group('OpenAI-compatible streaming contract', () {
    test('chat stream sends a streaming request and reads delta content',
        () async {
      late http.BaseRequest capturedRequest;
      late Map<String, dynamic> capturedBody;
      final client = PrivateLmClient(
        config: PrivateLmConfig(
          baseUrl: 'http://local.test:8080/v1/',
          apiKey: 'secret',
        ),
        httpClient: MockClient.streaming((request, body) async {
          capturedRequest = request;
          capturedBody =
              jsonDecode(await body.bytesToString()) as Map<String, dynamic>;
          return _sse([
            {
              'id': 'chatcmpl-1',
              'object': 'chat.completion.chunk',
              'created': 1,
              'model': 'local-model',
              'choices': [
                {
                  'index': 0,
                  'delta': {'role': 'assistant'},
                  'finish_reason': null,
                }
              ],
            },
            {
              'id': 'chatcmpl-1',
              'object': 'chat.completion.chunk',
              'created': 1,
              'model': 'local-model',
              'choices': [
                {
                  'index': 0,
                  'delta': {'content': 'Hello'},
                  'finish_reason': null,
                }
              ],
            },
            {
              'id': 'chatcmpl-1',
              'object': 'chat.completion.chunk',
              'created': 1,
              'model': 'local-model',
              'choices': [
                {'index': 0, 'delta': {}, 'finish_reason': 'stop'},
              ],
            },
          ]);
        }),
      );

      final deltas = await client
          .chatStream(
            [ChatMessage.user('Hi')],
            model: 'local-model',
            maxTokens: 32,
            stop: ['END'],
            temperature: 0.25,
          )
          .toList();

      expect(capturedRequest.url,
          Uri.parse('http://local.test:8080/v1/chat/completions'));
      expect(capturedRequest.headers['Authorization'], 'Bearer secret');
      expect(capturedRequest.headers['Accept'], 'text/event-stream');
      expect(capturedBody['stream'], isTrue);
      expect(capturedBody['model'], 'local-model');
      expect(capturedBody['max_tokens'], 32);
      expect(capturedBody['stop'], ['END']);
      expect(capturedBody['temperature'], 0.25);
      expect(capturedBody['messages'], [
        {'role': 'user', 'content': 'Hi'},
      ]);
      expect(deltas.map((delta) => delta.text).join(), 'Hello');
      expect(deltas.first.id, 'chatcmpl-1');
      expect(deltas.first.model, 'local-model');
      expect(deltas.last.finishReason, 'stop');
      expect(deltas.last.isDone, isTrue);
    });

    test('text completion stream reads legacy choice text and ignores done',
        () async {
      late Uri capturedUrl;
      late Map<String, dynamic> capturedBody;
      final client = PrivateLmClient(
        config: PrivateLmConfig(baseUrl: 'http://local.test:8080'),
        httpClient: MockClient.streaming((request, body) async {
          capturedUrl = request.url;
          capturedBody =
              jsonDecode(await body.bytesToString()) as Map<String, dynamic>;
          return _sse([
            {
              'id': 'cmpl-1',
              'object': 'text_completion',
              'model': 'local-model',
              'choices': [
                {'index': 0, 'text': 'A', 'finish_reason': null},
              ],
            },
            {
              'id': 'cmpl-1',
              'object': 'text_completion',
              'model': 'local-model',
              'choices': [
                {'index': 0, 'text': '', 'finish_reason': 'stop'},
              ],
            },
          ]);
        }),
      );

      final pieces = await client.completeStream(
        'Prompt',
        model: 'local-model',
        maxTokens: 8,
        stop: ['.'],
      ).toList();

      expect(capturedUrl.path, '/v1/completions');
      expect(capturedBody, {
        'prompt': 'Prompt',
        'stream': true,
        'model': 'local-model',
        'max_tokens': 8,
        'stop': ['.'],
      });
      expect(pieces, ['A']);
    });
  });
}

http.StreamedResponse _sse(List<Map<String, dynamic>> chunks) {
  final payload = [
    for (final chunk in chunks) 'data: ${jsonEncode(chunk)}\r\n\r\n',
    'data: [DONE]\r\n\r\n',
  ].join();
  return http.StreamedResponse(
    Stream<List<int>>.value(utf8.encode(payload)),
    200,
    headers: {'content-type': 'text/event-stream'},
  );
}
