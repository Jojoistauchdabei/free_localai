import 'dart:async';
import 'package:flutter/services.dart';
import 'llama_api.dart';

/// User-friendly controller for llama.cpp
class LlamaController implements LlamaFlutterApi {
  final _api = LlamaHostApi();
  static const _engine = MethodChannel('llama_flutter_android/engine');
  StreamController<String>? _tokenController;
  final _progressController = StreamController<double>.broadcast();
  
  bool _isLoading = false;
  bool _isGenerating = false;

  LlamaController({BinaryMessenger? binaryMessenger}) {
    LlamaFlutterApi.setUp(
      this,
      binaryMessenger: binaryMessenger,
    );
  }

  /// Load a GGUF model, plus its vision projector when [mmprojPath] is set.
  ///
  /// Returns null on success. If the text model loaded but the vision file
  /// didn't, the model stays usable as text-only and the reason is returned.
  Future<String?> loadModel({
    required String modelPath,
    int threads = 4,
    int contextSize = 2048,
    int? gpuLayers,
    String? mmprojPath,
    int? threadsBatch,
    int? nBatch,
    int? nUbatch,
    int? flashAttn,
    String? kvTypeK,
    String? kvTypeV,
  }) async {
    if (_isLoading) throw StateError('Already loading');
    final loaded = await _safeIsModelLoaded();
    if (loaded) throw StateError('Model already loaded');

    _isLoading = true;
    try {
      await _api.loadModel(ModelConfig(
        modelPath: modelPath,
        nThreads: threads,
        contextSize: contextSize,
        nGpuLayers: gpuLayers,
        mmprojPath: mmprojPath,
        nThreadsBatch: threadsBatch,
        nBatch: nBatch,
        nUbatch: nUbatch,
        flashAttn: flashAttn,
        kvTypeK: kvTypeK,
        kvTypeV: kvTypeV,
      ));
      return null;
    } on PlatformException catch (e) {
      const marker = 'VISION_LOAD_FAILED:';
      final text = '${e.message ?? ''} ${e.details ?? ''}';
      final at = text.indexOf(marker);
      if (at < 0) rethrow;
      return text.substring(at + marker.length).trim();
    } finally {
      _isLoading = false;
    }
  }

  /// Generate text with streaming tokens
  Stream<String> generate({
    required String prompt,
    int maxTokens = 512,
    double temperature = 0.7,
    double topP = 0.9,
    int topK = 40,
    double minP = 0.05,
    double typicalP = 1.0,
    double repeatPenalty = 1.1,
    double frequencyPenalty = 0.0,
    double presencePenalty = 0.0,
    int repeatLastN = 64,
    int mirostat = 0,
    double mirostatTau = 5.0,
    double mirostatEta = 0.1,
    int? seed,
    bool penalizeNewline = true,
  }) {
    if (_isGenerating) {
      throw StateError('Already generating');
    }

    _isGenerating = true;
    _tokenController = StreamController<String>.broadcast();
    
    // Start generation
    _follow(_api.generate(GenerateRequest(
      prompt: prompt,
      maxTokens: maxTokens,
      temperature: temperature,
      topP: topP,
      topK: topK,
      minP: minP,
      typicalP: typicalP,
      repeatPenalty: repeatPenalty,
      frequencyPenalty: frequencyPenalty,
      presencePenalty: presencePenalty,
      repeatLastN: repeatLastN,
      mirostat: mirostat,
      mirostatTau: mirostatTau,
      mirostatEta: mirostatEta,
      seed: seed,
      penalizeNewline: penalizeNewline,
    )));

    return _tokenController!.stream;
  }

  /// Ends the stream when the native side refuses the call without telling
  /// [onError] (e.g. the model was unloaded meanwhile).
  void _follow(Future<void> call) {
    final mine = _tokenController;
    call.catchError((Object error) {
      if (identical(mine, _tokenController)) onError('$error');
    });
  }

  /// Stop current generation
  Future<void> stop() async {
    if (!_isGenerating) return;
    await _api.stop();
    _isGenerating = false;
  }

  /// Android only: speed of the loaded model with [threads] CPU threads, in
  /// tokens per second. Takes a few seconds and clears the context.
  Future<({double prompt, double generate})> bench(int threads) async {
    final speeds = await _engine
        .invokeMethod<List<Object?>>('bench', {'threads': threads});
    return (prompt: speeds![0] as double, generate: speeds[1] as double);
  }

  /// Android only. `activity` grows with every finished piece of native work
  /// (also of an answer that is still stopping), so an unchanged value for a
  /// long time means the engine is stuck.
  Future<({int activity, int promptDone, int promptTotal})> progress() async {
    final v = await _engine.invokeMethod<List<Object?>>('progress');
    return (
      activity: v![0] as int,
      promptDone: v[1] as int,
      promptTotal: v[2] as int,
    );
  }

  /// Unload the model but keep this controller usable for another load.
  Future<void> unload() async {
    await stop();
    await _api.dispose();
  }

  /// Unload model and free resources
  Future<void> dispose() async {
    await stop();
    await _api.dispose();
    await _tokenController?.close();
    await _progressController.close();
  }

  /// Check if model is loaded
  Future<bool> isModelLoaded() async => await _api.isModelLoaded();

  Future<bool> _safeIsModelLoaded() async {
    try {
      return await _api.isModelLoaded();
    } on PlatformException catch (e) {
      if (e.code == 'channel-error') {
        return false;
      }
      rethrow;
    }
  }

  /// Get list of supported chat templates
  Future<List<String>> getSupportedTemplates() async => await _api.getSupportedTemplates();

  /// Generate chat response with automatic template formatting
  Stream<String> generateChat({
    required List<ChatMessage> messages,
    String? template,
    int maxTokens = 512,
    double temperature = 0.7,
    double topP = 0.9,
    int topK = 40,
    double minP = 0.05,
    double typicalP = 1.0,
    double repeatPenalty = 1.1,
    double frequencyPenalty = 0.0,
    double presencePenalty = 0.0,
    int repeatLastN = 64,
    int mirostat = 0,
    double mirostatTau = 5.0,
    double mirostatEta = 0.1,
    int? seed,
    bool penalizeNewline = true,
  }) {
    if (_isGenerating) {
      throw StateError('Already generating');
    }

    _isGenerating = true;
    _tokenController = StreamController<String>.broadcast();
    
    // Start chat generation
    _follow(_api.generateChat(ChatRequest(
      messages: messages,
      template: template,
      maxTokens: maxTokens,
      temperature: temperature,
      topP: topP,
      topK: topK,
      minP: minP,
      typicalP: typicalP,
      repeatPenalty: repeatPenalty,
      frequencyPenalty: frequencyPenalty,
      presencePenalty: presencePenalty,
      repeatLastN: repeatLastN,
      mirostat: mirostat,
      mirostatTau: mirostatTau,
      mirostatEta: mirostatEta,
      seed: seed,
      penalizeNewline: penalizeNewline,
    )));

    return _tokenController!.stream;
  }

  /// Get loading progress stream (0.0 to 1.0)
  Stream<double> get loadProgress => _progressController.stream;

  /// Check if currently generating
  bool get isGenerating => _isGenerating;

  /// Get current context usage information
  Future<ContextInfo> getContextInfo() async {
    return await _api.getContextInfo();
  }

  /// Clear conversation context (keeps model loaded)
  Future<void> clearContext() async {
    await _api.clearContext();
  }

  /// Set system prompt token length for smart context management
  void setSystemPromptLength(int length) {
    _api.setSystemPromptLength(length);
  }

  /// Register a custom chat template
  /// 
  /// Template content should use placeholders:
  /// - {system} for system messages
  /// - {user} for user messages
  /// - {assistant} for assistant messages
  /// 
  /// Example: "<s>[INST]{user}[/INST]{assistant}</s>"
  Future<void> registerCustomTemplate(String name, String content) async {
    await _api.registerCustomTemplate(name, content);
  }

  /// Unregister a custom chat template
  ///
  /// Removes a previously registered custom template
  Future<void> unregisterCustomTemplate(String name) async {
    await _api.unregisterCustomTemplate(name);
  }

  /// Detect GPU capabilities on this device.
  ///
  /// Returns [GpuInfo] with Vulkan device details and a non-binding
  /// [GpuInfo.recommendedGpuLayers] value.
  ///
  /// Notes:
  /// - [GpuInfo.deviceLocalMemoryBytes] reflects the largest device-local
  ///   Vulkan heap. On Android (UMA), this equals total system RAM, not
  ///   dedicated VRAM.
  /// - [GpuInfo.vulkanSupported] is true only when both a Vulkan instance
  ///   and a compute queue were confirmed. Vulkan availability does not
  ///   guarantee GPU is faster than CPU for a given model.
  /// - The caller is responsible for the final [ModelConfig.nGpuLayers] decision.
  Future<GpuInfo> detectGpu() async {
    return await _api.detectGpu();
  }

  // Implementation of LlamaFlutterApi interface methods
  @override
  void onToken(String token) {
    final tokens = _tokenController;
    if (tokens != null && !tokens.isClosed) tokens.add(token);
  }

  @override
  void onDone() {
    _isGenerating = false;
    _tokenController?.close();
    _tokenController = null;
  }

  @override
  void onError(String error) {
    _isGenerating = false;
    final tokens = _tokenController;
    if (tokens != null && !tokens.isClosed) {
      tokens.addError(Exception(error));
      tokens.close();
    }
    _tokenController = null;
  }

  @override
  void onLoadProgress(double progress) {
    if (!_progressController.isClosed) _progressController.add(progress);
  }
}
