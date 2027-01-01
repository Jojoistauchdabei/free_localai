import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_litert_lm/flutter_litert_lm_method_channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final platform = MethodChannelFlutterLitertLm();
  const channel = MethodChannel('flutter_litert_lm');

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (MethodCall methodCall) async {
      switch (methodCall.method) {
        case 'createEngine':
          return 'engine-123';
        case 'createConversation':
          return 'conv-456';
        case 'sendMessage':
          return {
            'role': 'model',
            'text': 'Hello!',
            'toolCalls': <Map<String, dynamic>>[],
          };
        case 'countTokens':
          return 5;
        default:
          return null;
      }
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('createEngine returns engine ID', () async {
    final id = await platform.createEngine({'modelPath': '/test.litertlm'});
    expect(id, 'engine-123');
  });

  test('createConversation returns conversation ID', () async {
    final id = await platform.createConversation('engine-123', null);
    expect(id, 'conv-456');
  });

  test('sendMessage returns response map', () async {
    final result = await platform.sendMessage(
      'conv-456',
      [
        {'type': 'text', 'text': 'Hi'}
      ],
      null,
    );
    expect(result['text'], 'Hello!');
    expect(result['role'], 'model');
  });

  group('sendMessageStream', () {
    const events = EventChannel('flutter_litert_lm/stream');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final contents = [
      {'type': 'text', 'text': 'Hi'}
    ];
    MockStreamHandlerEventSink? sink;
    late List<String?> ids;
    late FutureOr<void> Function(String? id) onStart;

    // Like the native plugins: one sink, events without a listener are lost.
    setUp(() {
      sink = null;
      ids = [];
      onStart = (_) {};
      messenger.setMockStreamHandler(
          events,
          MockStreamHandler.inline(
            onListen: (_, s) => sink = s,
            onCancel: (_) => sink = null,
          ));
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'startMessageStream') return null;
        final id = (call.arguments as Map)['requestId'] as String?;
        ids.add(id);
        await onStart(id);
        return null;
      });
    });
    tearDown(() => messenger.setMockStreamHandler(events, null));

    void text(String? id, String text) =>
        sink?.success({'requestId': id, 'role': 'model', 'text': text});
    void done(String? id) => sink?.success({'requestId': id, 'done': true});

    test('gets events sent right at the start', () async {
      onStart = (id) {
        text(id, 'A');
        done(id);
      };
      final answer = await platform
          .sendMessageStream('c', contents, null)
          .map((e) => e['text'])
          .toList()
          .timeout(const Duration(seconds: 2));
      expect(answer, ['A']);
    });

    test('late events of a stopped answer stay out of the next one', () async {
      final old = platform.sendMessageStream('c', contents, null).listen((_) {});
      await pumpEventQueue();
      final next = platform
          .sendMessageStream('c', contents, null)
          .map((e) => e['text'])
          .toList();
      await old.cancel();
      await pumpEventQueue();
      text(ids[0], 'old');
      done(ids[0]);
      text(ids[1], 'new');
      done(ids[1]);
      expect(await next.timeout(const Duration(seconds: 2)), ['new']);
    });

    test('reports errors while streaming and while starting', () async {
      onStart = (id) => sink?.success({
            'requestId': id,
            'error': {'code': 'STREAM_ERROR', 'message': 'broken'},
          });
      await expectLater(
          platform.sendMessageStream('c', contents, null).toList(),
          throwsA(isA<PlatformException>()
              .having((e) => e.message, 'message', 'broken')));
      onStart = (_) => throw PlatformException(code: 'BAD_ARGS');
      await expectLater(
          platform.sendMessageStream('c', contents, null).toList(),
          throwsA(isA<PlatformException>()
              .having((e) => e.code, 'code', 'BAD_ARGS')));
    });
  });

  test('countTokens returns count', () async {
    final count = await platform.countTokens('engine-123', 'Hello world');
    expect(count, 5);
  });
}
