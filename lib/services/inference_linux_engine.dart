// Linux inference engine — talks to libplm_bridge.so (see linux/bridge/
// plm_bridge.cpp) via dart:ffi. Implements the same surface the app expects
// from llama_flutter_android's LlamaController on Android/iOS, so
// inference_android.dart can delegate to it on Linux desktop.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart' as ffi;
import 'package:llama_flutter_android/llama_flutter_android.dart'
    show ChatMessage, ContextInfo, GpuInfo;

const String kBridgeLibraryWindows = 'plm_bridge.dll';
const String kBridgeLibraryPosix = 'libplm_bridge.so';

String get kBridgeLibrary =>
    Platform.isWindows ? kBridgeLibraryWindows : kBridgeLibraryPosix;

DynamicLibrary? _cachedDylib;

/// Only tests change this.
String bridgeLibraryPath = kBridgeLibrary;

DynamicLibrary _openBridge() {
  return _cachedDylib ??= DynamicLibrary.open(bridgeLibraryPath);
}

// ── FFI signatures ──────────────────────────────────────────────────────────

typedef _VersionC = Int32 Function();
typedef _LastErrorC = Pointer<ffi.Utf8> Function();
typedef _SetQuietC = Void Function(Int32);
typedef _SetClusterC = Void Function(
    Pointer<Pointer<ffi.Utf8>>, Pointer<Float>, Int32, Float);
typedef _WorkerStartC = Int32 Function(Pointer<ffi.Utf8>, Int32);
typedef _WorkerRunningC = Int32 Function();
typedef _WorkerStopC = Int32 Function();
typedef _GpuCountC = Int32 Function();
typedef _GpuNameC = Pointer<ffi.Utf8> Function(Int32);
typedef _GpuMemoryC = Uint64 Function(Int32);
typedef _GpuSpeedC = Double Function(Int32);
typedef _GpuCheckSpeedC = Double Function(Int32);
typedef _GpuErrorC = Int32 Function(Int32);
typedef _GpuIsIgpuC = Int32 Function(Int32);
typedef _GpuSelectionC = Void Function(Pointer<Int32>, Int32);
typedef _ProgressNative = Void Function(Float);
typedef _LoadStartC = Int32 Function(Pointer<ffi.Utf8>, Pointer<ffi.Utf8>,
    Int32, Int32, Int32, Pointer<NativeFunction<_ProgressNative>>);
typedef _LoadStartExC = Int32 Function(
    Pointer<ffi.Utf8>, // model path
    Int32, // n_ctx
    Int32, // threads
    Int32, // threads_batch
    Int32, // gpu layers
    Int32, // n_batch
    Int32, // n_ubatch
    Int32, // flash attention (-1 auto, 0 off, 1 on)
    Int32, // KV type K (ggml_type, 0 = default)
    Int32, // KV type V
    Int32, // use mmap (-1 auto, 0 no, 1 yes)
    Int32, // use mlock
    Pointer<NativeFunction<_ProgressNative>>);
typedef _LoadStartWithShardC = Int32 Function(
    Pointer<ffi.Utf8>, Pointer<ffi.Utf8>, Int32, Int32, Int32, Int32, Int32,
    Int32, Int32, Int32, Int32, Int32, Int32,
    Pointer<NativeFunction<_ProgressNative>>);
typedef _KvTypeFromNameC = Int32 Function(Pointer<ffi.Utf8>);
typedef _SetPrefixReuseC = Void Function(Int32);
typedef _LoadStateC = Int32 Function();
typedef _LoadProgressC = Float Function();
typedef _LoadErrorC = Pointer<ffi.Utf8> Function();
typedef _IsLoadedC = Int32 Function();
typedef _StopC = Void Function();
typedef _GenStartC = Int32 Function(
    Pointer<Pointer<ffi.Utf8>>,
    Pointer<Pointer<ffi.Utf8>>,
    Int32,
    Double,
    Double,
    Int32,
    Double,
    Double,
    Int32,
    Int32);
typedef _GenJsonStartC = Int32 Function(Pointer<ffi.Utf8>, Double, Double,
    Int32, Double, Double, Int32, Int32, Int32);
typedef _GenQueryC = Int32 Function(Int32);
typedef _GenReadC = Int32 Function(Int32, Pointer<ffi.Utf8>, Int32);
typedef _GenEndC = Void Function(Int32);
typedef _CountC = Int32 Function();
typedef _SetCountC = Void Function(Int32);
typedef _TokensUsedC = Int32 Function();
typedef _ContextSizeC = Int32 Function();
typedef _TemplateSourceC = Pointer<ffi.Utf8> Function();
typedef _MetricIntC = Int32 Function();
typedef _MetricDoubleC = Double Function();
typedef _FreeC = Void Function();

// Dart side
typedef _VersionD = int Function();
typedef _LastErrorD = Pointer<ffi.Utf8> Function();
typedef _SetQuietD = void Function(int);
typedef _SetClusterD = void Function(
    Pointer<Pointer<ffi.Utf8>>, Pointer<Float>, int, double);
typedef _WorkerStartD = int Function(Pointer<ffi.Utf8>, int);
typedef _WorkerRunningD = int Function();
typedef _WorkerStopD = int Function();
typedef _GpuCountD = int Function();
typedef _GpuNameD = Pointer<ffi.Utf8> Function(int);
typedef _GpuMemoryD = int Function(int);
typedef _GpuSpeedD = double Function(int);
typedef _GpuCheckSpeedD = double Function(int);
typedef _GpuErrorD = int Function(int);
typedef _GpuIsIgpuD = int Function(int);
typedef _GpuSelectionD = void Function(Pointer<Int32>, int);
typedef _LoadStartD = int Function(Pointer<ffi.Utf8>, Pointer<ffi.Utf8>, int,
    int, int, Pointer<NativeFunction<_ProgressNative>>);
typedef _LoadStartExD = int Function(
    Pointer<ffi.Utf8>,
    int,
    int,
    int,
    int,
    int,
    int,
    int,
    int,
    int,
    int,
    int,
    Pointer<NativeFunction<_ProgressNative>>);
typedef _LoadStartWithShardD = int Function(
    Pointer<ffi.Utf8>, Pointer<ffi.Utf8>, int, int, int, int, int, int, int,
    int, int, int, int, Pointer<NativeFunction<_ProgressNative>>);
typedef _KvTypeFromNameD = int Function(Pointer<ffi.Utf8>);
typedef _SetPrefixReuseD = void Function(int);
typedef _LoadStateD = int Function();
typedef _LoadProgressD = double Function();
typedef _LoadErrorD = Pointer<ffi.Utf8> Function();
typedef _IsLoadedD = int Function();
typedef _StopD = void Function();
typedef _GenStartD = int Function(
    Pointer<Pointer<ffi.Utf8>>,
    Pointer<Pointer<ffi.Utf8>>,
    int,
    double,
    double,
    int,
    double,
    double,
    int,
    int);
typedef _GenJsonStartD = int Function(Pointer<ffi.Utf8>, double, double, int,
    double, double, int, int, int);
typedef _GenQueryD = int Function(int);
typedef _GenReadD = int Function(int, Pointer<ffi.Utf8>, int);
typedef _GenEndD = void Function(int);
typedef _CountD = int Function();
typedef _SetCountD = void Function(int);
typedef _TokensUsedD = int Function();
typedef _ContextSizeD = int Function();
typedef _TemplateSourceD = Pointer<ffi.Utf8> Function();
typedef _MetricIntD = int Function();
typedef _MetricDoubleD = double Function();
typedef _FreeD = void Function();

// ── Bridge wrapper ──────────────────────────────────────────────────────────

class PlmBridge {
  static final DynamicLibrary _dylib = _openBridge();

  static _VersionD version =
      _dylib.lookupFunction<_VersionC, _VersionD>('plm_version');
  static _LastErrorD lastError =
      _dylib.lookupFunction<_LastErrorC, _LastErrorD>('plm_last_error');
  static _SetQuietD setQuiet =
      _dylib.lookupFunction<_SetQuietC, _SetQuietD>('plm_set_quiet');
  static _SetClusterD setCluster =
      _dylib.lookupFunction<_SetClusterC, _SetClusterD>('plm_set_cluster');
  static _WorkerStartD workerStart =
      _dylib.lookupFunction<_WorkerStartC, _WorkerStartD>('plm_worker_start');
  static _WorkerRunningD workerRunning = _dylib
      .lookupFunction<_WorkerRunningC, _WorkerRunningD>('plm_worker_running');
  static _WorkerStopD workerStop =
      _dylib.lookupFunction<_WorkerStopC, _WorkerStopD>('plm_worker_stop');
  static _GpuCountD gpuCount =
      _dylib.lookupFunction<_GpuCountC, _GpuCountD>('plm_gpu_count');
  static _GpuNameD gpuName =
      _dylib.lookupFunction<_GpuNameC, _GpuNameD>('plm_gpu_name');
  static _GpuMemoryD gpuFreeMemory =
      _dylib.lookupFunction<_GpuMemoryC, _GpuMemoryD>('plm_gpu_free_memory');
  static _GpuMemoryD gpuTotalMemory =
      _dylib.lookupFunction<_GpuMemoryC, _GpuMemoryD>('plm_gpu_total_memory');
  static _GpuSpeedD gpuMemorySpeed =
      _dylib.lookupFunction<_GpuSpeedC, _GpuSpeedD>('plm_gpu_memory_speed');
  static _GpuCheckSpeedD gpuCheckSpeed =
      _dylib.lookupFunction<_GpuCheckSpeedC, _GpuCheckSpeedD>(
          'plm_gpu_memory_check_speed');
  static _GpuErrorD gpuError =
      _dylib.lookupFunction<_GpuErrorC, _GpuErrorD>('plm_gpu_memory_error');
  static _GpuIsIgpuD gpuIsIgpu =
      _dylib.lookupFunction<_GpuIsIgpuC, _GpuIsIgpuD>('plm_gpu_is_igpu');
  static _GpuSelectionD setGpuSelection = _dylib
      .lookupFunction<_GpuSelectionC, _GpuSelectionD>('plm_set_gpu_selection');
  static _LoadStartD loadStart =
      _dylib.lookupFunction<_LoadStartC, _LoadStartD>('plm_load_start');

  /// Optional newer ABI: full context tuning. Missing on old bundled
  /// libraries, in which case the plain load call is used.
  static final _LoadStartExD? loadStartEx = _lookupLoadStartEx();
  static final _LoadStartWithShardD? loadStartWithShard =
      _lookupLoadStartWithShard();
  static final _KvTypeFromNameD? kvTypeFromName = _lookupKvTypeFromName();
  static final _SetPrefixReuseD? setPrefixReuse =
      _lookupPrefixReuse();
  static final _StopD? resetConversationNative =
      _lookupResetConversation();

  static _SetPrefixReuseD? _lookupPrefixReuse() {
    try {
      return _dylib.lookupFunction<_SetPrefixReuseC, _SetPrefixReuseD>(
          'plm_set_prefix_reuse');
    } catch (_) {
      return null;
    }
  }

  static _StopD? _lookupResetConversation() {
    try {
      return _dylib.lookupFunction<_StopC, _StopD>(
          'plm_reset_conversation');
    } catch (_) {
      return null;
    }
  }

  static _LoadStartExD? _lookupLoadStartEx() {
    try {
      return _dylib.lookupFunction<_LoadStartExC, _LoadStartExD>(
          'plm_load_start_ex');
    } catch (_) {
      return null;
    }
  }

  static _LoadStartWithShardD? _lookupLoadStartWithShard() {
    try {
      return _dylib.lookupFunction<_LoadStartWithShardC,
          _LoadStartWithShardD>('plm_load_start_ex_with_shard');
    } catch (_) {
      return null;
    }
  }

  static _KvTypeFromNameD? _lookupKvTypeFromName() {
    try {
      return _dylib.lookupFunction<_KvTypeFromNameC, _KvTypeFromNameD>(
          'plm_kv_type_from_name');
    } catch (_) {
      return null;
    }
  }

  /// Resolves a KV cache type name ("f16", "q8_0", …) for the bridge.
  /// Returns 0 (= bridge default) when the library is too old to know it.
  static int kvType(String name) {
    final lookup = kvTypeFromName;
    if (lookup == null) return 0;
    final ptr = name.toNativeUtf8();
    try {
      return lookup(ptr);
    } finally {
      ffi.calloc.free(ptr);
    }
  }
  static _LoadStateD loadState =
      _dylib.lookupFunction<_LoadStateC, _LoadStateD>('plm_load_state');
  static _LoadProgressD loadProgress = _dylib
      .lookupFunction<_LoadProgressC, _LoadProgressD>('plm_load_progress');
  static _LoadErrorD loadError =
      _dylib.lookupFunction<_LoadErrorC, _LoadErrorD>('plm_load_error');
  static _IsLoadedD isLoaded =
      _dylib.lookupFunction<_IsLoadedC, _IsLoadedD>('plm_is_loaded');
  static _StopD stop = _dylib.lookupFunction<_StopC, _StopD>('plm_stop');
  // Parallel generations: every call but genStart takes the id it returned.
  static _SetCountD setParallel =
      _dylib.lookupFunction<_SetCountC, _SetCountD>('plm_set_parallel');
  static _CountD parallel =
      _dylib.lookupFunction<_CountC, _CountD>('plm_parallel');
  static _GenStartD genStart =
      _dylib.lookupFunction<_GenStartC, _GenStartD>('plm_gen_start');
  // Tool-capable entry points are looked up gracefully: with an older bridge
  // callers fall back to plain text instead of faking tool support.
  static final _GenJsonStartD? genJsonStart = _lookupGenJsonStart();
  static final _GenReadD? _genToolCalls = _lookupGenToolCalls();
  static final _GenQueryD? _genTokens = _lookupGenQuery('plm_gen_tokens');
  static final _GenQueryD? _genPromptTokens =
      _lookupGenQuery('plm_gen_prompt_tokens');
  static _GenQueryD genState =
      _dylib.lookupFunction<_GenQueryC, _GenQueryD>('plm_gen_state');
  static _GenQueryD genWaiting =
      _dylib.lookupFunction<_GenQueryC, _GenQueryD>('plm_gen_waiting');
  static _GenQueryD genProgress =
      _dylib.lookupFunction<_GenQueryC, _GenQueryD>('plm_gen_progress');
  static _GenReadD genTake =
      _dylib.lookupFunction<_GenReadC, _GenReadD>('plm_gen_take');
  static _GenReadD genError =
      _dylib.lookupFunction<_GenReadC, _GenReadD>('plm_gen_error');
  static _GenEndD genRelease =
      _dylib.lookupFunction<_GenEndC, _GenEndD>('plm_gen_release');
  static _TokensUsedD tokensUsed =
      _dylib.lookupFunction<_TokensUsedC, _TokensUsedD>('plm_tokens_used');
  static _ContextSizeD contextSize =
      _dylib.lookupFunction<_ContextSizeC, _ContextSizeD>('plm_context_size');
  static _TemplateSourceD templateSource =
      _dylib.lookupFunction<_TemplateSourceC, _TemplateSourceD>(
          'plm_chat_template_source');
  static final _MetricIntD? promptEvalTokens =
      _lookupMetricInt('plm_prompt_eval_tokens');
  static final _MetricDoubleD? promptEvalMs =
      _lookupMetricDouble('plm_prompt_eval_ms');
  static final _MetricIntD? decodeEvalTokens =
      _lookupMetricInt('plm_decode_eval_tokens');
  static final _MetricDoubleD? decodeEvalMs =
      _lookupMetricDouble('plm_decode_eval_ms');
  static final _MetricIntD? generatedTokens =
      _lookupMetricInt('plm_generate_tokens');
  static _FreeD free = _dylib.lookupFunction<_FreeC, _FreeD>('plm_free');

  static _MetricIntD? _lookupMetricInt(String symbol) {
    try {
      return _dylib.lookupFunction<_MetricIntC, _MetricIntD>(symbol);
    } catch (_) {
      return null;
    }
  }

  static _MetricDoubleD? _lookupMetricDouble(String symbol) {
    try {
      return _dylib.lookupFunction<_MetricDoubleC, _MetricDoubleD>(symbol);
    } catch (_) {
      return null;
    }
  }

  static _GenJsonStartD? _lookupGenJsonStart() {
    try {
      return _dylib.lookupFunction<_GenJsonStartC, _GenJsonStartD>(
          'plm_gen_json_start');
    } catch (_) {
      return null;
    }
  }

  static _GenReadD? _lookupGenToolCalls() {
    try {
      return _dylib
          .lookupFunction<_GenReadC, _GenReadD>('plm_gen_tool_calls');
    } catch (_) {
      return null;
    }
  }

  static _GenQueryD? _lookupGenQuery(String symbol) {
    try {
      return _dylib.lookupFunction<_GenQueryC, _GenQueryD>(symbol);
    } catch (_) {
      return null;
    }
  }

  // Images and schemas: missing in older bridge libraries.
  static final void Function(Pointer<ffi.Utf8>)? _setMmproj = _optional(() =>
      _dylib.lookupFunction<Void Function(Pointer<ffi.Utf8>),
          void Function(Pointer<ffi.Utf8>)>('plm_set_mmproj'));
  static final _CountD? _visionLoaded = _optional(
      () => _dylib.lookupFunction<_CountC, _CountD>('plm_vision_loaded'));
  static final _LastErrorD? _visionError = _optional(() =>
      _dylib.lookupFunction<_LastErrorC, _LastErrorD>('plm_vision_error'));
  static final _CountD? _jsonSchema = _optional(() =>
      _dylib.lookupFunction<_CountC, _CountD>('plm_supports_json_schema'));

  static T? _optional<T>(T Function() lookup) {
    try {
      return lookup();
    } catch (_) {
      return null;
    }
  }

  /// Projector for the next load. An empty path loads text only.
  static void setMmproj(String path) {
    final ptr = path.toNativeUtf8();
    _setMmproj?.call(ptr);
    ffi.calloc.free(ptr);
  }

  static bool get visionLoaded =>
      genJsonStart != null && _visionLoaded?.call() == 1;

  static String get visionError {
    final error = _visionError;
    return error == null
        ? 'this engine build cannot read images'
        : _read(error());
  }

  static bool get supportsJsonSchema =>
      genJsonStart != null && _jsonSchema?.call() == 1;

  static bool get supportsTools =>
      genJsonStart != null && _genToolCalls != null && _genTokens != null;

  /// OpenAI-format JSON array of the tool calls of a finished generation.
  static String toolCallsJson(int id) {
    final read = _genToolCalls;
    final length = read?.call(id, nullptr, 0) ?? 0;
    if (length <= 0) return '[]';
    final buffer = ffi.calloc<Uint8>(length + 1);
    try {
      read!(id, buffer.cast<ffi.Utf8>(), length + 1);
      return utf8.decode(buffer.asTypedList(length));
    } finally {
      ffi.calloc.free(buffer);
    }
  }

  static String _read(Pointer<ffi.Utf8> ptr) {
    if (ptr == nullptr) return '';
    return ptr.toDartString();
  }

  static String lastErrorString() => _read(lastError());
  static String loadErrorString() => _read(loadError());
}

// ── Engine ──────────────────────────────────────────────────────────────────

/// Result from model loading (mirrors LoadResult in inference_android.dart).
class LinuxLoadResult {
  final bool success;
  final String message;
  LinuxLoadResult({required this.success, required this.message});
}

/// One running answer. Cancelling the [stream] subscription stops it and
/// frees its slot without touching other generations.
class LinuxGeneration {
  LinuxGeneration._(this._id, {bool tools = false}) : _tools = tools {
    _bytes = StreamController<List<int>>(onListen: _listen, onCancel: _close);
  }

  static const _bufferSize = 8192;

  final int _id;
  final bool _tools;
  late final StreamController<List<int>> _bytes;
  Timer? _timer;
  Pointer<Uint8> _buffer = nullptr;
  bool _closed = false;

  /// Tool calls, set when the engine finished this answer.
  String toolCallsJson = '[]';

  /// Token counts, set when this answer ended. Null with an older bridge.
  int? tokens;
  int? promptTokens;

  static int? _count(_GenQueryD? query, int id) {
    final n = query?.call(id) ?? -1;
    return n < 0 ? null : n;
  }

  /// Decoded as one stream: a character can be split across two tokens.
  late final Stream<String> stream =
      _bytes.stream.transform(const Utf8Decoder(allowMalformed: true));

  /// True while the engine has no room for this answer yet.
  bool get waiting => !_closed && PlmBridge.genWaiting(_id) == 1;

  /// Grows with every prompt or answer token the engine processed.
  int get progress => _closed ? 0 : PlmBridge.genProgress(_id);

  void _listen() {
    _buffer = ffi.calloc<Uint8>(_bufferSize);
    _timer = Timer.periodic(const Duration(milliseconds: 30), (_) => _drain());
  }

  void _drain() {
    while (!_closed) {
      final n = PlmBridge.genTake(_id, _buffer.cast<ffi.Utf8>(), _bufferSize);
      if (n == 0) return; // still running, nothing new
      if (n > 0) {
        _bytes.add(List<int>.of(_buffer.asTypedList(n)));
        continue;
      }
      if (PlmBridge.genState(_id) == 3) {
        final length =
            PlmBridge.genError(_id, _buffer.cast<ffi.Utf8>(), _bufferSize);
        _bytes.addError(utf8.decode(_buffer.asTypedList(length),
            allowMalformed: true));
      } else if (_tools) {
        toolCallsJson = PlmBridge.toolCallsJson(_id);
      }
      _close();
      unawaited(_bytes.close());
    }
  }

  void _close() {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    tokens = _count(PlmBridge._genTokens, _id);
    promptTokens = _count(PlmBridge._genPromptTokens, _id);
    PlmBridge.genRelease(_id);
    if (_buffer != nullptr) ffi.calloc.free(_buffer);
    _buffer = nullptr;
  }
}

class LinuxInferenceMetrics {
  final int promptTokens;
  final double promptMs;
  final int decodeTokens;
  final double decodeMs;
  final int generatedTokens;

  const LinuxInferenceMetrics({
    required this.promptTokens,
    required this.promptMs,
    required this.decodeTokens,
    required this.decodeMs,
    required this.generatedTokens,
  });

  double get prefillTokensPerSecond =>
      promptMs > 0 ? promptTokens * 1000 / promptMs : 0;

  double get decodeTokensPerSecond =>
      decodeMs > 0 ? decodeTokens * 1000 / decodeMs : 0;
}

/// Linux GGUF engine backed by libplm_bridge.so.
class LinuxLlamaEngine {
  final _progressController = StreamController<double>.broadcast();
  Timer? _loadTimer;
  Completer<String?>? _loading;

  /// The native side is still freeing a model. Its calls must wait: they
  /// would block the UI or read a context that is going away.
  static Future<void>? _freeing;
  static Future<void> settled() async {
    while (_freeing != null) {
      await _freeing;
    }
  }

  double _lastEmittedProgress = 0.0;

  /// Chats answered at once. They share one context buffer, so this costs no
  /// extra memory; llama.cpp batches their tokens together.
  static const defaultParallel = 4;

  /// Slots the loaded model really has.
  int get parallel =>
      _freeing != null ? 1 : PlmBridge.parallel().clamp(1, 16);

  /// llama.cpp load progress, 0..1.
  Stream<double> get loadProgress => _progressController.stream;

  bool get isModelLoaded => _freeing == null && PlmBridge.isLoaded() == 1;

  LinuxInferenceMetrics? get inferenceMetrics {
    if (_freeing != null) return null;
    final promptTokens = PlmBridge.promptEvalTokens;
    final promptMs = PlmBridge.promptEvalMs;
    final decodeTokens = PlmBridge.decodeEvalTokens;
    final decodeMs = PlmBridge.decodeEvalMs;
    final generatedTokens = PlmBridge.generatedTokens;
    if (promptTokens == null ||
        promptMs == null ||
        decodeTokens == null ||
        decodeMs == null ||
        generatedTokens == null) {
      return null;
    }
    return LinuxInferenceMetrics(
      promptTokens: promptTokens(),
      promptMs: promptMs(),
      decodeTokens: decodeTokens(),
      decodeMs: decodeMs(),
      generatedTokens: generatedTokens(),
    );
  }

  String get chatTemplateSource {
    try {
      return PlmBridge._read(PlmBridge.templateSource());
    } catch (_) {
      return '';
    }
  }

  static bool get bridgeAvailable {
    try {
      PlmBridge.version();
      return true;
    } catch (_) {
      return false;
    }
  }

  static void setCluster(
      List<String> endpoints, List<double> weights, double localWeight) {
    final endpointPtrs = ffi.calloc<Pointer<ffi.Utf8>>(endpoints.length);
    final native = <Pointer<ffi.Utf8>>[];
    final weightPtr = ffi.calloc<Float>(weights.length);
    try {
      for (var i = 0; i < endpoints.length; i++) {
        final ptr = endpoints[i].toNativeUtf8();
        native.add(ptr);
        endpointPtrs[i] = ptr;
        weightPtr[i] = weights[i].toDouble();
      }
      PlmBridge.setCluster(
          endpointPtrs, weightPtr, endpoints.length, localWeight);
    } finally {
      for (final ptr in native) {
        ffi.calloc.free(ptr);
      }
      ffi.calloc.free(endpointPtrs);
      ffi.calloc.free(weightPtr);
    }
  }

  static Future<void> startWorker({int port = 50052, int? threads}) async {
    final endpoint = '0.0.0.0:$port'.toNativeUtf8();
    try {
      final rc = PlmBridge.workerStart(endpoint, threads ?? 0);
      if (rc != 0) throw StateError('Linux RPC worker could not start');
    } finally {
      ffi.calloc.free(endpoint);
    }
  }

  static bool get workerRunning => PlmBridge.workerRunning() == 1;

  /// The real CPU model name ("AMD Ryzen 9 9900X …"), not the hostname.
  static String get cpuName {
    if (Platform.isLinux) {
      try {
        final cpuinfo = File('/proc/cpuinfo').readAsStringSync();
        for (final line in cpuinfo.split('\n')) {
          if (line.startsWith('model name')) {
            final colon = line.indexOf(':');
            if (colon > 0) {
              final name = line.substring(colon + 1).trim();
              if (name.isNotEmpty) return name;
            }
          }
        }
      } catch (_) {}
    }
    return Platform.localHostname.isEmpty ? 'PC CPU' : Platform.localHostname;
  }

  static List<String> get gpuNames => [
        for (var i = 0; i < PlmBridge.gpuCount(); i++)
          PlmBridge._read(PlmBridge.gpuName(i)),
      ];

  /// PCI address of a GPU, or empty when it is unknown.
  static String gpuPciId(int index) {
    try {
      return PlmBridge._read(PlmBridge._dylib
          .lookupFunction<_GpuNameC, Pointer<ffi.Utf8> Function(int)>(
              'plm_gpu_pci_id')(index));
    } catch (_) {
      return ''; // Older bridge library.
    }
  }

  static int gpuFreeMemoryBytes(int index) => PlmBridge.gpuFreeMemory(index);

  static int gpuTotalMemory(int index) => PlmBridge.gpuTotalMemory(index);

  static int get gpuTotalMemoryBytes {
    var total = 0;
    for (var i = 0; i < PlmBridge.gpuCount(); i++) {
      total += PlmBridge.gpuTotalMemory(i);
    }
    return total;
  }

  static List<double> get gpuMemorySpeeds => [
        for (var i = 0; i < PlmBridge.gpuCount(); i++)
          PlmBridge.gpuMemorySpeed(i),
      ];

  /// Readback ("check") bandwidth per device in GB/s — the device -> host
  /// half of the memory stress test, mirroring memtest_vulkan's checked speed.
  static List<double> get gpuCheckMemorySpeeds => [
        for (var i = 0; i < PlmBridge.gpuCount(); i++)
          PlmBridge.gpuCheckSpeed(i),
      ];

  /// True when the memory stress test failed for this device (allocation
  /// failure or readback verification mismatch).
  static List<bool> get gpuMemoryErrors => [
        for (var i = 0; i < PlmBridge.gpuCount(); i++)
          PlmBridge.gpuError(i) == 1,
      ];

  /// true per device when it is an integrated GPU: its "VRAM" is really
  /// system RAM, so the CPU's share of RAM is the rest.
  static List<bool> get gpuIntegrated => [
        for (var i = 0; i < PlmBridge.gpuCount(); i++)
          PlmBridge.gpuIsIgpu(i) == 1,
      ];

  /// Limits inference to these GPUs. An empty list means CPU only, which the
  /// bridge expects as a single -1 (a count of 0 would mean "all GPUs").
  static void setGpuSelection(List<int> selected) {
    final indices = selected.isEmpty ? const [-1] : selected;
    final ptr = ffi.calloc<Int32>(indices.length);
    try {
      for (var i = 0; i < indices.length; i++) {
        ptr[i] = indices[i];
      }
      PlmBridge.setGpuSelection(ptr, indices.length);
    } finally {
      ffi.calloc.free(ptr);
    }
  }

  static Future<void> stopWorker() async {
    PlmBridge.workerStop();
  }

  /// Loads a GGUF model. Returns an error message on failure, null on
  /// success — same contract as the Android LlamaController.loadModel.
  ///
  /// The tuning arguments mirror llama_context_params; 0 / -1 means "keep
  /// the bridge default". They are ignored by old bridge libraries.
  Future<String?> loadModel({
    required String modelPath,
    String? mmprojPath,
    String? extraShardPath,
    required int threads,
    required int contextSize,
    int gpuLayers = 0,
    int threadsBatch = 0,
    int nBatch = 0,
    int nUbatch = 0,
    int flashAttn = -1,
    String kvTypeK = 'f16',
    String kvTypeV = 'f16',
    int useMmap = -1,
    int useMlock = 0,
    int prefixReuse = -1,
    int parallel = defaultParallel,
  }) async {
    if (_freeing != null) await settled();
    PlmBridge.setQuiet(1);
    PlmBridge.setParallel(parallel);
    if (prefixReuse >= 0) {
      PlmBridge.setPrefixReuse?.call(prefixReuse);
    }

    PlmBridge.setMmproj(mmprojPath ?? '');

    final pathPtr = modelPath.toNativeUtf8();
    final hasMmproj = (mmprojPath ?? '').isNotEmpty;
    final mmprojPtr = hasMmproj
        ? mmprojPath!.toNativeUtf8()
        : Pointer<ffi.Utf8>.fromAddress(0);
    final hasExtraShard = (extraShardPath ?? '').isNotEmpty;
    final extraShardPtr = hasExtraShard
        ? extraShardPath!.toNativeUtf8()
        : Pointer<ffi.Utf8>.fromAddress(0);
    int rc;
    final ex = PlmBridge.loadStartEx;
    final withShard = PlmBridge.loadStartWithShard;
    if (hasExtraShard && withShard == null) {
      ffi.calloc.free(pathPtr);
      if (hasMmproj) ffi.calloc.free(mmprojPtr);
      ffi.calloc.free(extraShardPtr);
      return 'This llama.cpp bridge does not support extra GGUF shards. Rebuild the app and try again.';
    } else if (hasExtraShard) {
      rc = withShard!(
        pathPtr,
        extraShardPtr,
        contextSize,
        threads,
        threadsBatch,
        gpuLayers,
        nBatch,
        nUbatch,
        flashAttn,
        PlmBridge.kvType(kvTypeK),
        PlmBridge.kvType(kvTypeV),
        useMmap,
        useMlock,
        nullptr,
      );
    } else if (ex != null) {
      rc = ex(
        pathPtr,
        contextSize,
        threads,
        threadsBatch,
        gpuLayers,
        nBatch,
        nUbatch,
        flashAttn,
        PlmBridge.kvType(kvTypeK),
        PlmBridge.kvType(kvTypeV),
        useMmap,
        useMlock,
        nullptr,
      );
    } else {
      rc = PlmBridge.loadStart(
          pathPtr, mmprojPtr, contextSize, threads, gpuLayers, nullptr);
    }
    ffi.calloc.free(pathPtr);
    if (hasMmproj) ffi.calloc.free(mmprojPtr);
    if (hasExtraShard) ffi.calloc.free(extraShardPtr);
    if (rc != 0) return PlmBridge.lastErrorString();

    final completer = _loading = Completer<String?>();
    _lastEmittedProgress = 0.0;
    _loadTimer?.cancel();
    _loadTimer = Timer.periodic(const Duration(milliseconds: 120), (timer) {
      if (completer.isCompleted) {
        timer.cancel();
        return;
      }
      final state = PlmBridge.loadState();
      final progress = PlmBridge.loadProgress();
      if (progress > _lastEmittedProgress) {
        _lastEmittedProgress = progress;
        _progressController.add(progress.clamp(0.0, 1.0));
      }
      if (state == 2) {
        timer.cancel();
        completer.complete(null);
      } else if (state == 3) {
        timer.cancel();
        completer.complete(PlmBridge.loadErrorString());
      }
    });

    return completer.future;
  }

  /// Starts a chat generation. History is sent as full message list; the
  /// bridge applies the model's own chat template.
  LinuxGeneration generateChat({
    required List<ChatMessage> messages,
    String? template,
    required int maxTokens,
    required double temperature,
    required double topP,
    required int topK,
    required double minP,
    required double repeatPenalty,
    required int repeatLastN,
  }) {
    final n = messages.length;
    final rolesPtr = ffi.calloc<Pointer<ffi.Utf8>>(n);
    final contentsPtr = ffi.calloc<Pointer<ffi.Utf8>>(n);
    final roleNative = <Pointer<ffi.Utf8>>[];
    final contentNative = <Pointer<ffi.Utf8>>[];
    for (var i = 0; i < n; i++) {
      final role = messages[i].role;
      final content = messages[i].content;
      final r = role.toNativeUtf8();
      final c = content.toNativeUtf8();
      roleNative.add(r);
      contentNative.add(c);
      rolesPtr[i] = r;
      contentsPtr[i] = c;
    }

    final id = PlmBridge.genStart(
      rolesPtr,
      contentsPtr,
      n,
      temperature,
      topP,
      topK,
      minP,
      repeatPenalty,
      repeatLastN,
      maxTokens,
    );

    for (final p in roleNative) {
      ffi.calloc.free(p);
    }
    for (final p in contentNative) {
      ffi.calloc.free(p);
    }
    ffi.calloc.free(rolesPtr);
    ffi.calloc.free(contentsPtr);

    if (id <= 0) throw StateError(PlmBridge.lastErrorString());
    return LinuxGeneration._(id);
  }

  /// Starts a tool-capable generation from a full OpenAI-format message list
  /// (including assistant tool_calls and tool results). [tools] is the OpenAI
  /// tools array; when null or empty no schema is offered.
  ///
  /// Only parsed message content is streamed, never tool-call syntax.
  /// A [jsonSchema] forces the answer into that form. Message content may be
  /// a list of OpenAI text and image_url parts when vision is loaded.
  /// [localFiles] lets file:// images be read; never set it for messages that
  /// came from another program or device.
  /// The calls are in [LinuxGeneration.toolCallsJson] once the stream closed.
  LinuxGeneration generateChatJson({
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    String toolChoice = 'auto',
    Map<String, dynamic>? jsonSchema,
    bool localFiles = false,
    required int maxTokens,
    required double temperature,
    required double topP,
    required int topK,
    required double minP,
    required double repeatPenalty,
    required int repeatLastN,
    int seed = -1,
  }) {
    final request = jsonEncode({
      'messages': messages,
      'tools': tools,
      'tool_choice': toolChoice,
      // A schema wants the answer itself, not a reasoning phase before it.
      if (jsonSchema != null) ...{
        'json_schema': jsonSchema,
        'enable_thinking': false,
      },
      if (localFiles) 'local_files': true,
    }).toNativeUtf8();
    final int id;
    try {
      id = PlmBridge.genJsonStart!(request, temperature, topP, topK, minP,
          repeatPenalty, repeatLastN, maxTokens, seed);
    } finally {
      ffi.calloc.free(request);
    }
    if (id <= 0) throw StateError(PlmBridge.lastErrorString());
    return LinuxGeneration._(id, tools: true);
  }

  Future<void> resetConversation() async {
    if (_freeing != null) return;
    // Drops the cached prefixes of finished chats.
    PlmBridge.resetConversationNative?.call();
  }

  Future<ContextInfo?> getContextInfo() async {
    try {
      if (!isModelLoaded) return null;
      return ContextInfo(
        tokensUsed: PlmBridge.tokensUsed(),
        contextSize: PlmBridge.contextSize(),
        usagePercentage:
            PlmBridge.tokensUsed() * 100.0 / PlmBridge.contextSize(),
      );
    } catch (_) {
      return null;
    }
  }

  /// GPU probe — the CPU build has no GPU backend, so report none and let
  /// the app fall back to CPU inference.
  Future<GpuInfo> detectGpu() async {
    final names = gpuNames;
    final totalMemory = gpuTotalMemoryBytes;
    return GpuInfo(
      vulkanSupported: names.isNotEmpty,
      gpuName: names.join(' + '),
      vulkanApiVersion: names.isEmpty ? -1 : 1,
      deviceLocalMemoryBytes: totalMemory,
      freeRamBytes: _freeRamBytes(),
      recommendedGpuLayers: names.isEmpty ? 0 : 999999,
    );
  }

  static int get totalGpuMemoryBytes => gpuTotalMemoryBytes;

  /// Reported memory of every integrated GPU. An iGPU has no VRAM of its
  /// own — its "total" is a pool it can borrow from system RAM, so the CPU's
  /// share is what remains after subtracting it.
  static int get integratedGpuTotalMemoryBytes {
    try {
      final integrated = gpuIntegrated;
      var total = 0;
      for (var i = 0; i < PlmBridge.gpuCount(); i++) {
        if (i < integrated.length && integrated[i]) {
          total += PlmBridge.gpuTotalMemory(i);
        }
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// Free physical RAM on Linux and Windows.
  static int get freeRamBytes => _freeRamBytes();

  /// Total physical RAM on Linux and Windows, 0 when it can't be read.
  static int get totalRamBytes =>
      Platform.isWindows ? _windowsTotalRamBytes() : _totalRamBytes();

  static int _totalRamBytes() {
    try {
      final meminfo = File('/proc/meminfo').readAsStringSync();
      for (final line in meminfo.split('\n')) {
        if (line.startsWith('MemTotal:')) {
          final kb = int.parse(line.replaceAll(RegExp('[^0-9]'), ''));
          return kb * 1024;
        }
      }
    } catch (_) {}
    return 0;
  }

  static int _freeRamBytes() {
    try {
      if (Platform.isWindows) return _windowsAvailableRamBytes();
      final meminfo = File('/proc/meminfo').readAsStringSync();
      for (final line in meminfo.split('\n')) {
        if (line.startsWith('MemAvailable:')) {
          final kb = int.parse(line.replaceAll(RegExp('[^0-9]'), ''));
          return kb * 1024;
        }
      }
    } catch (_) {}
    return 0;
  }

  /// Windows: GlobalMemoryStatusEx over the kernel32 FFI.
  static int _windowsAvailableRamBytes() {
    final kernel32 = DynamicLibrary.open('kernel32.dll');

    final memoryStatus = ffi.calloc<Uint8>(64);
    final view = memoryStatus.cast<_MemoryStatusEx>();
    view.ref.dwLength = 64;

    final globalMemoryStatusEx = kernel32.lookupFunction<
        Int32 Function(Pointer<_MemoryStatusEx>),
        int Function(Pointer<_MemoryStatusEx>)>('GlobalMemoryStatusEx');
    if (globalMemoryStatusEx(view) == 0) {
      ffi.calloc.free(memoryStatus);
      return 0;
    }
    final avail = view.ref.ullAvailPhys;
    ffi.calloc.free(memoryStatus);
    return avail;
  }

  /// Windows: total physical RAM, 0 when it can't be read.
  static int _windowsTotalRamBytes() {
    final kernel32 = DynamicLibrary.open('kernel32.dll');

    final memoryStatus = ffi.calloc<Uint8>(64);
    final view = memoryStatus.cast<_MemoryStatusEx>();
    view.ref.dwLength = 64;

    final globalMemoryStatusEx = kernel32.lookupFunction<
        Int32 Function(Pointer<_MemoryStatusEx>),
        int Function(Pointer<_MemoryStatusEx>)>('GlobalMemoryStatusEx');
    if (globalMemoryStatusEx(view) == 0) {
      ffi.calloc.free(memoryStatus);
      return 0;
    }
    final total = view.ref.ullTotalPhys;
    ffi.calloc.free(memoryStatus);
    return total;
  }

  Future<void> dispose() async {
    _loadTimer?.cancel();
    _loadTimer = null;
    final loading = _loading;
    _loading = null;
    try {
      // Freeing waits for the engine's current step, which can take many
      // seconds, so it must not run on the UI isolate.
      await settled();
      final done = Completer<void>();
      _freeing = done.future;
      try {
        PlmBridge.stop(); // also ends a load that is still running
        await _freeAside(bridgeLibraryPath);
      } finally {
        _freeing = null;
        done.complete();
      }
    } catch (_) {}
    if (loading != null && !loading.isCompleted) {
      loading.complete('The load was cancelled.');
    }
  }

  static Future<void> _freeAside(String library) => Isolate.run(() {
        bridgeLibraryPath = library;
        PlmBridge.free();
      });
}

/// MEMORYSTATUS layout (GlobalMemoryStatusEx, kernel32).
base class _MemoryStatusEx extends Struct {
  @Uint32()
  external int dwLength;
  @Uint32()
  external int dwMemoryLoad;
  @Uint64()
  external int ullTotalPhys;
  @Uint64()
  external int ullAvailPhys;
  @Uint64()
  external int ullTotalPageFile;
  @Uint64()
  external int ullAvailPageFile;
  @Uint64()
  external int ullTotalVirtual;
  @Uint64()
  external int ullAvailVirtual;
  @Uint64()
  external int ullAvailExtendedVirtual;
}
