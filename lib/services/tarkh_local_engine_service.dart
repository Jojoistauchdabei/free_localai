import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';

/// Controls the Tarkh (quanta_core) engine bundled into the Android app.
///
/// The native side runs quanta_core as a loopback OpenAI-compatible server
/// in a foreground service. The [TarkhEngine] runtime then talks to it like
/// to any other Tarkh host, so the same code path works for a server on this
/// device and for a server on another device in the LAN.
class TarkhLocalEngineService extends GetxService {
  static const MethodChannel _channel =
      MethodChannel('com.orailnoor.privatelm/tarkh_engine');

  static String get _binary {
    const override = String.fromEnvironment('TARKH_TEST_CORE');
    if (kDebugMode && override.isNotEmpty) return override;
    return '${File(Platform.resolvedExecutable).parent.path}/quanta_core';
  }

  static bool get supported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          (defaultTargetPlatform == TargetPlatform.linux &&
              File(_binary).existsSync()));

  /// Android shares its CPU with the rest of the phone, so keep its default
  /// conservative. On Linux, use one worker per physical core and cap the
  /// default at 12 to avoid SMT oversubscription on larger hosts.
  static int get recommendedThreads {
    if (defaultTargetPlatform == TargetPlatform.android) return 4;
    return (Platform.numberOfProcessors ~/ 2).clamp(1, 12);
  }

  Process? _process;

  Future<int> _startLinux(String model, String? ple, int threads) async {
    await stop();
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final number = socket.port;
    await socket.close();
    final proc = await Process.start(_binary, [
      '--model',
      model,
      '--server',
      '--host',
      '127.0.0.1',
      '--port',
      '$number',
      '--threads',
      '$threads',
      if (ple != null) ...['--ple-file', ple],
      '--compute-mode',
      'cpu',
      '--no-spec',
      '--ctx',
      '4096',
    ], environment: {
      'LLAMA_API_KEY': '',
      'TARKH_NO_VK': '1'
    });
    _process = proc;
    lastOutput.value = '';
    for (final stream in [proc.stdout, proc.stderr]) {
      stream.transform(const Utf8Decoder(allowMalformed: true)).listen((chunk) {
        if (_process != proc) return;
        final log = lastOutput.value + chunk;
        lastOutput.value =
            log.length > 2000 ? log.substring(log.length - 2000) : log;
      });
    }
    unawaited(proc.exitCode.then((code) {
      if (_process != proc) return;
      running.value = false;
      port.value = null;
      lastError.value = 'Tarkh beendet (Code $code)';
      _process = null;
    }));
    running.value = true;
    lastError.value = '';
    port.value = number;
    return number;
  }

  final running = false.obs;
  final port = Rxn<int>();
  final lastOutput = ''.obs;
  final lastError = ''.obs;

  /// Starts quanta_core with [modelPath] and returns the actual port.
  Future<int?> start({
    required String modelPath,
    String? plePath,
    String? draftPath,
    int preferredPort = 8080,
    int? threads,
  }) async {
    if (!supported) return null;
    final threadCount = threads ?? recommendedThreads;
    if (modelPath.toLowerCase().contains('qwen4') &&
        modelPath.endsWith('.tarkh') &&
        (plePath == null || !File(plePath).existsSync())) {
      throw StateError(
          'Bitte qwen4_ple.tarkh zusammen mit dem Modell importieren.');
    }
    if (defaultTargetPlatform == TargetPlatform.linux)
      return _startLinux(modelPath, plePath, threadCount);
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>('start', {
        'modelPath': modelPath,
        'plePath': plePath,
        'draftPath': draftPath,
        'port': preferredPort,
        'threads': threadCount,
      });
      final actualPort = (result?['port'] as num?)?.toInt();
      port.value = actualPort;
      running.value = actualPort != null;
      lastError.value = '';
      return actualPort;
    } on PlatformException catch (e) {
      lastError.value = e.message ?? e.code;
      running.value = false;
      port.value = null;
      return null;
    } on MissingPluginException {
      lastError.value = 'Tarkh-Engine ist in diesem Build nicht enthalten.';
      running.value = false;
      port.value = null;
      return null;
    }
  }

  Future<void> stop() async {
    if (!supported) return;
    if (defaultTargetPlatform == TargetPlatform.linux) {
      final proc = _process;
      _process = null;
      running.value = false;
      port.value = null;
      if (proc != null) {
        proc.kill();
        await proc.exitCode.timeout(const Duration(seconds: 3), onTimeout: () {
          proc.kill(ProcessSignal.sigkill);
          return proc.exitCode;
        });
      }
      return;
    }
    try {
      await _channel.invokeMethod('stop');
    } on PlatformException catch (e) {
      lastError.value = e.message ?? e.code;
    } on MissingPluginException {
      // Kein natives Tarkh in diesem Build.
    }
    running.value = false;
    port.value = null;
  }

  Future<void> refresh() async {
    if (!supported || defaultTargetPlatform == TargetPlatform.linux) return;
    try {
      final status =
          await _channel.invokeMapMethod<String, dynamic>('status') ?? {};
      final active = status['running'] == true;
      running.value = active;
      port.value = active ? (status['port'] as num?)?.toInt() : null;
      lastOutput.value = '${status['output'] ?? ''}';
    } on PlatformException catch (e) {
      lastError.value = e.message ?? e.code;
    } on MissingPluginException {
      // Kein natives Tarkh in diesem Build.
    }
  }

  @override
  void onClose() {
    if (supported) {
      unawaited(stop());
    }
    super.onClose();
  }
}
