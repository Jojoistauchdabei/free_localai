import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:llama_flutter_android/llama_flutter_android.dart';
import 'package:privatelm/services/gpu_probe.dart';

typedef Speed = ({double prompt, double generate});

class FakeController implements LlamaController {
  FakeController(this.speedOf, {this.gpuLoadFails = false});

  final Speed Function(bool gpu, int threads) speedOf;
  final bool gpuLoadFails;
  final loads = <int>[];
  void Function()? onGpuLoad;
  int? _layers;

  bool get loaded => _layers != null;

  @override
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
    if (loaded) throw StateError('Model already loaded');
    loads.add(gpuLayers!);
    if (gpuLayers > 0) {
      onGpuLoad?.call();
      if (gpuLoadFails) throw Exception('out of memory');
    }
    _layers = gpuLayers;
    return null;
  }

  @override
  Future<Speed> bench(int threads) async => speedOf(_layers! > 0, threads);

  @override
  Future<void> unload() async => _layers = null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Map<String, String> store;
  setUp(() => store = {});

  Future<EngineChoice> choose(FakeController c,
          {int layers = 99, int fixed = 0, String version = '1'}) =>
      GpuProbe.choose(
        controller: c,
        modelPath: '/m/qwen2.5-1.5b-instruct-q4_k_m.gguf',
        gpuName: 'Mali-G715',
        gpuLayers: layers,
        fixedThreads: fixed,
        allCores: 9,
        bigCores: 5,
        modelBytes: 1100 << 20,
        appVersion: version,
        read: () => store,
        write: (v) async => store = v,
        supported: true,
      );

  // Pixel 8 Pro: slow GPU, small cores hold the CPU back.
  Speed pixel(bool gpu, int threads) => gpu
      ? (prompt: 12, generate: 6)
      : (prompt: threads == 5 ? 60 : 50, generate: threads == 5 ? 12 : 7);

  test('a slow GPU loses, the better thread count is kept and remembered',
      () async {
    final c = FakeController(pixel);
    expect(await choose(c), (gpuLayers: 0, threads: 5));
    expect(c.loads, [0, 99]);
    expect(c.loaded, isFalse);

    expect(await choose(c), (gpuLayers: 0, threads: 5));
    expect(c.loads, [0, 99], reason: 'measured only once');

    await choose(c, version: '2');
    expect(c.loads, [0, 99, 0, 99], reason: 'again after an app update');
  });

  test('a fast GPU wins', () async {
    final c = FakeController((gpu, threads) =>
        gpu ? (prompt: 400, generate: 25) : (prompt: 80, generate: 12));
    expect(await choose(c), (gpuLayers: 99, threads: 5));
    expect((await choose(c)).gpuLayers, 99);
    expect(c.loads, [0, 99]);
  });

  test('CPU is stored before the GPU is touched', () async {
    Map<String, String>? atGpuLoad;
    final c = FakeController(pixel)..onGpuLoad = () => atGpuLoad = Map.of(store);
    await choose(c);
    expect(atGpuLoad!.values, ['cpu:5']);
  });

  test('a GPU that fails to load is not tried again', () async {
    final c = FakeController(pixel, gpuLoadFails: true);
    expect(await choose(c), (gpuLayers: 0, threads: 5));
    expect(await choose(c), (gpuLayers: 0, threads: 5));
    expect(c.loads, [0, 99]);
  });

  test('a fixed thread count is kept and needs no test without a GPU',
      () async {
    final c = FakeController(pixel);
    expect(await choose(c, layers: 0, fixed: 1), (gpuLayers: 0, threads: 1));
    expect(c.loads, isEmpty);
    expect(await choose(c, fixed: 3), (gpuLayers: 0, threads: 3));
  });

  test('quantization, size class and big cores', () async {
    expect(GpuProbe.quantizationOf('/a/Qwen2.5-1.5B-Q4_K_M.gguf'), 'q4_k_m');
    expect(GpuProbe.quantizationOf('/a/gemma.f16.gguf'), 'f16');
    expect(GpuProbe.quantizationOf('/a/model.gguf'), 'unknown');
    expect(GpuProbe.sizeClass(300 << 20), 1);
    expect(GpuProbe.sizeClass(1100 << 20), 2);
    expect(GpuProbe.sizeClass(5 << 30), 8);

    final dir = await Directory.systemTemp.createTemp('cpu');
    addTearDown(() => dir.delete(recursive: true));
    const tensorG3 = [1704, 1704, 1704, 1704, 2367, 2367, 2367, 2367, 2914];
    for (final (i, mhz) in tensorG3.indexed) {
      final f = File('${dir.path}/cpu$i/cpufreq/cpuinfo_max_freq');
      await f.create(recursive: true);
      await f.writeAsString('${mhz}000\n');
    }
    await Directory('${dir.path}/cpufreq').create();
    expect(GpuProbe.countBigCores(dir.path), 5);
  });
}
