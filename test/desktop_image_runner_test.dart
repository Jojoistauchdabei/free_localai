import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:privatelm/services/desktop_image_runner.dart';

void main() {
  group('sd-cli adapter', () {
    late Directory dir;
    late File script;
    late DesktopImageRunner runner;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('sd fixture ');
      script = File('${dir.path}/fake sd-cli');
      await script.writeAsString(r'''#!/bin/sh
set -eu
printf '%s' "$PWD" > "$2.cwd"
printf '%s' "$4" > "$2.prompt"
test "$5" = "--width" && test "$6" = 256 || exit 4
test "${11}" = "--disable-image-metadata" || exit 5
printf '\r|==>| 1/2 - 0.21s/it\r|===| 2/2 - 4.12it/s\n'
case "$4" in
  fail) exit 7;;
  wait) exec sleep 15;;
  malformed) echo broken > "${13}";;
  *) cp "$2" "${13}";;
esac
''');
      await Process.run('chmod', ['700', script.path]);
      final model = File('${dir.path}/test image');
      await model
          .writeAsBytes(img.encodePng(img.Image(width: 256, height: 256)));
      runner = DesktopImageRunner(script.path, model.path);
    });
    tearDown(() async {
      final cwd = File('${runner.model}.cwd');
      if (await cwd.exists()) {
        expect(await Directory(await cwd.readAsString()).exists(), isFalse);
      }
      await dir.delete(recursive: true);
    });
    test('passes literal prompts, reports progress, returns a valid PNG',
        () async {
      const prompt = r'cat "a" $HOME ; echo hello';
      final progress = <int>[];
      final png = await runner.generate(
          prompt: prompt,
          size: 256,
          steps: 2,
          onProgress: (i, n) => progress.add(i));
      expect(await File('${runner.model}.prompt').readAsString(), prompt);
      expect(progress, [1, 2]);
      expect(img.decodePng(png!)!.width, 256);
    });
    test('rejects invalid PNG and failed processes', () async {
      await expectLater(
          runner.generate(prompt: 'malformed', size: 256, steps: 2),
          throwsFormatException);
      await expectLater(runner.generate(prompt: 'fail', size: 256, steps: 2),
          throwsStateError);
    });
    test('cancellation interrupts the child and blocks overlap', () async {
      final started = Completer<void>();
      final job = runner.generate(
          prompt: 'wait',
          size: 256,
          steps: 2,
          onProgress: (_, __) {
            if (!started.isCompleted) started.complete();
          });
      await started.future.timeout(const Duration(seconds: 3));
      await expectLater(runner.generate(prompt: 'next', size: 256, steps: 2),
          throwsStateError);
      runner.cancel();
      expect(await job.timeout(const Duration(seconds: 3)), isNull);
    });
    test('bounds generation time', () async {
      runner = DesktopImageRunner(script.path, runner.model,
          timeout: const Duration(milliseconds: 100));
      await expectLater(runner.generate(prompt: 'wait', size: 256, steps: 2),
          throwsA(isA<TimeoutException>()));
    });
  }, skip: Platform.isWindows);
}
