import 'package:get/get.dart';

import '../../system_ai_service.dart';
import '../runtime_engine.dart';

/// Runtime entry for the platform's built-in foundation model:
/// Gemini Nano on Android, Apple Intelligence on iPadOS/iOS.
class SystemAiEngine extends RuntimeEngine {
  int inputTokens = 0;
  int outputTokens = 0;
  double lastSpeed = 0;
  DateTime? lastActivityAt;

  SystemAiService? get _service =>
      Get.isRegistered<SystemAiService>() ? Get.find<SystemAiService>() : null;

  @override
  String get id => 'system_ai';

  /// Display name of the built-in model: Gemini on Android, Apple
  /// Intelligence on iPadOS/iOS.
  @override
  String get name {
    final service = _service;
    if (service == null) return 'System AI';
    final platformName = service.platformEngineName;
    return platformName == 'Gemini Nano' ? 'Gemini' : platformName;
  }

  @override
  List<String> get platforms => const ['android', 'ios'];

  @override
  RuntimeType get type => RuntimeType.text;

  @override
  String get version => 'Gemini Nano / Apple Intelligence';

  @override
  Future<RuntimeAvailability> checkAvailability() async {
    final service = _service;
    if (service == null) {
      return const RuntimeAvailability.unavailable(
          'System AI is not available in this build.');
    }
    if (!service.isSupportedPlatform) {
      return const RuntimeAvailability.unavailable(
          'System AI only works on Android, iPadOS and iOS.');
    }
    final availability = await service.refreshAvailability();
    return availability.available
        ? const RuntimeAvailability.available()
        : RuntimeAvailability.unavailable(availability.label);
  }

  @override
  Future<BenchmarkResult> benchmark(
      {required String prompt, int maxTokens = 64}) async {
    final service = _service;
    if (service == null) {
      return BenchmarkResult(
          success: false, error: 'System AI is not available in this build.');
    }
    final stopwatch = Stopwatch()..start();
    final text = await service.generate(prompt: prompt, maxTokens: maxTokens);
    stopwatch.stop();
    final latencyMs = stopwatch.elapsedMilliseconds.toDouble();
    if (text.startsWith('ERROR:')) {
      return BenchmarkResult(success: false, error: text);
    }
    inputTokens = (prompt.length / 4).ceil();
    outputTokens = ((text.length / 4).ceil()).clamp(1, 100000).toInt();
    lastSpeed = latencyMs > 0 ? outputTokens / (latencyMs / 1000.0) : 0;
    lastActivityAt = DateTime.now();
    return BenchmarkResult(
      success: true,
      inputTokens: inputTokens,
      outputTokens: outputTokens,
      latencyMs: latencyMs,
      tokensPerSecond: lastSpeed,
      at: lastActivityAt!,
    );
  }

  @override
  Future<TrafficStats> getTraffic() async {
    return TrafficStats(
      bytesReceived: outputTokens * 4,
      bytesSent: inputTokens * 4,
      liveSendBps: lastSpeed,
      liveRecvBps: lastSpeed,
      lastActivityAt: lastActivityAt,
    );
  }

  @override
  Future<List<CrashHost>> getCrashedHosts() async => const [];
}
