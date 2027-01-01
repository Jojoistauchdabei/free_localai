import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/controllers/model_controller.dart';
import 'package:privatelm/controllers/settings_controller.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/main.dart' show validateLastModel;
import 'package:privatelm/models/ai_model.dart';
import 'package:privatelm/services/download_service.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/local_image_service.dart';
import 'package:privatelm/services/model_finder.dart';

class _Hive extends HiveService {
  final data = <String, dynamic>{};
  @override
  T? getSetting<T>(String key, {T? defaultValue}) =>
      (data[key] ?? defaultValue) as T?;
  @override
  Future<void> setSetting(String key, dynamic value) async => data[key] = value;
}

/// A disk that needs a moment for every write.
class _SlowFile implements File {
  int written = 0;
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      _SlowHandle(this);
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _SlowHandle implements RandomAccessFile {
  _SlowHandle(this.file);
  final _SlowFile file;
  @override
  Future<RandomAccessFile> writeFrom(List<int> b, [int s = 0, int? e]) async {
    await Future<void>.delayed(const Duration(milliseconds: 1));
    file.written++;
    return this;
  }

  @override
  Future<RandomAccessFile> flush() async => this;
  @override
  Future<void> close() async {}
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Models extends ModelController {
  _Models(this.folder);
  final String folder;
  @override
  Future<Directory?> downloadsFolder() async => Directory(folder);
}

class _Downloads extends DownloadService {
  _Downloads(this.path);
  final String path;
  @override
  Future<String> get modelsDir async => path;
}

/// An image service whose cancelled render still runs.
class _BusyImages extends LocalImageService {
  @override
  Future<bool> unloadModel() async => false;
}

void main() {
  late Directory dir, nas;
  late _Hive hive;
  late ModelFinder finder;

  setUp(() async {
    WidgetsFlutterBinding.ensureInitialized();
    dir = await Directory.systemTemp.createTemp('library');
    nas = await Directory.systemTemp.createTemp('library_nas');
    hive = _Hive();
    Get.put<HiveService>(hive);
    Get.put(SettingsController());
    Get.put<DownloadService>(_Downloads(dir.path));
    Get.put(InferenceService());
    finder = Get.put(ModelFinder());
    final file = File('${nas.path}/Big.gguf')..writeAsStringSync('weights');
    finder.models.assignAll([
      FoundModel(
          name: 'Big.gguf',
          path: file.path,
          size: 7,
          modified: DateTime(2026),
          location: 'NAS · Models'),
      FoundModel(
          name: 'Away.gguf',
          path: '${nas.path}/gone/Away.gguf',
          size: 9,
          modified: DateTime(2026),
          location: 'USB',
          available: false),
    ]);
  });
  tearDown(() async {
    Get.reset();
    await dir.delete(recursive: true);
    await nas.delete(recursive: true);
  });

  test('found models are listed, hidden instead of deleted, and come back',
      () async {
    Get.put<LocalImageService>(LocalImageService());
    final models = Get.put(ModelController());
    await models.refreshDownloaded();
    expect(models.downloadedFiles, containsAll(['Big.gguf', 'Away.gguf']));
    expect(models.foundModel('Big.gguf')!.location, 'NAS · Models');
    expect(models.foundModel('Away.gguf')!.available, isFalse);
    expect(models.availableModels.map((m) => m.filename), contains('Big.gguf'));

    await models.deleteModel('Big.gguf');
    expect(models.isDownloaded('Big.gguf'), isFalse);
    expect(File('${nas.path}/Big.gguf').existsSync(), isTrue);
    expect(models.hiddenFoundCount, 1);

    await models.showHiddenModels();
    expect(models.isDownloaded('Big.gguf'), isTrue);
  });

  test('the app\'s own copy wins over a found one', () async {
    File('${dir.path}/Big.gguf').writeAsStringSync('own');
    Get.put<LocalImageService>(LocalImageService());
    final models = Get.put(ModelController());
    await models.refreshDownloaded();
    expect(models.foundModel('Big.gguf'), isNull);
    expect(await Get.find<DownloadService>().modelPath('Big.gguf'),
        '${dir.path}/Big.gguf');
  });

  const deepSeek = 'DeepSeek-V4.1-Flash-1214-Cloudroom-128G-IQ1_S.gguf';
  const engram = 'engram-DeepSeek-V4.1-Flash-1214-IQ4_NL.gguf';
  const vision = 'gemma-3-4b-it-mmproj-f16.gguf';

  Future<List<String>> leftAfterDeleting(
      String name, List<String> files) async {
    for (final file in files) {
      File('${dir.path}/$file').writeAsStringSync('own');
    }
    Get.put<LocalImageService>(LocalImageService());
    final models = Get.put(ModelController());
    await models.refreshDownloaded();
    await models.deleteModel(name);
    return [for (final f in dir.listSync()) f.uri.pathSegments.last]..sort();
  }

  test('deleting a model takes its hidden second file along', () async {
    expect(
        await leftAfterDeleting(
            deepSeek, [deepSeek, engram, 'engram-Other-IQ4.gguf', 'x.gguf']),
        ['engram-Other-IQ4.gguf', 'x.gguf']);
  });

  test('a second file stays while another build of the model needs it',
      () async {
    const other = 'DeepSeek-V4.1-Flash-1214-Cloudroom-256G-IQ3_XXS.gguf';
    expect(await leftAfterDeleting(deepSeek, [deepSeek, engram, other]),
        [other, engram]);
  });

  test('a vision file stays while an imported copy uses it', () async {
    const copy = 'gemma-3-4b-it-Q4_K_M.gguf';
    expect(
        await leftAfterDeleting(
            'gemma-3-4b-it-q4_k_m.gguf', ['gemma-3-4b-it-q4_k_m.gguf', vision]),
        isEmpty);
    Get.reset();
    Get.put<HiveService>(hive);
    Get.put(SettingsController());
    Get.put<DownloadService>(_Downloads(dir.path));
    Get.put(InferenceService());
    expect(
        await leftAfterDeleting(copy, [copy, 'Gemma-3-4b-it-Q4_K_M.gguf', vision]),
        contains(vision));
  });

  test('a Tarkh table stays while another model of the family needs it',
      () async {
    expect(
        await leftAfterDeleting('Qwen4-A.tarkh',
            ['Qwen4-A.tarkh', 'Qwen4-B.tarkh', 'qwen4_ple.tarkh']),
        ['Qwen4-B.tarkh', 'qwen4_ple.tarkh']);
  });

  test('a Tarkh table goes with the last model of its family', () async {
    expect(
        await leftAfterDeleting('Qwen4-A.tarkh',
            ['Qwen4-A.tarkh', 'Inkling-2.tarkh', 'qwen4_ple.tarkh']),
        ['Inkling-2.tarkh']);
  });

  test('a projector next to a found model makes it ready for images',
      () async {
    Get.put<LocalImageService>(LocalImageService());
    final models = Get.put(ModelController());
    final big = finder.models.first;
    finder.models[0] = FoundModel(
        name: big.name,
        path: big.path,
        size: big.size,
        modified: big.modified,
        location: big.location,
        companions: ['${nas.path}/mmproj-Big.gguf']);
    await models.refreshDownloaded();
    AiModel named(String name) =>
        models.availableModels.firstWhere((m) => m.filename == name);
    expect(models.isVisionFileReady(named('Big.gguf')), isTrue);
    expect(models.isVisionFileReady(named('Away.gguf')), isFalse);
  });

  test('importing waits for the disk instead of filling memory', () async {
    final file = _SlowFile();
    var read = 0, ahead = 0;
    Stream<List<int>> source() async* {
      for (; read < 50; read++) {
        if (read - file.written > ahead) ahead = read - file.written;
        yield [1, 2];
      }
    }

    var copied = 0;
    await copyStreamToFile(source(), file, (n) => copied = n);
    expect(copied, 100);
    expect(ahead, lessThanOrEqualTo(1));
  });

  test('saving to Downloads copies the model and replaces nothing', () async {
    final folder = Directory('${nas.path}/Downloads');
    File('${dir.path}/Own.gguf').writeAsStringSync('own');
    Get.put<LocalImageService>(LocalImageService());
    final models = Get.put<ModelController>(_Models(folder.path));
    await models.refreshDownloaded();
    final own = '${dir.path}/Own.gguf';
    expect(await models.copyToDownloads(own, 'Own.gguf'), 'Own.gguf');
    File(own).writeAsStringSync('changed');
    expect(await models.copyToDownloads(own, 'Own.gguf'), 'Own (1).gguf');
    expect(File('${folder.path}/Own.gguf').readAsStringSync(), 'own');
    expect(File('${folder.path}/Own (1).gguf').readAsStringSync(), 'changed');
    expect(folder.listSync(), hasLength(2));
    expect(models.activeDownloads, isEmpty);
  });

  test('a paused transfer survives a refresh, its leftovers do not',
      () async {
    final old = DateTime.now().subtract(const Duration(hours: 1));
    for (final name in [
      'Paused.gguf.multi', 'Paused.gguf.multi.json', //
      'Crashed.gguf.multi',
      'Done.gguf', 'Done.gguf.multi', 'Done.gguf.multi.json',
    ]) {
      File('${dir.path}/$name')
        ..writeAsStringSync('x')
        ..setLastModifiedSync(old);
    }
    Get.put<LocalImageService>(LocalImageService());
    final models = Get.put(ModelController());
    // The controller also refreshes once by itself.
    await models.refreshDownloaded();
    await models.refreshDownloaded();
    expect(
        [for (final f in dir.listSync()) f.uri.pathSegments.last]..sort(),
        ['Done.gguf', 'Paused.gguf.multi', 'Paused.gguf.multi.json']);
  });

  group('the remembered model', () {
    Future<Object?> remembered(String name, String path) async {
      hive.data[AppConstants.keyLocalModelName] = name;
      hive.data[AppConstants.keyLocalModelPath] = path;
      await validateLastModel();
      return hive.data[AppConstants.keyLocalModelName];
    }

    test('outside the app folder is kept', () async {
      expect(await remembered('Big.gguf', '${nas.path}/Big.gguf'), 'Big.gguf');
      expect(await remembered('A.gguf', '${nas.path}/unplugged/A.gguf'),
          'A.gguf');
    });

    test('is forgotten once its file is gone', () async {
      expect(await remembered('Gone.gguf', '${nas.path}/Gone.gguf'), '');
      expect(await remembered('Gone.gguf', '${dir.path}/Gone.gguf'), '');
      expect(hive.data[AppConstants.keyLocalModelPath], '');
    });
  });

  test('unloading reports an image model that is still busy', () async {
    final images = Get.put<LocalImageService>(_BusyImages());
    final models = Get.put(ModelController());
    images.isModelLoaded.value = true;
    expect(await models.unloadModel(), isFalse);
    images.isModelLoaded.value = false;
    expect(await models.unloadModel(), isTrue);
  });
}
