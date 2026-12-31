import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/controllers/model_controller.dart';
import 'package:privatelm/controllers/settings_controller.dart';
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

  test('unloading reports an image model that is still busy', () async {
    final images = Get.put<LocalImageService>(_BusyImages());
    final models = Get.put(ModelController());
    images.isModelLoaded.value = true;
    expect(await models.unloadModel(), isFalse);
    images.isModelLoaded.value = false;
    expect(await models.unloadModel(), isTrue);
  });
}
