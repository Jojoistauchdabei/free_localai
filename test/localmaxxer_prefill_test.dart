import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/localmaxxer_engine.dart';

void main() {
  test('DeepSeek counts cached tokens and drains rejected turns', () async {
    final child = await Process.start('python3', [
      '-I',
      '-c',
      r'''
import json, struct, sys
while header := sys.stdin.buffer.read(4):
    req = json.loads(sys.stdin.buffer.read(int.from_bytes(header, "little")))
    if req["type"] == "shutdown":
        break
    def send(kind, **kwargs):
        raw = json.dumps(dict(type=kind, id=req["id"], **kwargs)).encode()
        sys.stdout.buffer.write(struct.pack("<I", len(raw)) + raw)
        sys.stdout.buffer.flush()
    if req["type"] == "generate":
        send("gen_start", prompt_tokens=3079, prefilled_tokens=2000)
        if req["max_tokens"] == 1010:
            continue
        send("gen_progress", read=3000, total=3079)
        send("tokens", text="OK")
    else:
        assert req["type"] == "cancel"
        send("tokens", text="late")
    send("done", stats=dict(context_used=3080, tokens=1, ttft_ms=10, tok_s=0))
'''
    ]);
    final engine =
        LocalMaxxerEngine.fromProcess(child, 'deepseek-v4.1-flash', 4096);
    addTearDown(engine.close);
    final pieces = <String>[];
    Future<String> ask(int limit) => engine.generate([
          {'role': 'user', 'content': ' synthetic' * 3072 + ' Say OK.'},
        ], limit, pieces.add);
    await expectLater(
        ask(1010),
        throwsA(isA<StateError>().having(
            (e) => e.message, 'budget', contains('3079 input + 1010 output'))));
    expect(pieces, isEmpty);
    expect(await ask(1009), 'OK');
    expect(pieces, ['OK']);
  }, skip: !Platform.isLinux, timeout: const Timeout(Duration(seconds: 5)));

  test('Progress keeps a slow prompt alive, silence ends it', () async {
    final child = await Process.start('python3', [
      '-I',
      '-c',
      r'''
import json, struct, sys, time
while header := sys.stdin.buffer.read(4):
    req = json.loads(sys.stdin.buffer.read(int.from_bytes(header, "little")))
    if req["type"] == "shutdown":
        break
    def send(kind, **kwargs):
        raw = json.dumps(dict(type=kind, id=req["id"], **kwargs)).encode()
        sys.stdout.buffer.write(struct.pack("<I", len(raw)) + raw)
        sys.stdout.buffer.flush()
    if req["type"] == "generate":
        if req["max_tokens"] == 1:
            continue
        for n in range(8):
            time.sleep(.25)
            send("gen_progress", read=n, total=8)
        send("tokens", text="OK")
    send("done", stats=dict(context_used=9, tokens=1, ttft_ms=10, tok_s=0))
'''
    ]);
    final engine =
        LocalMaxxerEngine.fromProcess(child, 'deepseek-v4.1-flash', 4096)
          ..stallLimit = const Duration(seconds: 1);
    addTearDown(engine.close);
    Future<String> ask(int limit) => engine.generate([
          {'role': 'user', 'content': 'hi'},
        ], limit, null);
    expect(await ask(2), 'OK'); // Two seconds in total, never one silent.
    await expectLater(ask(1), throwsA(isA<TimeoutException>()));
    expect(await ask(2), 'OK');
  }, skip: !Platform.isLinux, timeout: const Timeout(Duration(seconds: 15)));

  test('A new turn waits for a cancelled one to end', () async {
    final child = await Process.start('python3', [
      '-I',
      '-c',
      r'''
import json, struct, sys, time
while header := sys.stdin.buffer.read(4):
    req = json.loads(sys.stdin.buffer.read(int.from_bytes(header, "little")))
    if req["type"] == "shutdown":
        break
    def send(kind, **kwargs):
        raw = json.dumps(dict(type=kind, id=req["id"], **kwargs)).encode()
        sys.stdout.buffer.write(struct.pack("<I", len(raw)) + raw)
        sys.stdout.buffer.flush()
    if req["type"] == "generate" and req["max_tokens"] == 1:
        continue
    if req["type"] == "cancel":
        time.sleep(.5)
    else:
        send("tokens", text="OK")
    send("done", stats=dict(context_used=9, tokens=1, ttft_ms=10, tok_s=0))
'''
    ]);
    final engine =
        LocalMaxxerEngine.fromProcess(child, 'deepseek-v4.1-flash', 4096);
    addTearDown(engine.close);
    Future<String> ask(int limit) => engine.generate([
          {'role': 'user', 'content': 'hi'},
        ], limit, null);
    final cancelled = ask(1);
    await expectLater(ask(2), throwsStateError); // Really busy: still refused.
    await engine.stop();
    final next = ask(2);
    expect(await cancelled, '');
    expect(await next, 'OK');
  }, skip: !Platform.isLinux, timeout: const Timeout(Duration(seconds: 15)));

  test('Revisions replace earlier text and a dead engine is reported',
      () async {
    final child = await Process.start('python3', [
      '-I',
      '-c',
      r'''
import json, struct, sys
header = sys.stdin.buffer.read(4)
req = json.loads(sys.stdin.buffer.read(int.from_bytes(header, "little")))
def send(kind, **kwargs):
    raw = json.dumps(dict(type=kind, id=req["id"], **kwargs)).encode()
    sys.stdout.buffer.write(struct.pack("<I", len(raw)) + raw)
    sys.stdout.buffer.flush()
send("tokens", text="Let me ")
send("tokens", text="look. Wait")
send("tokens", text="", redo=True)
send("tokens", text="Let me look. ")
send("tokens", text="Let me look. Wait, d", redo=True)
send("tokens", text="one.")
send("done", stats=dict(context_used=9, tokens=1, ttft_ms=10, tok_s=0))
'''
    ]);
    final engine =
        LocalMaxxerEngine.fromProcess(child, 'deepseek-v4.1-flash', 4096);
    addTearDown(engine.close);
    final live = StringBuffer();
    final reply = await engine.generate([
      {'role': 'user', 'content': 'hi'},
    ], 9, live.write);
    expect(reply, 'Let me look. Wait, done.');
    expect('$live', reply);
    await child.exitCode;
    await Future<void>.delayed(Duration.zero);
    expect(engine.isDead, isTrue);
  }, skip: !Platform.isLinux, timeout: const Timeout(Duration(seconds: 15)));

  test('A stop also reaches a turn that is still waiting', () async {
    final child = await Process.start('python3', [
      '-I',
      '-c',
      r'''
import json, struct, sys, time
while header := sys.stdin.buffer.read(4):
    req = json.loads(sys.stdin.buffer.read(int.from_bytes(header, "little")))
    if req["type"] == "shutdown":
        break
    if req["type"] == "generate" and req["max_tokens"] == 1:
        continue
    if req["type"] == "cancel":
        time.sleep(.3)
    raw = json.dumps(dict(type="done", id=req["id"], stats={})).encode()
    sys.stdout.buffer.write(struct.pack("<I", len(raw)) + raw)
    sys.stdout.buffer.flush()
'''
    ]);
    final engine =
        LocalMaxxerEngine.fromProcess(child, 'deepseek-v4.1-flash', 4096);
    addTearDown(engine.close);
    Future<String> ask(int limit) => engine.generate([
          {'role': 'user', 'content': 'hi'},
        ], limit, null);
    final first = ask(1);
    await engine.stop();
    final waiting = expectLater(ask(2), throwsStateError);
    await engine.stop();
    final last = ask(3);
    await waiting;
    expect(await first, '');
    expect(await last, '');
  }, skip: !Platform.isLinux, timeout: const Timeout(Duration(seconds: 15)));

  // One request per handler call; `send` answers it.
  Future<LocalMaxxerEngine> fake(String body) async =>
      LocalMaxxerEngine.fromProcess(
          await Process.start('python3', [
            '-I',
            '-c',
            '''
import json, struct, sys, time
def raw(data):
    sys.stdout.buffer.write(struct.pack("<I", len(data)) + data)
    sys.stdout.buffer.flush()
def send(kind, **kwargs):
    raw(json.dumps(dict(type=kind, id=req["id"], **kwargs)).encode())
while header := sys.stdin.buffer.read(4):
    req = json.loads(sys.stdin.buffer.read(int.from_bytes(header, "little")))
$body
'''
          ]),
          'deepseek-v4.1-flash',
          4096);
  Future<String> ask(LocalMaxxerEngine engine) => engine.generate([
        {'role': 'user', 'content': 'hi'},
      ], 9, null);

  test('Token counts belong to the latest turn', () async {
    final engine = await fake('''
    if req["type"] == "shutdown":
        break
    if req["id"] == "1":
        send("gen_start", prompt_tokens=30, prefilled_tokens=10)
        send("done", stats=dict(tokens=9, context_used=39))
    else:
        send("done", stats={})''');
    addTearDown(engine.close);
    await ask(engine);
    expect((engine.promptTokens, engine.completionTokens), (30, 9));
    expect(engine.truncated, isTrue); // The limit is 9.
    await ask(engine);
    expect((engine.promptTokens, engine.completionTokens), (null, null));
    expect(engine.truncated, isFalse);
  }, skip: !Platform.isLinux, timeout: const Timeout(Duration(seconds: 15)));

  test('An engine with a broken output counts as dead', () async {
    final engine = await fake('''
    if req["type"] == "shutdown":
        break
    raw(b"\\xff")''');
    addTearDown(engine.close);
    await expectLater(ask(engine), throwsFormatException);
    expect(engine.isDead, isTrue);
  }, skip: !Platform.isLinux, timeout: const Timeout(Duration(seconds: 15)));

  test('Every close waits until a hung process is gone', () async {
    final child = await Process.start('sleep', ['60']);
    final engine =
        LocalMaxxerEngine.fromProcess(child, 'deepseek-v4.1-flash', 4096);
    unawaited(engine.close());
    await engine.close();
    expect(Directory('/proc/${child.pid}').existsSync(), isFalse);
  }, skip: !Platform.isLinux, timeout: const Timeout(Duration(seconds: 15)));
}
