// Starts the real app with a synthetic model, for testing the UI without a
// model, GPU or network. Never part of a release: build it explicitly with
//   flutter build linux --debug -t tool/server_monitor_qa/app.dart
// See README.md in this directory.
import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:privatelm/main.dart' as app;
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/mesh/mesh_logic.dart';
import 'package:privatelm/services/mesh_service.dart';

void main() {
  if (Platform.environment['PLM_QA'] != '1') {
    stderr.writeln('Refusing to run outside the QA sandbox (PLM_QA=1).');
    exit(2);
  }
  // main() keeps services that are already registered.
  Get.lazyPut<InferenceService>(SyntheticInference.new, fenix: true);
  Get.lazyPut<MeshClusterService>(SyntheticMesh.new, fenix: true);
  app.main();
}

const _words = 'This is a synthetic reply from the test engine. It is long '
    'enough to watch the text arrive piece by piece in the live view. ';

/// Directives in the prompt choose the behaviour: [wait] [slow] [long]
/// [fail] [secret].
class SyntheticInference extends InferenceService {
  @override
  bool get supportsLocalInference => true;

  int _run = 0;
  int _stops = 0;

  @override
  int get stopCount => _stops;

  @override
  void onInit() {
    super.onInit();
    WidgetsFlutterBinding.ensureInitialized();
    final dir = Platform.environment['PLM_QA_DIR'];
    if (dir == null) return;
    final command = File('$dir/command');
    Timer.periodic(const Duration(milliseconds: 200), (_) async {
      if (!command.existsSync()) return;
      final name = command.readAsStringSync().trim();
      command.deleteSync();
      if (name == 'load') await loadModel('/qa/synthetic-7b.gguf');
      if (name == 'unload') await unloadModel();
    });
  }

  @override
  Future<String> loadModel(String modelPath,
      {String? modelName,
      String? modelRuntime,
      bool enableLiteRtVision = false,
      String? mmprojPath,
      String? extraShardPath}) async {
    isLoadingModel.value = true;
    loadingModelName.value = modelName ?? 'synthetic-7b.gguf';
    for (var i = 0; i <= 20; i++) {
      modelLoadProgress.value = i / 20;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    isLoadingModel.value = false;
    loadedModelName.value = loadingModelName.value;
    loadedModelRuntime.value = 'llama';
    loadedBackend.value = 'cpu';
    contextTokensTotal.value = 8192;
    isModelLoaded.value = true;
    return 'Synthetic model loaded.';
  }

  @override
  Future<void> unloadModel() async {
    isModelLoaded.value = false;
    loadedModelName.value = '';
    loadedModelRuntime.value = '';
  }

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
    GenerationHandle? handle,
    String? conversationId,
  }) async {
    if (!isModelLoaded.value) return 'ERROR: No model loaded.';
    Future<void> pause(int ms) =>
        Future<void>.delayed(Duration(milliseconds: ms));
    if (prompt.contains('[wait]')) await pause(5000);

    final run = ++_run;
    bool current() => run == _run;
    isGenerating.value = true;
    generationSource.value = source;
    tokenCount.value = 0;
    final out = StringBuffer();
    try {
      await pause(prompt.contains('[slow]') ? 5000 : 700);
      if (prompt.contains('[fail]')) return 'ERROR: Synthetic engine failure';
      final text = prompt.contains('[secret]')
          ? 'Your key is sk-synthetic0123456789abcdef and the mail is '
              'nobody@example.com. $_words'
          : _words * (prompt.contains('[long]') ? 12 : 2);
      final pieces = RegExp(r'\S{1,6}\s?').allMatches(text);
      for (final piece in pieces.take(maxTokens ?? 1 << 20)) {
        if (!current()) return out.toString();
        await pause(40);
        if (!current()) return out.toString();
        tokenCount.value++;
        out.write(piece[0]);
        onToken?.call(piece[0]!);
      }
      contextTokensUsed.value = prompt.length ~/ 4 + tokenCount.value;
      return out.toString();
    } finally {
      if (current()) {
        isGenerating.value = false;
        generationSource.value = '';
      }
    }
  }

  @override
  Future<void> stopGeneration() async {
    _run++;
    _stops++;
    isGenerating.value = false;
    generationSource.value = '';
  }

  @override
  Future<void> resetConversation() async {}

  @override
  Future<void> refreshContextInfo() async {}
}

/// Offers one remote model, the only way two requests really run in parallel.
class SyntheticMesh extends MeshClusterService {
  @override
  void onInit() {
    super.onInit();
    clusterEnabled.value = true;
  }

  @override
  List<MeshHostedModel> get hostedModels => const [
        MeshHostedModel(
          nodeId: 'synthetic',
          nodeName: 'Test phone',
          modelName: 'remote-3b',
          controlEndpoint: '127.0.0.1:9',
        ),
      ];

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
    await Future<void>.delayed(const Duration(seconds: 1));
    final out = StringBuffer();
    for (final word in ('Remote answer. $_words' * 4).split(' ')) {
      await Future<void>.delayed(const Duration(milliseconds: 60));
      out.write('$word ');
      onToken?.call('$word ');
    }
    return out.toString();
  }
}
