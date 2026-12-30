@Timeout(Duration(minutes: 90))
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/comfy/comfy_catalog.dart';
import 'package:privatelm/services/comfy/comfy_studio_service.dart';

/// Real install and run on this computer's graphics card:
/// `PRIVATELM_COMFY_LIVE=install,flux PRIVATELM_COMFY_DIR=/path flutter test test/comfy_studio_live_test.dart`
void main() {
  final steps =
      (Platform.environment['PRIVATELM_COMFY_LIVE'] ?? '').split(',').toSet();

  test('installs ComfyUI and creates files', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = null;
    final studio = ComfyStudioService();
    await studio.refreshState();
    printOnFailure(studio.log);
    // ignore: avoid_print
    void say(String text) => print('[live] $text');
    say('${studio.gpu.value?.name} ${studio.phase.value} '
        '${studio.installed}');
    studio.status.listen((s) => s.isEmpty ? null : say(s));
    if (steps.contains('install')) {
      if (studio.phase.value == StudioPhase.notInstalled) {
        await studio.install();
      }
      expect(studio.phase.value, StudioPhase.stopped);
    }
    addTearDown(studio.stop);
    for (final model in StudioModel.values) {
      if (!steps.contains(model.name)) continue;
      final watch = Stopwatch()..start();
      final file = await studio.generate(model,
          prompt: model == StudioModel.dust
              ? 'A simple coffee mug with a curved handle'
              : 'A red fox reading a book in a cozy library',
          seed: 7);
      say('${model.name}: ${file.path} in ${watch.elapsed.inSeconds} s');
      expect(await file.length(), greaterThan(1000));
      expect(studio.results.first.path, file.path);
    }
    await studio.stop();
    expect(studio.phase.value, StudioPhase.stopped);
  }, skip: steps.contains('') ? 'needs a graphics card and ~14 GB' : false);
}
