import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/services/download_service.dart';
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

    test('an outdated stored hash rejects at most one download', () async {
      hive.data['model_sha256'] = {
        'm.gguf': {'sha256': sha256Hex([1]), 'size': 1}
      };
      Future<String> get() => downloads.downloadModel(
          url: 'http://127.0.0.1:${server.port}/m.gguf', filename: 'm.gguf');
      await expectLater(get(), throwsA(isA<Exception>()));
      expect(downloads.activeDownloads, isEmpty);
      await get();
      expect(File('${dir.path}/m.gguf').lengthSync(), data.length);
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
