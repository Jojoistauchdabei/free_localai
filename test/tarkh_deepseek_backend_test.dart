import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/localmaxxer_engine.dart';
import 'package:privatelm/services/runtimes/engines/tarkh_engine.dart';
import 'package:privatelm/services/tarkh_deepseek_backend.dart';

/// Stands in for lmx-engine and does what the prompt says.
const _engine = r'''
import json, struct, sys, time
while header := sys.stdin.buffer.read(4):
    req = json.loads(sys.stdin.buffer.read(int.from_bytes(header, "little")))
    def send(kind, **kwargs):
        raw = json.dumps(dict(type=kind, id=req["id"], **kwargs)).encode()
        sys.stdout.buffer.write(struct.pack("<I", len(raw)) + raw)
        sys.stdout.buffer.flush()
    if req["type"] == "shutdown":
        break
    if req["type"] == "generate":
        prompt = req["messages"][-1]["content"]
        if prompt == "hang":
            send("gen_start", prompt_tokens=5, prefilled_tokens=0)
            continue
        if prompt == "slow":
            for n in range(8):
                time.sleep(.25)
                send("gen_progress", read=n, total=8)
        send("tokens", text="A first")
        send("tokens", text="Grüße", redo=True)
    send("done", stats=dict(context_used=9, tokens=2, ttft_ms=10, tok_s=0))
''';

void main() {
  late LocalMaxxerEngine engine;
  late TarkhDeepSeekBackend backend;

  setUp(() async {
    engine = LocalMaxxerEngine.fromProcess(
        await Process.start('python3', ['-I', '-c', _engine]),
        'deepseek-v4.1-flash',
        4096);
    backend = await TarkhDeepSeekBackend.serve(engine, 'm',
        keepAliveInterval: const Duration(milliseconds: 100));
    addTearDown(backend.close);
  });

  TarkhEngine client([Duration timeout = const Duration(seconds: 10)]) =>
      TarkhEngine(
          baseUrl: 'http://127.0.0.1:${backend.port}',
          generationTimeout: timeout);

  test('the app shows a draft live and ends with the revised text', () async {
    final streamed = StringBuffer();
    final reply = await client()
        .chat(prompt: 'hi', modelId: 'm', onToken: streamed.write);
    expect('$streamed', 'A first');
    expect(reply, 'Grüße');
  }, skip: !Platform.isLinux);

  test('other clients only ever get the final text', () async {
    final http = HttpClient();
    addTearDown(() => http.close(force: true));
    final request = await http.postUrl(
        Uri.parse('http://127.0.0.1:${backend.port}/v1/chat/completions'));
    request.write('{"stream":true,"messages":[{"role":"user","content":"hi"}]}');
    final body = await utf8.decoder.bind(await request.close()).join();
    expect(body, contains('"content":"Grüße"'));
    expect(body, isNot(contains('A first')));
    expect(body, isNot(contains('replacement')));
  }, skip: !Platform.isLinux);

  test('a slow prompt outlives the timeout of the client', () async {
    final reply = await client(const Duration(milliseconds: 800))
        .chat(prompt: 'slow', modelId: 'm'); // Two seconds without any text.
    expect(reply, 'Grüße');
  }, skip: !Platform.isLinux);

  test('a stuck engine ends the answer despite the keep-alives', () async {
    engine.stallLimit = const Duration(seconds: 1);
    await expectLater(
        client().chat(prompt: 'hang', modelId: 'm'),
        throwsA(isA<StateError>()
            .having((e) => e.message, 'message', contains('no progress'))));
    expect(await client().chat(prompt: 'hi', modelId: 'm'), 'Grüße');
  }, skip: !Platform.isLinux);

  test('stopping a streamed answer frees the engine for the next', () async {
    final handle = GenerationHandle();
    final stopped = expectLater(
        client().chat(prompt: 'hang', modelId: 'm', handle: handle),
        throwsA(anything));
    await _until(() => engine.promptTokens != null);
    handle.cancel();
    await stopped;
    await _until(() => engine.completionTokens != null); // the turn has ended
    expect(await client().chat(prompt: 'hi', modelId: 'm'), 'Grüße');
  }, skip: !Platform.isLinux);

  test('hanging up on a plain answer frees the engine, too', () async {
    Future<Socket> ask(String prompt) async {
      final socket = await Socket.connect('127.0.0.1', backend.port);
      final body = jsonEncode({
        'messages': [
          {'role': 'user', 'content': prompt}
        ]
      });
      socket.write('POST /v1/chat/completions HTTP/1.1\r\nHost: x\r\n'
          'Content-Length: ${body.length}\r\n\r\n$body');
      await socket.flush();
      return socket;
    }

    (await ask('hang')).destroy();
    await _until(() => engine.completionTokens != null);
    final answer = await utf8.decoder.bind(await ask('hi')).join();
    expect(answer, startsWith('HTTP/1.1 200'));
    final body = jsonDecode(answer.split('\r\n\r\n').last);
    expect(body['choices'][0]['message']['content'], 'Grüße');
  }, skip: !Platform.isLinux);
}

Future<void> _until(bool Function() done) async {
  for (var i = 0; i < 250 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(done(), isTrue);
}
