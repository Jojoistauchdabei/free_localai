import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'engine_turn_status.dart';
import 'cluster_service.dart' show LocalGpuDevice;

/// Where the engine may run, taken from the hardware selection. The engine
/// itself always takes the first dedicated card it sees, so the others are
/// hidden from its process.
class LocalMaxxerHardware {
  /// The card to use, null for CPU only.
  final LocalGpuDevice? gpu;
  final List<String> environment;
  const LocalMaxxerHardware._(this.gpu, this.environment);

  static const _mesa = '/usr/share/vulkan/icd.d/radeon_icd.json';
  static const _nvidia = '/usr/share/vulkan/icd.d/nvidia_icd.json';

  /// Reads "vendor:device" of a card, e.g. "1002:731f".
  static Future<String> readVulkanId(String pciId,
      {String pci = '/sys/bus/pci/devices'}) async {
    Future<String> read(String name) async =>
        (await File('$pci/$pciId/$name').readAsString())
            .trim()
            .replaceFirst('0x', '');
    return '${await read('vendor')}:${await read('device')}';
  }

  /// The engine drives one card: the selected one with the most memory.
  /// Throws when the selection cannot be honoured, never uses another card.
  static Future<LocalMaxxerHardware> resolve(List<LocalGpuDevice> devices,
      {Future<String> Function(String pciId) vulkanId = readVulkanId}) async {
    // Detection found nothing to choose from: the profile's default card.
    if (devices.isEmpty) {
      return const LocalMaxxerHardware._(null, ['VK_DRIVER_FILES=$_mesa']);
    }
    final selected = devices.where((d) => d.selected).toList();
    if (selected.isEmpty) {
      return const LocalMaxxerHardware._(null, ['LMX_CPU=1']);
    }
    final cards = selected.where((d) => !d.isIntegrated).toList()
      ..sort((a, b) => b.totalMemoryBytes.compareTo(a.totalMemoryBytes));
    if (cards.isEmpty) {
      throw Exception('$errorPrefix cannot use integrated graphics. Turn on '
          'a dedicated graphics card in Settings > Hardware.');
    }
    final gpu = cards.first;
    final String id;
    try {
      id = await vulkanId(gpu.pciId);
      for (final other in devices) {
        if (other.selected || other.isIntegrated) continue;
        if (await vulkanId(other.pciId) == id) throw StateError('same model');
      }
    } catch (_) {
      throw Exception('$errorPrefix cannot tell ${gpu.name} apart from the '
          'cards that are turned off, so it was not started.');
    }
    return LocalMaxxerHardware._(gpu, [
      'MESA_VK_DEVICE_SELECT=$id!',
      if (id.startsWith('1002:')) 'VK_DRIVER_FILES=$_mesa',
      if (id.startsWith('10de:')) 'VK_DRIVER_FILES=$_nvidia',
    ]);
  }

  bool get cpuOnly => environment.contains('LMX_CPU=1');

  /// Start of messages about the selection, which the UI shows as they are.
  static const errorPrefix = 'LocalMaxxer Turbo';
}

/// LocalMaxxer v0.3.0, text only. Never send agent or tool configuration.
class LocalMaxxerEngine {
  static const profiles = {
    'DeepSeek-V4.1-Flash-1214-Cloudroom-128G-IQ1_S.gguf': 'lean',
    'Qwen4-35B-A3B-Merged-IQ2_XXS.gguf': 'Merged-IQ2_XXS',
    'Qwen4-35B-A3B-Cloudroom-8bit.gguf': 'Cloudroom-8bit',
  };
  final Process _process;
  final String model;
  final int context;
  late final StreamIterator<Map<String, dynamic>> _events;
  String? _active;
  int used = 0;

  /// Why the engine left the graphics card out and runs on the CPU, if so.
  String? gpuOff;
  int _seq = 0;
  bool _closed = false;
  bool _stopping = false;
  bool _exited = false;
  int _stops = 0;

  /// The process is gone or was given up. Only a new engine can answer.
  bool get isDead => _closed || _exited;
  String _phase = 'waiting for engine';

  /// Longest wait for a sign of life. Long prompts take minutes to read but
  /// report progress, so the total time says nothing about a stuck engine.
  Duration stallLimit = const Duration(minutes: 5);
  final _idle = Stopwatch();

  /// The latest turn. After a stop it still runs until the engine confirms.
  Future<void> _turn = Future.value();

  /// Display only; nothing here depends on it.
  final EngineTurnStatus _status;

  LocalMaxxerEngine.fromProcess(this._process, this.model, this.context,
      {EngineTurnStatus? status})
      : _status = status ?? EngineTurnStatus.current {
    _events = StreamIterator(frames(_process.stdout));
    unawaited(_process.stderr.drain<void>());
    unawaited(_process.exitCode.then((_) => _exited = true));
  }

  static Stream<Map<String, dynamic>> frames(Stream<List<int>> input) async* {
    final header = ByteData(4);
    int h = 0, used = 0;
    Uint8List? payload;
    await for (final bytes in input) {
      int i = 0;
      while (i < bytes.length) {
        if (payload == null) {
          header.setUint8(h++, bytes[i++]);
          if (h < 4) continue;
          final n = header.getUint32(0, Endian.little);
          if (n == 0 || n > 16 * 1024 * 1024) {
            throw const FormatException('Invalid LocalMaxxer frame');
          }
          payload = Uint8List(n);
          h = 0;
          used = 0;
        }
        final count = (bytes.length - i).clamp(0, payload.length - used);
        payload.setRange(used, used + count, bytes, i);
        i += count;
        used += count;
        if (used == payload.length) {
          yield jsonDecode(utf8.decode(payload)) as Map<String, dynamic>;
          payload = null;
        }
      }
    }
    if (h != 0 || payload != null) {
      throw const FormatException('Incomplete LocalMaxxer frame');
    }
  }

  /// Start of the message for a load refused for lack of free VRAM. The UI
  /// looks for it to show the message itself instead of generic tips.
  static const vramErrorPrefix = 'Not enough free graphics memory';

  /// The engine's own refusal names neither the limit nor what is free.
  static bool isVramRefusal(String engineMessage) =>
      engineMessage.contains('graphics card with') &&
      engineMessage.contains('free memory');

  static String vramMessage(({int free, int total})? vram) {
    String gb(int bytes) => (bytes / (1 << 30)).toStringAsFixed(1);
    final now = vram == null
        ? ''
        : ' Only ${gb(vram.free)} of ${gb(vram.total)} GB are free right now.';
    // 5.5 GB is LEAST_VRAM in the engine build this profile ships with.
    return '$vramErrorPrefix: DeepSeek V4.1 Flash needs at least 5.5 GB.$now '
        'Close other apps that use the graphics card, such as dictation '
        'tools, games or browsers, then load the model again.';
  }

  /// Free and total VRAM of the card at [pciId], or of the largest AMD card.
  static Future<({int free, int total})?> readVram(
      {String drm = '/sys/class/drm', String? pciId}) async {
    ({int free, int total})? best;
    try {
      await for (final card in Directory(drm).list()) {
        if (!RegExp(r'/card\d+$').hasMatch(card.path)) continue;
        try {
          if (pciId != null &&
              !(await Directory('${card.path}/device').resolveSymbolicLinks())
                  .endsWith('/$pciId')) {
            continue;
          }
          Future<int> read(String name) async => int.parse(
              (await File('${card.path}/device/$name').readAsString()).trim());
          final total = await read('mem_info_vram_total');
          final used = await read('mem_info_vram_used');
          if (best == null || total > best.total) {
            best = (free: total - used, total: total);
          }
        } catch (_) {} // Not an AMD card.
      }
    } catch (_) {}
    return best;
  }

  /// Loading reports no progress and takes minutes when other programs keep
  /// the drive busy (164 s measured, 26 s when idle).
  static const loadLimit = Duration(minutes: 10);

  /// Whether the app was started with the Turbo profile.
  static bool get profileActive =>
      Platform.isLinux &&
      (Platform.environment['PLM_LMX_ROOT'] ?? '').isNotEmpty;

  /// Whether this model runs on LocalMaxxer in this app profile.
  static bool handles(String path) =>
      profileActive &&
      profiles.containsKey(File(path).uri.pathSegments.last);

  static Future<LocalMaxxerEngine?> open(
      String path, String? shard, int context,
      {LocalMaxxerHardware? hardware}) async {
    final root = Platform.environment['PLM_LMX_ROOT'];
    final name = File(path).uri.pathSegments.last;
    final profile = profiles[name];
    if (!Platform.isLinux || root == null || root.isEmpty || profile == null) {
      return null;
    }
    final deep = profile == 'lean';
    final model = deep ? 'deepseek-v4.1-flash' : 'qwen4-35b-a3b';
    final dir = '$root/$profile/$model';
    final target =
        deep ? 'DeepSeek-V4.1-Flash-1214-Cloudroom-00001-of-00002.gguf' : name;
    if (!await FileSystemEntity.identical(
        await File(path).resolveSymbolicLinks(),
        await File('$dir/$target').resolveSymbolicLinks())) {
      throw StateError('LocalMaxxer model mismatch');
    }
    if (deep &&
        (shard == null ||
            !await FileSystemEntity.identical(
                await File(shard).resolveSymbolicLinks(),
                await File('$dir/${target.replaceFirst('00001', '00002')}')
                    .resolveSymbolicLinks()))) {
      throw StateError('Engram mismatch');
    }
    hardware ??= await LocalMaxxerHardware.resolve(const []);
    if (deep && hardware.cpuOnly) {
      throw Exception('${LocalMaxxerHardware.errorPrefix} needs a graphics '
          'card for DeepSeek V4.1 Flash. Turn one on in Settings > Hardware.');
    }
    final p = await Process.start('/usr/bin/systemd-run', [
      '--user',
      '--scope',
      '--quiet',
      '-p',
      'MemoryMax=30G',
      '-p',
      'MemorySwapMax=256M',
      '/usr/bin/env',
      'LMX_MODELS=$root/$profile',
      if (deep) 'PLM_LMX_HOST_KV=1',
      'HOME=$root/sandbox',
      ...hardware.environment,
      '$root/engine/target/release/lmx-engine',
      'serve',
      '--parent-pid',
      '$pid'
    ]);
    final engine = LocalMaxxerEngine.fromProcess(
        p, model, context.clamp(2048, deep ? 262144 : 4096));
    try {
      await engine
          ._request('load', {}, null)
          .timeout(loadLimit);
      return engine;
    } catch (e) {
      print('[LocalMaxxer] load failed: $e');
      await engine.close();
      if (deep && e is StateError && isVramRefusal(e.message)) {
        throw Exception(
            vramMessage(await readVram(pciId: hardware.gpu?.pciId)));
      }
      rethrow;
    }
  }

  Future<void> _writes = Future.value();

  /// Writes one frame at a time. Writing during another frame's flush throws,
  /// which used to lose cancel requests and leave the engine busy.
  Future<void> _send(Map<String, dynamic> message) {
    final frame = _frame(message);
    final write = _writes.then((_) async {
      _process.stdin.add(frame);
      await _process.stdin.flush();
    });
    _writes = write.then<void>((_) {}, onError: (Object _) {});
    return write;
  }

  static Uint8List _frame(Map<String, dynamic> message) {
    final body = utf8.encode(jsonEncode(message));
    if (body.length > 16 * 1024 * 1024) throw ArgumentError('Prompt too large');
    return (BytesBuilder(copy: false)
          ..add((ByteData(4)..setUint32(0, body.length, Endian.little))
              .buffer
              .asUint8List())
          ..add(body))
        .takeBytes();
  }

  Future<String> _request(String type, Map<String, dynamic> fields,
      void Function(String)? emit) async {
    if (_active != null || _closed) throw StateError('LocalMaxxer unavailable');
    _stopping = false;
    final id = _active = (++_seq).toString();
    final text = StringBuffer();
    var emitted = '';
    _phase = 'waiting for engine or tokenization';
    String? budgetError;
    if (type == 'generate') _status.begin();
    final elapsed = Stopwatch()..start();
    try {
      await _send({
        'type': type,
        'id': id,
        'model': model,
        'context': context,
        'turbo': true,
        ...fields
      });
      while (await _events.moveNext()) {
        final e = _events.current;
        if (e['id'] != id) continue;
        _idle.reset();
        if (e['type'] == 'error') throw StateError(e['message'].toString());
        if (type == 'load' && e['type'] == 'model_state') {
          if (e['loaded'] != true || e['model'] != model) {
            throw StateError('LocalMaxxer load failed');
          }
          if (e['context'] != context) {
            throw StateError(
                'Requested $context tokens, received ${e['context']}');
          }
          gpuOff = e['gpu_off'] as String?;
          print('[LocalMaxxer] $model loaded with $context tokens'
              '${gpuOff == null ? '' : ', CPU only: $gpuOff'}');
          return '';
        }
        if (e['type'] == 'gen_start') {
          final prompt = e['prompt_tokens'] as int;
          final cached = e['prefilled_tokens'] as int;
          final output = fields['max_tokens'] as int;
          _phase = 'prefill $cached/$prompt';
          _status.progress(cached, prompt);
          print(
              '[LocalMaxxer] prompt=$prompt reused=$cached outputLimit=$output '
              'startMs=${elapsed.elapsedMilliseconds}');
          // DeepSeek deep_turn reserves eight positions with fold disabled.
          if (model == 'deepseek-v4.1-flash' && prompt + output + 8 > context) {
            budgetError = 'Context overflow: $prompt input + $output output '
                '+ 8 reserved exceeds $context. Reduce prompt or max_tokens.';
            await stop();
          }
        }
        if (e['type'] == 'gen_progress') {
          _phase = 'prefill ${e['read']}/${e['total']}';
          _status.progress(e['read'], e['total']);
        }
        if (e['type'] == 'tokens') {
          _phase = 'decoding';
          _status.answering();
        }
        if (!_stopping && e['type'] == 'tokens' && e['think'] != true) {
          // Turbo revises itself: "redo" replaces everything written so far.
          if (e['redo'] == true) text.clear();
          text.write(e['text'] as String);
          // Emitted text cannot be taken back. After a revision that differs,
          // stay silent until the reply continues what was already emitted.
          final whole = text.toString();
          if (whole.length > emitted.length && whole.startsWith(emitted)) {
            emit?.call(whole.substring(emitted.length));
            emitted = whole;
          }
        }
        if (e['type'] == 'done') {
          if (budgetError != null) throw StateError(budgetError);
          _status.end(stopped: _stopping);
          if (e['stats']?['context_full'] == true) {
            throw StateError(
                'LocalMaxxer context full. Reduce prompt or max_tokens.');
          }
          used = e['stats']?['context_used'] as int? ?? 0;
          print(
              '[LocalMaxxer] ${e['stats']?['tokens']} tokens, ${e['stats']?['tok_s']} t/s, ttftMs=${e['stats']?['ttft_ms']}');
          return text.toString();
        }
      }
      throw StateError('LocalMaxxer exited unexpectedly');
    } finally {
      _active = null;
      if (type == 'generate') _status.end();
    }
  }

  Future<String> generate(List<Map<String, String>> messages, int limit,
      void Function(String)? emit) async {
    // A cancelled turn ends only after the engine's current step. Callers see
    // the model as free before that, so wait instead of refusing them.
    final stops = _stops;
    while (_active != null && _stopping && !_closed) {
      await _turn.timeout(const Duration(seconds: 60));
    }
    if (stops != _stops) throw StateError('Interrupted');
    if (_active != null || _closed) throw StateError('LocalMaxxer unavailable');
    _idle
      ..reset()
      ..start();
    final pending = _request(
        'generate',
        {
          'messages': messages,
          'max_tokens': limit.clamp(1, context),
          'effort': 'off'
        },
        emit);
    _turn = pending.then<void>((_) {}, onError: (Object _) {});
    try {
      while (true) {
        final left = stallLimit - _idle.elapsed;
        try {
          return await pending.timeout(left.isNegative ? Duration.zero : left);
        } on TimeoutException {
          if (_idle.elapsed >= stallLimit) rethrow;
        }
      }
    } on TimeoutException {
      final phase = _phase;
      // Cancel this turn and drain its terminal frame before accepting another.
      try {
        await stop().timeout(const Duration(seconds: 2));
        await pending.timeout(const Duration(seconds: 10));
      } catch (_) {
        await close();
      }
      throw TimeoutException('LocalMaxxer made no progress for '
          '${stallLimit.inSeconds}s during $phase. '
          'Reduce prompt or output size.');
    }
  }

  Future<void> stop() async {
    _stops++; // Also reaches turns that still wait in generate().
    if (_closed || _active == null) return;
    _stopping = true;
    _status.stopping();
    await _send({'type': 'cancel', 'id': _active});
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _send({'type': 'shutdown'}).timeout(const Duration(seconds: 2));
      await _process.stdin.close();
    } catch (_) {}
    try {
      await _process.exitCode.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      _process.kill(ProcessSignal.sigkill);
    }
    await _events.cancel();
  }
}
