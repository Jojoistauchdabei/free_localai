@TestOn('linux')
library;

import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/localmaxxer_engine.dart';

const _deep = 'DeepSeek-V4.1-Flash-1214-Cloudroom-128G-IQ1_S.gguf';
const _qwen = 'Qwen4-35B-A3B-Cloudroom-8bit.gguf';

// Answers a load only if no file named "hang" lies next to it.
const _engine = r'''
#!/usr/bin/python3 -I
import json, os, struct, sys, time
if os.path.exists(os.path.join(os.path.dirname(os.path.abspath(__file__)), "hang")):
    time.sleep(60)
while header := sys.stdin.buffer.read(4):
    req = json.loads(sys.stdin.buffer.read(int.from_bytes(header, "little")))
    if req["type"] == "shutdown":
        break
    raw = json.dumps(dict(type="model_state", id=req["id"], loaded=True,
                          model=req["model"], context=req["context"])).encode()
    sys.stdout.buffer.write(struct.pack("<I", len(raw)) + raw)
    sys.stdout.buffer.flush()
''';

void main() {
  late Directory tmp;
  late String root;
  late File binary;
  File file(String path) => File('${tmp.path}/$path')
    ..createSync(recursive: true);
  void link(String target, String path) =>
      Link('$root/$path').createSync(target, recursive: true);

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('lmx');
    root = '${tmp.path}/root';
    binary = file('root/engine/target/release/lmx-engine')
      ..writeAsStringSync(_engine.trimLeft());
    Process.runSync('chmod', ['+x', binary.path]);
    const dir = 'lean/deepseek-v4.1-flash/DeepSeek-V4.1-Flash-1214-Cloudroom';
    link(file('models/$_deep').path, '$dir-00001-of-00002.gguf');
    link(file('models/engram.gguf').path, '$dir-00002-of-00002.gguf');
    link(file('models/$_qwen').path, 'Cloudroom-8bit/qwen4-35b-a3b/$_qwen');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Future<bool> available(String name) =>
      LocalMaxxerEngine.available('${tmp.path}/$name', root: root);

  test('is offered only for the files the engine is set up for', () async {
    expect(await available('models/$_deep'), isTrue);
    expect(await available('models/$_qwen'), isTrue);
    file('copy/$_qwen');
    file('models/Other.gguf');
    expect(await available('copy/$_qwen'), isFalse);
    expect(await available('models/Other.gguf'), isFalse);
    expect(await available('models/missing/$_qwen'), isFalse);
    expect(
        await available('models/Qwen4-35B-A3B-Merged-IQ2_XXS.gguf'), isFalse);
    file('models/engram.gguf').deleteSync();
    expect(await available('models/$_deep'), isFalse);
    Process.runSync('chmod', ['-x', binary.path]);
    expect(await available('models/$_qwen'), isFalse);
  });

  test('a file it cannot run is refused with a readable reason', () async {
    final copy = file('copy/$_qwen').path;
    await expectLater(
        LocalMaxxerEngine.open(copy, null, 2048, root: root),
        throwsA(isA<Exception>().having((e) => '$e', 'message',
            contains('LocalMaxxer Turbo is set up for another copy'))));
  });

  test('loads without the second file and can be closed while loading',
      () async {
    final scope = await Process.run('/usr/bin/systemd-run',
        ['--user', '--scope', '--quiet', 'true']).then((r) => r.exitCode,
        onError: (_) => 1);
    if (scope != 0) return markTestSkipped('needs a systemd user session');
    final hardware = await LocalMaxxerHardware.resolve(const []);
    Future<LocalMaxxerEngine?> open(
            void Function(LocalMaxxerEngine) onStarted) =>
        LocalMaxxerEngine.open('${tmp.path}/models/$_deep', null, 2048,
            hardware: hardware, root: root, onStarted: onStarted);

    final engine = await open((_) {});
    expect(engine!.model, 'deepseek-v4.1-flash');
    await engine.close();

    file('root/engine/target/release/hang');
    late LocalMaxxerEngine started;
    final hanging = expectLater(open((e) => started = e), throwsStateError);
    await Future<void>.delayed(const Duration(seconds: 1));
    await started.close();
    await hanging;
    final left = await Process.run('pgrep', ['-f', binary.path]);
    expect(left.stdout, isEmpty);
  }, timeout: const Timeout(Duration(seconds: 40)));
}
