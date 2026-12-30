// Real parallel chats on the desktop bridge. Run manually:
//   LD_LIBRARY_PATH=<bundle>/lib flutter test \
//     --dart-define=PARALLEL_MODEL=/path/model.gguf \
//     test/parallel_inference_live_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/services/app_log_service.dart';
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_linux_engine.dart';
import 'package:privatelm/services/inference_service.dart';

class _Store extends HiveService {
  @override
  T? getSetting<T>(String key, {T? defaultValue}) => defaultValue;
  @override
  Future<void> setSetting(String key, dynamic value) async {}
}

void main() {
  const model = String.fromEnvironment('PARALLEL_MODEL');

  test('InferenceService answers several chats at once', () async {
    Get.put<HiveService>(_Store());
    Get.put(AppLogService());
    final inference = Get.put(InferenceService());
    LinuxLlamaEngine.setGpuSelection(const []); // CPU only
    final loaded = await inference.loadModel(model);
    expect(inference.isModelLoaded.value, isTrue, reason: loaded);
    expect(inference.maxParallel, LinuxLlamaEngine.defaultParallel);

    // Six chats on four slots: the last two wait their turn.
    final events = <int>[];
    final waited = <int>{};
    final answers = await Future.wait([
      for (var i = 0; i < 6; i++)
        inference.generate(
          prompt: 'please send the the report number $i to anna by monday',
          maxTokens: 40,
          conversationId: '$i',
          onToken: (_) => events.add(i),
          handle: GenerationHandle()
            ..onWaiting = (waiting) {
              if (waiting) waited.add(i);
            },
        ),
    ]);
    print(answers);
    expect(answers.every((a) => a.isNotEmpty && !a.startsWith('ERROR')), isTrue);
    expect(waited, {4, 5});
    expect(events.indexOf(1) < events.lastIndexOf(0), isTrue,
        reason: 'answers must overlap');
    expect(inference.isGenerating.value, isFalse);

    // Stopping one leaves the other alone; unloading ends the rest.
    final handle = GenerationHandle();
    final cut = inference.generate(
        prompt: 'one two three four five six seven eight nine ten',
        maxTokens: 400,
        handle: handle,
        onToken: (_) => handle.cancel());
    final kept = inference.generate(
        prompt: 'i uh think we should meet on on friday', maxTokens: 40);
    await cut.timeout(const Duration(seconds: 20));
    expect(await kept, contains('Friday'));
    final open = inference.generate(prompt: 'hello there', maxTokens: 400);
    await inference.unloadModel();
    await open.timeout(const Duration(seconds: 20));
    expect(inference.isGenerating.value, isFalse);
    Get.reset();
  }, skip: model.isEmpty, timeout: const Timeout(Duration(minutes: 2)));
}
