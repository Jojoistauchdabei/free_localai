import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';

import 'cluster_service.dart';
import 'gguf_metadata.dart';
import 'localmaxxer_engine.dart';
import 'tarkh_deepseek_backend.dart';

/// Controls the Tarkh (quanta_core) engine bundled into the Android app.
///
/// The native side runs quanta_core as a loopback OpenAI-compatible server
/// in a foreground service. The [TarkhEngine] runtime then talks to it like
/// to any other Tarkh host, so the same code path works for a server on this
/// device and for a server on another device in the LAN.
class TarkhLocalEngineService extends GetxService {
  static const MethodChannel _channel =
      MethodChannel('com.orailnoor.privatelm/tarkh_engine');

  @visibleForTesting
  static String? debugBinary;

  static String get _binary {
    if (debugBinary != null) return debugBinary!;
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
  TarkhDeepSeekBackend? _deep;
  LocalMaxxerEngine? _opening;
  int _epoch = 0;
  Timer? _monitor;

  static Future<bool> needsDeepSeekBackend(String path) async {
    if (defaultTargetPlatform != TargetPlatform.linux ||
        !path.toLowerCase().endsWith('.gguf') ||
        !await File(path).exists()) {
      return false;
    }
    final arch = await readGgufArchitecture(path);
    if (arch == 'qwen35') {
      throw UnsupportedError(
          'This Tarkh build cannot load Qwen3.5 GGUF. Choose llama.cpp.');
    }
    if (arch != 'deepseek41') return false;
    if (!await LocalMaxxerEngine.available(path)) {
      throw UnsupportedError(
          'DeepSeek V4.1 requires the LocalMaxxer profile and both matching shards.');
    }
    return true;
  }

  Future<int> _startDeepSeek(String path) async {
    await stop();
    final epoch = _epoch;
    final hardware = await LocalMaxxerHardware.resolve(
        Get.isRegistered<ClusterService>()
            ? Get.find<ClusterService>().localGpuDevices.toList()
            : const []);
    if (epoch != _epoch) throw StateError('Load cancelled');
    final backend = await TarkhDeepSeekBackend.open(path, hardware, (engine) {
      if (epoch != _epoch) {
        unawaited(engine.close());
      } else {
        _opening = engine;
      }
    }).whenComplete(() {
      if (epoch == _epoch) _opening = null;
    });
    if (epoch != _epoch) {
      await backend.close();
      throw StateError('Load cancelled');
    }
    _deep = backend;
    lastOutput.value = 'Tarkh compatibility mode · LocalMaxxer DeepSeek V4.1';
    lastError.value = '';
    running.value = true;
    port.value = backend.port;
    _monitor = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_deep == backend && backend.engine.isDead) {
        lastError.value = 'DeepSeek backend stopped';
        unawaited(stop());
        onExit?.call();
      }
    });
    return backend.port;
  }

  Future<int> _startLinux(
      String model, String? ple, String? draft, int threads) async {
    await stop();
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final number = socket.port;
    await socket.close();
    // Let the kernel end the engine when the app dies without cleaning up
    // (crash, kill). The signal follows the spawning thread, which on desktop
    // lives as long as the Flutter engine. setpriv execs, so the PID stays.
    const setpriv = '/usr/bin/setpriv';
    final guarded = File(setpriv).existsSync();
    final proc = await Process.start(guarded ? setpriv : _binary, [
      if (guarded) ...['--pdeathsig', 'KILL', '--', _binary],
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
      if (draft == null)
        '--no-spec'
      else ...[
        File(draft).uri.pathSegments.last.toLowerCase().contains('eagle3')
            ? '--eagle3'
            : '--dflash2',
        draft,
      ],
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
      lastError.value = 'Tarkh stopped (exit code $code)';
      _process = null;
      onExit?.call();
    }));
    running.value = true;
    lastError.value = '';
    port.value = number;
    return number;
  }

  /// Called when a running engine ends by itself, not after [stop].
  void Function()? onExit;

  @override
  void onInit() {
    super.onInit();
    if (defaultTargetPlatform != TargetPlatform.android || kIsWeb) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'exited' || !running.value) return;
      running.value = false;
      port.value = null;
      lastOutput.value = '${call.arguments ?? ''}';
      lastError.value = 'Tarkh stopped unexpectedly.';
      onExit?.call();
    });
    // The foreground service can outlive the previous Flutter session. This
    // session knows nothing about that engine, so free its memory.
    unawaited(stop());
  }

  final running = false.obs;
  final port = Rxn<int>();
  final lastOutput = ''.obs;
  final lastError = ''.obs;

  /// Starts quanta_core with [modelPath] and returns the actual port. The
  /// default port stays clear of the app's own API server (8080).
  Future<int?> start({
    required String modelPath,
    String? plePath,
    String? draftPath,
    int preferredPort = 18080,
    int? threads,
  }) async {
    if (!supported) return null;
    final threadCount = threads ?? recommendedThreads;
    if (modelPath.toLowerCase().contains('qwen4') &&
        modelPath.endsWith('.tarkh') &&
        (plePath == null || !File(plePath).existsSync())) {
      throw StateError('Import qwen4_ple.tarkh together with the model.');
    }
    if (defaultTargetPlatform == TargetPlatform.linux) {
      if (await needsDeepSeekBackend(modelPath)) {
        return _startDeepSeek(modelPath);
      }
      return _startLinux(modelPath, plePath, draftPath, threadCount);
    }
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
      lastError.value = 'The Tarkh engine is not included in this build.';
      running.value = false;
      port.value = null;
      return null;
    }
  }

  Future<void> stop() async {
    if (!supported) return;
    if (defaultTargetPlatform == TargetPlatform.linux) {
      _epoch++;
      _monitor?.cancel();
      _monitor = null;
      final deep = _deep;
      _deep = null;
      final opening = _opening;
      _opening = null;
      final proc = _process;
      _process = null;
      running.value = false;
      port.value = null;
      await opening?.close();
      await deep?.close();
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
