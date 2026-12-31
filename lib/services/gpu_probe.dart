import 'dart:io' show Directory, File, Platform;
import 'dart:math' show log, max, ln2;

import 'package:get/get.dart';
import 'package:llama_flutter_android/llama_flutter_android.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'hive_service.dart';

/// What a phone should run a GGUF model on.
typedef EngineChoice = ({int gpuLayers, int threads});

/// Finds out once whether a phone's GPU or CPU answers faster, and with how
/// many threads. Phone GPUs with Vulkan are often slower than the CPU: a
/// Pixel 8 Pro reads prompts at about 12 tokens/s on its Mali GPU.
///
/// The result is kept per GPU, quantization, model size and app version.
/// "CPU" is written before the GPU is tried, so a driver that kills the app
/// is not tried again.
class GpuProbe {
  static const _storageKey = 'gguf_engine_choice';
  static const _maxEntries = 20;

  /// Call this before a regular load, with no model loaded. It loads and
  /// unloads the model itself when there is no result yet (some 10-40 s,
  /// once) and leaves [controller] ready for the regular load.
  ///
  /// [gpuLayers] is 0 when the GPU can't be used. [fixedThreads] is a thread
  /// count that must be kept (user setting), or 0 to choose one here.
  static Future<EngineChoice> choose({
    required LlamaController controller,
    required String modelPath,
    required String gpuName,
    required int gpuLayers,
    int fixedThreads = 0,
    void Function()? onProbe,
    bool Function()? isCancelled,
    int? allCores,
    int? bigCores,
    int? modelBytes,
    String? appVersion,
    Map<Object?, Object?>? Function()? read,
    Future<void> Function(Map<String, String>)? write,
    bool? supported,
  }) async {
    final all = allCores ?? Platform.numberOfProcessors;
    final fallback =
        (gpuLayers: gpuLayers, threads: fixedThreads > 0 ? fixedThreads : all);
    if (!(supported ?? Platform.isAndroid)) return fallback;

    final big = (bigCores ?? countBigCores()).clamp(1, all);
    final candidates =
        fixedThreads > 0 ? {fixedThreads} : {if (big > 1) big, all};
    if (gpuLayers <= 0 && candidates.length == 1) {
      return (gpuLayers: 0, threads: candidates.single);
    }

    read ??= () => Get.find<HiveService>().getSetting<Map>(_storageKey);
    write ??= (v) => Get.find<HiveService>().setSetting(_storageKey, v);
    var gpuTried = false;
    try {
      final key = [
        gpuLayers > 0 ? gpuName : 'no-gpu',
        quantizationOf(modelPath),
        sizeClass(modelBytes ?? await File(modelPath).length()),
        't$fixedThreads',
        appVersion ?? await _appVersion(),
      ].join('|');
      final known = {
        for (final e in (read() ?? const {}).entries) '${e.key}': '${e.value}',
      };
      final saved = _decode(known[key], gpuLayers);
      if (saved != null) return saved;

      Future<void> save(EngineChoice choice) {
        known.remove(key); // newest last
        while (known.length >= _maxEntries) {
          known.remove(known.keys.first);
        }
        known[key] = '${choice.gpuLayers > 0 ? 'gpu' : 'cpu'}:${choice.threads}';
        return write!(Map.of(known));
      }

      bool cancelled() => isCancelled?.call() ?? false;
      onProbe?.call();

      // CPU first: it can't crash, and its result is the fallback.
      var best = double.infinity;
      var threads = candidates.first;
      await _load(controller, modelPath, 0, threads);
      try {
        for (final n in candidates) {
          if (cancelled()) return fallback;
          final secs = secondsPerTurn(await controller.bench(n));
          print('[GpuProbe] CPU, $n threads: ${secs.toStringAsFixed(1)} s per turn');
          if (secs < best) {
            best = secs;
            threads = n;
          }
        }
      } finally {
        await controller.unload();
      }
      var choice = (gpuLayers: 0, threads: threads);
      if (cancelled()) return fallback;
      await save(choice);
      if (gpuLayers <= 0) return choice;

      gpuTried = true;
      try {
        await _load(controller, modelPath, gpuLayers, threads);
        final secs = secondsPerTurn(await controller.bench(threads));
        print('[GpuProbe] $gpuName: ${secs.toStringAsFixed(1)} s per turn');
        if (secs < best) {
          choice = (gpuLayers: gpuLayers, threads: threads);
          await save(choice);
        }
      } catch (e) {
        print('[GpuProbe] GPU failed, staying on the CPU: $e');
      } finally {
        await controller.unload();
      }
      return choice;
    } catch (e) {
      // The regular load reports real problems with the file.
      print('[GpuProbe] No result: $e');
      return gpuTried ? (gpuLayers: 0, threads: fallback.threads) : fallback;
    }
  }

  static Future<void> _load(
          LlamaController c, String path, int layers, int threads) =>
      // Small context: only speed matters, and memory may be tight.
      c.loadModel(
        modelPath: path,
        threads: threads,
        contextSize: 512,
        gpuLayers: layers,
      );

  static EngineChoice? _decode(String? value, int gpuLayers) {
    final parts = value?.split(':');
    if (parts == null || parts.length != 2) return null;
    final threads = int.tryParse(parts[1]);
    if (threads == null || threads < 1) return null;
    return (gpuLayers: parts[0] == 'gpu' ? gpuLayers : 0, threads: threads);
  }

  /// Time for a usual turn: 700 prompt tokens, 200 tokens of answer.
  static double secondsPerTurn(({double prompt, double generate}) speed) =>
      700 / speed.prompt + 200 / speed.generate;

  static String quantizationOf(String path) =>
      RegExp(r'(?:^|[-_.])((?:i?q\d+(?:_[a-z0-9]+)*)|(?:bf|f)(?:16|32))(?=[-.]|$)')
          .allMatches(path.split('/').last.toLowerCase())
          .lastOrNull
          ?.group(1) ??
      'unknown';

  /// Doubling steps: up to 1 GB, 2 GB, 4 GB, ...
  static int sizeClass(int bytes) =>
      1 << max(0, (log(bytes / (1 << 30)) / ln2).ceil());

  /// Cores faster than the slowest kind (Tensor G3: 1 + 4 of 9). Threads on
  /// the small cores make the big ones wait. All cores if they are equal or
  /// their speed is unreadable.
  static int countBigCores([String root = '/sys/devices/system/cpu']) {
    try {
      final speeds = [
        for (final dir in Directory(root).listSync())
          if (RegExp(r'/cpu\d+$').hasMatch(dir.path))
            int.parse(File('${dir.path}/cpufreq/cpuinfo_max_freq')
                .readAsStringSync()
                .trim()),
      ];
      final slowest = speeds.reduce((a, b) => a < b ? a : b);
      final big = speeds.where((s) => s > slowest).length;
      return big > 0 ? big : speeds.length;
    } catch (_) {
      return Platform.numberOfProcessors;
    }
  }

  static Future<String> _appVersion() async {
    final info = await PackageInfo.fromPlatform();
    return '${info.version}+${info.buildNumber}';
  }
}
