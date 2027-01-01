import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/agent_sandbox.dart';

void main() {
  test('Linux workspace persists only within a session', () async {
    final a = AgentSandbox(AgentBackend.bubblewrap);
    final b = AgentSandbox(AgentBackend.bubblewrap);
    addTearDown(a.close);
    addTearDown(b.close);
    expect(await a.run('echo hello > note'), '\nexit 0');
    expect(await a.run('cat note && test ! -e /host && test ! -e /home'),
        'hello\n\nexit 0');
    expect(await b.run('test ! -e note'), '\nexit 0');
  }, skip: !Platform.isLinux || !File('/usr/bin/bwrap').existsSync());
  test('Bloodhut reuses one offline hut and deletes it', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final calls = <String>[];
    server.listen((req) async {
      calls.add('${req.method} ${req.uri.path}');
      final body = await utf8.decoder.bind(req).join();
      if (req.uri.path == '/huts') {
        expect(jsonDecode(body)['internet'], false);
        req.response.write('{"id":"abc"}');
      } else if (req.method == 'POST') {
        expect(jsonDecode(body)['cmd'], 'pwd');
        req.response.write('{"out":"/work","err":"","code":0}');
      }
      await req.response.close();
    });
    final a = AgentSandbox(AgentBackend.bloodhut, port: server.port);
    for (var i = 0; i < 2; i++) {
      expect(await a.run('pwd'), '/work\nexit 0');
    }
    await a.close();
    expect(calls, [
      'POST /huts',
      'POST /huts/abc/run',
      'POST /huts/abc/run',
      'DELETE /huts/abc'
    ]);
  });
}
