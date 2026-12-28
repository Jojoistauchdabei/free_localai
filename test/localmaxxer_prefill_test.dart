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
}
