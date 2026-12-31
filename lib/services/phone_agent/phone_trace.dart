import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Writes agent runs as JSON lines, for example to fine-tune a small model.
///
/// A run is its `step` lines plus one `outcome` line with the same `run` id;
/// only runs with the outcome "success" are good examples.
class PhoneTrace {
  PhoneTrace(this._directory);

  final Future<Directory> Function() _directory;
  String? _run;
  IOSink? _sink;

  Future<void> start() async {
    try {
      final folder = Directory('${(await _directory()).path}/traces');
      await folder.create(recursive: true);
      final now = DateTime.now();
      final day = now.toIso8601String().substring(0, 10);
      _sink = File('${folder.path}/agent-$day.jsonl')
          .openWrite(mode: FileMode.append);
      _run = now.microsecondsSinceEpoch.toRadixString(36);
    } catch (error) {
      debugPrint('Phone agent trace: $error');
      _sink = null;
    }
  }

  void step(Map<String, dynamic> data) => _write('step', data);

  Future<void> finish(String status, int steps) async {
    _write('outcome', {'status': status, 'steps': steps});
    final sink = _sink;
    _sink = null;
    try {
      await sink?.close();
    } catch (error) {
      debugPrint('Phone agent trace: $error');
    }
  }

  void _write(String type, Map<String, dynamic> data) =>
      _sink?.writeln(jsonEncode({
        'type': type,
        'run': _run,
        ...data,
        'ts': DateTime.now().toIso8601String(),
      }));
}
