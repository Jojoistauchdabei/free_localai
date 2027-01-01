import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/lan_model_share_service.dart';
import 'package:privatelm/services/storage/model_integrity.dart';

void main() {
  group('Hugging Face URL parsing', () {
    test('splits repo, revision and path', () {
      final parsed = parseHuggingFaceUrl(
          'https://huggingface.co/Qwen/Qwen4-35B-A3B-GGUF/resolve/main/UD-Q4/file.gguf');
      expect(parsed?.repo, 'Qwen/Qwen4-35B-A3B-GGUF');
      expect(parsed?.revision, 'main');
      expect(parsed?.path, 'UD-Q4/file.gguf');
    });

    test('rejects non-HF and non-resolve URLs', () {
      expect(parseHuggingFaceUrl('https://example.com/model.gguf'), isNull);
      expect(
          parseHuggingFaceUrl(
              'https://huggingface.co/Qwen/Qwen4-35B-A3B-GGUF'),
          isNull);
    });

    test('rejects insecure, spoofed, credentialed and malformed URLs', () {
      for (final url in [
        'http://huggingface.co/Qwen/Qwen4/resolve/main/model.gguf',
        'https://huggingface.co.example.com/Qwen/Qwen4/resolve/main/model.gguf',
        'https://user@huggingface.co/Qwen/Qwen4/resolve/main/model.gguf',
        'https://huggingface.co/Qwen/Qwen4/resolve/main/../model.gguf',
        'https://huggingface.co/Qwen/Qwen4/resolve/main/',
      ]) {
        expect(parseHuggingFaceUrl(url), isNull, reason: url);
      }
    });
  });

  group('hash extraction', () {
    const hash =
        '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

    test('takes the LFS sha256 for the matching path', () {
      final tree = [
        {'path': 'other.gguf', 'lfs': {'oid': 'f' * 64}},
        {'path': 'model.gguf', 'lfs': {'oid': hash}},
      ];
      expect(sha256FromHfTree(tree, 'model.gguf'), hash);
    });

    test('returns null for non-LFS entries (git sha1 only)', () {
      final tree = [
        {'path': 'config.json', 'oid': 'abc123'},
      ];
      expect(sha256FromHfTree(tree, 'config.json'), isNull);
    });

    test('returns null when the path is missing', () {
      expect(sha256FromHfTree(const [], 'model.gguf'), isNull);
    });

    test('reads a sha256 out of an ETag', () {
      expect(sha256FromEtag('"$hash"'), hash);
      expect(sha256FromEtag('W/"$hash"'), hash);
      expect(sha256FromEtag(' $hash '), hash);
      expect(sha256FromEtag('"not-a-hash"'), isNull);
      expect(sha256FromEtag('"$hash"junk'), isNull);
      expect(sha256FromEtag('"$hash'), isNull);
      expect(sha256FromEtag(null), isNull);
    });
  });

  group('hash lookup', () {
    late HttpServer server;
    late Map<String, void Function(HttpResponse)> routes;
    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        routes[request.uri.path]!(request.response);
        await request.response.close();
      });
    });
    tearDown(() => server.close(force: true));
    Future<String?> lookup(String path) =>
        fetchHfSha256('http://127.0.0.1:${server.port}$path');
    void Function(HttpResponse) redirect(String to, [String? linked]) => (r) {
          r.statusCode = HttpStatus.found;
          r.headers.set('location', to);
          if (linked != null) r.headers.set('x-linked-etag', '"$linked"');
        };

    test('the storage server\'s ETag is not taken for the content hash',
        () async {
      routes = {
        '/old': redirect('/new'),
        '/new': redirect('/storage', 'a' * 64),
        '/plain': redirect('/storage'),
        '/storage': (r) => r.headers.set('etag', '"${'b' * 64}"'),
      };
      expect(await lookup('/new'), 'a' * 64);
      expect(await lookup('/old'), 'a' * 64, reason: 'renamed repository');
      expect(await lookup('/plain'), isNull);
      expect(await lookup('/storage'), isNull);
    });
  });

  group('LAN range parsing', () {
    test('parses standard, open-ended and suffix ranges', () {
      expect(LanModelShareService.parseRangeHeader('bytes=0-99', 1000), (0, 99));
      expect(
          LanModelShareService.parseRangeHeader('bytes=900-', 1000), (900, 999));
      expect(
          LanModelShareService.parseRangeHeader('bytes=-100', 1000), (900, 999));
    });

    test('clamps the end and rejects unsatisfiable ranges', () {
      expect(
          LanModelShareService.parseRangeHeader('bytes=900-5000', 1000),
          (900, 999));
      expect(
          LanModelShareService.parseRangeHeader('bytes=1000-', 1000), isNull);
      expect(LanModelShareService.parseRangeHeader('items=0-1', 1000), isNull);
      expect(LanModelShareService.parseRangeHeader(null, 1000), isNull);
    });
  });
}
