import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:package_info_plus/package_info_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/update_service.dart';

class _FakePaths extends PathProviderPlatform {
  _FakePaths(this.external);
  final String external;

  @override
  Future<String?> getExternalStoragePath() async => external;
}

void main() {
  const name = 'app-release.apk';
  const base =
      'https://github.com/${AppConstants.githubRepo}/releases/download';
  const bytes = [1, 2, 3];
  Map<String, dynamic> asset(String filename, {String tag = 'v1.0.20'}) => {
        'name': filename,
        'size': bytes.length,
        'state': 'uploaded',
        'digest': 'sha256:${sha256.convert(bytes)}',
        'browser_download_url': '$base/$tag/$filename',
      };
  Map<String, dynamic> feed(List<Map<String, dynamic>> assets) => {
        'tag_name': 'v1.0.20',
        'prerelease': false,
        'draft': false,
        'assets': assets,
      };
  AppRelease parse(Map<String, dynamic> json) =>
      UpdateService.parseRelease(json, 'arm64-v8a');

  test('selects stable workflow APK and prefers exact ABI when present', () {
    final assets = [asset('app-debug-signed-test.apk'), asset(name)];
    expect(parse(feed(assets)).apkName, name);
    assets.add(asset('app-universal-release.apk'));
    expect(parse(feed(assets)).apkName, 'app-universal-release.apk');
    assets.add(asset('app-arm64-v8a-release.apk'));
    expect(parse(feed(assets)).apkName, 'app-arm64-v8a-release.apk');
  });

  test('accepts encoded metadata and compares numeric release versions', () {
    final release = parse(
        feed([asset(name, tag: 'v1.0.20%2B42')])..['tag_name'] = 'v1.0.20+42');
    expect(release.apkName, name);
    expect(release.version, '1.0.20');
    expect(UpdateService.compareVersions(release.version, '1.0.9'), isPositive);
    expect(UpdateService.compareVersions(release.version, '1.0.20+1'), 0);
    expect(UpdateService.compareVersions(release.version, '1.1.0'), isNegative);
  });

  test('rejects unpublished, prerelease and malformed release tags', () {
    for (final fields in [
      {'draft': true},
      {'prerelease': true},
      {'tag_name': 'v1.0.20-beta.1'},
      {'tag_name': 'v1.0.020'},
      {'tag_name': 'v1.0.20/../../other'},
    ]) {
      expect(() => parse(feed([asset(name)])..addAll(fields)),
          throwsFormatException);
    }
  });

  test('does not install incomplete, foreign or mismatched assets', () {
    for (final candidate in [
      asset('app-debug-signed-test.apk'),
      asset('app-x86_64-release.apk'),
      asset(name)..['state'] = 'starter',
      asset(name)..['size'] = 0,
      asset(name)..remove('digest'),
      asset(name)..['digest'] = 'sha256:0123',
      asset(name, tag: 'v1.0.19'),
      asset(name)..['browser_download_url'] = 'https://example.com/$name',
    ]) {
      expect(parse(feed([candidate])).apkUrl, isNull);
    }
  });

  test('checks files by size and SHA-256, including same-size corruption',
      () async {
    final dir = await Directory.systemTemp.createTemp('ota-test-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/test.apk');
    final release = parse(feed([asset(name)]));
    expect(await release.matches(file), isFalse);
    await file.writeAsBytes(bytes);
    expect(await release.matches(file), isTrue);
    await file.writeAsBytes([1, 2, 4]);
    expect(await release.matches(file), isFalse);
    await file.writeAsBytes([1]);
    expect(await release.matches(file), isFalse);
  });

  group('a download that outlives the app process', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('com.aichat.ai_chat/model_import');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late Directory dir;
    late HiveService hive;
    late List<MethodCall> calls;
    late bool known;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('update-resume-');
      Hive.init(dir.path);
      hive = Get.put(await HiveService().init());
      await hive.setSetting(AppConstants.keyAutoUpdateCheck, false);
      PathProviderPlatform.instance = _FakePaths(dir.path);
      PackageInfo.setMockInitialValues(
          appName: 'PrivateLM',
          packageName: 'p',
          version: '1.0.19',
          buildNumber: '1',
          buildSignature: '');
      UpdateService.debugSupported = true;
      calls = [];
      known = true;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return switch (call.method) {
          'downloadUpdate' => 7,
          'resumeUpdateDownload' => known,
          'installApk' => 'started',
          _ => null,
        };
      });
    });

    tearDown(() async {
      messenger.setMockMethodCallHandler(channel, null);
      UpdateService.debugSupported = null;
      Get.reset();
      await Hive.close();
      await dir.delete(recursive: true);
    });

    /// Starts a download and returns its file name. The service is dropped
    /// without an end event, as when Android kills the app.
    Future<String> download() async {
      final service = UpdateService()
        ..availableUpdate.value = parse(feed([asset(name)]));
      await service.downloadAndInstall();
      expect(service.state.value, UpdateState.downloading);
      return (calls.last.arguments as Map)['filename'] as String;
    }

    Future<UpdateService> restart() async {
      calls.clear();
      final service = UpdateService()..onInit();
      addTearDown(service.onClose);
      await Future.delayed(const Duration(milliseconds: 100));
      return service;
    }

    test('is taken up, verified and installed after a restart', () async {
      final filename = await download();
      final service = await restart();
      expect(calls.single.method, 'resumeUpdateDownload');
      expect(calls.single.arguments, {'downloadId': 7, 'filename': filename});
      expect(service.state.value, UpdateState.downloading);

      final file = File('${dir.path}/updates/$filename');
      await file.create(recursive: true);
      await file.writeAsBytes(bytes);
      service.onNativeProgress(
          filename, bytes.length, bytes.length, 'Update downloaded');
      await Future.delayed(const Duration(milliseconds: 1500));
      expect(calls.last.method, 'installApk');

      await restart();
      expect(calls, isEmpty);
    });

    test('is forgotten when Android no longer knows it', () async {
      await download();
      known = false;
      final service = await restart();
      expect(service.state.value, UpdateState.idle);
      await restart();
      expect(calls, isEmpty);
    });

    test('is removed when its version is already installed', () async {
      await download();
      PackageInfo.setMockInitialValues(
          appName: 'PrivateLM',
          packageName: 'p',
          version: '1.0.20',
          buildNumber: '1',
          buildSignature: '');
      final service = await restart();
      expect(calls.single.method, 'cancelUpdateDownload');
      expect(service.state.value, UpdateState.idle);
    });
  });
}
