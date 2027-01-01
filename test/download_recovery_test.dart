import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/services/download_service.dart' hide DownloadProgress;
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/lan_model_share_service.dart';
import 'package:privatelm/services/storage/chunk_source.dart';
import 'package:privatelm/services/storage/model_integrity.dart';
import 'package:privatelm/services/storage/multi_source_downloader.dart';
import 'package:privatelm/services/storage/sha256.dart';

class _Hive extends HiveService {
  final data = <String, dynamic>{};
  @override
  T? getSetting<T>(String key, {T? defaultValue}) =>
      (data[key] ?? defaultValue) as T?;
  @override
  Future<void> setSetting(String key, dynamic value) async => data[key] = value;
}

class _Downloads extends DownloadService {
  _Downloads(this.path);
  final String path;
  @override
  Future<String> get modelsDir async => path;
}

class _Source implements ChunkSource {
  _Source(this.id, this.data, {this.fail = 0});
  @override
  final String id;
  final Uint8List data;
  int fail;
  int reads = 0;
  @override
  int get maxConcurrency => 4;
  @override
  double? get speedGbps => null;
  @override
  Future<int> size() async => data.length;
  @override
  Future<Uint8List> read(int offset, int length) async {
    reads++;
    if (fail-- > 0) throw StateError('connection lost');
    return Uint8List.sublistView(data, offset, offset + length);
  }
}

class _FullDisk implements RandomAccessFile {
  _FullDisk(this.file);
  final RandomAccessFile file;
  @override
  Future<RandomAccessFile> writeFrom(List<int> b, [int s = 0, int? e]) async {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    throw const FileSystemException('No space left on device');
  }

  @override
  Future<RandomAccessFile> truncate(int length) => file.truncate(length);
  @override
  Future<RandomAccessFile> setPosition(int p) => file.setPosition(p);
  @override
  Future<void> close() => file.close();
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _FullDiskFile implements File {
  _FullDiskFile(this.file);
  final File file;
  @override
  String get path => file.path;
  @override
  Future<bool> exists() => file.exists();
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      _FullDisk(await file.open(mode: mode));
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) => file.delete();
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

base class _Disk extends IOOverrides {
  @override
  File createFile(String path) => path.endsWith('full.gguf.part')
      ? _FullDiskFile(super.createFile(path))
      : super.createFile(path);
}

void main() {
  late Directory dir;
  final data = Uint8List.fromList(List.generate(1 << 20, (i) => i % 251));

  setUp(() async => dir = await Directory.systemTemp.createTemp('dl_recovery'));
  tearDown(() async {
    Get.reset();
    hashLookupTimeout = const Duration(seconds: 10);
    await dir.delete(recursive: true);
  });

  test('a single source is retried after a failed chunk', () async {
    final target = File('${dir.path}/a.gguf');
    await MultiSourceDownloader().download(
        sources: [_Source('peer', data, fail: 1)],
        totalSize: data.length,
        target: target,
        chunkSize: 65536).timeout(const Duration(seconds: 5));
    expect(await target.readAsBytes(), data);
  });

  test('a lost single source fails and leaves nothing behind', () async {
    await expectLater(
        MultiSourceDownloader().download(
            sources: [_Source('peer', data, fail: 1000)],
            totalSize: data.length,
            target: File('${dir.path}/a.gguf'),
            chunkSize: 65536).timeout(const Duration(seconds: 5)),
        throwsA(isA<MultiSourceException>()));
    expect(dir.listSync(), isEmpty);
  });

  test('a full disk stops the transfer early and frees the space', () async {
    final source = _Source('a', data);
    await IOOverrides.runWithIOOverrides(
        () => expectLater(
            MultiSourceDownloader().download(
                sources: [source],
                totalSize: data.length,
                target: File('${dir.path}/full.gguf'),
                chunkSize: 16384),
            throwsA(isA<FileSystemException>())),
        _Disk());
    expect(source.reads, lessThanOrEqualTo(8), reason: 'of 64 chunks');
    expect(dir.listSync(), isEmpty);
  });

  test('a transfer can be cancelled', () async {
    var seen = 0;
    await expectLater(
        MultiSourceDownloader().download(
            sources: [_Source('a', data)],
            totalSize: data.length,
            target: File('${dir.path}/a.gguf'),
            chunkSize: 16384,
            onProgress: (p) => seen = p.chunksDone,
            isCancelled: () => seen >= 5),
        throwsA(isA<MultiSourceCancelled>()));
    expect(dir.listSync(), isEmpty);
  });

  test('a paused transfer fetches only the missing chunks later', () async {
    final target = File('${dir.path}/a.gguf');
    Future<String> run(_Source source, String id, bool Function() stop,
            [void Function(DownloadProgress)? onProgress]) =>
        MultiSourceDownloader().download(
            sources: [source],
            totalSize: data.length,
            target: target,
            chunkSize: 16384,
            resumeId: id,
            onProgress: onProgress,
            isCancelled: stop);
    final first = _Source('a', data);
    await expectLater(run(first, 'v1', () => first.reads >= 20),
        throwsA(isA<MultiSourceCancelled>()));
    expect(target.existsSync(), isFalse);

    final second = _Source('a', data);
    DownloadProgress? start;
    await run(second, 'v1', () => false, (p) => start ??= p);
    expect(second.reads, inInclusiveRange(40, 50), reason: 'of 64 chunks');
    expect(start!.bytesDone, greaterThan(10 * 16384));
    expect(target.readAsBytesSync(), data);
    expect(dir.listSync(), hasLength(1));
  });

  test('a paused transfer of another version is not continued', () async {
    final target = File('${dir.path}/a.gguf');
    final old = _Source('a', data);
    await expectLater(
        MultiSourceDownloader().download(
            sources: [old],
            totalSize: data.length,
            target: target,
            chunkSize: 16384,
            resumeId: 'v1',
            isCancelled: () => old.reads >= 20),
        throwsA(isA<MultiSourceCancelled>()));
    final fresh = Uint8List.fromList([for (final b in data) 255 - b]);
    await MultiSourceDownloader().download(
        sources: [_Source('a', fresh)],
        totalSize: data.length,
        target: target,
        chunkSize: 16384,
        resumeId: 'v2');
    expect(target.readAsBytesSync(), fresh);
  });

  group('devices with different versions', () {
    Future<(LanModelPeer, HttpServer)> peer(String address, Uint8List file) async {
      final server = await HttpServer.bind(address, 0);
      server.listen((q) async {
        final range = LanModelShareService.parseRangeHeader(
            q.headers.value(HttpHeaders.rangeHeader), file.length);
        final (start, end) = range ?? (0, file.length - 1);
        if (range != null) {
          q.response.statusCode = HttpStatus.partialContent;
          q.response.headers
              .set('Content-Range', 'bytes $start-$end/${file.length}');
        }
        q.response.contentLength = end - start + 1;
        if (q.method != 'HEAD') {
          q.response.add(Uint8List.sublistView(file, start, end + 1));
        }
        await q.response.close();
      });
      return (
        LanModelPeer(
            host: address, port: server.port, name: address, models: const []),
        server
      );
    }

    test('are never mixed into one file', () async {
      Get.put<HiveService>(_Hive());
      Get.put<DownloadService>(_Downloads(dir.path));
      final big = Uint8List(12 << 20)..fillRange(0, 12 << 20, 1);
      final sameSize = Uint8List(12 << 20)..fillRange(0, 12 << 20, 2);
      final longer = Uint8List(13 << 20)..fillRange(0, 13 << 20, 3);
      final peers = [
        await peer('127.0.0.1', big),
        await peer('127.0.0.2', sameSize),
        await peer('127.0.0.3', longer),
        await peer('127.0.0.4', big),
      ];
      addTearDown(() async {
        for (final (_, server) in peers) {
          await server.close(force: true);
        }
      });
      final error = await LanModelShareService()
          .downloadMulti('m.gguf', [for (final (p, _) in peers) p]);
      expect(error, isNull);
      expect(File('${dir.path}/m.gguf').readAsBytesSync(), big);
    });

    test('a file of another size is refused', () async {
      final (p, server) = await peer('127.0.0.1', data);
      addTearDown(() => server.close(force: true));
      await expectLater(
          HttpRangeChunkSource(Uri.parse('http://${p.host}:${p.port}/m'),
                  size: data.length - 1)
              .read(0, 10),
          throwsA(isA<StateError>()));
    });

    test('the hash of an earlier local copy does not block a new one',
        () async {
      Get.put<HiveService>(_Hive()
        ..data['model_sha256'] = {
          'm.gguf': {'sha256': sha256Hex([1]), 'size': data.length}
        });
      Get.put<DownloadService>(_Downloads(dir.path));
      final (p, server) = await peer('127.0.0.1', data);
      addTearDown(() => server.close(force: true));
      expect(await LanModelShareService().downloadMulti('m.gguf', [p]), isNull);
      expect(File('${dir.path}/m.gguf').readAsBytesSync(), data);
    });
  });

  test('a peer that accepts but never answers fails the read', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((_) {});
    await expectLater(
        HttpRangeChunkSource(Uri.parse('http://127.0.0.1:${server.port}/m'),
                size: 10, idleTimeout: const Duration(milliseconds: 200))
            .read(0, 10),
        throwsA(isA<TimeoutException>()));
    await server.close(force: true);
  });

  test('LAN copy survives one dropped connection from its only peer', () async {
    Get.put<HiveService>(_Hive());
    Get.put<DownloadService>(_Downloads(dir.path));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var gets = 0;
    server.listen((q) async {
      if (q.method != 'HEAD' && ++gets == 1) {
        (await q.response.detachSocket(writeHeaders: false)).destroy();
        return;
      }
      q.response.contentLength = data.length;
      if (q.method != 'HEAD') {
        q.response.statusCode = HttpStatus.partialContent;
        q.response.add(data);
      }
      await q.response.close();
    });
    final lan = LanModelShareService();
    final error = await lan.downloadMulti('m.gguf', [
      LanModelPeer(
          host: '127.0.0.1',
          port: server.port,
          name: 'p',
          models: const ['m.gguf'])
    ]).timeout(const Duration(seconds: 10));
    await server.close(force: true);
    expect(error, isNull);
    expect(lan.activeTransfers, isEmpty);
    expect(File('${dir.path}/m.gguf').lengthSync(), data.length);
  });

  group('download service', () {
    late HttpServer server;
    late _Hive hive;
    late _Downloads downloads;
    var silent = false;
    setUp(() async {
      silent = false;
      hive = _Hive();
      Get.put<HiveService>(hive);
      downloads = _Downloads(dir.path);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((q) async {
        if (silent) return;
        q.response.contentLength = data.length;
        if (q.method != 'HEAD') q.response.add(data);
        await q.response.close();
      });
    });
    tearDown(() => server.close(force: true));

    test('the hash of an earlier copy does not delete a download', () async {
      hive.data['model_sha256'] = {
        'm.gguf': {'sha256': sha256Hex([1]), 'size': 1}
      };
      Future<String> get() => downloads.downloadModel(
          url: 'http://127.0.0.1:${server.port}/m.gguf', filename: 'm.gguf');
      await get();
      expect(downloads.activeDownloads, isEmpty);
      expect(File('${dir.path}/m.gguf').lengthSync(), data.length);
    });

    test('an outdated published hash rejects at most one download', () async {
      hive.data['model_sha_expected'] = {'m.gguf': sha256Hex([1])};
      Future<String> get() => downloads.downloadModel(
          url: 'http://127.0.0.1:${server.port}/m.gguf', filename: 'm.gguf');
      await expectLater(get(), throwsA(isA<Exception>()));
      expect(downloads.activeDownloads, isEmpty);
      await get();
      expect(File('${dir.path}/m.gguf').lengthSync(), data.length);
    });

    test('the speed of a resumed download leaves out the earlier bytes',
        () async {
      File('${dir.path}/m.gguf.download').writeAsBytesSync(data.sublist(4096));
      final slow = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => slow.close(force: true));
      final rest = Completer<void>();
      slow.listen((q) async {
        final range = q.headers.value(HttpHeaders.rangeHeader);
        if (range == null) return q.response.close();
        q.response.bufferOutput = false;
        q.response.statusCode = HttpStatus.partialContent;
        q.response.contentLength = 4096;
        q.response.headers.set('Content-Range',
            'bytes ${data.length - 4096}-${data.length - 1}/${data.length}');
        q.response.add(Uint8List(2048));
        await rest.future;
        q.response.add(Uint8List(2048));
        await q.response.close();
      });
      final speeds = <double>[];
      final done = downloads.downloadModel(
          url: 'http://127.0.0.1:${slow.port}/m.gguf', filename: 'm.gguf');
      downloads.activeDownloads['m.gguf']!.bytesPerSecond.listen(speeds.add);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      rest.complete();
      await done;
      expect(speeds, isNotEmpty);
      // 2 kB after half a second, not the whole megabyte.
      expect(speeds.last, lessThan(20000));
    });

    test('deleting a model forgets everything about it', () async {
      for (final name in [
        'm.gguf', 'm.gguf.sha256', 'm.gguf.multi', 'm.gguf.multi.json', //
        'other.gguf',
      ]) {
        File('${dir.path}/$name').writeAsStringSync('x');
      }
      hive.data['model_sha256'] = {'m.gguf': {}, 'other.gguf': {}};
      await downloads.deleteModel('m.gguf');
      expect(dir.listSync().map((f) => f.uri.pathSegments.last),
          ['other.gguf']);
      expect((hive.data['model_sha256'] as Map).keys, ['other.gguf']);
      for (final name in ['../x.gguf', '..', r'a\b', '']) {
        await expectLater(downloads.deleteModel(name), throwsArgumentError);
      }
    });

    test('a paused download from several devices keeps its progress',
        () async {
      final file = Uint8List(40 << 20)..fillRange(0, 40 << 20, 7);
      final chunks = <int>[];
      var paused = false;
      final source = await HttpServer.bind(InternetAddress.anyIPv4, 0);
      addTearDown(() => source.close(force: true));
      source.listen((q) async {
        final (start, end) = LanModelShareService.parseRangeHeader(
                q.headers.value(HttpHeaders.rangeHeader), file.length) ??
            (0, file.length - 1);
        if (q.method != 'HEAD' && end - start > 16384) {
          chunks.add(start);
          // Let some chunks finish, then pause while the others still run.
          if (!paused && start >= 8 << 20) {
            await Future<void>.delayed(const Duration(milliseconds: 300));
          }
        }
        q.response.statusCode =
            q.method == 'HEAD' ? HttpStatus.ok : HttpStatus.partialContent;
        q.response.contentLength = end - start + 1;
        q.response.headers
            .set('Content-Range', 'bytes $start-$end/${file.length}');
        if (q.method != 'HEAD') {
          q.response.add(Uint8List.sublistView(file, start, end + 1));
        }
        await q.response.close();
      });
      Get.put<DownloadService>(downloads);
      final lan = Get.put(LanModelShareService());
      lan.peers.add(LanModelPeer(
          host: '127.0.0.2',
          port: source.port,
          name: 'p',
          models: const ['m.gguf']));
      Future<String> get() => downloads.downloadModel(
          url: 'http://127.0.0.1:${source.port}/m.gguf', filename: 'm.gguf');

      final first = get();
      downloads.activeDownloads['m.gguf']!.downloadedBytes.listen((bytes) {
        if (bytes >= 8 << 20) downloads.pauseDownload('m.gguf');
      });
      expect(await first, 'PAUSED');
      paused = true;
      chunks.clear();
      lan.peers.clear(); // The other device is gone; the internet is enough.
      // Finishing would show a toast, which needs a window. So pause again.
      final second = get();
      final seen = <int>[];
      downloads.activeDownloads['m.gguf']!.downloadedBytes.listen((bytes) {
        seen.add(bytes);
        downloads.pauseDownload('m.gguf');
      });
      expect(await second, 'PAUSED');
      expect(seen.first, greaterThanOrEqualTo(12 << 20));
      expect(chunks, isNot(contains(0)));
    });

    test('pause works while the hash lookup gets no answer', () async {
      silent = true;
      hashLookupTimeout = const Duration(milliseconds: 300);
      final result = downloads.downloadModel(
          url: 'http://127.0.0.1:${server.port}/m.gguf', filename: 'm.gguf');
      downloads.pauseDownload('m.gguf');
      expect(await result.timeout(const Duration(seconds: 5)), 'PAUSED');
      expect(downloads.activeDownloads, isEmpty);
    });

    test('a found model is read in place but never deleted', () async {
      final other = await Directory('${dir.path}/nas').create();
      final file = File('${other.path}/x.gguf')..writeAsStringSync('weights');
      downloads.externalPaths['x.gguf'] = file.path;
      expect(await downloads.modelPath('x.gguf'), file.path);
      expect(await downloads.ownPath('x.gguf'), '${dir.path}/x.gguf');
      await downloads.deleteModel('x.gguf');
      expect(file.existsSync(), isTrue);
    });
  });
}
