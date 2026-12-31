import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../core/platform_caps.dart';
import 'unkernel_frames.dart';

/// Boots Alpine via the unkernel CLI (`npx unkernel`) on a PTY.
///
/// The kernel runs in this process's child, not in a browser. Guest files
/// persist in the app support directory, and the host home directory is
/// mounted at `/host` inside the guest.
class UnkernelShell {
  UnkernelShell({
    required this.onOutput,
    required this.onStatus,
    required this.onExit,
    @visibleForTesting this.guestCommand,
  });

  /// Runs this instead of unkernel.
  final List<String>? guestCommand;

  final void Function(String data) onOutput;
  final void Function(String status) onStatus;
  final void Function(int? code) onExit;

  static const unsupportedMessage =
      'The shell runs on desktop (Linux, macOS, Windows), where Node can boot '
      'unkernel.';

  /// Whether this platform can boot the shell at all. iPad/iPhone and Android
  /// don't ship python3/npx and can't spawn a PTY child, so the Agent tab and
  /// its Shell segment are hidden there.
  static bool get isSupported =>
      PlatformCaps.canRunUnkernelShell(PlatformCaps.current);

  Process? _process;
  StreamSubscription<List<int>>? _stdoutSub;
  StreamSubscription<String>? _stderrSub;
  var _parser = UnkernelFrameParser();
  var _starting = false;
  var _generation = 0;
  int _cols = 80;
  int _rows = 24;

  // Command execution: the command runs between two printed markers. The
  // prompt text differs between guest images, so it only serves as a hint.
  static final RegExp _promptEnd = RegExp(
      r'(?:\x1b\[6n|[#$⇒][ \t]*(?:\x1b\[[0-9;]*m[ \t]*)*)$');
  static final RegExp _ansi =
      RegExp(r'\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[@-_])');
  static final RegExp _terminalReply = RegExp(r'^\x1b\[[?>]?[\d;]*[Rcnt]$');

  /// Longest output kept per command: its start plus its last part.
  static const _keepHead = 16000;
  static const _keepTail = 4000;

  Completer<String>? _command;
  Timer? _commandTimer;
  int _commandId = 0;
  var _head = StringBuffer();
  var _tail = '';
  var _outputLength = 0;
  var _started = false;
  var _pending = '';

  /// The end of the terminal output, to recognise the prompt.
  var _recent = '';
  var _prompt = Completer<void>();
  var _input = _Input.booting;
  late StringBuffer _decoded;
  late ByteConversionSink _decoder;

  bool get isRunning => _process != null;

  Future<void> start() async {
    if (_process != null || _starting) return;
    _starting = true;
    final generation = ++_generation;
    _finished = false;
    _parser = UnkernelFrameParser();
    _decoded = StringBuffer();
    // Keeps characters whole that are split between two reads.
    _decoder = const Utf8Decoder(allowMalformed: true)
        .startChunkedConversion(StringConversionSink.fromStringSink(_decoded));
    _recent = '';
    _input = _Input.booting;
    if (_prompt.isCompleted) _prompt = Completer<void>();
    onStatus('Booting');
    try {
      if (!isSupported) {
        throw StateError(unsupportedMessage);
      }
      final python = await _which('python3');
      final npx = guestCommand?.first ?? await _which('npx');
      if (python == null) {
        throw StateError('python3 was not found.');
      }
      if (npx == null) {
        throw StateError('npx was not found. Install Node 24 or newer.');
      }

      final support = await getApplicationSupportDirectory();
      final dir = Directory('${support.path}/unkernel');
      await dir.create(recursive: true);
      final script = File('${dir.path}/unkernel_pty.py');
      await script.writeAsString(
        await rootBundle.loadString('assets/unkernel_pty.py'),
      );

      final home = Platform.environment['HOME'];
      final args = <String>[script.path, '--'];
      if (guestCommand != null) {
        args.addAll(guestCommand!);
      } else {
        args.addAll([
          npx,
          '--yes',
          'unkernel',
          '--mem',
          '384',
          '--data',
          '${dir.path}/alpine-data.img',
        ]);
        if (home != null && home.isNotEmpty && !home.contains(':')) {
          args.addAll(['--mount', '$home:/host']);
        }
      }

      final process = await Process.start(
        python,
        args,
        workingDirectory: dir.path,
        environment: {
          ...Platform.environment,
          'PYTHONUNBUFFERED': '1',
        },
      );
      if (generation != _generation) {
        process.kill(ProcessSignal.sigterm);
        return;
      }
      _process = process;
      // Writing to a guest that just exited must not be an uncaught error.
      unawaited(process.stdin.done.then((_) {}, onError: (_) {}));
      _stdoutSub = process.stdout.listen(
        (chunk) {
          if (generation != _generation) return;
          _onStdout(chunk);
        },
        onError: (Object err) {
          if (generation != _generation) return;
          onOutput('\r\n$err\r\n');
        },
      );
      _stderrSub = process.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen((line) {
        if (generation != _generation || line.trim().isEmpty) return;
        onOutput('\r\n$line\r\n');
      });
      unawaited(process.exitCode.then((code) {
        if (generation != _generation) return;
        _finish(code);
      }));
      _send(UnkernelFrames.resizeFrame(_cols, _rows));
    } catch (err) {
      if (generation != _generation) return;
      onStatus('Failed');
      onOutput('\r\n$err\r\n');
      onExit(null);
    } finally {
      _starting = false;
    }
  }

  void write(String data) {
    if (_process == null || data.isEmpty) return;
    // The CLI treats Ctrl-] as "quit". Keep that off the key path;
    // the header button restarts the session instead.
    final filtered = data.replaceAll('\x1d', '');
    if (filtered.isEmpty) return;
    if (!_terminalReply.hasMatch(filtered)) _noteInput(filtered);
    _send(UnkernelFrames.encode(UnkernelFrames.data, utf8.encode(filtered)));
  }

  /// Remembers whether somebody is in the middle of a line, so an agent
  /// command is never glued to it.
  void _noteInput(String data) {
    if (_input == _Input.booting) return;
    _input = data.contains(RegExp(r'[\r\n\x03\x04]'))
        ? _Input.running
        : _Input.typing;
    if (_prompt.isCompleted) _prompt = Completer<void>();
  }

  void resize(int cols, int rows) {
    if (cols < 1 || rows < 1) return;
    _cols = cols;
    _rows = rows;
    if (_process == null) return;
    _send(UnkernelFrames.resizeFrame(cols, rows));
  }

  /// Runs a command inside the guest shell and resolves with its output.
  /// `timeout` bounds how long we wait; a late command is interrupted.
  Future<String> execute(String command,
      {Duration timeout = const Duration(seconds: 60)}) async {
    if (_process == null) return 'Shell is not running.';
    if (_command != null) {
      return 'Shell is busy. Wait for the previous command.';
    }
    final completer = _command = Completer<String>();
    final id = ++_commandId;
    if (_input != _Input.ready) {
      final wait = _input == _Input.booting ? timeout : _promptWait;
      if (_input != _Input.typing) {
        await Future.any([_prompt.future, completer.future])
            .timeout(wait, onTimeout: () {});
      }
      if (completer.isCompleted) return completer.future;
      if (_input != _Input.ready) {
        _command = null;
        return _input == _Input.booting
            ? 'The shell is still starting. Try again in a moment.'
            : 'The Shell tab is in use. Finish what is running there or clear '
                'the typed line first.';
      }
    }
    _head = StringBuffer();
    _tail = '';
    _outputLength = 0;
    _started = false;
    _pending = '';
    _commandTimer = Timer(timeout, () {
      _interrupt('Command timed out after ${timeout.inSeconds}s and was '
          'interrupted.');
    });
    // eval keeps a trailing `&`, a comment or an open quote away from the
    // markers. The echoed line has `%s` where the output has the number.
    final quoted = command.replaceAll("'", r"'\''");
    write("printf '\\n__PLM%s__\\n' ${id}b; eval '$quoted'; "
        "printf '\\n__PLM%s__\\n' ${id}e\r");
    return completer.future;
  }

  static const _promptWait = Duration(seconds: 3);

  /// Stops the running agent command, if any.
  void cancelCommand() => _interrupt('Stopped.');

  void _interrupt(String reason) {
    if (_command == null) return;
    // Only a command that was already sent can be interrupted.
    final sent = _commandTimer != null;
    final output = _output();
    _finishCommand(output.isEmpty ? reason : '$reason\n$output');
    if (sent) write('\x03');
  }

  void _finishCommand(String result) {
    _commandTimer?.cancel();
    _commandTimer = null;
    final completer = _command;
    _command = null;
    if (completer != null && !completer.isCompleted) completer.complete(result);
  }

  void _keep(String text) {
    _outputLength += text.length;
    final room = _keepHead - _head.length;
    if (room >= text.length) {
      _head.write(text);
      return;
    }
    if (room > 0) _head.write(text.substring(0, room));
    final rest = _tail + text.substring(room > 0 ? room : 0);
    _tail = rest.length > _keepTail
        ? rest.substring(rest.length - _keepTail)
        : rest;
  }

  String _output() {
    final skipped = _outputLength - _head.length - _tail.length;
    final text = skipped > 0
        ? '$_head\n[... $skipped characters left out ...]\n$_tail'
        : '$_head$_tail';
    return text.replaceAll(_ansi, '').replaceAll('\r', '').trim();
  }

  void _readCommand(String text) {
    if (_commandTimer == null) return;
    _pending += text;
    if (!_started) {
      final marker = '__PLM${_commandId}b__';
      final at = _pending.indexOf(marker);
      if (at < 0) {
        _pending = _last(_pending, marker.length);
        return;
      }
      _started = true;
      _pending = _pending.substring(at + marker.length);
    }
    final marker = '__PLM${_commandId}e__';
    final end = _pending.indexOf(marker);
    // A syntax error returns to the prompt without the end marker.
    if (end >= 0 || _pending.endsWith('\x1b[6n')) {
      _keep(end >= 0 ? _pending.substring(0, end) : _pending);
      _finishCommand(_output());
      return;
    }
    // Hold back what may be the start of the marker.
    final rest = _last(_pending, marker.length);
    _keep(_pending.substring(0, _pending.length - rest.length));
    _pending = rest;
  }

  static String _last(String text, int length) =>
      text.length <= length ? text : text.substring(text.length - length);

  Future<void> stop() async {
    _generation++;
    final process = _process;
    _process = null;
    _finishCommand('Shell stopped while a command was running.');
    await _stdoutSub?.cancel();
    await _stderrSub?.cancel();
    _stdoutSub = null;
    _stderrSub = null;
    if (process == null) return;
    process.kill(ProcessSignal.sigterm);
    try {
      await process.exitCode.timeout(const Duration(seconds: 3));
    } catch (_) {
      process.kill(ProcessSignal.sigkill);
    }
  }

  void _send(List<int> frame) {
    final process = _process;
    if (process == null) return;
    try {
      process.stdin.add(frame);
    } catch (_) {}
  }

  void _onStdout(List<int> chunk) {
    List<UnkernelFrame> frames;
    try {
      frames = _parser.add(chunk);
    } catch (err) {
      onOutput('\r\n$err\r\n');
      return;
    }
    for (final frame in frames) {
      if (frame.type == UnkernelFrames.data && frame.payload.isNotEmpty) {
        onStatus('Running');
        _decoder.add(frame.payload);
        final text = _decoded.toString();
        _decoded.clear();
        if (text.isEmpty) continue;
        _readCommand(text);
        _recent = _last(_recent + text, 64);
        if (_input != _Input.typing && _promptEnd.hasMatch(_recent)) {
          _input = _Input.ready;
          if (!_prompt.isCompleted) _prompt.complete();
        }
        onOutput(text);
      } else if (frame.type == UnkernelFrames.exit) {
        final code = int.tryParse(utf8.decode(frame.payload).trim());
        _finish(code);
      }
    }
  }

  var _finished = false;

  void _finish(int? code) {
    if (_finished || _process == null) return;
    _finished = true;
    _process = null;
    _finishCommand('Shell exited while a command was running.');
    onStatus('Stopped');
    onExit(code);
  }

  static Future<String?> _which(String bin) async {
    try {
      final result = await Process.run('which', [bin]);
      if (result.exitCode != 0) return null;
      final path = (result.stdout as String).trim();
      return path.isEmpty ? null : path;
    } catch (_) {
      return null;
    }
  }
}

enum _Input { booting, ready, typing, running }
