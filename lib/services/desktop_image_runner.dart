import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// One isolated sd-cli process per image. Never resolve a binary from a
/// downloaded model folder or the current working directory.
class DesktopImageRunner {
  DesktopImageRunner(this.executable, this.model,
      {this.timeout = const Duration(minutes: 15)});

  final String executable;
  final String model;
  final Duration timeout;
  Process? _process;
  bool _cancelled = false;
  bool _running = false;

  static String? discover() {
    final override = Platform.environment['PRIVATELM_SD_CLI'];
    final name = Platform.isWindows ? 'sd-cli.exe' : 'sd-cli';
    final file = override ??
        File(Platform.resolvedExecutable).parent.uri.resolve(name).toFilePath();
    if (!File(file).isAbsolute || !File(file).existsSync()) return null;
    if (!Platform.isWindows && File(file).statSync().mode & 0x49 == 0) {
      return null;
    }
    return file;
  }

  void cancel() {
    _cancelled = true;
    _process?.kill(ProcessSignal.sigkill);
  }

  Future<Uint8List?> generate({
    required String prompt,
    required int size,
    required int steps,
    void Function(int, int)? onProgress,
  }) async {
    if (_running) throw StateError('Image generation already in progress.');
    _running = true;
    _cancelled = false;
    Directory? temp;
    try {
      temp = await Directory.systemTemp.createTemp('privatelm-sd-');
      if (_cancelled) return null;
      final output = File.fromUri(temp.uri.resolve('image.png'));
      final process = _process = await Process.start(
          executable,
          [
            '--model',
            model,
            '--prompt',
            prompt,
            '--width',
            '$size',
            '--height',
            '$size',
            '--steps',
            '$steps',
            '--disable-image-metadata',
            '--output',
            output.path,
          ],
          workingDirectory: temp.path);
      if (_cancelled) cancel();
      unawaited(process.stdin.close());
      final progress = RegExp(r'\| (\d+)/(\d+) - [\d.]+(?:it/s|s/it)');
      Future<void> drain(Stream<List<int>> stream) async {
        await for (final line in stream
            .transform(const Utf8Decoder(allowMalformed: true))
            .transform(const LineSplitter())) {
          final match = progress.firstMatch(line);
          if (!_cancelled && match != null && match[2] == '$steps') {
            final step = int.tryParse(match[1]!);
            if (step != null && step > 0 && step <= steps) {
              onProgress?.call(step, steps);
            }
          }
        }
      }

      final (code, _, _) = await (
        process.exitCode,
        drain(process.stdout),
        drain(process.stderr),
      ).wait.timeout(timeout, onTimeout: () async {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode;
        throw TimeoutException('Image generation timed out.');
      });
      if (_cancelled) return null;
      if (code != 0) {
        throw StateError(
            'sd-cli exited with code $code. Check model compatibility and available memory.');
      }
      if (!await output.exists() || await output.length() > 4194304) {
        throw const FormatException('Missing or oversized image.');
      }
      final bytes = await output.readAsBytes();
      await _validateAsync(bytes, size);
      return _cancelled ? null : bytes;
    } finally {
      _process = null;
      _running = false;
      if (temp != null) await temp.delete(recursive: true);
    }
  }

  // Keep the process and progress callback out of the isolate closure.
  static Future<void> _validateAsync(Uint8List bytes, int size) =>
      Isolate.run(() => _validate(bytes, size));

  static void _validate(Uint8List bytes, int size) {
    final decoder = img.PngDecoder();
    final info = decoder.startDecode(bytes);
    if (info == null ||
        info.width != size ||
        info.height != size ||
        info.numFrames > 1 ||
        decoder.decodeFrame(0) == null) {
      throw const FormatException('Invalid PNG from sd-cli.');
    }
  }
}
