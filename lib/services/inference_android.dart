import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io' show Platform, Directory, File;
import 'dart:math' show max;
import 'package:path_provider/path_provider.dart';
import 'package:flutter_litert_lm/flutter_litert_lm.dart';
import 'package:get/get.dart';
import 'package:llama_flutter_android/llama_flutter_android.dart';

import 'cluster_service.dart';
import 'generation_handle.dart';
import 'gpu_probe.dart';
import 'hive_service.dart';
import 'inference_linux_engine.dart';
import 'local_tools.dart';
import 'localmaxxer_engine.dart';
import 'openai_tools.dart';
import 'tps_optimizer_service.dart';

/// Whether the current platform supports local inference.
bool get supportsLocalInference =>
    Platform.isAndroid ||
    Platform.isIOS ||
    Platform.isLinux ||
    Platform.isWindows;

/// Linux and Windows desktop share the native plm_bridge engine.
bool get isDesktopBridge => Platform.isLinux || Platform.isWindows;

/// True when the app runs as a 32-bit process (32-bit Android, e.g. Android
/// Go phones). LiteRT ships 64-bit only, and the address space limits model
/// size.
bool get isRunning32Bit =>
    Abi.current() == Abi.androidArm || Abi.current() == Abi.androidIA32;

Future<int> fileLength(String path) => File(path).length();

/// Result from model loading.
class LoadResult {
  final bool success;
  final String message;
  final String gpuName;
  final int gpuLayers;
  final String runtime;
  final String backend;
  LoadResult({
    required this.success,
    required this.message,
    this.gpuName = '',
    this.gpuLayers = 0,
    this.runtime = '',
    this.backend = '',
  });
}

/// Android & iOS inference engine — wraps llama_flutter_android.
class InferenceEngine {
  LocalMaxxerEngine? _lmx;
  Future<LocalMaxxerEngine?> Function()? _openLmx;
  Future<void>? _reviving;

  /// Replaces an engine that crashed or was given up after a stall.
  Future<LocalMaxxerEngine> _liveLmx(LocalMaxxerEngine current) async {
    if (!current.isDead) return current;
    await (_reviving ??= () async {
      try {
        print('[LocalMaxxer] engine is gone, starting it again');
        await current.close();
        if (_disposed) return;
        final fresh = await _openLmx?.call();
        if (fresh == null) throw StateError('LocalMaxxer unavailable');
        if (_disposed || !identical(_lmx, current)) {
          await fresh.close();
        } else {
          _lmx = fresh;
        }
      } finally {
        _reviving = null;
      }
    }());
    final engine = _lmx;
    if (engine == null || engine.isDead) throw StateError('LocalMaxxer unavailable');
    return engine;
  }

  /// A LocalMaxxer process that still loads its model.
  LocalMaxxerEngine? _openingLmx;
  Future<LocalMaxxerEngine?>? _openLmxDone;

  LlamaController? _controller;
  // Linux & Windows desktop: local GGUF via the plm_bridge library instead
  // of the llama_flutter_android method channel.
  final LinuxLlamaEngine? _linux = isDesktopBridge ? LinuxLlamaEngine() : null;
  LiteLmEngine? _liteEngine;
  LiteLmConversation? _liteConversation;
  StreamSubscription? _subscription;
  StreamSubscription? _loadProgressSub;
  Timer? _idleTimer;
  void Function()? _onStop;
  bool _isLiteRt = false;
  // GGUF model loaded together with a working vision projector.
  bool _ggufVisionLoaded = false;
  bool get ggufVisionLoaded => _ggufVisionLoaded;

  /// Whether an answer can be forced into a JSON schema.
  bool get supportsJsonSchema =>
      _linux != null && _lmx == null && PlmBridge.supportsJsonSchema;

  bool _disposed = false;

  /// Answers this engine can generate at once. The phone runtimes hold one
  /// native context with one token stream, so chats take turns there.
  int get maxParallel => _lmx != null ? 1 : _linux?.parallel ?? 1;

  /// Pending native stop of the previous answer.
  Future<void>? _stopping;

  /// Waits until the native side is ready for the next answer.
  Future<void> settle() async {
    if (_lmx != null) return; // waits for a cancelled turn by itself
    await _stopping;
    _stopping = null;
    await Future<void>.delayed(const Duration(milliseconds: 300));
  }

  bool _hasLoadedModel = false;

  static final _cancelled =
      LoadResult(success: false, message: 'The load was cancelled.');

  String? _liteConversationSystemPrompt;
  double? _liteConversationTemperature;
  // What that conversation holds, without the model's latest reply.
  List<Map<String, String>> _liteConversationTurns = const [];
  // Which chat or caller the native LiteRT conversation belongs to.
  // A different one must never continue another's conversation.
  String? _liteConversationOwner;

  Future<LoadResult> loadModel({
    required String modelPath,
    String? modelRuntime,
    required int contextSize,
    required String deviceTier,
    bool isTensorSoC = false,
    String liteRtPerformanceMode = 'auto_fast',
    bool forceLiteRtCpu = false,
    bool clearLiteRtCache = false,
    bool enableLiteRtVision = false,
    bool allowGgufGpu = true,
    String? mmprojPath,
    String? extraShardPath,
    void Function(double)? onProgress,
  }) async {
    if (_disposed) return _cancelled;
    final runtime = _runtimeFor(modelPath, modelRuntime);
    if (runtime == 'litert') {
      if (isDesktopBridge) {
        return LoadResult(
          success: false,
          message:
              'LiteRT-LM models are Android-only in this build. Use a GGUF model on desktop.',
        );
      }
      return _loadLiteRtModel(
        modelPath,
        contextSize: contextSize,
        performanceMode: liteRtPerformanceMode,
        forceCpu: forceLiteRtCpu,
        clearCache: clearLiteRtCache,
        enableVision: enableLiteRtVision,
        onProgress: onProgress,
      );
    }

    if (isDesktopBridge) {
      return _loadLinuxModel(
        modelPath,
        // Without a choice only the Turbo profile picks LocalMaxxer.
        localMaxxer: runtime == 'localmaxxer' ||
            (modelRuntime ?? '').isEmpty &&
                LocalMaxxerEngine.handles(modelPath),
        contextSize: contextSize,
        mmprojPath: mmprojPath,
        extraShardPath: extraShardPath,
        onProgress: onProgress,
      );
    }

    if (runtime == 'localmaxxer') {
      return LoadResult(
        success: false,
        message: 'LocalMaxxer runs on Linux desktops only.',
      );
    }

    if (extraShardPath != null && extraShardPath.isNotEmpty) {
      return LoadResult(
        success: false,
        message:
            'This model needs an extra GGUF shard; companion-shard loading is currently supported by the Linux desktop bridge only.',
      );
    }

    _isLiteRt = false;
    _ggufVisionLoaded = false;
    _controller = LlamaController();

    // The native plugin can still hold a model this engine never loaded
    // (e.g. after a Dart hot restart, or if an earlier unload was skipped).
    // Free it first so the model the user picked actually loads.
    try {
      if (await _controller!.isModelLoaded()) {
        print('[Inference] Freeing a stale native model before loading');
        await _controller!.dispose();
        _controller = LlamaController();
      }
    } catch (_) {}

    // ── GPU Detection ──
    int gpuLayers = 0;
    String gpuNameStr = '';
    int freeRamBytes = 0;

    try {
      if (!allowGgufGpu) {
        throw StateError('GPU disabled by CPU Safe mode');
      }
      final gpu = await _controller!.detectGpu();
      gpuNameStr = gpu.gpuName;
      freeRamBytes = gpu.freeRamBytes;

      print('[Inference] GPU: ${gpu.gpuName}');
      print('[Inference]   Vulkan: ${gpu.vulkanSupported}');
      print('[Inference]   Free RAM: ${gpu.freeRamBytes ~/ 1024 ~/ 1024}MB');
      print('[Inference]   Recommended layers: ${gpu.recommendedGpuLayers}');

      // The plugin decides eligibility (SoC/driver blocklist, free RAM).
      if (gpu.vulkanSupported && gpu.recommendedGpuLayers > 0) {
        // On phones the GPU shares system RAM, and offloading copies the
        // weights into GPU buffers (CPU mode maps the file instead). If the
        // model + vision file won't fit in free RAM with that copy, Android's
        // low-memory killer closes the app — so stay on the CPU.
        final modelBytes = await _fileLength(modelPath);
        final visionBytes =
            mmprojPath == null ? 0 : await _fileLength(mmprojPath);
        final needed = ((modelBytes + visionBytes) * 1.25).round();
        final free = gpu.freeRamBytes;
        if (free > 0 && needed > free) {
          print('[Inference] Model needs ~${needed ~/ (1024 * 1024)}MB for GPU '
              'offload but only ${free ~/ (1024 * 1024)}MB is free — using CPU');
        } else {
          gpuLayers = gpu.recommendedGpuLayers;
          print(
              '[Inference] ✓ GPU offload: $gpuLayers layers on ${gpu.gpuName}');
        }
      }
    } catch (e) {
      print('[Inference] GPU detection failed: $e — CPU fallback');
    }

    // ── Thread Tuning ──
    int threads = Platform.numberOfProcessors.clamp(1, 256);
    // The cluster view's CPU allocation wins when set; otherwise keep every
    // logical core (the old default). Swept on the Pixel 8 Pro.
    var configuredThreads = 0;
    try {
      configuredThreads = Get.find<ClusterService>().cpuThreads.value;
    } catch (_) {}
    threads = TpsOptimizerService.androidThreads(
      configured: configuredThreads,
      logicalCores: Platform.numberOfProcessors,
    );

    // Google Tensor SoC (Pixel 6/7/8) has known Q4_K_M dequant bugs
    // that corrupt logits at >1 thread on Gemma models. Force single-threaded
    // to eliminate KV cache races in the quantization dot-product path.
    final modelName = modelPath.toLowerCase();
    if (isTensorSoC && modelName.contains('gemma')) {
      threads = 1;
      print(
          '[Inference] Tensor SoC + Gemma detected — forcing single-threaded inference');
    }

    if (allowGgufGpu) {
      final choice = await GpuProbe.choose(
        controller: _controller!,
        modelPath: modelPath,
        gpuName: gpuNameStr,
        gpuLayers: gpuLayers,
        fixedThreads: threads == 1
            ? 1
            : configuredThreads > 0
                ? threads
                : 0,
        isCancelled: () => _disposed,
      );
      if (_disposed) return _cancelled;
      gpuLayers = choice.gpuLayers;
      threads = choice.threads;
    }

    // ── Load Progress ──
    await _loadProgressSub?.cancel();
    _loadProgressSub = null;
    try {
      _loadProgressSub = _controller!.loadProgress.listen((progress) {
        onProgress?.call(_normalizeProgress(progress));
      });
    } catch (_) {}

    // ── Load ──
    // Tuning overrides stay user-tunable through Hive settings (no UI needed):
    // tps_n_batch, tps_n_ubatch, tps_threads_batch, tps_flash_attn,
    // tps_kv_cache_type, tps_kv_cache_type_k/_v.
    int settingInt(String key, int fallback) {
      try {
        return Get.find<HiveService>().getSetting<int>(key) ?? fallback;
      } catch (_) {
        return fallback;
      }
    }

    String settingString(String key, String fallback) {
      try {
        return Get.find<HiveService>().getSetting<String>(key) ?? fallback;
      } catch (_) {
        return fallback;
      }
    }

    final freeRamMb = freeRamBytes > 0 ? freeRamBytes ~/ (1024 * 1024) : 0;
    final kvType = settingString('tps_kv_cache_type',
        TpsOptimizerService.kvCacheTypeForContext(contextSize));
    final flashAttn =
        settingInt('tps_flash_attn', TpsOptimizerService.flashAttnDefault());
    final nUbatch = settingInt('tps_n_ubatch',
        TpsOptimizerService.ubatchForDevice(availableRamMb: freeRamMb));

    final controller = _controller;
    if (_disposed || controller == null) return _cancelled;
    final visionError = await controller.loadModel(
      modelPath: modelPath,
      threads: threads,
      contextSize: contextSize,
      gpuLayers: gpuLayers,
      mmprojPath: mmprojPath,
      threadsBatch: settingInt('tps_threads_batch', 0),
      nBatch: settingInt('tps_n_batch', 0),
      nUbatch: nUbatch,
      flashAttn: flashAttn,
      kvTypeK: settingString('tps_kv_cache_type_k', kvType),
      kvTypeV: settingString('tps_kv_cache_type_v', kvType),
    );
    if (_disposed) {
      // Unloaded while the native side was loading: nobody else frees it.
      try {
        await controller.dispose();
      } catch (_) {}
      return _cancelled;
    }
    _hasLoadedModel = true;
    _ggufVisionLoaded = mmprojPath != null && visionError == null;
    if (visionError != null) {
      print('[Inference] Vision projector not loaded: $visionError');
    }

    final accel = gpuLayers > 0
        ? 'GPU ($gpuLayers layers, $gpuNameStr)'
        : 'CPU ($threads threads)';
    print('[Inference] ✓ Model loaded: $accel, ctx=$contextSize, ubatch $nUbatch, flash_attn $flashAttn, kv $kvType');

    return LoadResult(
      success: true,
      message: 'Model loaded ($accel).',
      gpuName: gpuNameStr,
      gpuLayers: gpuLayers,
      runtime: 'llama',
      backend: gpuLayers > 0 ? 'gpu' : 'cpu',
    );
  }

  /// Linux desktop GGUF load: bridge-based, CPU threads scaled to the host.
  Future<LoadResult> _loadLinuxModel(
    String modelPath, {
    required bool localMaxxer,
    required int contextSize,
    String? mmprojPath,
    String? extraShardPath,
    void Function(double)? onProgress,
  }) async {
    final engine = _linux!;
    _isLiteRt = false;
    _ggufVisionLoaded = false;

    // The bridge process-level singleton can still hold a stale model.
    try {
      if (await Future(() => PlmBridge.isLoaded() == 1)) {
        print('[Inference] Freeing a stale native model before loading');
        await engine.dispose();
      }
    } catch (_) {}

    await _lmx?.close();
    _lmx = null;
    // A restart after a crash keeps the hardware this load was started with.
    LocalMaxxerHardware? hardware;
    _openLmx = () async {
      hardware ??= await LocalMaxxerHardware.resolve(
          Get.isRegistered<ClusterService>()
              ? Get.find<ClusterService>().localGpuDevices.toList()
              : const []);
      if (_disposed) return null;
      try {
        return await (_openLmxDone = LocalMaxxerEngine.open(
            modelPath, extraShardPath, contextSize,
            hardware: hardware, onStarted: (engine) {
          _openingLmx = engine;
          if (_disposed) unawaited(engine.close());
        }));
      } finally {
        _openingLmx = null;
        _openLmxDone = null;
      }
    };
    final turbo = localMaxxer ? await _openLmx!() : null;
    if (_disposed) {
      await turbo?.close();
      return _cancelled;
    }
    if (turbo != null) {
      _lmx = turbo;
      onProgress?.call(1);
      final onCpu = hardware!.cpuOnly || turbo.gpuOff != null;
      return LoadResult(
        success: true,
        message: 'LocalMaxxer Turbo (experimental, text only)'
            '${hardware!.cpuOnly || turbo.gpuOff == null ? '' : '. Runs on '
                'the CPU, the graphics card could not be used: '
                '${turbo.gpuOff}'}',
        runtime: 'localmaxxer',
        backend: onCpu ? 'cpu' : 'gpu',
        gpuName: onCpu
            ? ''
            : 'LocalMaxxer Turbo · ${hardware!.gpu?.name ?? 'Vulkan'}',
      );
    }

    if (localMaxxer) {
      return LoadResult(
        success: false,
        message: 'LocalMaxxer Turbo is not installed.',
      );
    }

    // Respect the core count configured in the cluster view (0 = auto).
    // The old default was every logical CPU; on the i5-8350U that measured
    // 0.8 TPS vs 9.6 TPS at 6 threads (SMT siblings thrash the shared cache).
    final logical = Platform.numberOfProcessors;
    var threads = TpsOptimizerService.threadsForDevice(logical, desktop: true);
    if (threads <= 0) threads = logical;
    try {
      final configured = Get.find<ClusterService>().cpuThreads.value;
      if (configured > 0) threads = configured;
    } catch (_) {}
    // Reading prompts gains from more cores, unless the user set a limit.
    var batchThreads = TpsOptimizerService.batchThreadsFor(logical, threads);
    try {
      if (Get.find<ClusterService>().cpuThreads.value > 0) {
        batchThreads = threads;
      }
    } catch (_) {}
    threads = threads.clamp(1, 256);
    // The bridge offloads every layer to the selected GPUs, but keeps models
    // with an extra shard on the CPU.
    var gpus = '';
    try {
      if ((extraShardPath ?? '').isEmpty) {
        gpus = Get.find<ClusterService>()
            .selectedLocalGpus
            .map((d) => d.name)
            .join(' + ');
      }
    } catch (_) {}

    // Tuning overrides stay user-tunable through Hive settings (no UI needed):
    // tps_n_batch, tps_n_ubatch, tps_threads_batch, tps_flash_attn,
    // tps_kv_cache_type, tps_kv_cache_type_k/_v, tps_use_mmap, tps_use_mlock.
    int settingInt(String key, int fallback) {
      try {
        return Get.find<HiveService>().getSetting<int>(key) ?? fallback;
      } catch (_) {
        return fallback;
      }
    }

    String settingString(String key, String fallback) {
      try {
        return Get.find<HiveService>().getSetting<String>(key) ?? fallback;
      } catch (_) {
        return fallback;
      }
    }

    final freeRamMb = LinuxLlamaEngine.freeRamBytes ~/ (1024 * 1024);
    final nUbatch = settingInt('tps_n_ubatch',
        TpsOptimizerService.ubatchForDevice(availableRamMb: freeRamMb));
    final flashAttn = settingInt('tps_flash_attn', 1);
    final kvType = settingString('tps_kv_cache_type', 'f16');

    await LinuxLlamaEngine.settled();
    if (_disposed) return _cancelled;
    final progress = engine.loadProgress.listen((p) => onProgress?.call(p));
    final error = await engine.loadModel(
      modelPath: modelPath,
      mmprojPath: mmprojPath,
      extraShardPath: extraShardPath,
      threads: threads,
      threadsBatch:
          settingInt('tps_threads_batch', batchThreads.clamp(1, 256)),
      // A CPU needs minutes for the default 2048 tokens. The engine reports
      // progress and reacts to a stop only between batches.
      nBatch: settingInt('tps_n_batch', gpus.isEmpty ? 512 : 0),
      nUbatch: nUbatch,
      flashAttn: flashAttn,
      kvTypeK: settingString('tps_kv_cache_type_k', kvType),
      kvTypeV: settingString('tps_kv_cache_type_v', kvType),
      useMmap: settingInt('tps_use_mmap', -1),
      useMlock: settingInt('tps_use_mlock', 0),
      prefixReuse: settingInt('tps_prefix_reuse', 1),
      parallel:
          settingInt('tps_parallel', LinuxLlamaEngine.defaultParallel)
              .clamp(1, 16),
      contextSize: contextSize,
      gpuLayers: 0,
    );
    unawaited(progress.cancel());
    if (_disposed) return _cancelled;
    if (error != null) {
      return LoadResult(success: false, message: error);
    }

    final wantsVision = (mmprojPath ?? '').isNotEmpty;
    _ggufVisionLoaded = wantsVision && PlmBridge.visionLoaded;
    final visionNote = wantsVision && !_ggufVisionLoaded
        ? ' Images are off: ${PlmBridge.visionError}.'
        : '';
    final accel = gpus.isEmpty ? 'CPU' : 'GPU $gpus';
    print(
        '[Inference] ✓ Model loaded: $accel ($threads threads, ubatch $nUbatch, '
        'flash_attn $flashAttn, kv $kvType), ctx=$contextSize');
    return LoadResult(
      success: true,
      message: gpus.isEmpty
          ? 'Model loaded (CPU, $threads threads).$visionNote'
          : 'Model loaded ($accel).$visionNote',
      gpuName: gpus,
      gpuLayers: 0,
      runtime: 'llama',
      backend: gpus.isEmpty ? 'cpu' : 'gpu',
    );
  }

  Future<LoadResult> _loadLiteRtModel(
    String modelPath, {
    required int contextSize,
    required String performanceMode,
    required bool forceCpu,
    required bool clearCache,
    required bool enableVision,
    void Function(double)? onProgress,
  }) async {
    if (!Platform.isAndroid) {
      throw UnsupportedError(
          'LiteRT-LM is enabled for Android only in this app.');
    }

    _isLiteRt = true;
    _controller = null;

    final tempDir = await getTemporaryDirectory();
    final cacheDir = Directory('${tempDir.path}/litert_cache');
    final backend = forceCpu || performanceMode == 'cpu_safe'
        ? LiteLmBackend.cpu
        : LiteLmBackend.gpu;
    final backendLabel = backend == LiteLmBackend.gpu ? 'GPU' : 'CPU';

    try {
      onProgress?.call(0.05);
      if (clearCache && await cacheDir.exists()) {
        try {
          await cacheDir.delete(recursive: true);
        } catch (_) {}
      }
      await cacheDir.create(recursive: true);
      onProgress?.call(0.18);

      _liteEngine = await _createLiteRtEngine(
        modelPath: modelPath,
        contextSize: contextSize,
        cacheDir: cacheDir.path,
        backend: backend,
        enableVision: enableVision,
      );
      _hasLoadedModel = true;
      onProgress?.call(0.92);
      print(
          '[Inference] LiteRT-LM loaded with $backendLabel backend, ctx=$contextSize');
      return LoadResult(
        success: true,
        message: 'LiteRT-LM model loaded ($backendLabel backend).',
        gpuName: backend == LiteLmBackend.gpu ? 'LiteRT GPU' : '',
        gpuLayers: backend == LiteLmBackend.gpu ? 1 : 0,
        runtime: 'litert',
        backend: backend.name,
      );
    } catch (error) {
      print('[Inference] LiteRT-LM load failed: $error');
      final errorStr = error.toString();
      if (errorStr.contains('TF_LITE_VISION_ENCODER')) {
        return LoadResult(
          success: false,
          message:
              'This LiteRT-LM file is text-only, but it was loaded as a vision model. Turn off Vision for this model or re-import it as a normal chat model.',
        );
      }
      if (enableVision && errorStr.contains('exactly one signature but got')) {
        print(
            '[Inference] Vision encoder signature mismatch. Falling back to text-only mode.');
        try {
          _liteEngine = await _createLiteRtEngine(
            modelPath: modelPath,
            contextSize: contextSize,
            cacheDir: cacheDir.path,
            backend: backend,
            enableVision: false,
          );
          _hasLoadedModel = true;
          onProgress?.call(0.92);
          return LoadResult(
            success: true,
            message:
                'Model loaded in text-only mode. Its vision features are incompatible with the LiteRT engine (expected 1 signature, found multiple).',
            gpuName: backend == LiteLmBackend.gpu ? 'LiteRT GPU' : '',
            gpuLayers: backend == LiteLmBackend.gpu ? 1 : 0,
            runtime: 'litert',
            backend: backend.name,
          );
        } catch (fallbackError) {
          print('[Inference] LiteRT-LM fallback load failed: $fallbackError');
          return LoadResult(
            success: false,
            message: 'LiteRT load failed: $fallbackError',
          );
        }
      }
      if (errorStr.contains('exactly one signature but got')) {
        return LoadResult(
          success: false,
          message:
              'This vision model is incompatible with the LiteRT engine (expected 1 signature, found multiple). Please try a standard GGUF model or a text-only LiteRT model instead.',
        );
      }
      rethrow;
    }
  }

  Future<LiteLmEngine> _createLiteRtEngine({
    required String modelPath,
    required int contextSize,
    required String cacheDir,
    required LiteLmBackend backend,
    required bool enableVision,
  }) {
    return LiteLmEngine.create(
      LiteLmEngineConfig(
        modelPath: modelPath,
        backend: backend,
        cacheDir: cacheDir,
        visionBackend: enableVision ? LiteLmBackend.cpu : null,
        audioBackend: null,
        maxNumTokens: contextSize,
      ),
    );
  }

  double _normalizeProgress(double progress) {
    if (progress.isNaN || progress.isInfinite) return 0.0;
    final normalized = progress > 1 ? progress / 100 : progress;
    return normalized.clamp(0.0, 1.0).toDouble();
  }

  Future<String> generate({
    required String prompt,
    List<Map<String, String>>? conversationHistory,
    required String systemPrompt,
    required String modelName,
    required int maxTokens,
    required double temperature,
    String? imagePath,
    String? audioPath,
    String conversationKey = 'chat:',
    Map<String, dynamic>? jsonSchema,
    GenerationHandle? handle,
    void Function(String token)? onToken,
  }) async {
    if (!isDesktopBridge) {
      await _stopping;
      _stopping = null;
      if (handle?.isCancelled ?? false) return '';
      final unregister = handle?.onCancel(() => unawaited(stop()));
      try {
        return await _generateMobile(
          prompt: prompt,
          conversationHistory: conversationHistory,
          systemPrompt: systemPrompt,
          modelName: modelName,
          maxTokens: maxTokens,
          temperature: temperature,
          imagePath: imagePath,
          audioPath: audioPath,
          conversationKey: conversationKey,
          handle: handle,
          onToken: onToken,
        );
      } finally {
        unregister?.call();
      }
    }
    // API clients decide themselves what belongs to the conversation.
    final fromServer = conversationKey.startsWith('server:');
    final turbo = _lmx;
    if (turbo != null) {
      if ((imagePath ?? '').isNotEmpty || (audioPath ?? '').isNotEmpty) {
        throw UnsupportedError('LocalMaxxer supports text only');
      }
      final history = [...?conversationHistory];
      // The UI can include the current prompt. Server history excludes it.
      if (!fromServer && history.isNotEmpty &&
          history.last['role'] == 'user' && history.last['content'] == prompt) {
        history.removeLast();
      }
      final engine = await _liveLmx(turbo);
      if (handle?.isCancelled ?? false) return '';
      final unregister = handle
          ?.onCancel(() => unawaited(engine.stop().catchError((_) {})));
      try {
        // API clients keep every streamed character, so they get the text
        // once the engine is done revising it.
        final reply = await engine.generate([
          {'role': 'system', 'content': systemPrompt},
          for (final m in history)
            {'role': m['role'] ?? 'user', 'content': m['content'] ?? ''},
          {'role': 'user', 'content': prompt},
        ], maxTokens, fromServer ? null : onToken);
        if (fromServer && reply.isNotEmpty) onToken?.call(reply);
        return reply;
      } finally {
        handle?.promptTokens = engine.promptTokens;
        handle?.completionTokens = engine.completionTokens;
        handle?.truncated = engine.truncated;
        unregister?.call();
      }
    }
    return _generateLinux(
      prompt: prompt,
      conversationHistory: conversationHistory,
      systemPrompt: systemPrompt,
      maxTokens: maxTokens,
      temperature: temperature,
      imagePath: imagePath,
      audioPath: audioPath,
      jsonSchema: jsonSchema,
      fullHistory: fromServer,
      handle: handle,
      onToken: onToken,
    );
  }

  Future<String> _generateMobile({
    required String prompt,
    required List<Map<String, String>>? conversationHistory,
    required String systemPrompt,
    required String modelName,
    required int maxTokens,
    required double temperature,
    required String? imagePath,
    required String? audioPath,
    required String conversationKey,
    required GenerationHandle? handle,
    required void Function(String token)? onToken,
  }) async {
    if (_isLiteRt) {
      return _generateLiteRt(
        prompt: prompt,
        conversationHistory: conversationHistory,
        systemPrompt: systemPrompt,
        maxTokens: maxTokens,
        temperature: temperature,
        imagePath: imagePath,
        audioPath: audioPath,
        conversationKey: conversationKey,
        handle: handle,
        onToken: onToken,
      );
    }

    if (_controller == null) throw Exception('No model loaded');
    if (imagePath != null && imagePath.isNotEmpty && !_ggufVisionLoaded) {
      return 'This model can\'t read images. Load a vision model (one marked '
          'Vision in Models) to ask about photos.';
    }
    if (audioPath != null && audioPath.isNotEmpty) {
      return 'GGUF audio input is not available in this build yet. Text files can be read when their content is attached, but audio needs a model/runtime path that supports audio input.';
    }

    final fullHistory = conversationKey.startsWith('server:');
    final completer = Completer<String>();
    final buffer = StringBuffer();
    bool completed = false;
    int tokenCount = 0;
    Timer? hardTimer;
    final controller = _controller;

    // Timeouts and stop must halt the native engine too; cancelling the Dart
    // subscription alone leaves llama.cpp generating in the background.
    void finish(String result, {bool stopNative = true, bool cut = false}) {
      if (!completed && !_disposed) {
        completed = true;
        hardTimer?.cancel();
        handle?.completionTokens = tokenCount;
        handle?.truncated = cut || tokenCount >= maxTokens;
        _idleTimer?.cancel();
        _subscription?.cancel();
        _onStop = null;
        if (stopNative) {
          _stopping = (controller
                  ?.stop()
                  .timeout(const Duration(seconds: 1))
                  .catchError((_) {}) ??
              Future<void>.value());
        }
        if (!completer.isCompleted) completer.complete(result);
      }
    }

    _onStop = () {
      finish(buffer.toString());
    };

    // ── Use generateChat() for native template handling ──
    Stream<String>? stream;
    try {
      final messages = _buildChatMessages(
          prompt, conversationHistory, systemPrompt,
          imagePath: imagePath, fullHistory: fullHistory);
      stream = _controller!.generateChat(
        messages: messages,
        template: null,
        maxTokens: maxTokens,
        temperature: temperature,
        topP: 0.9,
        topK: 40,
        minP: 0.05,
        repeatPenalty: 1.1,
        repeatLastN: 64,
      );
      print('[Inference] generateChat() started (${messages.length} messages)');
    } catch (e) {
      print('[Inference] generateChat() failed: $e — fallback to generate()');
      try {
        await _controller!.stop();
      } catch (_) {}
      await Future.delayed(const Duration(milliseconds: 100));
      final fullPrompt =
          _buildPrompt(prompt, conversationHistory, systemPrompt, modelName);
      stream = _controller!.generate(
        prompt: fullPrompt,
        maxTokens: maxTokens,
        temperature: temperature,
        topP: 0.9,
        topK: 40,
        minP: 0.05,
        repeatPenalty: 1.1,
        repeatLastN: 64,
      );
    }

    _subscription = stream.listen(
      (token) {
        if (tokenCount == 0) {
          print('[Inference] ✓ FIRST TOKEN received! Prefill done.');
        }
        // Any token (even one that cleans to nothing) means the engine is
        // alive. The limit only catches a stuck engine: big models on CPU
        // can pause several seconds between tokens.
        _idleTimer?.cancel();
        _idleTimer = Timer(tokenStallTimeout, () {
          print('[Inference] Idle timeout — $tokenCount tokens');
          finish(_stalled(buffer), cut: true);
        });
        final clean = _sanitizeGemmaGarbage(token);
        if (clean.isEmpty) return;
        buffer.write(clean);
        tokenCount++;
        onToken?.call(clean);
      },
      onDone: () {
        print('[Inference] Stream onDone — $tokenCount tokens total');
        finish(buffer.toString(), stopNative: false);
      },
      onError: (error) {
        print('[Inference] Stream error: $error');
        finish('ERROR: Generation failed — $error');
      },
    );

    // Once the first token arrives the per-token stall timeout takes over.
    final promptLimit =
        _promptLimit(prompt, conversationHistory, systemPrompt, fullHistory);
    _idleTimer = Timer(promptLimit, () {
      if (tokenCount == 0) {
        finish(
            'ERROR: Model did not respond. Try a smaller model or shorter conversation.');
      }
    });

    // Hard timeout: prefill plus the requested tokens must fit.
    hardTimer = Timer(_hardTimeout(maxTokens, minSeconds: 300) + promptLimit, () {
      if (!completed) {
        final partial = buffer.toString();
        finish(partial.isEmpty
            ? 'ERROR: Generation timed out.'
            : '$partial$_timeLimitNote', cut: true);
      }
    });

    return await completer.future;
  }

  /// One turn for an API client, which runs the returned tool calls itself.
  Future<ToolTurn> generateToolTurn(ToolRequest request, int maxTokens,
      {GenerationHandle? handle}) async {
    final engine = _toolEngine();
    final generation = engine.generateChatJson(
      messages: request.messages,
      tools: request.choice == 'none' ? null : request.tools,
      toolChoice: request.choice,
      maxTokens: maxTokens, temperature: request.temperature, topP: 1.0, topK: 40,
      minP: 0.05, repeatPenalty: 1.1, repeatLastN: 64,
    );
    final answer = await _follow(generation,
        maxTokens: maxTokens, parallel: engine.parallel, handle: handle);
    final error = answer.error;
    if (error != null) {
      throw error.startsWith('TOOLS_UNSUPPORTED')
          ? const ToolsUnsupportedException()
          : StateError(error);
    }
    if (!answer.complete) throw StateError('Incomplete tool turn');
    // The bridge can return partial calls when the token budget runs out.
    if (answer.cut) {
      return (content: answer.text, calls: <JsonObject>[]);
    }
    final calls = jsonDecode(generation.toolCallsJson) as List;
    return (content: answer.text, calls: calls.cast<JsonObject>().toList());
  }

  LinuxLlamaEngine _toolEngine() {
    final engine = _linux;
    if (_lmx != null || engine == null || !PlmBridge.supportsTools ||
        !engine.isModelLoaded) {
      throw const ToolsUnsupportedException();
    }
    return engine;
  }

  /// Runs a native tool-calling round trip (Linux/Windows bridge only):
  /// offers [LocalToolRegistry.specs] to the model, streams only parsed
  /// content, dispatches structured tool calls through the strictly
  /// validated registry and feeds the results back — up to [maxRounds]
  /// rounds, then returns the model's final text.
  ///
  /// Throws [ToolsUnsupportedException] when the loaded bridge, platform or
  /// chat template has no native tool support, so callers can fall back to
  /// plain text generation instead of faking tool calls.
  Future<String> generateWithTools({
    required String prompt,
    List<Map<String, String>>? conversationHistory,
    required String systemPrompt,
    required int maxTokens,
    required double temperature,
    GenerationHandle? handle,
    void Function(String token)? onToken,
    int maxRounds = 4,
  }) async {
    final engine = _toolEngine();
    final messages = <Map<String, dynamic>>[
      for (final m
          in _buildChatMessages(prompt, conversationHistory, systemPrompt))
        {'role': m.role, 'content': m.content},
    ];

    var reply = '';
    for (var round = 0; round < maxRounds; round++) {
      if (handle?.isCancelled ?? false) break;
      final generation = engine.generateChatJson(
        messages: messages,
        tools: LocalToolRegistry.specs,
        maxTokens: maxTokens,
        temperature: temperature,
        topP: 1.0,
        topK: 40,
        minP: 0.05,
        repeatPenalty: 1.1,
        repeatLastN: 64,
      );
      final answer = await _follow(generation,
          maxTokens: maxTokens,
          parallel: engine.parallel,
          handle: handle,
          onToken: onToken);
      final error = answer.error;
      if (error != null) {
        if (error.startsWith('TOOLS_UNSUPPORTED')) {
          throw const ToolsUnsupportedException();
        }
        return 'ERROR: Generation failed — $error';
      }
      reply = answer.text;
      if (!answer.complete || answer.cut) break;

      final calls = jsonDecode(generation.toolCallsJson) as List<dynamic>;
      if (calls.isEmpty) break;

      // Assistant turn with the structured calls, then one tool message
      // per call — the format the template expects on the next round.
      messages.add({
        'role': 'assistant',
        'content': reply,
        'tool_calls': calls,
      });
      for (final call in calls) {
        final map = call as Map<String, dynamic>;
        final fn = (map['function'] ?? const <String, dynamic>{})
            as Map<String, dynamic>;
        final result = LocalToolRegistry.dispatch(
          id: (map['id'] ?? '') as String,
          name: (fn['name'] ?? '') as String,
          argumentsJson: (fn['arguments'] ?? '') as String,
        );
        messages.add(result.toMessage());
      }
    }
    return reply;
  }

  /// Linux desktop generation: full history through the bridge's chat
  /// template, streamed token pieces, same timeouts as the phone builds.
  Future<String> _generateLinux({
    required String prompt,
    List<Map<String, String>>? conversationHistory,
    required String systemPrompt,
    required int maxTokens,
    required double temperature,
    String? imagePath,
    String? audioPath,
    Map<String, dynamic>? jsonSchema,
    required bool fullHistory,
    GenerationHandle? handle,
    void Function(String token)? onToken,
  }) async {
    final engine = _linux;
    if (engine == null || !engine.isModelLoaded) {
      throw Exception('No model loaded');
    }
    final hasImage = (imagePath ?? '').isNotEmpty;
    if (hasImage && !_ggufVisionLoaded) {
      return 'ERROR: This model can\'t read images. Load a vision model (one '
          'marked Vision in Models) to ask about photos.';
    }
    if ((audioPath ?? '').isNotEmpty) {
      return 'ERROR: Audio input is not available on the desktop.';
    }
    if (handle?.isCancelled ?? false) return '';

    // Everything below is local to this answer: several run side by side.
    final messages = _buildChatMessages(
        prompt, conversationHistory, systemPrompt,
        fullHistory: fullHistory);
    final generation = hasImage || jsonSchema != null
        ? engine.generateChatJson(
            messages: [
              for (final m in messages.take(messages.length - 1))
                {'role': m.role, 'content': m.content},
              {
                'role': 'user',
                'content': hasImage
                    ? [
                        {
                          'type': 'image_url',
                          'image_url': {
                            'url': File(imagePath!).absolute.uri.toString()
                          },
                        },
                        {'type': 'text', 'text': prompt},
                      ]
                    : prompt,
              },
            ],
            jsonSchema: jsonSchema,
            localFiles: hasImage,
            maxTokens: maxTokens,
            temperature: temperature,
            topP: 0.9,
            topK: 40,
            minP: 0.05,
            // A penalty on repeats would work against JSON punctuation.
            repeatPenalty: jsonSchema != null ? 1.0 : 1.1,
            repeatLastN: 64,
          )
        : engine.generateChat(
            messages: messages,
            template: null,
            maxTokens: maxTokens,
            temperature: temperature,
            topP: 0.9,
            topK: 40,
            minP: 0.05,
            repeatPenalty: 1.1,
            repeatLastN: 64,
          );
    final answer = await _follow(generation,
        maxTokens: maxTokens,
        parallel: engine.parallel,
        handle: handle,
        onToken: onToken);
    return answer.error == null
        ? answer.text
        : 'ERROR: Generation failed — ${answer.error}';
  }

  /// Collects one answer of the bridge and watches over it. `complete` is
  /// true only when the engine itself finished the answer, `cut` when a
  /// limit, the context or a stuck engine ended it.
  Future<({String text, String? error, bool complete, bool cut})> _follow(
    LinuxGeneration generation, {
    required int maxTokens,
    required int parallel,
    GenerationHandle? handle,
    void Function(String token)? onToken,
  }) async {
    final completer =
        Completer<({String text, String? error, bool complete, bool cut})>();
    final buffer = StringBuffer();
    var tokenCount = 0;
    StreamSubscription<String>? subscription;
    Timer? watchdog;
    var lastProgress = 0;
    var lastActivity = DateTime.now();
    DateTime? waitingSince;
    var worked = Duration.zero;
    final hardLimit =
        _hardTimeout(maxTokens, minSeconds: 180) * parallel;

    // Cancelling the subscription stops the native job, too.
    void finish(String result,
        {String? error, bool complete = false, bool cut = false}) {
      if (completer.isCompleted) return;
      watchdog?.cancel();
      // Cancelling closes the native job, which also reads its counters.
      unawaited(subscription?.cancel() ?? Future<void>.value());
      final tokens = generation.tokens;
      if (tokens != null) {
        handle?.completionTokens = (handle.completionTokens ?? 0) + tokens;
        cut = cut || tokens >= maxTokens;
      }
      handle?.truncated = cut;
      handle?.promptTokens = generation.promptTokens;
      completer.complete(
          (text: result, error: error, complete: complete, cut: cut));
    }

    subscription = generation.stream.listen(
      (token) {
        final clean = _sanitizeGemmaGarbage(token);
        if (clean.isEmpty) return;
        buffer.write(clean);
        tokenCount++;
        onToken?.call(clean);
      },
      onDone: () => finish(buffer.toString(), complete: true),
      onError: (error) {
        print('[Inference] Stream error: $error');
        // A full context ends the answer, but what was written still counts.
        if ('$error'.contains('context full') && buffer.isNotEmpty) {
          finish(buffer.toString(), complete: true, cut: true);
          return;
        }
        finish(buffer.toString(), error: '$error');
      },
    );

    // Other chats slow this one down, so judge it by the engine's progress on
    // it (prompt tokens included). While it waits for its turn, the progress of
    // the others counts: each of them has its own watchdog.
    const step = Duration(seconds: 1);
    watchdog = Timer.periodic(step, (_) {
      final now = DateTime.now();
      final progress = generation.progress;
      if (generation.waiting) {
        var since = waitingSince ??= now;
        if (_engineProgressAt.isAfter(since)) since = _engineProgressAt;
        if (now.difference(since) > queueStallTimeout) {
          finish('ERROR: The model is stuck on an earlier answer. Load the '
              'model again.');
        }
        lastActivity = now;
        return;
      }
      waitingSince = null;
      worked += step;
      if (progress != lastProgress) {
        lastProgress = progress;
        lastActivity = _engineProgressAt = now;
      }
      final partial = buffer.toString();
      if (tokenCount == 0 &&
          now.difference(lastActivity) > const Duration(seconds: 180)) {
        finish(
            'ERROR: Model did not respond. Try a smaller model or shorter conversation.');
      } else if (tokenCount > 0 &&
          now.difference(lastActivity) > tokenStallTimeout) {
        finish(_stalled(buffer), cut: true);
      } else if (worked > hardLimit) {
        finish(partial.isEmpty
            ? 'ERROR: Generation timed out.'
            : '$partial$_timeLimitNote', cut: true);
      }
    });

    final unregister = handle?.onCancel(() => finish(buffer.toString()));
    try {
      return await completer.future;
    } finally {
      unregister?.call();
    }
  }

  Future<String> _generateLiteRt({
    required String prompt,
    List<Map<String, String>>? conversationHistory,
    required String systemPrompt,
    required int maxTokens,
    required double temperature,
    String? imagePath,
    String? audioPath,
    required String conversationKey,
    GenerationHandle? handle,
    void Function(String token)? onToken,
  }) async {
    if (_liteEngine == null) throw Exception('No LiteRT-LM model loaded');

    await _subscription?.cancel();
    await _ensureLiteRtConversation(
      prompt: prompt,
      conversationHistory: conversationHistory,
      systemPrompt: systemPrompt,
      temperature: temperature,
      owner: conversationKey,
    );
    // Stopped while the conversation was being created.
    if (handle?.isCancelled ?? false) return '';

    final completer = Completer<String>();
    final buffer = StringBuffer();
    bool completed = false;
    bool hasVisibleOutput = false;
    var tokenCount = 0;
    Timer? hardTimer;
    final promptLimit =
        _promptLimit(prompt, conversationHistory, systemPrompt,
            conversationKey.startsWith('server:'));
    final conversation = _liteConversation;

    // Unless the stream ended on its own, the native engine is still
    // generating: cancel it, otherwise it keeps running and blocks the next
    // conversation reset.
    void finish(String result,
        {bool cancelNative = true, bool cut = false}) {
      if (!completed && !_disposed) {
        completed = true;
        hardTimer?.cancel();
        handle?.completionTokens = tokenCount;
        handle?.truncated = cut || tokenCount >= maxTokens;
        _idleTimer?.cancel();
        _subscription?.cancel();
        _onStop = null;
        if (cancelNative) {
          _stopping = conversation?.cancel().catchError((_) {});
        }
        if (!completer.isCompleted) completer.complete(result);
      }
    }

    _onStop = () => finish(buffer.toString());

    if ((imagePath != null && imagePath.isNotEmpty) ||
        (audioPath != null && audioPath.isNotEmpty)) {
      final contents = <LiteLmContent>[
        LiteLmContent.text(prompt),
        if (imagePath != null && imagePath.isNotEmpty)
          LiteLmContent.imageFile(imagePath),
        if (audioPath != null && audioPath.isNotEmpty)
          LiteLmContent.audioFile(audioPath),
      ];

      _subscription =
          _liteConversation!.sendMultimodalMessageStream(contents).listen(
        (delta) {
          var text = _cleanLiteRtChunk(delta.text);
          if (text.isEmpty) return;

          if (!hasVisibleOutput) {
            if (!_hasPrintableText(text)) return;
            text = text.trimLeft();
            hasVisibleOutput = true;
          }

          if (tokenCount == 0) {
            print('[Inference] LiteRT-LM multimodal FIRST TOKEN received');
          }
          tokenCount++;
          buffer.write(text);
          onToken?.call(text);
          // LiteRT has no native token limit; enforce it here.
          if (tokenCount >= maxTokens) {
            finish(buffer.toString());
            return;
          }
          _idleTimer?.cancel();
          _idleTimer = Timer(tokenStallTimeout, () {
            print(
                '[Inference] LiteRT-LM multimodal idle timeout - $tokenCount chunks');
            finish(_stalled(buffer), cut: true);
          });
        },
        onDone: () {
          print(
              '[Inference] LiteRT-LM multimodal stream done - $tokenCount chunks');
          finish(buffer.toString(), cancelNative: false);
        },
        onError: (error) {
          print('[Inference] LiteRT-LM multimodal stream error: $error');
          finish('ERROR: LiteRT-LM multimodal generation failed - $error');
        },
      );

      _idleTimer = Timer(promptLimit, () {
        if (tokenCount == 0) {
          finish('ERROR: LiteRT-LM multimodal model did not respond.');
        }
      });

      hardTimer = Timer(_hardTimeout(maxTokens, minSeconds: 240) + promptLimit, () {
        if (!completed) {
          final partial = buffer.toString();
          finish(partial.isEmpty
              ? 'ERROR: LiteRT-LM multimodal generation timed out.'
              : '$partial$_timeLimitNote', cut: true);
        }
      });

      return completer.future;
    }

    _subscription = _liteConversation!.sendMessageStream(prompt).listen(
      (delta) {
        var text = _cleanLiteRtChunk(delta.text);
        if (text.isEmpty) return;

        if (!hasVisibleOutput) {
          if (!_hasPrintableText(text)) return;
          text = text.trimLeft();
          hasVisibleOutput = true;
        }

        if (tokenCount == 0) {
          print('[Inference] LiteRT-LM FIRST TOKEN received');
        }
        tokenCount++;
        buffer.write(text);
        onToken?.call(text);
        // LiteRT has no native token limit; enforce it here.
        if (tokenCount >= maxTokens) {
          finish(buffer.toString());
          return;
        }
        _idleTimer?.cancel();
        _idleTimer = Timer(tokenStallTimeout, () {
          print('[Inference] LiteRT-LM idle timeout - $tokenCount chunks');
          finish(_stalled(buffer), cut: true);
        });
      },
      onDone: () {
        print('[Inference] LiteRT-LM stream done - $tokenCount chunks');
        finish(buffer.toString(), cancelNative: false);
      },
      onError: (error) {
        print('[Inference] LiteRT-LM stream error: $error');
        finish('ERROR: LiteRT-LM generation failed - $error');
      },
    );

    _idleTimer = Timer(promptLimit, () {
      if (tokenCount == 0) {
        finish('ERROR: LiteRT-LM model did not respond. Try a smaller model.');
      }
    });

    hardTimer = Timer(_hardTimeout(maxTokens, minSeconds: 180) + promptLimit, () {
      if (!completed) {
        final partial = buffer.toString();
        finish(partial.isEmpty
            ? 'ERROR: LiteRT-LM generation timed out.'
            : '$partial$_timeLimitNote', cut: true);
      }
    });

    return completer.future;
  }

  /// Whether a native conversation that holds [turns] and the reply to them
  /// can go on with [history]. Not after an answer was generated anew or an
  /// earlier message changed: the model would still see the old ones.
  static bool continuesConversation(
      List<Map<String, String>> turns, List<Map<String, String>> history) {
    if (history.length != turns.length + 1 ||
        history.last['role'] != 'assistant') {
      return false;
    }
    for (var i = 0; i < turns.length; i++) {
      if (turns[i]['role'] != history[i]['role'] ||
          turns[i]['content'] != history[i]['content']) {
        return false;
      }
    }
    return true;
  }

  Future<void> _ensureLiteRtConversation({
    required String prompt,
    required List<Map<String, String>>? conversationHistory,
    required String systemPrompt,
    required double temperature,
    required String owner,
  }) async {
    final history = _withoutPrompt(conversationHistory ?? const [], prompt);
    final continues = continuesConversation(_liteConversationTurns, history);
    _liteConversationTurns = [
      ...history,
      {'role': 'user', 'content': prompt},
    ];
    // Server requests are stateless: each one carries its own history, so it
    // always gets a fresh conversation and never sees chat context.
    final shouldReset = _liteConversation == null ||
        owner.startsWith('server:') ||
        _liteConversationOwner != owner ||
        _liteConversationSystemPrompt != systemPrompt ||
        _liteConversationTemperature != temperature ||
        !continues;

    if (!shouldReset) return;

    try {
      await _liteConversation?.dispose();
    } catch (_) {}
    _liteConversation = null; // Creating the next one can fail.

    _liteConversation = await _liteEngine!.createConversation(
      LiteLmConversationConfig(
        systemInstruction: systemPrompt,
        initialMessages:
            _buildLiteRtInitialMessages(prompt, conversationHistory,
                full: owner.startsWith('server:')),
        samplerConfig: LiteLmSamplerConfig(
          temperature: temperature,
          topK: 64,
          topP: 0.95,
        ),
      ),
    );
    _liteConversationSystemPrompt = systemPrompt;
    _liteConversationTemperature = temperature;
    _liteConversationOwner = owner;
  }

  Future<void> stop() async {
    if (_disposed) return;
    if (_lmx != null) return _lmx!.stop();
    _idleTimer?.cancel();
    final stopCallback = _onStop;
    _onStop = null;
    stopCallback?.call();
    unawaited(_subscription?.cancel() ?? Future<void>.value());
    if (_linux != null) return; // each answer is stopped by its handle
    if (_isLiteRt) {
      try {
        await _liteConversation?.cancel();
      } catch (_) {}
      return;
    }
    try {
      await _controller?.stop().timeout(const Duration(milliseconds: 800));
    } catch (_) {}
  }

  /// Reset any persistent conversation state so the next generation
  /// starts with a clean context.
  Future<void> resetConversation() async {
    if (_linux != null) return _linux.resetConversation();
    if (_isLiteRt) {
      try {
        await _liteConversation?.dispose();
      } catch (_) {}
      _liteConversation = null;
      _liteConversationSystemPrompt = null;
      _liteConversationTemperature = null;
      _liteConversationTurns = const [];
      _liteConversationOwner = null;
    }
    // llama.cpp (GGUF) is stateless per-generation — no native
    // conversation object to reset.
  }

  Future<ContextInfo?> getContextInfo() async {
    final turbo = _lmx;
    if (turbo != null) {
      return ContextInfo(
        tokensUsed: turbo.used,
        contextSize: turbo.context,
        usagePercentage: turbo.used * 100.0 / turbo.context,
      );
    }
    if (_linux != null) {
      return _linux.getContextInfo();
    }
    if (_isLiteRt) return null;
    try {
      return await _controller?.getContextInfo();
    } catch (_) {
      return null;
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    await stop();
    _disposed = true;
    // Wait for an engine that is still opening, or two would run at once.
    final opening = _openLmxDone;
    if (opening != null) {
      await _openingLmx?.close();
      try {
        await (await opening)?.close();
      } catch (_) {} // Its load was cut short.
    }
    if (_lmx != null) {
      await _lmx!.close();
      _lmx = null;
      return;
    }
    if (_linux != null) {
      try {
        await _linux.dispose();
      } catch (_) {}
      return;
    }
    if (_hasLoadedModel) {
      try {
        await _controller?.dispose();
      } catch (_) {}
    }
    try {
      await _liteConversation?.dispose();
    } catch (_) {}
    try {
      await _liteEngine?.dispose();
    } catch (_) {}
    unawaited(_loadProgressSub?.cancel() ?? Future<void>.value());
    _loadProgressSub = null;
    _controller = null;
    _liteConversation = null;
    _liteEngine = null;
    _isLiteRt = false;
    _hasLoadedModel = false;
    _liteConversationSystemPrompt = null;
    _liteConversationTemperature = null;
    _liteConversationTurns = const [];
  }

  // ── Helpers ──

  /// Safety cap on a single generation. It scales with the token budget
  /// (allowing ~1 token/s) so slow phones aren't cut off mid-answer; the idle
  /// timeouts already catch a model that has stopped producing tokens. The
  /// cap keeps absurdly large max-token budgets (1M context → long replies)
  /// from scheduling year-long safety-net timers.
  static const int _maxHardTimeoutSeconds = 3600;
  static Duration _hardTimeout(int maxTokens, {int minSeconds = 180}) {
    final seconds = maxTokens > minSeconds ? maxTokens : minSeconds;
    return Duration(
        seconds: seconds > _maxHardTimeoutSeconds
            ? _maxHardTimeoutSeconds
            : seconds);
  }

  /// How long the engine may read the prompt before its first token. Slow
  /// phones read about 5 tokens per second, and nothing reports progress.
  static Duration _promptLimit(String prompt,
      List<Map<String, String>>? history, String systemPrompt, bool full) {
    var chars = prompt.length + systemPrompt.length;
    for (final m in _sentHistory(history, prompt, full: full)) {
      chars += (m['content'] ?? '').length;
    }
    return Duration(seconds: (chars ~/ 3 ~/ 5).clamp(180, 1800));
  }

  static const _timeLimitNote =
      '\n\n⚠️ Stopped: this reply hit the time limit for one response.';

  String _runtimeFor(String modelPath, String? modelRuntime) {
    final runtime = modelRuntime?.toLowerCase();
    if (const {'litert', 'llama', 'localmaxxer'}.contains(runtime)) {
      return runtime!;
    }
    final lower = modelPath.toLowerCase();
    if (lower.endsWith('.litertlm')) return 'litert';
    return 'llama';
  }

  /// The part of [history] that goes to the model next to [prompt]. The UI
  /// can include the current prompt and is limited to the last 16 messages;
  /// the [full] history of an API client is sent as it is.
  static List<Map<String, String>> _sentHistory(
      List<Map<String, String>>? history, String prompt,
      {required bool full}) {
    if (history == null || full) return history ?? const [];
    return _withoutPrompt(
        history.sublist(max(0, history.length - 16)), prompt);
  }

  static List<Map<String, String>> _withoutPrompt(
          List<Map<String, String>> history, String prompt) =>
      history.isNotEmpty &&
              history.last['role'] == 'user' &&
              history.last['content'] == prompt
          ? history.sublist(0, history.length - 1)
          : history;

  List<LiteLmMessage> _buildLiteRtInitialMessages(
    String prompt,
    List<Map<String, String>>? history, {
    required bool full,
  }) {
    return _sentHistory(history, prompt, full: full)
        .where((msg) => (msg['content'] ?? '').trim().isNotEmpty)
        .map((msg) {
      final content = msg['content'] ?? '';
      return msg['role'] == 'assistant'
          ? LiteLmMessage.model(content)
          : LiteLmMessage.user(content);
    }).toList();
  }

  String _cleanLiteRtChunk(String text) {
    return _sanitizeGemmaGarbage(
      text
          .replaceAll(
              RegExp(r'[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F-\u009F]'),
              '')
          .replaceAll(RegExp(r'[\u200B-\u200D\uFEFF]'), '')
          .replaceAll('\uFFFD', '')
          .replaceAll('<|endoftext|>', '')
          .replaceAll('<|im_end|>', '')
          .replaceAll('<|end|>', ''),
    );
  }

  /// Strip Gemma garbage tokens that leak when Q4_K_M dequant is corrupt
  /// on Google Tensor SoC. Harmless on devices that don't produce them.
  /// NOTE: Do NOT trim() — SentencePiece tokens rely on leading spaces.
  Future<int> _fileLength(String path) async {
    try {
      return await File(path).length();
    } catch (_) {
      return 0;
    }
  }

  /// How long generation may go without a new token before it's treated as
  /// stuck and ended. Only tests change this.
  static Duration tokenStallTimeout = const Duration(seconds: 30);

  /// How long an answer waits in line while the engine makes no progress on
  /// any other. Longer than every limit that frees the engine. Only tests
  /// change this.
  static Duration queueStallTimeout = const Duration(minutes: 5);

  /// When the desktop engine last worked on any answer.
  DateTime _engineProgressAt = DateTime(0);

  /// The reply of an engine that stopped responding, marked as incomplete.
  static String _stalled(StringBuffer partial) => partial.isEmpty
      ? 'ERROR: The model stopped responding.'
      : '$partial\n\n⚠️ Stopped: the model stopped responding.';

  String _sanitizeGemmaGarbage(String text) {
    return text
        .replaceAll(RegExp(r'<unused\d+>'), '')
        .replaceAll(RegExp(r'\[@BOS@\]'), '')
        .replaceAll('<bos>', '')
        .replaceAll('<mask>', '')
        .replaceAll('<pad>', '')
        .replaceAll('<unk>', '')
        .replaceAll('<s>', '')
        .replaceAll('</s>', '');
  }

  bool _hasPrintableText(String text) {
    for (final rune in text.runes) {
      if (rune > 32 &&
          rune != 0x7F &&
          rune != 0x200B &&
          rune != 0x200C &&
          rune != 0x200D &&
          rune != 0xFEFF &&
          rune != 0xFFFD) {
        return true;
      }
    }
    return false;
  }

  List<ChatMessage> _buildChatMessages(
    String prompt,
    List<Map<String, String>>? history,
    String systemPrompt, {
    String? imagePath,
    bool fullHistory = false,
  }) {
    final messages = <ChatMessage>[];
    messages.add(ChatMessage(role: 'system', content: systemPrompt));

    for (final msg in _sentHistory(history, prompt, full: fullHistory)) {
      messages.add(ChatMessage(
          role: msg['role'] ?? 'user', content: msg['content'] ?? ''));
    }

    messages
        .add(ChatMessage(role: 'user', content: prompt, imagePath: imagePath));
    return messages;
  }

  String _buildPrompt(
    String userMessage,
    List<Map<String, String>>? history,
    String systemPrompt,
    String modelName,
  ) {
    // Auto-detect template from model name
    final name = modelName.toLowerCase();
    if (name.contains('gemma')) {
      return _buildGemma(userMessage, history, systemPrompt);
    }
    if (name.contains('llama-3') || name.contains('llama3')) {
      return _buildLlama3(userMessage, history, systemPrompt);
    }
    return _buildChatML(userMessage, history, systemPrompt);
  }

  String _buildChatML(
      String msg, List<Map<String, String>>? history, String sys) {
    final buf = StringBuffer();
    buf.write('<|im_start|>system\n$sys<|im_end|>\n');
    if (history != null) {
      final recent =
          history.length > 8 ? history.sublist(history.length - 8) : history;
      for (final m in recent) {
        final content = m['content'] ?? '';
        final trunc =
            content.length > 300 ? '${content.substring(0, 300)}...' : content;
        buf.write('<|im_start|>${m['role'] ?? 'user'}\n$trunc<|im_end|>\n');
      }
    }
    buf.write('<|im_start|>user\n$msg<|im_end|>\n<|im_start|>assistant\n');
    return buf.toString();
  }

  String _buildGemma(
      String msg, List<Map<String, String>>? history, String sys) {
    final buf = StringBuffer();
    buf.write(
        '<start_of_turn>user\n$sys<end_of_turn>\n<start_of_turn>model\nUnderstood.<end_of_turn>\n');
    if (history != null) {
      final recent =
          history.length > 4 ? history.sublist(history.length - 4) : history;
      for (final m in recent) {
        final role = m['role'] == 'assistant' ? 'model' : 'user';
        final content = m['content'] ?? '';
        final trunc =
            content.length > 300 ? '${content.substring(0, 300)}...' : content;
        buf.write('<start_of_turn>$role\n$trunc<end_of_turn>\n');
      }
    }
    buf.write('<start_of_turn>user\n$msg<end_of_turn>\n<start_of_turn>model\n');
    return buf.toString();
  }

  String _buildLlama3(
      String msg, List<Map<String, String>>? history, String sys) {
    final buf = StringBuffer();
    buf.write(
        '<|begin_of_text|><|start_header_id|>system<|end_header_id|>\n\n$sys<|eot_id|>');
    if (history != null) {
      final recent =
          history.length > 4 ? history.sublist(history.length - 4) : history;
      for (final m in recent) {
        final content = m['content'] ?? '';
        final trunc =
            content.length > 300 ? '${content.substring(0, 300)}...' : content;
        buf.write(
            '<|start_header_id|>${m['role'] ?? 'user'}<|end_header_id|>\n\n$trunc<|eot_id|>');
      }
    }
    buf.write(
        '<|start_header_id|>user<|end_header_id|>\n\n$msg<|eot_id|><|start_header_id|>assistant<|end_header_id|>\n\n');
    return buf.toString();
  }
}
