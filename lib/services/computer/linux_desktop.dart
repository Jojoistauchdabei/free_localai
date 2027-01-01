import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'uinput_device.dart';

/// Part of the desktop (fractions 0..1) that an image shows.
class ScreenRegion {
  const ScreenRegion(this.left, this.top, this.size);
  static const full = ScreenRegion(0, 0, 1);

  /// A region around a point that stays completely on screen.
  factory ScreenRegion.around(double x, double y, double size) => ScreenRegion(
      (x - size / 2).clamp(0.0, 1 - size),
      (y - size / 2).clamp(0.0, 1 - size),
      size);

  final double left, top, size;
  double x(double value) => left + value * size;
  double y(double value) => top + value * size;
}

/// What the agent can do to a computer. Coordinates are desktop fractions.
abstract class Desktop {
  Future<void> start();
  Future<void> stop();

  /// JPEG of [view], scaled down for the model.
  Future<Uint8List> screenshot(ScreenRegion view);
  Future<void> move(double x, double y);
  Future<void> click({String button = 'left', int count = 1});
  Future<void> drag(double x1, double y1, double x2, double y2);
  Future<void> scroll(int notches, {bool horizontal = false});
  Future<void> type(String text);
  Future<void> key(String chord);
  Future<String> open(String target);
  Future<String> shell(String command);

  /// Ends a running [shell] command.
  void cancel();
}

/// The user's real Linux desktop, with the user's own permissions.
class LinuxDesktop implements Desktop {
  LinuxDesktop({
    this.commandTimeout = const Duration(minutes: 2),
    this.toolTimeout = const Duration(seconds: 15),
    Map<String, String>? environment,
    Future<UinputDevice> Function()? createInput,
  })  : _env = hostEnvironment(environment ?? Platform.environment),
        _createInput = createInput ?? UinputDevice.create;

  final Duration commandTimeout, toolTimeout;
  final Map<String, String> _env;
  final Future<UinputDevice> Function() _createInput;
  UinputDevice? _input;
  Directory? _temp;
  Process? _command;
  int _cancels = 0;
  String _layout = 'us';

  static bool get isSupported => Platform.isLinux;
  bool get _wayland => (_env['WAYLAND_DISPLAY'] ?? '').isNotEmpty;

  /// Inside an AppImage the bundled libraries would break host programs, so
  /// every reference to the mounted image is removed for child processes.
  static Map<String, String> hostEnvironment(Map<String, String> parent) {
    final appDir = parent['APPDIR'];
    if (appDir == null || appDir.isEmpty) return Map.of(parent);
    final result = <String, String>{};
    parent.forEach((key, value) {
      if (const {'APPDIR', 'APPIMAGE', 'ARGV0', 'OWD'}.contains(key)) return;
      final kept = value.split(':').where((part) => !part.startsWith(appDir));
      if (kept.isNotEmpty) result[key] = kept.join(':');
    });
    return result;
  }

  Future<ProcessResult> _run(String tool, List<String> args,
      {Encoding? output = utf8}) async {
    final process = await Process.start(tool, args,
        environment: _env, includeParentEnvironment: false);
    unawaited(process.stdin.close());
    final stdout = process.stdout
        .fold(BytesBuilder(copy: false), (all, part) => all..add(part));
    final stderr = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();
    try {
      final (bytes, errors, code) =
          await (stdout, stderr, process.exitCode).wait.timeout(toolTimeout);
      final data = bytes.takeBytes();
      return ProcessResult(process.pid, code,
          output == null ? data : output.decode(data), errors);
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      rethrow;
    }
  }

  String? _which(String tool) {
    for (final dir in (_env['PATH'] ?? '/usr/bin').split(':')) {
      if (dir.isNotEmpty && File('$dir/$tool').existsSync()) return tool;
    }
    return null;
  }

  @override
  Future<void> start() async {
    _temp = await Directory.systemTemp.createTemp('privatelm-computer-');
    _layout = await _detectLayout();
    _input = await _createInput();
  }

  @override
  Future<void> stop() async {
    cancel();
    _input?.close();
    _input = null;
    final temp = _temp;
    _temp = null;
    if (temp != null && temp.existsSync()) await temp.delete(recursive: true);
  }

  Future<String> _detectLayout() async {
    final config = _env['XDG_CONFIG_HOME'] ?? '${_env['HOME']}/.config';
    final kde = File('$config/kxkbrc');
    if ((_env['XDG_CURRENT_DESKTOP'] ?? '').contains('KDE') &&
        kde.existsSync()) {
      final match = RegExp(r'^LayoutList=(.+)$', multiLine: true)
          .firstMatch(await kde.readAsString());
      if (match != null) return match.group(1)!;
    }
    try {
      final status = await _run('localectl', ['status']);
      final match =
          RegExp(r'X11 Layout:\s*(\S+)').firstMatch(status.stdout as String);
      if (match != null) return match.group(1)!;
    } catch (_) {}
    return 'us';
  }

  UinputDevice get _device =>
      _input ?? (throw StateError('Desktop control is not running.'));

  @override
  Future<Uint8List> screenshot(ScreenRegion view) async {
    final path = '${_temp!.path}/screen.png';
    final old = File(path);
    if (old.existsSync()) old.deleteSync();
    // Tools in order of preference; each captures the entire desktop.
    final tools = <(String, List<String>)>[
      ('spectacle', ['-b', '-n', '-f', '-p', '-o', path]),
      if (_wayland) ('grim', ['-c', path]),
      ('gnome-screenshot', ['-p', '-f', path]),
      if (!_wayland) ('import', ['-window', 'root', path]),
    ];
    final kde = (_env['XDG_CURRENT_DESKTOP'] ?? '').contains('KDE');
    if (!kde) tools.add(tools.removeAt(0));
    final errors = <String>[];
    for (final (tool, args) in tools) {
      if (_which(tool) == null) continue;
      try {
        final result = await _run(tool, args);
        if (old.existsSync() && old.lengthSync() > 0) {
          return await _encode(path, view);
        }
        errors.add('$tool: ${result.stderr}'.trim());
      } on TimeoutException {
        errors.add('$tool: timed out');
      }
    }
    throw StateError(errors.isEmpty
        ? 'No screenshot tool found. Install spectacle, grim or '
            'gnome-screenshot.'
        : 'Screenshot failed. ${errors.join('; ')}');
  }

  // Static so the isolate closure does not capture this object.
  static Future<Uint8List> _encode(String path, ScreenRegion view) =>
      Isolate.run(() => encodeView(File(path).readAsBytesSync(), view));

  /// Crops [png] to [view] and limits the longer edge to 1280 pixels.
  static Uint8List encodeView(Uint8List png, ScreenRegion view) {
    var image = img.decodeImage(png);
    if (image == null) throw const FormatException('Unreadable screenshot.');
    if (view.size < 1) {
      image = img.copyCrop(image,
          x: (view.left * image.width).round(),
          y: (view.top * image.height).round(),
          width: (view.size * image.width).round(),
          height: (view.size * image.height).round());
    }
    const limit = 1280;
    if (math.max(image.width, image.height) > limit) {
      image = image.width >= image.height
          ? img.copyResize(image,
              width: limit, interpolation: img.Interpolation.average)
          : img.copyResize(image,
              height: limit, interpolation: img.Interpolation.average);
    }
    return img.encodeJpg(image, quality: 85);
  }

  @override
  Future<void> move(double x, double y) => _device.moveTo(x, y);
  @override
  Future<void> click({String button = 'left', int count = 1}) =>
      _device.click(button: button, count: count);
  @override
  Future<void> drag(double x1, double y1, double x2, double y2) =>
      _device.drag(x1, y1, x2, y2);
  @override
  Future<void> scroll(int notches, {bool horizontal = false}) =>
      _device.scroll(notches, horizontal: horizontal);
  @override
  Future<void> key(String chord) =>
      _device.pressChord(parseKeyChord(chord, layout: _layout));

  /// Pastes instead of pressing keys: umlauts, emoji and every keyboard
  /// layout work. Shift+Insert also pastes in terminals, where ctrl+v would
  /// not. Both previous clipboards are put back afterwards.
  @override
  Future<void> type(String text) async {
    // Stop closes the device but cannot interrupt this method. Holding on to
    // the device keeps a stopped step from typing into the next task.
    final device = _device;
    void checkRunning() {
      if (!identical(device, _input)) throw StateError('Typing was stopped.');
    }

    final submit = text.endsWith('\n');
    final body = submit ? text.substring(0, text.length - 1) : text;
    if (body.isNotEmpty) {
      final previous = await _readClipboard();
      checkRunning();
      final selection = await _readClipboard(primary: true);
      checkRunning();
      try {
        await _writeClipboard(utf8.encode(body), primary: true);
        checkRunning();
        await _writeClipboard(utf8.encode(body));
        await Future<void>.delayed(const Duration(milliseconds: 120));
        checkRunning();
        await device.pressChord(parseKeyChord('shift+insert'));
        await Future<void>.delayed(const Duration(milliseconds: 500));
      } finally {
        try {
          if (selection != null) {
            await _writeClipboard(selection.$2,
                type: selection.$1, primary: true);
          }
        } finally {
          if (previous != null) {
            await _writeClipboard(previous.$2, type: previous.$1);
          }
        }
      }
    }
    checkRunning();
    if (submit) await device.pressChord(parseKeyChord('enter'));
  }

  Future<(String, List<int>)?> _readClipboard(
      {bool primary = false}) async {
    final source = _wayland
        ? [if (primary) '--primary']
        : ['-selection', primary ? 'primary' : 'clipboard'];
    try {
      final types = await _run(
          _wayland ? 'wl-paste' : 'xclip',
          _wayland
              ? [...source, '--list-types']
              : [...source, '-t', 'TARGETS', '-o']);
      final offered = (types.stdout as String).split('\n');
      for (final type in const [
        'image/png',
        'text/plain;charset=utf-8',
        'UTF8_STRING'
      ]) {
        if (!offered.contains(type)) continue;
        final data = await _run(
            _wayland ? 'wl-paste' : 'xclip',
            _wayland
                ? [...source, '--no-newline', '--type', type]
                : [...source, '-t', type, '-o'],
            output: null);
        if (data.exitCode == 0) return (type, data.stdout as List<int>);
      }
    } catch (_) {
      // An unreadable clipboard must not prevent typing.
    }
    return null;
  }

  Future<void> _writeClipboard(List<int> data,
      {String? type, bool primary = false}) async {
    final Process process;
    try {
      process = await Process.start(
          _wayland ? 'wl-copy' : 'xclip',
          _wayland
              ? [
                  if (primary) '--primary',
                  if (type != null) ...['--type', type]
                ]
              : [
                  '-selection',
                  primary ? 'primary' : 'clipboard',
                  if (type != null) ...['-t', type]
                ],
          environment: _env,
          includeParentEnvironment: false);
    } on ProcessException {
      throw StateError('Typing needs '
          '${_wayland ? 'wl-copy (package wl-clipboard)' : 'xclip'}.');
    }
    // The tool stays in the background to serve the clipboard; only the
    // foreground process is awaited, not its inherited output pipes.
    Future<int> write() async {
      process.stdin.add(data);
      await process.stdin.close();
      return process.exitCode;
    }

    final code =
        await write().timeout(const Duration(seconds: 5), onTimeout: () {
      process.kill(ProcessSignal.sigkill);
      return -1;
    });
    if (code != 0) throw StateError('Could not write to the clipboard.');
  }

  @override
  Future<String> open(String target) async {
    final started = _cancels;
    final value = target.trim();
    final home = _env['HOME'] ?? '';
    final path = value.startsWith('~') ? home + value.substring(1) : value;
    final isUrl = RegExp(r'^[a-zA-Z][\w+.-]*:').hasMatch(value);
    if (isUrl || path.startsWith('/')) {
      if (!isUrl &&
          FileSystemEntity.typeSync(path) == FileSystemEntityType.notFound) {
        return 'Not found: $path';
      }
      return _launch('xdg-open', [path], value, started);
    }
    final id = await _findApplication(value);
    if (id == null) {
      return 'No installed application matches "$value". Use "shell" to '
          'search or start it.';
    }
    return _launch('gtk-launch', [id], id, started);
  }

  /// A stop while the process is being started finds nothing to end yet.
  /// [started] is the value of [_cancels] when the step began.
  void _endIfCancelled(Process process, int started) {
    if (started == _cancels) return;
    process.kill();
    unawaited(process.stdin.close().catchError((_) {}));
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());
    throw StateError('The step was stopped.');
  }

  Future<String> _launch(
      String tool, List<String> args, String label, int started) async {
    if (started != _cancels) throw StateError('The step was stopped.');
    final process = await Process.start(tool, args,
        environment: _env, includeParentEnvironment: false);
    _endIfCancelled(process, started);
    unawaited(process.stdout.drain<void>());
    final error = StringBuffer();
    process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen((text) {
      // The opened program inherits this pipe and may log for hours: keep
      // reading, but only remember the beginning.
      final room = 2000 - error.length;
      if (room > 0) {
        error.write(text.length > room ? text.substring(0, room) : text);
      }
    });
    // Some launchers stay in the foreground as long as the program runs.
    final code = await process.exitCode
        .timeout(const Duration(seconds: 4), onTimeout: () => 0);
    return code == 0 ? 'Opened $label.' : 'Could not open $label. $error';
  }

  Future<String?> _findApplication(String query) async {
    final wanted = query.toLowerCase();
    final home = _env['HOME'];
    final roots = <String>{
      '$home/.local/share',
      ...(_env['XDG_DATA_DIRS'] ?? '/usr/local/share:/usr/share').split(':'),
      '/usr/share',
      '/var/lib/flatpak/exports/share',
      '$home/.local/share/flatpak/exports/share',
    };
    String? partial;
    for (final root in roots) {
      final dir = Directory('$root/applications');
      if (!dir.existsSync()) continue;
      await for (final file in dir.list()) {
        if (file is! File || !file.path.endsWith('.desktop')) continue;
        final id = file.uri.pathSegments.last;
        final base = id.substring(0, id.length - 8).toLowerCase();
        String text;
        try {
          text = await file.readAsString();
        } catch (_) {
          continue;
        }
        if (text.contains(RegExp(r'^NoDisplay=true', multiLine: true))) {
          continue;
        }
        final names = RegExp(r'^Name(?:\[\w+\])?=(.+)$', multiLine: true)
            .allMatches(text.split('\n[Desktop Action').first)
            .map((m) => m.group(1)!.trim().toLowerCase())
            .toList();
        if (base == wanted || names.contains(wanted)) return id;
        if (partial == null &&
            (base.split('.').last == wanted ||
                names.any((name) => name.contains(wanted)))) {
          partial = id;
        }
      }
    }
    return partial;
  }

  @override
  Future<String> shell(String command) async {
    final started = _cancels;
    // `timeout` runs the command in its own process group and forwards our
    // signal to it, so Stop also ends everything the command started.
    final process = await Process.start('timeout',
        ['-k', '2', '${commandTimeout.inSeconds}', 'bash', '-c', command],
        workingDirectory: _env['HOME'],
        environment: _env,
        includeParentEnvironment: false);
    _endIfCancelled(process, started);
    _command = process;
    await process.stdin.close();
    final output = _BoundedOutput();
    final streams = Future.wait([
      for (final stream in [process.stdout, process.stderr])
        stream
            .transform(const Utf8Decoder(allowMalformed: true))
            .forEach(output.add),
    ]);
    try {
      final code = await process.exitCode;
      // Programs left in the background keep the pipes open; do not wait.
      await streams.timeout(const Duration(milliseconds: 500),
          onTimeout: () => const []);
      final status = code == 124
          ? 'Stopped after ${commandTimeout.inSeconds} s.'
          : 'Exit code $code.';
      return '$status\n$output'.trim();
    } finally {
      if (identical(_command, process)) _command = null;
    }
  }

  @override
  void cancel() {
    _cancels++;
    _command?.kill();
  }
}

/// Keeps the beginning and end of long output without buffering all of it.
class _BoundedOutput {
  static const _half = 3000;
  final _head = StringBuffer();
  String _tail = '';
  bool _cut = false;

  void add(String text) {
    var rest = text;
    if (_head.length < _half) {
      final take = math.min(_half - _head.length, rest.length);
      _head.write(rest.substring(0, take));
      rest = rest.substring(take);
    }
    _tail += rest;
    if (_tail.length > _half) {
      _cut = true;
      _tail = _tail.substring(_tail.length - _half);
    }
  }

  @override
  String toString() => '$_head${_cut ? '\n… output shortened …\n' : ''}$_tail';
}
