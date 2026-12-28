import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/inference_android.dart';
import 'package:privatelm/services/localmaxxer_engine.dart';

void main() {
  test('IPC handles fragmented UTF-8 and multiple frames', () async {
    final body = utf8.encode('{"text":"Grüße"}');
    final frame = [
      ...(ByteData(4)..setUint32(0, body.length, Endian.little))
          .buffer
          .asUint8List(),
      ...body
    ];
    expect(
        await LocalMaxxerEngine.frames(Stream.fromIterable([
          [frame.first],
          frame.sublist(1, 14),
          [...frame.skip(14), ...frame]
        ])).toList(),
        [
          {'text': 'Grüße'},
          {'text': 'Grüße'}
        ]);
  });
  test('IPC rejects invalid lengths and truncated frames', () async {
    for (final bytes in [
      [0, 0, 0, 0],
      [1, 0, 0, 1],
      [9, 0, 0, 0, 123],
      [1]
    ]) {
      await expectLater(
          LocalMaxxerEngine.frames(Stream.value(bytes)).drain<void>(),
          throwsFormatException);
    }
  });
  final models = Platform.environment['PLM_LMX_TEST_MODELS'];
  for (final name in LocalMaxxerEngine.profiles.keys) {
    test('Linux chat and cancellation $name', () async {
      final app = InferenceEngine();
      addTearDown(app.dispose);
      final result = await app.loadModel(
          modelPath: '$models/$name',
          contextSize: 2048,
          deviceTier: 'high',
          extraShardPath: name.startsWith('DeepSeek')
              ? '$models/engram-DeepSeek-V4.1-Flash-1214-IQ4_NL.gguf'
              : null);
      expect(result.runtime, 'localmaxxer', reason: result.message);
      Future<String> ask(String prompt, void Function(String) emit) =>
          app.generate(
              prompt: prompt,
              systemPrompt: 'Antworte auf Deutsch.',
              modelName: name,
              maxTokens: 160,
              temperature: 0.6,
              onToken: emit);
      final out = StringBuffer();
      final answer = await ask(
          'Erkläre in drei Sätzen, wie eine Wärmepumpe funktioniert.',
          out.write);
      expect(answer, isNotEmpty);
      expect(out.toString(), answer);
      print('$name $answer');
      expect((await app.getContextInfo())!.tokensUsed, greaterThan(0));
      int pieces = 0;
      await ask('Zähle von eins bis tausend.', (_) {
        if (++pieces == 1) {
          unawaited(app.stop());
        }
      });
      expect(pieces, 1);
      expect(
          await ask('Was ergibt 2 + 2? Antworte nur mit einer Ziffer.', (_) {}),
          contains('4'));
    },
        skip:
            models == null || !Platform.environment.containsKey('PLM_LMX_ROOT'),
        timeout: const Timeout(Duration(minutes: 4)));
  }
}
