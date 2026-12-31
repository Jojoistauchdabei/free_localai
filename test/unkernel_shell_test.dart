@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/unkernel_shell.dart';

/// Behaves like the Alpine guest: echo, `ESC[6n` after the prompt, Ctrl-C.
const _guest = r'''
import os, pty, signal, subprocess, sys, termios, tty, select
P = '\x1b[36m~ \x1b[35m⇒\x1b[0m \x1b[6n'
def w(s): os.write(1, s.encode())
tty.setraw(0)
w('booting\r\n'); w(P)
line = b''
child = None
while True:
    ready, _, _ = select.select([0], [], [], 0.02)
    if child and child.poll() is not None:
        child = None
        w(P)
    if not ready: continue
    for c in os.read(0, 4096):
        if c == 3:
            if child: child.terminate(); child.wait(); child = None
            line = b''
            w('^C\r\n'); w(P)
        elif c == 13:
            w('\r\n')
            child = subprocess.Popen(['sh', '-c', line.decode()], stdin=subprocess.DEVNULL)
            line = b''
        else:
            line += bytes([c]); os.write(1, bytes([c]))
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late UnkernelShell shell;
  final output = StringBuffer();

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('unkernel_shell_test');
    final guest = File('${dir.path}/guest.py')..writeAsStringSync(_guest);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => dir.path);
    output.clear();
    shell = UnkernelShell(
      onOutput: output.write,
      onStatus: (_) {},
      onExit: (_) {},
      guestCommand: ['python3', guest.path],
    );
    await shell.start();
  });

  tearDown(() async {
    await shell.stop();
    await dir.delete(recursive: true);
  });

  test('returns the output of each command, whatever the prompt', () async {
    expect(await shell.execute('echo hi'), 'hi');
    expect(await shell.execute("echo 'a  b' # note"), 'a  b');
    expect(await shell.execute("printf 'costs 5\$ '; echo x"), 'costs 5\$ x');
    // A syntax error must end at the prompt, not after the timeout.
    expect(await shell.execute('echo "open', timeout: const Duration(seconds: 9)),
        isNot(contains('timed out')));
  });

  test('a late command is interrupted and does not disturb the next', () async {
    final late = await shell.execute('sleep 20; echo OLD',
        timeout: const Duration(milliseconds: 400));
    expect(late, contains('timed out'));
    expect(await shell.execute('echo new'), 'new');
    final stopped = shell.execute('sleep 20; echo OLD');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    shell.cancelCommand();
    expect(await stopped, contains('Stopped'));
    expect(await shell.execute('echo next'), 'next');
  });

  test('is never glued to a line the user is typing', () async {
    await shell.execute('true');
    shell.write('rm -rf ');
    expect(await shell.execute('ls'), contains('in use'));
    shell.write('\x03');
    expect(await shell.execute('echo free'), 'free');
  });

  test('a lot of output stays cheap', () async {
    var worst = 0;
    var last = DateTime.now();
    final timer = Timer.periodic(const Duration(milliseconds: 5), (_) {
      final now = DateTime.now();
      worst = [worst, now.difference(last).inMilliseconds]
          .reduce((a, b) => a > b ? a : b);
      last = now;
    });
    final result = await shell.execute('seq 1 200000');
    timer.cancel();
    expect(result, startsWith('1\n2\n'));
    expect(result, endsWith('200000'));
    expect(result.length, lessThan(21000));
    // The old code needed seconds for this.
    expect(worst, lessThan(1500));
  });
}
