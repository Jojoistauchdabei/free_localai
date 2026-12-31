import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Runs flint_router.dart in front of two fake nodes.
void main() {
  test('one bad or slow request does not take the replicas down', () async {
    var generated = 0;
    final nodes = <HttpServer>[];
    for (var i = 0; i < 2; i++) {
      final node = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      nodes.add(node);
      node.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        if (request.uri.path != '/health') generated++;
        if (body == 'bad') request.response.statusCode = 503;
        if (body == 'slow') await Future.delayed(const Duration(seconds: 2));
        request.response.write('{"status":"ok"}');
        unawaited(request.response.close().catchError((_) {}));
      });
      addTearDown(() => node.close(force: true));
    }
    final free = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = free.port;
    await free.close();
    final flutter = Platform.environment['FLUTTER_ROOT'];
    final router = await Process.start(
      flutter == null ? 'dart' : '$flutter/bin/cache/dart-sdk/bin/dart',
      ['flint_router.dart'],
      environment: {
        'FLINT_NODES':
            nodes.map((n) => 'http://127.0.0.1:${n.port}').join(','),
        'FLINT_ROUTER_PORT': '$port',
        'FLINT_ANSWER_SECONDS': '1',
      },
    );
    addTearDown(router.kill);
    unawaited(router.stderr.drain<void>());
    await router.stdout
        .transform(utf8.decoder)
        .firstWhere((line) => line.contains('[router]'))
        .timeout(const Duration(seconds: 60));

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    Future<int> ask(String body) async {
      final request = await client
          .postUrl(Uri.parse('http://127.0.0.1:$port/v1/chat/completions'));
      request.write(body);
      final response = await request.close();
      await response.drain<void>();
      return response.statusCode;
    }

    expect(await ask('bad'), 503);
    expect(generated, 2, reason: 'tried on both nodes');
    expect(await ask('good'), 200);
    generated = 0;
    expect(await ask('slow'), 504);
    expect(generated, 1, reason: 'a slow answer is not generated twice');
    expect(await ask('good'), 200);
  }, timeout: const Timeout(Duration(seconds: 90)), skip: Platform.isWindows);
}
