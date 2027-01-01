/// A readable source of file bytes for multi-source download.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

abstract class ChunkSource {
  /// Stable id used for per-source concurrency accounting.
  String get id;

  /// How many parallel reads this source allows (disk=1-2, LAN http≈4-8).
  int get maxConcurrency;

  /// Optional measured speed in GB/s for scheduling; null if unknown.
  double? get speedGbps;

  /// Read exactly [length] bytes at [offset]. Throws on error/short read.
  Future<Uint8List> read(int offset, int length);

  /// Total size in bytes.
  Future<int> size();
}

/// An HTTP source that must honour `Range`. Used for LAN
/// devices sharing models and for web servers.
class HttpRangeChunkSource implements ChunkSource {
  @override
  final String id;
  final Uri uri;
  @override
  final int maxConcurrency;
  @override
  final double? speedGbps;
  final int _size;
  final HttpClient _client;

  /// A peer that accepts the connection but stops sending (suspended app,
  /// lost Wi-Fi) fails the chunk after this long instead of blocking forever.
  final Duration idleTimeout;

  /// Extra request headers (e.g. an Authorization token for gated files).
  final Map<String, String> headers;

  HttpRangeChunkSource(
    this.uri, {
    required int size,
    String? id,
    this.maxConcurrency = 4,
    this.speedGbps,
    this.headers = const {},
    this.idleTimeout = const Duration(seconds: 30),
    HttpClient? client,
  })  : id = id ?? uri.toString(),
        _size = size,
        _client = client ?? (HttpClient()..connectionTimeout = const Duration(seconds: 10));

  @override
  Future<int> size() async => _size;

  @override
  Future<Uint8List> read(int offset, int length) async {
    final req = await _client.getUrl(uri).timeout(idleTimeout);
    headers.forEach(req.headers.set);
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-${offset + length - 1}');
    final resp = await req.close().timeout(idleTimeout, onTimeout: () {
      req.abort();
      throw TimeoutException('No answer from ${uri.host}', idleTimeout);
    });
    if (resp.statusCode == HttpStatus.partialContent) {
      // "bytes 0-99/1234": another total is another version of the file.
      final range = resp.headers.value(HttpHeaders.contentRangeHeader);
      final total = int.tryParse(range?.split('/').last.trim() ?? '');
      if (total != null && total != _size) {
        await resp.listen(null).cancel();
        throw StateError('$id holds $total bytes, expected $_size');
      }
      final body = BytesBuilder(copy: false);
      await for (final chunk in resp.timeout(idleTimeout)) {
        body.add(chunk);
      }
      if (body.length != length) {
        throw StateError('range short read ${body.length}!=$length');
      }
      return body.takeBytes();
    }
    if (resp.statusCode == HttpStatus.ok) {
      // The server ignored Range and sends the whole file; keep our part only.
      if (resp.contentLength >= 0 && resp.contentLength != _size) {
        await resp.listen(null).cancel();
        throw StateError('$id holds ${resp.contentLength} bytes, '
            'expected $_size');
      }
      final body = BytesBuilder();
      var at = 0;
      await for (final chunk in resp.timeout(idleTimeout)) {
        final from = (offset - at).clamp(0, chunk.length);
        final to = (offset + length - at).clamp(0, chunk.length);
        body.add(chunk.sublist(from, to));
        at += chunk.length;
        if (body.length == length) return body.takeBytes();
      }
      throw StateError('full body too short $at');
    }
    throw StateError('HTTP ${resp.statusCode} for $uri');
  }
}
