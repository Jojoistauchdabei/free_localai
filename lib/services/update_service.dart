import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show kIsWeb, debugPrint, compute, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import '../core/distribution.dart';

import '../core/constants.dart';
import '../core/ui.dart';
import '../widgets/update_sheet.dart';
import 'hive_service.dart';

/// A published GitHub release and the APK chosen for this device.
class AppRelease {
  final String version;
  final String name;
  final String notes;
  final String pageUrl;
  final DateTime? publishedAt;
  final String? apkName;
  final String? apkUrl;
  final int apkSize;
  final String? apkSha256;

  /// Keep multi-hundred-MB APK hashing off the UI isolate and stream from disk.
  Future<bool> matches(File file) async {
    if (apkSha256 == null ||
        apkSize <= 0 ||
        !await file.exists() ||
        await file.length() != apkSize) {
      return false;
    }
    return await compute(_fileDigest, file.path) == apkSha256;
  }

  static Future<String> _fileDigest(String path) async =>
      (await sha256.bind(File(path).openRead()).single).toString();

  const AppRelease({
    required this.version,
    required this.name,
    required this.notes,
    required this.pageUrl,
    this.publishedAt,
    this.apkName,
    this.apkUrl,
    this.apkSize = 0,
    this.apkSha256,
  });

  Map<String, Object?> toMap() => {
        'version': version,
        'name': name,
        'notes': notes,
        'pageUrl': pageUrl,
        'publishedAt': publishedAt?.toIso8601String(),
        'apkName': apkName,
        'apkUrl': apkUrl,
        'apkSize': apkSize,
        'apkSha256': apkSha256,
      };

  factory AppRelease.fromMap(Map map) => AppRelease(
        version: map['version'] as String,
        name: map['name'] as String,
        notes: map['notes'] as String,
        pageUrl: map['pageUrl'] as String,
        publishedAt: DateTime.tryParse(map['publishedAt'] as String? ?? ''),
        apkName: map['apkName'] as String,
        apkUrl: map['apkUrl'] as String,
        apkSize: map['apkSize'] as int,
        apkSha256: map['apkSha256'] as String,
      );
}

enum UpdateState { idle, checking, downloading, verifying, installing, error }

/// Checks GitHub Releases for a newer APK, downloads it and hands it to the
/// Android package installer. Android only.
class UpdateService extends GetxService with WidgetsBindingObserver {
  static const _channel = MethodChannel('com.aichat.ai_chat/model_import');
  static const _promptInterval = Duration(hours: 24);

  /// The running download. Android's DownloadManager continues it when the
  /// app's process ends, so the next start has to find it again.
  static const _downloadKey = 'update_download';

  final HiveService _hive = Get.find<HiveService>();

  final currentVersion = ''.obs;
  final availableUpdate = Rxn<AppRelease>();
  final state = UpdateState.idle.obs;
  final progress = 0.0.obs;
  final downloadedBytes = 0.obs;
  final totalBytes = 0.obs;
  final lastError = ''.obs;
  final needsInstallPermission = false.obs;
  final autoCheck = true.obs;
  final lastCheck = Rxn<DateTime>();

  int? _downloadId;
  String? _activeFilename;
  AppRelease? _pendingInstall;
  bool _sheetOpen = false;

  static const bool isTestPackage = bool.fromEnvironment('PRIVATELM_TEST_PACKAGE');
  // Store builds update through the store. The stable release feed contains a
  // different package/signing identity than test packages.
  static bool get isSupported =>
      debugSupported ??
      (directDistribution && !isTestPackage && !kIsWeb && Platform.isAndroid);

  @visibleForTesting
  static bool? debugSupported;

  @override
  void onInit() {
    super.onInit();
    autoCheck.value = _hive.getSetting<bool>(AppConstants.keyAutoUpdateCheck,
            defaultValue: true) ??
        true;
    final last = _hive.getSetting<int>(AppConstants.keyLastUpdateCheck);
    if (last != null) {
      lastCheck.value = DateTime.fromMillisecondsSinceEpoch(last);
    }
    if (!isSupported) return;
    WidgetsBinding.instance.addObserver(this);
    unawaited(_start());
  }

  @override
  void onClose() {
    if (isSupported) WidgetsBinding.instance.removeObserver(this);
    super.onClose();
  }

  Future<void> _start() async {
    try {
      currentVersion.value = (await PackageInfo.fromPlatform()).version;
    } catch (_) {}
    await _resumeDownload();
    unawaited(_cleanupOldApks());
    if (!autoCheck.value) return;
    await Future.delayed(const Duration(seconds: 5));
    if (!autoCheck.value || isClosed) return;
    final age = DateTime.now().difference(lastCheck.value ?? DateTime(1970));
    if (!age.isNegative &&
        age < _promptInterval &&
        _hive.getSetting<String>(AppConstants.keyLastCheckedVersion) ==
            currentVersion.value) {
      return;
    }
    final release = await checkForUpdate();
    if (release == null) return;
    final skipped =
        _hive.getSetting<String>(AppConstants.keySkippedUpdateVersion);
    final lastPrompt =
        _hive.getSetting<int>(AppConstants.keyLastUpdatePrompt) ?? 0;
    final due = DateTime.now()
            .difference(DateTime.fromMillisecondsSinceEpoch(lastPrompt)) >
        _promptInterval;
    if (release.version != skipped && due) {
      await _hive.setSetting(AppConstants.keyLastUpdatePrompt,
          DateTime.now().millisecondsSinceEpoch);
      showUpdateSheet();
    }
  }

  Future<void> setAutoCheck(bool value) async {
    autoCheck.value = value;
    await _hive.setSetting(AppConstants.keyAutoUpdateCheck, value);
  }

  Future<void> skipVersion(String version) =>
      _hive.setSetting(AppConstants.keySkippedUpdateVersion, version);

  /// Fetches the latest release. Returns it when it is newer than the
  /// installed version. A manual check reports the result with a toast.
  Future<AppRelease?> checkForUpdate({bool manual = false}) async {
    if (!isSupported ||
        (state.value != UpdateState.idle && state.value != UpdateState.error)) {
      return null;
    }
    state.value = UpdateState.checking;
    try {
      if (currentVersion.value.isEmpty) {
        currentVersion.value = (await PackageInfo.fromPlatform()).version;
      }
      final res = await http.get(
        Uri.parse(
            'https://api.github.com/repos/${AppConstants.githubRepo}/releases/latest'),
        headers: const {'Accept': 'application/vnd.github+json'},
      ).timeout(const Duration(seconds: 15));
      if (res.statusCode != 200) {
        throw HttpException('GitHub returned ${res.statusCode}');
      }
      final release = parseRelease(
          jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>,
          _abiTag());
      final newer = compareVersions(release.version, currentVersion.value) > 0;
      if (newer && release.apkUrl == null) {
        throw const FormatException('No verified APK available');
      }
      final now = DateTime.now();
      lastCheck.value = now;
      await _hive.setSetting(
          AppConstants.keyLastUpdateCheck, now.millisecondsSinceEpoch);

      await _hive.setSetting(AppConstants.keyLastCheckedVersion,
          newer ? '' : currentVersion.value);
      _pendingInstall = null;
      needsInstallPermission.value = false;
      availableUpdate.value = newer ? release : null;
      state.value = UpdateState.idle;
      if (manual && !newer) {
        showToast('You\'re up to date',
            'PrivateLM ${currentVersion.value} is the latest version.',
            tone: ToastTone.success);
      }
      return availableUpdate.value;
    } catch (e) {
      debugPrint('Update check failed: $e');
      lastError.value = e is FormatException
          ? 'No compatible update with a valid checksum was published.'
          : 'Check your connection and try again.';
      state.value = UpdateState.error;
      if (manual) {
        showToast('Couldn\'t check for updates', lastError.value,
            tone: ToastTone.error);
      }
      return null;
    }
  }

  static AppRelease parseRelease(Map<String, dynamic> json, String abi) {
    final tag = json['tag_name'] as String? ?? '';
    final validTag = RegExp(
      r'^v(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)'
      r'(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$',
    );
    if (!validTag.hasMatch(tag) ||
        tag.length > 128 ||
        json['draft'] != false ||
        json['prerelease'] != false) {
      throw const FormatException('Expected a stable published release');
    }
    final assets = (json['assets'] as List).cast<Map<String, dynamic>>();
    const releases = 'https://github.com/${AppConstants.githubRepo}/releases';
    Map<String, dynamic>? asset;
    String? digest;
    for (final name in {
      'app-$abi-release.apk',
      'app-universal-release.apk',
      'app-release.apk'
    }) {
      final match = assets.firstWhereOrNull((a) => a['name'] == name);
      if (match == null) continue;
      final size = match['size'];
      final url = match['browser_download_url'];
      final hash = match['digest'];
      if (match['state'] != 'uploaded' ||
          size is! int ||
          size <= 0 ||
          hash is! String ||
          !RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(hash) ||
          (url != '$releases/download/$tag/$name' &&
              url != '$releases/download/${Uri.encodeComponent(tag)}/$name')) {
        continue;
      }
      asset = match;
      digest = hash.substring(7);
      break;
    }
    return AppRelease(
      version: _normalize(tag),
      name: (json['name'] as String?)?.trim().isNotEmpty == true
          ? json['name'] as String
          : 'PrivateLM $tag',
      notes: json['body'] as String? ?? '',
      pageUrl: '$releases/tag/$tag',
      apkSha256: digest,
      publishedAt: DateTime.tryParse(json['published_at'] as String? ?? ''),
      apkName: asset?['name'] as String?,
      apkUrl: asset?['browser_download_url'] as String?,
      apkSize: (asset?['size'] as num?)?.toInt() ?? 0,
    );
  }

  static String _abiTag() {
    switch (Abi.current()) {
      case Abi.androidArm64:
        return 'arm64-v8a';
      case Abi.androidArm:
        return 'armeabi-v7a';
      case Abi.androidX64:
        return 'x86_64';
      default:
        return 'universal';
    }
  }

  static String _normalize(String v) {
    var s = v.trim();
    if (s.startsWith('v') || s.startsWith('V')) s = s.substring(1);
    final plus = s.indexOf('+');
    if (plus >= 0) s = s.substring(0, plus);
    return s;
  }

  /// Numeric comparison of dotted versions ("1.0.10" > "1.0.9").
  static int compareVersions(String a, String b) {
    List<int> parts(String v) => _normalize(v)
        .split(RegExp(r'[.\-]'))
        .map((p) => int.tryParse(p) ?? 0)
        .toList();
    final pa = parts(a), pb = parts(b);
    for (var i = 0; i < 3; i++) {
      final x = i < pa.length ? pa[i] : 0;
      final y = i < pb.length ? pb[i] : 0;
      if (x != y) return x.compareTo(y);
    }
    return 0;
  }

  // ── Download & install ────────────────────────────────────────────────

  Future<void> downloadAndInstall() async {
    final release = availableUpdate.value;
    if (!isSupported ||
        release == null ||
        release.apkUrl == null ||
        release.apkName == null ||
        release.apkSha256 == null ||
        (state.value != UpdateState.idle && state.value != UpdateState.error)) {
      return;
    }
    lastError.value = '';
    _pendingInstall = null;
    needsInstallPermission.value = false;
    progress.value = 0;
    downloadedBytes.value = 0;
    totalBytes.value = release.apkSize;
    state.value = UpdateState.verifying;
    String? attempt;
    try {
      final cached = await _apkFile(release.apkName!, release.version);
      if (cached == null) return _fail('Update folder unavailable.');
      if (await cached.exists()) {
        if (await release.matches(cached)) {
          await _install(cached, release);
          return;
        }
        await cached.delete();
      }
      // Per-attempt names prevent late callbacks from affecting a retry.
      final filename = _fileName(
          '${DateTime.now().microsecondsSinceEpoch}-${release.apkName}',
          release.version);
      attempt = filename;
      _activeFilename = filename;
      state.value = UpdateState.downloading;
      final id = await _channel.invokeMethod<num>('downloadUpdate', {
        'url': release.apkUrl,
        'filename': filename,
      });
      if (id == null) throw StateError('Missing download id');
      if (_activeFilename != filename) {
        await _removeDownload(id.toInt());
        return;
      }
      _downloadId = id.toInt();
      await _hive.setSetting(_downloadKey, {
        'id': id.toInt(),
        'filename': filename,
        'release': release.toMap(),
      });
    } catch (e) {
      if (attempt != _activeFilename) return;
      _activeFilename = null;
      _fail("Couldn't start the download.");
    }
  }

  /// Takes up a download that an earlier process of the app started.
  Future<void> _resumeDownload() async {
    final saved = _hive.getSetting<Map>(_downloadKey);
    if (saved == null || state.value != UpdateState.idle) return;
    final int id;
    final String filename;
    final AppRelease release;
    try {
      id = saved['id'] as int;
      filename = saved['filename'] as String;
      release = AppRelease.fromMap(saved['release'] as Map);
    } catch (e) {
      debugPrint('Unreadable update download: $e');
      return _forgetDownload();
    }
    if (compareVersions(release.version, currentVersion.value) <= 0) {
      await _forgetDownload();
      return _removeDownload(id);
    }
    availableUpdate.value = release;
    totalBytes.value = release.apkSize;
    _downloadId = id;
    _activeFilename = filename;
    state.value = UpdateState.downloading;
    var found = false;
    try {
      found = await _channel.invokeMethod<bool>('resumeUpdateDownload',
              {'downloadId': id, 'filename': filename}) ??
          false;
    } catch (e) {
      debugPrint('Update download not resumed: $e');
    }
    if (found || _activeFilename != filename) return;
    _downloadId = null;
    _activeFilename = null;
    state.value = UpdateState.idle;
    await _forgetDownload();
  }

  Future<void> _forgetDownload() => _hive.setSetting(_downloadKey, null);

  Future<void> _removeDownload(int id) async {
    try {
      await _channel.invokeMethod('cancelUpdateDownload', {'downloadId': id});
    } catch (_) {}
  }

  Future<void> cancelDownload() async {
    if (state.value != UpdateState.downloading) return;
    final id = _downloadId;
    _downloadId = null;
    _activeFilename = null;
    state.value = UpdateState.idle;
    await _forgetDownload();
    if (id != null) await _removeDownload(id);
  }

  /// Progress events for "update:<filename>", routed from DownloadService.
  void onNativeProgress(
      String filename, int downloaded, int total, String status) {
    if (state.value != UpdateState.downloading || filename != _activeFilename) {
      return;
    }
    if (status == 'Downloading update...') {
      downloadedBytes.value = downloaded;
      progress.value = (downloaded / totalBytes.value).clamp(0.0, 1.0);
      return;
    }
    _downloadId = null;
    _activeFilename = null;
    if (status == 'Update downloaded') {
      progress.value = 1;
      state.value = UpdateState.verifying;
      unawaited(_verifyDownloaded(filename, availableUpdate.value!));
    } else if (status == 'Update cancelled') {
      unawaited(_forgetDownload());
      state.value = UpdateState.idle;
    } else {
      unawaited(_forgetDownload());
      _fail('The download failed. Try again.');
    }
  }

  Future<void> _verifyDownloaded(String filename, AppRelease release) async {
    try {
      final cached = await _apkFile(release.apkName!, release.version);
      if (cached == null) return _fail('Update folder unavailable.');
      final file = File('${cached.parent.path}/$filename');
      if (!await release.matches(file)) {
        if (await file.exists()) await file.delete();
        await _forgetDownload();
        return _fail('Update integrity check failed. Download again.');
      }
      await file.rename(cached.path);
      await _forgetDownload();
      await _install(cached, release);
    } catch (_) {
      await _forgetDownload();
      _fail('Could not verify the downloaded update.');
    }
  }

  Future<void> _install(File file, AppRelease release,
      {bool retry = false}) async {
    state.value = UpdateState.installing;
    try {
      final result = await _channel.invokeMethod<String>('installApk', {
        'path': file.path,
        'requestPermission': !retry,
        'version': release.version
      });
      if (result == 'needs_permission') {
        if (retry) {
          needsInstallPermission.value = false;
          return _fail(
              'Installation permission denied. Tap Download & install to retry.');
        }
        _pendingInstall = release;
        needsInstallPermission.value = true;
      } else if (result == 'started') {
        needsInstallPermission.value = false;
      } else {
        return _fail('Android rejected this update.');
      }
      state.value = UpdateState.idle;
    } catch (e) {
      _fail("Couldn't open the installer.");
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final release = _pendingInstall;
    if (state == AppLifecycleState.resumed &&
        release != null &&
        this.state.value == UpdateState.idle) {
      _pendingInstall = null;
      needsInstallPermission.value = false;
      this.state.value = UpdateState.verifying;
      unawaited(_resumeInstall(release));
    }
  }

  Future<void> _resumeInstall(AppRelease release) async {
    try {
      final file = await _apkFile(release.apkName!, release.version);
      if (file == null || !await release.matches(file)) {
        return _fail('Update integrity check failed. Download again.');
      }
      await _install(file, release, retry: true);
    } catch (_) {
      _fail('Could not verify the downloaded update.');
    }
  }

  void _fail(String message) {
    lastError.value = message;
    state.value = UpdateState.error;
  }

  // ── Files ─────────────────────────────────────────────────────────────

  static String _fileName(String apkName, String version) =>
      'PrivateLM-$version-$apkName';

  Future<Directory?> _updatesDir() async {
    final base = await getExternalStorageDirectory();
    if (base == null) return null;
    return Directory('${base.path}/updates');
  }

  Future<File?> _apkFile(String apkName, String version) async {
    final dir = await _updatesDir();
    return dir == null
        ? null
        : File('${dir.path}/${_fileName(apkName, version)}');
  }

  /// Removes downloaded APKs for versions that are already installed.
  Future<void> _cleanupOldApks() async {
    try {
      final dir = await _updatesDir();
      if (dir == null || !await dir.exists()) return;
      await for (final f in dir.list()) {
        if (f is! File) continue;
        final m =
            RegExp(r'PrivateLM-([\d.]+)-').firstMatch(f.uri.pathSegments.last);
        final stale = (await f.lastModified())
            .isBefore(DateTime.now().subtract(const Duration(days: 7)));
        if (m == null ||
            stale ||
            compareVersions(m.group(1)!, currentVersion.value) <= 0) {
          await f.delete();
        }
      }
    } catch (_) {}
  }

  // ── UI ────────────────────────────────────────────────────────────────

  Future<void> showUpdateSheet([BuildContext? context]) async {
    final ctx = context ?? Get.context;
    if (ctx == null || availableUpdate.value == null || _sheetOpen) return;
    _sheetOpen = true;
    try {
      await showAppSheet(ctx, builder: (_) => const UpdateSheet());
    } finally {
      _sheetOpen = false;
    }
  }
}
