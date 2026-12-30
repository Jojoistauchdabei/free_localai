import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:image/image.dart' as img;
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/local_image_service.dart';

class _Store extends HiveService {
  final values = <String, dynamic>{AppConstants.keyImageSteps: 2};
  @override
  T? getSetting<T>(String key, {T? defaultValue}) =>
      values[key] as T? ?? defaultValue;
  @override
  Future<void> setSetting(String key, dynamic value) async =>
      values[key] = value;
}

void main() {
  late LocalImageService images;
  setUp(() {
    Get.put<HiveService>(_Store());
    images = Get.put(LocalImageService());
  });
  tearDown(() => Get.reset());
  test('invalid prompts and dimensions are rejected before loading', () async {
    for (final prompt in [' ', 'a\x00b', 'x' * 4097]) {
      expect(await images.generateImage(prompt: prompt), isNull);
      expect(images.lastFailureReason, contains('prompt'));
    }
    for (final size in [128, 300, 576]) {
      expect(await images.generateImage(prompt: 'test', size: size), isNull);
      expect(images.lastFailureReason, contains('size'));
    }
    expect(images.isBusy, isFalse);
  });
  final available =
      LocalImageService.isDesktop && LocalImageService.canHostImage;
  test('real sd-cli fails cleanly for a broken checkpoint', () async {
    final dir = await Directory.systemTemp.createTemp('sd-checkpoint-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/bad.safetensors');
    await file.writeAsBytes(List.filled(512, 0));
    await images.loadModel(file.path);
    expect(images.isModelLoaded.value, isTrue);
    expect(images.lastModelPath, file.path);
    final running = images.generateImage(prompt: 'test', size: 256);
    expect(images.isBusy, isTrue);
    expect(await images.loadModel(file.path), startsWith('ERROR:'));
    expect(await running, isNull);
    expect(images.lastFailureReason, contains('sd-cli'));
    expect(images.isBusy, isFalse);
    await images.unloadModel();
    expect(images.lastModelPath, isEmpty);
    expect(images.isModelLoaded.value, isFalse);
  }, skip: !available);
  final path = Platform.environment['PRIVATELM_SD_TEST_MODEL'];
  test('real checkpoint produces 256 px PNG', () async {
    await images.loadModel(path!);
    expect(images.isModelLoaded.value, isTrue);
    final bytes =
        await images.generateImage(prompt: 'mountain lake', size: 256);
    expect(bytes, isNotNull, reason: images.lastFailureReason);
    expect(img.decodePng(bytes!)!.width, 256);
    await images.unloadModel();
  },
      skip: !available || path == null,
      timeout: const Timeout(Duration(minutes: 16)));
}
