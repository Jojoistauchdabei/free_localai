/// Content hashes for downloaded model files.
///
/// Hugging Face publishes a SHA-256 for every LFS file (all large model
/// weights). We fetch it once, verify the finished download against it, and
/// remember the verified hash so a model can be trusted before it is loaded.
/// Files that were only partially downloaded or came from a broken peer are
/// rejected at that point.
library;

import 'dart:convert';
import 'dart:io';

final _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');
final _etagSha256Pattern = RegExp(r'^(?:W/)?(?:"([0-9a-f]{64})"|([0-9a-f]{64}))$',
    caseSensitive: false);

/// Splits a Hugging Face resolve URL into repo, revision and file path.
/// Example: `https://huggingface.co/Qwen/Qwen4/resolve/main/model.gguf`
/// → (`Qwen/Qwen4`, `main`, `model.gguf`).
({String repo, String revision, String path})? parseHuggingFaceUrl(
    String url) {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.toLowerCase() != 'huggingface.co' ||
      uri.userInfo.isNotEmpty ||
      (uri.hasPort && uri.port != 443)) return null;
  final parts = uri.pathSegments;
  final resolve = parts.indexOf('resolve');
  // owner/repo/resolve/<revision>/<path…
  if (resolve != 2 || parts.length < resolve + 3) return null;
  final revision = parts[resolve + 1];
  final path = parts.sublist(resolve + 2);
  if (parts[0].isEmpty || parts[1].isEmpty || revision.isEmpty ||
      path.any((part) => part.isEmpty || part == '.' || part == '..')) {
    return null;
  }
  return (
    repo: parts.sublist(0, resolve).join('/'),
    revision: revision,
    path: path.join('/'),
  );
}

/// SHA-256 of [path] from a Hugging Face tree API response, or null when the
/// entry is missing or not stored as an LFS object (non-LFS `oid` is a git
/// SHA-1, not a content SHA-256).
String? sha256FromHfTree(Object? tree, String path) {
  if (tree is! List) return null;
  for (final entry in tree) {
    if (entry is! Map || entry['path'] != path) continue;
    final lfs = entry['lfs'];
    if (lfs is Map) {
      final oid = lfs['oid'];
      if (oid is String && _sha256Pattern.hasMatch(oid.toLowerCase())) {
        return oid.toLowerCase();
      }
    }
    return null;
  }
  return null;
}

/// Extracts a SHA-256 from an `X-Linked-Etag` header value
/// (`"<hex>"` or `W/"<hex>"`), or null when it isn't a content hash.
String? sha256FromEtag(String? etag) {
  if (etag == null) return null;
  final match = _etagSha256Pattern.firstMatch(etag.trim());
  return (match?.group(1) ?? match?.group(2))?.toLowerCase();
}

/// Fetches the SHA-256 Hugging Face publishes for [url] (a resolve URL).
/// Returns null when the URL isn't on Hugging Face, the model is gated and
/// [authToken] is missing, or no hash is published.
Future<String?> fetchHfSha256(String url, {String? authToken}) async {
  final parsed = parseHuggingFaceUrl(url);
  if (parsed != null) {
    final api = Uri.https(
      'huggingface.co',
      '/api/models/${parsed.repo}/tree/${parsed.revision}',
      {'recursive': 'true'},
    );
    final body = await _get(api, authToken: authToken);
    if (body != null) {
      try {
        final hash = sha256FromHfTree(jsonDecode(body), parsed.path);
        if (hash != null) return hash;
      } catch (_) {}
    }
  }
  return sha256FromEtag(await _linkedEtag(url, authToken: authToken));
}

/// The lookup runs before a download starts, so a silent server must not
/// block it.
Duration hashLookupTimeout = const Duration(seconds: 10);

Future<String?> _get(Uri uri, {String? authToken}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    final request = await client.getUrl(uri).timeout(hashLookupTimeout);
    if (authToken != null && authToken.isNotEmpty) {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $authToken');
    }
    final response = await request.close().timeout(hashLookupTimeout);
    final body = await response
        .transform(utf8.decoder)
        .join()
        .timeout(hashLookupTimeout);
    if (response.statusCode != HttpStatus.ok) return null;
    return body;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

/// The `X-Linked-Etag` Hugging Face sends with its redirect to the storage
/// server. A plain `ETag` is no content hash: the storage server's one also
/// has 64 hex digits but names its own storage block.
Future<String?> _linkedEtag(String url, {String? authToken}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    final first = Uri.parse(url);
    var uri = first;
    // A renamed repository redirects to its new name first.
    for (var hop = 0; hop < 5; hop++) {
      final request = await client.headUrl(uri).timeout(hashLookupTimeout);
      request.followRedirects = false;
      if (authToken != null &&
          authToken.isNotEmpty &&
          uri.origin == first.origin) {
        request.headers
            .set(HttpHeaders.authorizationHeader, 'Bearer $authToken');
      }
      final response = await request.close().timeout(hashLookupTimeout);
      await response.drain<void>().timeout(hashLookupTimeout);
      final linked = response.headers.value('x-linked-etag');
      if (linked != null) return linked;
      final next = response.headers.value(HttpHeaders.locationHeader);
      if (!response.isRedirect || next == null) return null;
      uri = uri.resolve(next);
    }
    return null;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}
