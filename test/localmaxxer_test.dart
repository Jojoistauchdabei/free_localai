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
  test('VRAM refusal names the limit and what is free', () async {
    expect(
        LocalMaxxerEngine.isVramRefusal(
            'DeepSeek needs a graphics card with 8 GB of free memory. Close games.'),
        isTrue);
    expect(LocalMaxxerEngine.isVramRefusal('standins.bin is missing'), isFalse);

    final drm = await Directory.systemTemp.createTemp('drm');
    addTearDown(() => drm.delete(recursive: true));
    for (final (card, total, used) in [
      ('card1', 8 << 30, 4 << 30),
      ('card2', 2 << 30, 0),
      ('card1-DP-1', 64 << 30, 0),
    ]) {
      final dir = await Directory('${drm.path}/$card/device')
          .create(recursive: true);
      await File('${dir.path}/mem_info_vram_total').writeAsString('$total\n');
      await File('${dir.path}/mem_info_vram_used').writeAsString('$used\n');
    }
    await Directory('${drm.path}/card0/device').create(recursive: true);
    final vram = await LocalMaxxerEngine.readVram(drm: drm.path);
    final message = LocalMaxxerEngine.vramMessage(vram);
    expect(message, startsWith(LocalMaxxerEngine.vramErrorPrefix));
    expect(message, contains('at least 5.5 GB'));
    expect(message, contains('Only 4.0 of 8.0 GB'));
    expect(LocalMaxxerEngine.vramMessage(null), isNot(contains('Only')));
  }, skip: !Platform.isLinux);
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
