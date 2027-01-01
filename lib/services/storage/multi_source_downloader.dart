/// Multi-source chunked downloader — your "Steam on NAS + local PC, pull in
/// parallel" idea.
///
/// Splits a file into aligned chunks; each chunk is fetched from one of
/// several identical [ChunkSource]s; per-source concurrency is capped;
/// failed chunks are re-queued (work-stealing, preferring a *different*
/// source); progress is reported; integrity is verified (always whole-file
/// SHA-256 at the end). Output is assembled to a temp file and atomically
/// renamed. A cancelled transfer with a `resumeId` continues later.
///
/// HONEST LIMIT: real speed = min(sum of *independent* source bandwidth,
/// target disk write, this client's NIC). Parallel sources only help when
/// they are genuinely separate storage/links; reading the same slow disk
/// twice does not make it faster.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'chunk_source.dart';
import 'file_manifest.dart';
import 'sha256.dart';

class DownloadProgress {
  final int chunksDone;
  final int chunksTotal;
  final int bytesDone;
  final int bytesTotal;
  final double bytesPerSecond; // since this start, without resumed bytes

  const DownloadProgress({
    required this.chunksDone,
    required this.chunksTotal,
    required this.bytesDone,
    required this.bytesTotal,
    required this.bytesPerSecond,
  });

  double get fraction =>
      bytesTotal <= 0 ? 0 : (bytesDone / bytesTotal).clamp(0, 1).toDouble();
}

class MultiSourceException implements Exception {
  final String message;
  const MultiSourceException(this.message);
  @override
  String toString() => 'MultiSourceException: $message';
}

/// Thrown when `isCancelled` stopped the transfer.
class MultiSourceCancelled extends MultiSourceException {
  const MultiSourceCancelled() : super('cancelled');
}

/// Devices can hold different versions of a model under one name, and mixing
/// them gives a broken file. Compares samples from across the file and keeps
/// the sources that agree with the first one that answers.
///
/// The returned id stands for that content, see `resumeId`.
Future<({List<ChunkSource> sources, String id})> matchingSources(
    List<ChunkSource> sources, int totalSize) async {
  const count = 8;
  final length = totalSize < 16384 ? totalSize : 16384;
  Future<String?> sample(ChunkSource source) async {
    try {
      final parts = await Future.wait([
        for (var i = 0; i < count; i++)
          source.read((totalSize - length) * i ~/ (count - 1), length),
      ]).timeout(const Duration(seconds: 20));
      return sha256Hex([for (final part in parts) ...part]);
    } catch (_) {
      return null; // Not reachable, or a file of another size.
    }
  }

  final samples = await Future.wait(sources.map(sample));
  final id = samples.nonNulls.firstOrNull;
  if (id == null) throw const MultiSourceException('no source answers');
  return (
    sources: [
      for (var i = 0; i < sources.length; i++)
        if (samples[i] == id) sources[i],
    ],
    id: '$totalSize:$id',
  );
}

/// Suffix of a cancelled transfer that can be resumed. Its finished chunks
/// are listed in a `.json` file next to it.
const resumablePartSuffix = '.multi';

class MultiSourceDownloader {
  /// Retries per chunk before giving up.
  final int maxAttemptsPerChunk;

  MultiSourceDownloader({this.maxAttemptsPerChunk = 3});

  /// Download [totalSize] bytes from [sources] (all hold identical content)
  /// into [target]; returns final whole-file SHA-256 (hex).
  ///
  /// With a [resumeId] a cancelled transfer keeps its chunks, and the next
  /// one with the same id fetches only the rest.
  Future<String> download({
    required List<ChunkSource> sources,
    required int totalSize,
    required File target,
    String? expectedSha256,
    int chunkSize = kDefaultChunkSize,
    String? resumeId,
    void Function(DownloadProgress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    if (sources.isEmpty) throw const MultiSourceException('no sources');
    final effChunk = chunkSize > 0 ? chunkSize : kDefaultChunkSize;
    final chunks = planChunks(totalSize, chunkSize: effChunk);

    final tmp = File(
        '${target.path}${resumeId == null ? '.part' : resumablePartSuffix}');
    final state = File('${tmp.path}.json');

    if (chunks.isEmpty) {
      await tmp.writeAsBytes(const []);
      await _atomicMove(tmp, target);
      return sha256Hex(const []);
    }

    // Honesty: confirm every source really has the same total size.
    final sizes = await Future.wait(sources.map((s) => s.size()));
    for (var i = 0; i < sources.length; i++) {
      if (sizes[i] != totalSize) {
        throw MultiSourceException(
            'source ${sources[i].id} size ${sizes[i]} != $totalSize');
      }
    }

    final doneChunks = <int>{};
    if (resumeId != null) {
      try {
        final saved = jsonDecode(await state.readAsString()) as Map;
        if (saved['id'] == resumeId &&
            saved['chunkSize'] == effChunk &&
            await tmp.length() == totalSize) {
          doneChunks.addAll((saved['done'] as List)
              .cast<int>()
              .where((i) => i >= 0 && i < chunks.length));
        }
      } catch (_) {
        // Nothing usable from an earlier transfer.
      }
      if (doneChunks.isEmpty && await state.exists()) await state.delete();
    }
    final out = await tmp.open(
        mode: doneChunks.isEmpty ? FileMode.write : FileMode.append);
    if (doneChunks.isEmpty) await out.truncate(totalSize);

    // Serialize writes (chunks are disjoint but RandomAccessFile isn't
    // concurrent-safe). Reads happen in parallel; writes are queued.
    // Each chunk waits for its own write, so memory stays bounded when the
    // network is faster than the disk.
    Object? error;
    Future<void> writeChain = Future.value();
    Future<void> enqueueWrite(int offset, Uint8List data) =>
        writeChain = writeChain.then((_) async {
          if (error != null) return;
          try {
            await out.setPosition(offset);
            await out.writeFrom(data);
          } catch (e) {
            // A full or failing disk won't get better with another source.
            error ??= e;
          }
        });

    final inFlight = <String, int>{for (final s in sources) s.id: 0};
    final cap = <String, int>{
      for (final s in sources) s.id: s.maxConcurrency.clamp(1, 64),
    };

    final queue = <int>[
      for (var i = 0; i < chunks.length; i++)
        if (!doneChunks.contains(i)) i,
    ];

    var chunksDone = chunks.length - queue.length;
    var bytesDone = 0;
    for (final i in doneChunks) {
      bytesDone += chunks[i].length;
    }
    final resumedBytes = bytesDone;

    final attempts = <int, int>{};
    final lastFailedSource = <int, String>{};
    final sw = Stopwatch()..start();

    var active = 0;
    final done = Completer<void>();

    void report() {
      onProgress?.call(DownloadProgress(
        chunksDone: chunksDone,
        chunksTotal: chunks.length,
        bytesDone: bytesDone,
        bytesTotal: totalSize,
        bytesPerSecond: sw.elapsedMilliseconds <= 0
            ? 0
            : (bytesDone - resumedBytes) * 1000 / sw.elapsedMilliseconds,
      ));
    }

    ChunkSource? pickSource(String? avoidId) {
      ChunkSource? best;
      var bestFree = -1;
      var bestSpeed = -1.0;
      for (final s in sources) {
        if (s.id == avoidId) continue;
        final free = cap[s.id]! - inFlight[s.id]!;
        if (free <= 0) continue;
        final speed = s.speedGbps ?? 0;
        if (free > bestFree || (free == bestFree && speed > bestSpeed)) {
          best = s;
          bestFree = free;
          bestSpeed = speed;
        }
      }
      return best;
    }

    void finishIfIdle() {
      if (done.isCompleted) return;
      if (error != null) {
        done.completeError(error!);
      } else if (active == 0 && queue.isEmpty) {
        done.complete();
      }
    }

    void tick() {
      if (error != null) return;
      while (queue.isNotEmpty) {
        // With nothing running there is no callback to wait for, so the
        // source that just failed has to be tried again.
        final src = pickSource(lastFailedSource[queue.first]) ??
            (active == 0 ? pickSource(null) : null);
        if (src == null) break; // no free capacity; wait for a callback
        final idx = queue.removeAt(0);
        final chunk = chunks[idx];
        inFlight[src.id] = inFlight[src.id]! + 1;
        active++;
        () async {
          try {
            final data = await src.read(chunk.offset, chunk.length);
            if (data.length != chunk.length) {
              throw StateError('short read ${data.length}!=${chunk.length}');
            }
            if (isCancelled?.call() ?? false) {
              error ??= const MultiSourceCancelled();
            }
            await enqueueWrite(chunk.offset, data);
            inFlight[src.id] = inFlight[src.id]! - 1;
            active--;
            if (error == null) {
              chunksDone++;
              doneChunks.add(idx);
              bytesDone += chunk.length;
              report();
            }
          } catch (e) {
            inFlight[src.id] = inFlight[src.id]! - 1;
            active--;
            final n = (attempts[idx] ?? 0) + 1;
            attempts[idx] = n;
            lastFailedSource[idx] = src.id;
            if (isCancelled?.call() ?? false) {
              error ??= const MultiSourceCancelled();
            } else if (n >= maxAttemptsPerChunk) {
              error ??= MultiSourceException('chunk $idx failed after $n attempts: $e');
            } else {
              queue.add(idx); // re-queue; prefer another source
            }
          }
          tick();
          finishIfIdle();
        }();
      }
      finishIfIdle();
    }

    tick();

    try {
      try {
        await done.future;
      } finally {
        await writeChain;
        await out.close();
      }

      // Verify whole-file SHA-256 (one extra read pass).
      final actual = await sha256File(tmp);
      if (expectedSha256 != null &&
          actual.toLowerCase() != expectedSha256.toLowerCase()) {
        throw MultiSourceException(
            'whole-file sha256 mismatch: got $actual want $expectedSha256');
      }
      await _atomicMove(tmp, target);
      if (resumeId != null && await state.exists()) await state.delete();
      return actual;
    } catch (e) {
      if (e is MultiSourceCancelled &&
          resumeId != null &&
          doneChunks.isNotEmpty) {
        await state.writeAsString(
            jsonEncode({
              'id': resumeId,
              'chunkSize': effChunk,
              'done': doneChunks.toList(),
            }),
            flush: true);
        rethrow;
      }
      // Never leave a multi-GB leftover behind, above all on a full disk.
      for (final file in [tmp, if (resumeId != null) state]) {
        try {
          await file.delete();
        } catch (_) {}
      }
      rethrow;
    }
  }

  Future<void> _atomicMove(File tmp, File target) async {
    await tmp.rename(target.path); // Replaces an existing file.
  }
}

/// Streaming SHA-256 of a file (one read pass). Lowercase hex.
Future<String> sha256File(File file) async {
  final d = Sha256Digest();
  await for (final chunk in file.openRead()) {
    d.add(chunk);
  }
  return _hex(d.finish());
}

String _hex(Uint8List bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}
