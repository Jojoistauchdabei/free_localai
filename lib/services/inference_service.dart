import 'dart:async';
import 'dart:convert';
import 'dart:math' show max, min;
import 'package:get/get.dart';
import 'hive_service.dart';
import '../core/constants.dart';
import 'device_info_service.dart';
import 'app_log_service.dart';
import 'cluster_service.dart';
import 'generation_handle.dart';
import 'local_tools.dart';
import 'openai_tools.dart';
import 'stop_sequence_filter.dart';

// Conditionally import llama_flutter_android — only on Android
import 'inference_android.dart' if (dart.library.html) 'inference_stub.dart'
    as platform;

/// Cross-platform inference service.
/// - Android / iOS: uses llama_flutter_android for local GGUF models
/// - Android: uses flutter_litert_lm for LiteRT-LM models
/// - Web: cloud-only mode (local inference coming soon)
class InferenceService extends GetxService {
  final HiveService _hive = Get.find<HiveService>();

  // ── Observable State ──
  final isModelLoaded = false.obs;
  final isGenerating = false.obs;
  final isLoadingModel = false.obs;
  final isVisionLoaded = false.obs;
  final loadingModelName = ''.obs;
  final loadedModelName = ''.obs;
  final tokenCount = 0.obs;
  final tokensPerSecond = 0.0.obs;
  final contextTokensUsed = 0.obs;
  final contextTokensTotal = 0.obs;
  final modelLoadProgress = 0.0.obs;
  final generationSource = ''.obs;
  final gpuName = ''.obs;
  final gpuLayersUsed = 0.obs;

  /// Chats beyond what the engine can answer at once wait here in order.
  GenerationGate _gate = GenerationGate();
  final _requests = <GenerationHandle>{};

  /// How many answers the loaded engine generates at the same time.
  int get maxParallel => _gate.limit;

  /// Answers running or waiting right now.
  int get pendingRequests => _requests.length;

  /// Incremented when every generation is stopped at once (model unload).
  /// A single answer is stopped through its own [GenerationHandle]. Callers
  /// compare it before/after generate() to detect a cut short result.
  int get stopCount => _stopCount;
  int _stopCount = 0;
  final isGpuAccelerated = false.obs;
  final loadedModelRuntime = ''.obs;
  final loadedBackend = ''.obs;

  @override
  void onClose() {
    super.onClose();
    // Release the native engine / loaded model when the GetX service is torn
    // down — never hold a multi-GB llama.cpp model for the process lifetime.
    unawaited(unloadModel());
  }

  /// Whether the current platform supports local inference.
  bool get supportsLocalInference => platform.supportsLocalInference;

  // Platform-specific engine
  platform.InferenceEngine? _engine;
  String _sessionNativeRuntime = '';

  String get sessionNativeRuntime => _sessionNativeRuntime;

  /// The loaded GGUF model has a working vision projector (images allowed).
  bool get ggufVisionLoaded => _engine?.ggufVisionLoaded ?? false;

  /// Whether [generate] can force an answer into a JSON schema.
  bool get supportsJsonSchema =>
      isModelLoaded.value && (_engine?.supportsJsonSchema ?? false);

  Future<String> Function()? _repeatLoad;

  /// Loads the current model again with the same files and options, e.g.
  /// after the hardware selection changed.
  Future<String> reloadModel() async =>
      await _repeatLoad?.call() ?? 'ERROR: No model loaded.';

  Future<String> loadModel(
    String modelPath, {
    String? modelName,
    String? modelRuntime,
    bool enableLiteRtVision = false,
    String? mmprojPath,
    String? extraShardPath,
  }) async {
    if (!supportsLocalInference) {
      return 'ERROR: Local inference is not available on this platform. Use Cloud mode.';
    }
    if (isLoadingModel.value) return 'ERROR: Model is already loading.';
    // Set before the first await, so that a second load can't slip in.
    isLoadingModel.value = true;
    final problem = await _loadProblem(modelPath, modelRuntime);
    if (problem != null) {
      isLoadingModel.value = false;
      return problem;
    }

    try {
      final runtime = _runtimeFor(modelPath, modelRuntime);
      final isLiteRt = runtime == 'litert';
      final liteRtMode = _hive.getSetting<String>(
            AppConstants.keyLiteRtPerformanceMode,
            defaultValue: AppConstants.defaultLiteRtPerformanceMode,
          ) ??
          AppConstants.defaultLiteRtPerformanceMode;
      // The Performance setting alone decides: CPU safe never uses the GPU;
      // Auto fast and GPU fast always try it. A crash doesn't pause the GPU
      // for later loads (Auto fast still falls back to CPU if a GPU load
      // itself fails).
      final cpuOnly = liteRtMode == 'cpu_safe';
      final forceLiteRtCpu = isLiteRt && cpuOnly;
      final shouldTryLiteRtGpu = isLiteRt && !cpuOnly;
      final allowGgufGpu = !isLiteRt && !cpuOnly;
      // Clear crash state left by older versions of the app.
      await _hive.setSetting(AppConstants.keyLiteRtGpuCrashDetected, false);
      await _hive.setSetting(AppConstants.keyLiteRtGpuLoadPending, false);
      await _hive.setSetting(AppConstants.keyGgufGpuPending, false);

      await unloadModel();
      loadingModelName.value = modelName ?? modelPath.split('/').last;
      modelLoadProgress.value = 0.0;

      final engine = _engine = platform.InferenceEngine();

      final contextSize = _hive.getSetting<int>(
            AppConstants.keyContextSize,
            defaultValue: AppConstants.defaultContextSize,
          ) ??
          AppConstants.defaultContextSize;

      final finalContextSize = isLiteRt
          ? contextSize.clamp(512, AppConstants.liteRtMaxContextSize)
          : contextSize.clamp(512, AppConstants.ggufContextSizeSteps.last);

      final lastLoadedContext =
          _hive.getSetting<int>('last_loaded_context_size') ?? 0;
      final contextChanged = isLiteRt && lastLoadedContext != finalContextSize;

      final deviceTier = _getDeviceTier();
      final isTensorSoC = _getIsTensorSoC();

      // Phone cluster: GGUF layers spread across worker phones. This phone
      // then runs its share on the CPU.
      var clusterWorkers = 0;
      if (runtime == 'localmaxxer' && Get.isRegistered<ClusterService>()) {
        // It runs on this device alone and only needs the chosen GPU.
        final cluster = Get.find<ClusterService>();
        await cluster.ensureGpuSelection();
        cluster.loadedGpuIndices
            .assignAll([for (final d in cluster.selectedLocalGpus) d.index]);
      } else if (!isLiteRt && Get.isRegistered<ClusterService>()) {
        // Last line of defence: cluster planning must never leave this load
        // flag set forever (a wedged worker used to block every later load).
        clusterWorkers = await Get.find<ClusterService>()
            .applyForNextLoad(modelPath, modelName: modelName)
            .timeout(const Duration(seconds: 60), onTimeout: () {
          Get.find<AppLogService>().error(
              'Cluster planning timed out; loading on this device only');
          return 0;
        });
      }

      final requestedModelName = modelName ?? modelPath.split('/').last;
      var activeModelName = requestedModelName;
      if (!identical(engine, _engine)) throw StateError(_cancelledLoad);
      var result = await _loadModelOnEngine(
        engine: engine,
        modelPath: modelPath,
        modelRuntime: modelRuntime,
        contextSize: finalContextSize,
        deviceTier: deviceTier,
        isTensorSoC: isTensorSoC,
        liteRtPerformanceMode: liteRtMode,
        forceLiteRtCpu: forceLiteRtCpu,
        clearLiteRtCache: contextChanged,
        tryLiteRtGpu: shouldTryLiteRtGpu,
        enableLiteRtVision: enableLiteRtVision,
        allowGgufGpu: allowGgufGpu && clusterWorkers == 0,
        mmprojPath: mmprojPath,
        extraShardPath: extraShardPath,
      );

      if (!identical(engine, _engine)) throw StateError(_cancelledLoad);
      if (!result.success) {
        isModelLoaded.value = false;
        isLoadingModel.value = false;
        loadingModelName.value = '';
        modelLoadProgress.value = 0.0;
        loadedModelName.value = '';
        loadedModelRuntime.value = '';
        loadedBackend.value = '';
        gpuName.value = '';
        gpuLayersUsed.value = 0;
        isGpuAccelerated.value = false;
        Get.find<AppLogService>().error(
          'Local model load failed',
          details:
              'model=$requestedModelName, runtime=$runtime, backend=${result.backend}, message=${result.message}',
        );
        return result.message;
      }

      _gate = GenerationGate(engine.maxParallel);
      isModelLoaded.value = result.success;
      _repeatLoad = () => loadModel(
            modelPath,
            modelName: modelName,
            modelRuntime: modelRuntime,
            enableLiteRtVision: enableLiteRtVision,
            mmprojPath: mmprojPath,
            extraShardPath: extraShardPath,
          );
      isLoadingModel.value = false;
      loadingModelName.value = '';
      modelLoadProgress.value = 1.0;
      loadedModelName.value = activeModelName;
      loadedModelRuntime.value = result.runtime;
      isVisionLoaded.value = isLiteRt
          ? enableLiteRtVision &&
              !result.message.toLowerCase().contains('text-only')
          : engine.ggufVisionLoaded;
      if (result.runtime == 'llama' || result.runtime == 'litert') {
        _sessionNativeRuntime = result.runtime;
      }
      loadedBackend.value = result.backend;
      gpuName.value = result.gpuName;
      gpuLayersUsed.value = result.gpuLayers;
      isGpuAccelerated.value = result.backend == 'gpu' || result.gpuLayers > 0;
      contextTokensUsed.value = 0;
      contextTokensTotal.value = finalContextSize;
      await refreshContextInfo(); // an engine may use less than requested

      await _hive.setSetting(AppConstants.keyLocalModelPath, modelPath);
      await _hive.setSetting(
          AppConstants.keyLocalModelName, loadedModelName.value);
      await _hive.setSetting(
          AppConstants.keyLocalModelRuntime, loadedModelRuntime.value);
      await _hive.setSetting(
          AppConstants.keyLocalModelBackend, loadedBackend.value);

      if (isLiteRt) {
        await _hive.setSetting('last_loaded_context_size', finalContextSize);
      }

      if (clusterWorkers > 0) {
        final cluster = Get.find<ClusterService>();
        await cluster.refreshSplit(modelPath);
        return 'Model loaded across ${cluster.splitSummary ?? '${clusterWorkers + 1} phones'}.';
      }
      return result.message;
    } catch (e) {
      isModelLoaded.value = false;
      isLoadingModel.value = false;
      loadingModelName.value = '';
      modelLoadProgress.value = 0.0;
      loadedBackend.value = '';
      Get.find<AppLogService>().error('Failed to load local model', details: e);
      return 'ERROR: Failed to load model — $e';
    }
  }

  /// Why this file can't run here, or null.
  Future<String?> _loadProblem(String modelPath, String? modelRuntime) async {
    if (platform.isRunning32Bit) {
      final lower = modelPath.toLowerCase();
      if (_runtimeFor(modelPath, modelRuntime) == 'litert') {
        return 'ERROR: LiteRT models need 64-bit Android. This phone runs '
            '32-bit Android; use a small GGUF model (under 1.5 GB) instead.';
      }
      // A 32-bit process can't map a model this large next to everything else.
      if (lower.endsWith('.gguf') &&
          await _fileBytes(modelPath) > 1536 * 1024 * 1024) {
        return 'ERROR: This model is too large for 32-bit Android. Choose a '
            'GGUF model under 1.5 GB (for example a 1B Q4 model).';
      }
    }

    if (modelPath.toLowerCase().endsWith('.safetensors')) {
      return 'ERROR: Cannot load image generation models (.safetensors) into the local text engine. Native local image generation requires the upcoming stable-diffusion engine update. Use Cloud Stability AI for now.';
    }
    return null;
  }

  Future<void> unloadModel() async {
    final engine = _engine;
    _engine = null;
    if (Get.isRegistered<ClusterService>()) {
      Get.find<ClusterService>().clearSplit();
    }
    // Also ends requests that still wait for the old model.
    if (engine != null || _requests.isNotEmpty) await stopGeneration();
    if (engine != null) {
      await engine.dispose();
      // A new load that started meanwhile owns the state below.
      if (_engine != null) return;
    }
    isModelLoaded.value = false;
    isVisionLoaded.value = false;
    loadedModelName.value = '';
    loadingModelName.value = '';
    loadedModelRuntime.value = '';
    loadedBackend.value = '';
    gpuLayersUsed.value = 0;
    isGpuAccelerated.value = false;
    gpuName.value = '';
    contextTokensUsed.value = 0;
    contextTokensTotal.value = 0;
    _sessionNativeRuntime = '';
  }

  /// Generates one answer. Several calls may overlap: engines that support
  /// it answer them in parallel, the others take them one after another.
  ///
  /// [conversationId] keeps engines with native conversation state (LiteRT)
  /// from continuing another chat. Cancel [handle] to stop just this answer.
  /// A [jsonSchema] forces the answer into that form ([supportsJsonSchema]).
  Future<String> generate({
    required String prompt,
    String? systemPrompt,
    List<Map<String, String>>? conversationHistory,
    String source = 'chat',
    String? conversationId,
    String? imagePath,
    String? audioPath,
    int? maxTokens,
    double? temperature,
    Map<String, dynamic>? jsonSchema,
    List<String> stopSequences = const [],
    void Function(String token)? onToken,
    GenerationHandle? handle,
  }) =>
      _generate(
        prompt: prompt,
        systemPrompt: systemPrompt,
        conversationHistory: conversationHistory,
        source: source,
        conversationId: conversationId,
        imagePath: imagePath,
        audioPath: audioPath,
        maxTokens: maxTokens,
        temperature: temperature,
        jsonSchema: jsonSchema,
        stopSequences: stopSequences,
        onToken: onToken,
        handle: handle,
      );

  /// Agent-mode generation with native tool calling: offers the strictly
  /// validated local tools to the model, runs the dispatch/result loop in
  /// the engine and returns the model's final text.
  ///
  /// Falls back to plain generation (no tools, honest text-only reply)
  /// whenever the loaded model or platform can't do native tool calls —
  /// tool-call syntax is never faked or surfaced as text.
  Future<String> generateWithTools({
    required String prompt,
    String? systemPrompt,
    List<Map<String, String>>? conversationHistory,
    String source = 'agent',
    String? conversationId,
    int? maxTokens,
    List<String> stopSequences = const [],
    void Function(String token)? onToken,
    GenerationHandle? handle,
  }) =>
      _generate(
        prompt: prompt,
        systemPrompt: systemPrompt,
        conversationHistory: conversationHistory,
        source: source,
        conversationId: conversationId,
        maxTokens: maxTokens,
        stopSequences: stopSequences,
        onToken: onToken,
        handle: handle,
        tools: true,
      );

  /// Reply length for a request from an API client. An explicit [requested]
  /// length counts even above the app's own [setting]; both end where the
  /// context would overflow, which would cost the whole reply. The prompt is
  /// estimated on the high side, at three bytes per token.
  static int apiTokenLimit({
    required int? requested,
    required int setting,
    required int contextTokens,
    required int promptBytes,
  }) {
    final wanted = requested != null && requested > 0 ? requested : setting;
    if (contextTokens <= 0) return wanted;
    final free = max(256, contextTokens - promptBytes ~/ 3 - 64);
    return min(wanted, free);
  }

  /// Coding tools write whole files in one tool turn.
  static const _defaultToolTurnTokens = 8192;

  /// One client-owned turn. The HTTP client supplies any tool results.
  Future<ToolTurn> generateToolTurn(ToolRequest turn, int? maxTokens,
      {GenerationHandle? handle}) async {
    final engine = _engine;
    if (engine == null || !isModelLoaded.value) {
      throw const ToolsUnsupportedException();
    }
    final setting = _hive.getSetting<int>(AppConstants.keyMaxTokens,
            defaultValue: AppConstants.defaultMaxTokens) ??
        AppConstants.defaultMaxTokens;
    final limit = apiTokenLimit(
      requested: maxTokens,
      setting: max(setting, _defaultToolTurnTokens),
      contextTokens: contextTokensTotal.value,
      promptBytes:
          utf8.encode(jsonEncode([turn.messages, turn.tools])).length,
    );
    final request = handle ?? GenerationHandle();
    _requests.add(request);
    isGenerating.value = true;
    try {
      final result = await _gate.run(request, () {
        if (!identical(engine, _engine) || !isModelLoaded.value) {
          throw StateError('The model was unloaded.');
        }
        generationSource.value = 'server';
        return engine.generateToolTurn(turn, limit, handle: request);
      });
      if (result == null || request.isCancelled) {
        throw StateError('Interrupted');
      }
      return result;
    } finally {
      _finished(request);
    }
  }

  void _finished(GenerationHandle request) {
    _requests.remove(request);
    if (_requests.isEmpty) {
      isGenerating.value = false;
      generationSource.value = '';
    }
  }

  Future<String> _generate({
    required String prompt,
    required String? systemPrompt,
    required List<Map<String, String>>? conversationHistory,
    required String source,
    String? conversationId,
    String? imagePath,
    String? audioPath,
    required int? maxTokens,
    required List<String> stopSequences,
    required void Function(String token)? onToken,
    double? temperature,
    Map<String, dynamic>? jsonSchema,
    required GenerationHandle? handle,
    bool tools = false,
  }) async {
    if (!supportsLocalInference || _engine == null || !isModelLoaded.value) {
      return 'ERROR: No model loaded. Go to Models tab to download and load one.';
    }

    if (jsonSchema != null && !supportsJsonSchema) {
      return 'ERROR: The loaded model or engine cannot give structured answers.';
    }

    final request = handle ?? GenerationHandle();
    final engine = _engine!;
    final gate = _gate;
    _requests.add(request);
    isGenerating.value = true;
    try {
      final result = await gate.run(request, () async {
        if (!identical(engine, _engine) || !isModelLoaded.value) {
          return 'ERROR: The model was unloaded.';
        }
        final text = await _generateNow(
          engine: engine,
          request: request,
          prompt: prompt,
          systemPrompt: systemPrompt,
          conversationHistory: conversationHistory,
          source: source,
          conversationId: conversationId,
          imagePath: imagePath,
          audioPath: audioPath,
          temperature: temperature,
          jsonSchema: jsonSchema,
          maxTokens: maxTokens,
          stopSequences: stopSequences,
          onToken: onToken,
          tools: tools,
        );
        // Single-answer engines may still be winding down after a stop.
        if (gate.limit == 1 && gate.waiting > 0) await engine.settle();
        return text;
      });
      return result ?? 'ERROR: Generation was stopped.';
    } finally {
      _finished(request);
    }
  }

  Future<String> _generateNow({
    required platform.InferenceEngine engine,
    required GenerationHandle request,
    required String prompt,
    required String? systemPrompt,
    required List<Map<String, String>>? conversationHistory,
    required String source,
    required String? conversationId,
    required String? imagePath,
    required String? audioPath,
    required double? temperature,
    required Map<String, dynamic>? jsonSchema,
    required int? maxTokens,
    required List<String> stopSequences,
    required void Function(String token)? onToken,
    required bool tools,
  }) async {
    // Ends only this answer in the engine. A stop sequence uses it too: that
    // is a normal finish, so [request] must not count as cancelled then.
    final run = GenerationHandle();
    final unregister = request.onCancel(run.cancel);
    tokenCount.value = 0;
    tokensPerSecond.value = 0.0;
    generationSource.value = source;

    Timer? tokenFlushTimer;
    final tokenFlushBuffer = StringBuffer();

    void flushTokenBuffer() {
      if (tokenFlushBuffer.isEmpty) return;
      final text = tokenFlushBuffer.toString();
      tokenFlushBuffer.clear();
      onToken?.call(text);
    }

    final stopFilter = StopSequenceFilter(stopSequences);
    var stopSequenceHit = false;

    try {
      final effectiveTemperature = temperature ??
          _hive.getSetting<double>(
            AppConstants.keyTemperature,
            defaultValue: AppConstants.defaultTemperature,
          ) ??
          AppConstants.defaultTemperature;

      final settingMaxTokens = _hive.getSetting<int>(
            AppConstants.keyMaxTokens,
            defaultValue: AppConstants.defaultMaxTokens,
          ) ??
          AppConstants.defaultMaxTokens;
      final asked = maxTokens != null && maxTokens > 0;
      final effectiveMaxTokens = asked && source == 'server'
          ? apiTokenLimit(
              requested: maxTokens,
              setting: settingMaxTokens,
              contextTokens: contextTokensTotal.value,
              promptBytes: utf8.encode(prompt).length +
                  utf8.encode(systemPrompt ?? AppConstants.systemPrompt).length +
                  (conversationHistory ?? const []).fold(
                      0, (n, m) => n + utf8.encode(m['content'] ?? '').length),
            )
          : asked
              ? min(maxTokens, settingMaxTokens)
              : settingMaxTokens;

      void handleToken(String rawToken) {
        if (request.isCancelled) return;
        var token = rawToken;
        if (stopFilter.isActive) {
          token = stopFilter.add(rawToken);
          if (stopFilter.stopped && !stopSequenceHit) {
            stopSequenceHit = true;
            run.cancel();
          }
          if (token.isEmpty) return;
        }
        request.countToken();
        tokenCount.value = request.tokenCount;
        tokensPerSecond.value = request.tokensPerSecond;
        if (loadedModelRuntime.value == 'litert') {
          tokenFlushBuffer.write(token);
          tokenFlushTimer ??= Timer(const Duration(milliseconds: 60), () {
            tokenFlushTimer = null;
            flushTokenBuffer();
          });
        } else {
          onToken?.call(token);
        }
      }

      String? toolReply;
      if (tools) {
        try {
          toolReply = await engine.generateWithTools(
            prompt: prompt,
            conversationHistory: conversationHistory,
            systemPrompt: systemPrompt ?? AppConstants.systemPrompt,
            maxTokens: effectiveMaxTokens,
            temperature: effectiveTemperature,
            handle: run,
            onToken: handleToken,
          );
        } on ToolsUnsupportedException {
          // Nothing was generated yet: answer as plain text, no faking.
        }
      }
      final result = toolReply ?? await engine.generate(
        prompt: prompt,
        conversationHistory: conversationHistory,
        systemPrompt: systemPrompt ?? AppConstants.systemPrompt,
        modelName: loadedModelName.value,
        maxTokens: effectiveMaxTokens,
        temperature: effectiveTemperature,
        imagePath: imagePath,
        audioPath: audioPath,
        conversationKey: '$source:${conversationId ?? ''}',
        jsonSchema: jsonSchema,
        handle: run,
        onToken: handleToken,
      );
      tokenFlushTimer?.cancel();
      if (request.isCancelled) return result;
      if (stopFilter.isActive) {
        final tail = stopFilter.flush();
        if (tail.isNotEmpty) {
          tokenFlushBuffer.write(tail);
        }
      }
      flushTokenBuffer();
      final finalText = stopSequenceHit ? stopFilter.text : result;

      await refreshContextInfo();
      // Detect Tensor SoC + Gemma Q4_K_M corruption: model outputs only
      // special tokens and terminates immediately with empty result.
      if (result.trim().isEmpty &&
          request.tokenCount < 5 &&
          loadedModelName.value.toLowerCase().contains('gemma')) {
        final isTensor = _getIsTensorSoC();
        if (isTensor) {
          return '⚠️ This Gemma model is incompatible with your Pixel\'s Google Tensor chip. '
              'The Q4_K_M quantization format has a known bug on Tensor SoC that produces empty responses.\n\n'
              'Try one of these fixes:\n'
              '1. Download a Q4_0 or Q5_K_M version of the same model\n'
              '2. Use a different model (Qwen, Phi, or Llama-3)\n'
              '3. Switch to Cloud mode in Settings';
        }
      }

      return finalText;
    } catch (e) {
      tokenFlushTimer?.cancel();
      if (!request.isCancelled) flushTokenBuffer();
      Get.find<AppLogService>().error('Local generation failed', details: e);
      return 'ERROR: $e';
    } finally {
      unregister();
      request.promptTokens = run.promptTokens;
      request.completionTokens = run.completionTokens;
      request.truncated = run.truncated && !stopSequenceHit;
    }
  }

  /// Stops every running and waiting answer. To stop one, cancel its handle.
  Future<void> stopGeneration() async {
    _stopCount++;
    tokenCount.value = 0;
    for (final request in List.of(_requests)) {
      request.cancel();
    }
  }

  /// Drops cached conversation state of finished chats.
  Future<void> resetConversation() async {
    final engine = _engine;
    if (engine != null) {
      await engine.resetConversation();
    }
  }

  Future<void> refreshContextInfo() async {
    if (!supportsLocalInference || _engine == null || !isModelLoaded.value) {
      return;
    }

    final info = await _engine!.getContextInfo();
    if (info == null) return;

    contextTokensUsed.value = info.tokensUsed;
    contextTokensTotal.value = info.contextSize;
  }

  String _getDeviceTier() {
    try {
      final device = Get.find<DeviceInfoService>();
      return device.deviceTier.value;
    } catch (_) {
      return 'mid';
    }
  }

  bool _getIsTensorSoC() {
    try {
      final device = Get.find<DeviceInfoService>();
      return device.isTensorSoC.value;
    } catch (_) {
      return false;
    }
  }

  static const _cancelledLoad = 'The load was cancelled.';

  Future<platform.LoadResult> _loadModelOnEngine({
    required platform.InferenceEngine engine,
    required String modelPath,
    required String? modelRuntime,
    required int contextSize,
    required String deviceTier,
    bool isTensorSoC = false,
    required String liteRtPerformanceMode,
    required bool forceLiteRtCpu,
    required bool clearLiteRtCache,
    required bool tryLiteRtGpu,
    required bool enableLiteRtVision,
    bool allowGgufGpu = false,
    String? mmprojPath,
    String? extraShardPath,
  }) async {
    // Auto fast: if a LiteRT GPU load fails, retry this load on the CPU.
    // Nothing is remembered — the next load tries the GPU again.
    final fallbackToCpu = tryLiteRtGpu && liteRtPerformanceMode == 'auto_fast';
    Future<platform.LoadResult> loadOnCpu() {
      modelLoadProgress.value = 0.0;
      return engine.loadModel(
        modelPath: modelPath,
        modelRuntime: modelRuntime,
        contextSize: contextSize,
        deviceTier: deviceTier,
        isTensorSoC: isTensorSoC,
        liteRtPerformanceMode: liteRtPerformanceMode,
        forceLiteRtCpu: true,
        clearLiteRtCache: true,
        enableLiteRtVision: enableLiteRtVision,
        extraShardPath: extraShardPath,
        onProgress: (p) => modelLoadProgress.value = _normalizeProgress(p),
      );
    }

    try {
      final result = await engine.loadModel(
        modelPath: modelPath,
        modelRuntime: modelRuntime,
        contextSize: contextSize,
        deviceTier: deviceTier,
        isTensorSoC: isTensorSoC,
        liteRtPerformanceMode: liteRtPerformanceMode,
        forceLiteRtCpu: forceLiteRtCpu,
        clearLiteRtCache: clearLiteRtCache,
        enableLiteRtVision: enableLiteRtVision,
        allowGgufGpu: allowGgufGpu,
        mmprojPath: mmprojPath,
        extraShardPath: extraShardPath,
        onProgress: (p) => modelLoadProgress.value = _normalizeProgress(p),
      );
      if (result.success || !fallbackToCpu) return result;
      return await loadOnCpu();
    } catch (e) {
      if (fallbackToCpu) {
        try {
          return await loadOnCpu();
        } catch (cpuError) {
          return platform.LoadResult(
            success: false,
            message: 'ERROR: Failed to load model - $cpuError',
          );
        }
      }
      return platform.LoadResult(
        success: false,
        message: 'ERROR: Failed to load model - $e',
      );
    }
  }

  Future<int> _fileBytes(String path) async {
    try {
      return await platform.fileLength(path);
    } catch (_) {
      return 0;
    }
  }

  double _normalizeProgress(double progress) {
    if (progress.isNaN || progress.isInfinite) return 0.0;
    final normalized = progress > 1 ? progress / 100 : progress;
    return normalized.clamp(0.0, 1.0).toDouble();
  }

  String _runtimeFor(String modelPath, String? modelRuntime) {
    final runtime = modelRuntime?.toLowerCase();
    if (const {'litert', 'llama', 'localmaxxer'}.contains(runtime)) {
      return runtime!;
    }
    return modelPath.toLowerCase().endsWith('.litertlm') ? 'litert' : 'llama';
  }
}
