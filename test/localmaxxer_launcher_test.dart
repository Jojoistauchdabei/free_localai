import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Programs opened by the app do not keep the Turbo profile locked',
      () async {
    final root = await Directory.systemTemp.createTemp('lmx');
    addTearDown(() => root.delete(recursive: true));
    final app = File('${root.path}/bundle/privatelm');
    await app.create(recursive: true);
    // Leaves a program behind, like a browser opened from the app.
    await app.writeAsString('#!/bin/sh\n'
        'sleep 5 >/dev/null 2>&1 &\n'
        'flock -n "\$PRIVATELM_DATA_DIR/profile.lock" true && exit 9\n'
        'echo "\$1"; exit 3\n');
    await Process.run('chmod', ['+x', app.path]);
    for (final word in ['first run', 'second run']) {
      final run = await Process.run('tool/privatelm-localmaxxer', [word],
          environment: {'PLM_LMX_ROOT': root.path});
      expect((run.exitCode, run.stdout), (3, '$word\n'));
    }
  }, skip: !Platform.isLinux);
}
