import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/services/update_service.dart';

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
}
