import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:get/get.dart';
import 'package:permission_handler/permission_handler.dart';

import '../core/distribution.dart';

import 'app_log_service.dart';
import 'hive_service.dart';

/// Keeps the app process (mesh node, API server, cluster worker) alive while
/// PrivateLM is in the background or the screen is off, using a foreground
/// service.
///
/// Note on the detached worker: the llama.cpp RPC worker on Android is not a
/// standalone executable. It lives inside this APK (libplm_bridge.so, served
/// from the ":cluster" process by the llama plugin), so it cannot be run from
/// a Shizuku shell as its own process. Keeping the whole app process alive
/// (this service + the Shizuku watchdog) is the closest achievable thing.
///
/// flutter_background_service has a single background isolate per app. The
/// image-generation service uses the same isolate, so [nodeBackgroundStart]
/// also handles its "progress" events. While either service runs, both share
/// the foreground notification; that is a limitation of the plugin, not of
/// the node itself.
class NodeBackgroundService extends GetxService {
  static const String _channelId = 'mesh_node';
  static const String _channelName = 'Mesh node';
  static const int _notificationId = 4302;
  static const String _enabledKey = 'node_background_enabled';

  final enabled = false.obs;
  final isRunning = false.obs;

  final FlutterLocalNotificationsPlugin _notifications =
      FlutterLocalNotificationsPlugin();
  bool _notificationsReady = false;
  Timer? _aliveTimer;

  Future<NodeBackgroundService> init() async {
    if (!_isAndroid) return this;
    try {
      final hive = Get.isRegistered<HiveService>() ? Get.find<HiveService>() : null;
      final wanted = hive?.getSetting<bool>(_enabledKey) ?? false;
      enabled.value = wanted;
      isRunning.value = await FlutterBackgroundService().isRunning();
      if (wanted && !isRunning.value) {
        // Restored after a reboot/restart. No permission prompts here: the
        // app was just started by the user or by BootReceiver.
        await start(requestPermissions: false);
      } else if (wanted) {
        _sendAlive();
      }
    } catch (e) {
      _log('Background node init failed', e);
    }
    return this;
  }

  static bool get _isAndroid => !kIsWeb && Platform.isAndroid;

  /// Starts the foreground service that keeps the node process alive.
  Future<bool> start({
    String title = 'Mesh node running',
    String content = 'The mesh node keeps running in the background.',
    bool requestPermissions = true,
  }) async {
    if (!_isAndroid) return false;
    try {
      await _ensureNotifications();
      if (requestPermissions) {
        await _notifications
            .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin>()
            ?.requestNotificationsPermission();
        await Permission.notification.request();
        if (directDistribution) {
          await Permission.ignoreBatteryOptimizations.request();
        }
      }
      await FlutterBackgroundService().configure(
        androidConfiguration: AndroidConfiguration(
          onStart: nodeBackgroundStart,
          autoStart: false,
          autoStartOnBoot: false,
          isForegroundMode: true,
          notificationChannelId: _channelId,
          initialNotificationTitle: title,
          initialNotificationContent: content,
          foregroundServiceNotificationId: _notificationId,
          // Must match the manifest. dataSync would be ended after 6 hours.
          foregroundServiceTypes: const [AndroidForegroundType.specialUse],
        ),
        iosConfiguration: IosConfiguration(autoStart: false),
      );
      final service = FlutterBackgroundService();
      if (!await service.isRunning()) {
        final started = await service.startService();
        if (!started) {
          _log('Background node service could not be started');
          return false;
        }
      }
      service.invoke('nodeStatus', {'title': title, 'content': content});
      _sendAlive();
      enabled.value = true;
      isRunning.value = true;
      await _persist(true);
      _log('Background node service started');
      return true;
    } catch (e) {
      _log('Background node start failed', e);
      return false;
    }
  }

  /// The servers run in the app, not in the service: tell the service that
  /// the app is still there.
  void _sendAlive() {
    _aliveTimer?.cancel();
    void send(_) => FlutterBackgroundService().invoke('nodeAlive');
    send(null);
    _aliveTimer = Timer.periodic(NodeLiveness.interval, send);
  }

  @override
  void onClose() {
    _aliveTimer?.cancel();
    super.onClose();
  }

  /// Updates the foreground notification text while the service runs.
  void setStatus(String content, {String title = 'Mesh node running'}) {
    if (!_isAndroid) return;
    FlutterBackgroundService().invoke('nodeStatus', {
      'title': title,
      'content': content,
    });
  }

  Future<void> stop() async {
    _aliveTimer?.cancel();
    enabled.value = false;
    isRunning.value = false;
    await _persist(false);
    if (!_isAndroid) return;
    try {
      FlutterBackgroundService().invoke('stopService');
      await _notifications.cancel(_notificationId);
      _log('Background node service stopped');
    } catch (e) {
      _log('Background node stop failed', e);
    }
  }

  /// Asks for the battery optimization exemption without starting the
  /// service (the system dialog is the normal, non-Shizuku route).
  Future<void> requestBatteryExemption() async {
    if (!_isAndroid) return;
    if (directDistribution) {
      await Permission.ignoreBatteryOptimizations.request();
    }
  }

  Future<void> _ensureNotifications() async {
    if (_notificationsReady) return;
    const android = AndroidInitializationSettings('@mipmap/ic_launcher');
    const settings = InitializationSettings(android: android);
    await _notifications.initialize(settings);
    await _notifications
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(
          const AndroidNotificationChannel(
            _channelId,
            _channelName,
            description: 'Keeps the mesh node and API server running',
            importance: Importance.low,
          ),
        );
    _notificationsReady = true;
  }

  Future<void> _persist(bool value) async {
    if (!Get.isRegistered<HiveService>()) return;
    await Get.find<HiveService>().setSetting(_enabledKey, value);
  }

  void _log(String message, [Object? details]) {
    if (Get.isRegistered<AppLogService>()) {
      Get.find<AppLogService>().info(message, details: details);
    }
  }
}

/// Notices in the background isolate that the app is gone. Swiping it away
/// ends the mesh node and the servers, while this service and its
/// notification stay.
class NodeLiveness {
  static const interval = Duration(seconds: 15);
  static const _allowedMisses = 3;

  int? _missed; // null until the node has reported for the first time

  /// The app reported. True when it had been counted as gone.
  bool alive() {
    final wasGone = (_missed ?? 0) >= _allowedMisses;
    _missed = 0;
    return wasGone;
  }

  /// One [interval] passed. True when the app has to be counted as gone now.
  /// Counting instead of comparing times: in deep sleep both sides pause.
  bool tick() {
    final missed = _missed;
    if (missed == null || missed >= _allowedMisses) return false;
    return (_missed = missed + 1) == _allowedMisses;
  }
}

/// Entry point of the background isolate. Must be a top-level function and
/// annotated for AOT builds.
@pragma('vm:entry-point')
void nodeBackgroundStart(ServiceInstance service) async {
  DartPluginRegistrant.ensureInitialized();

  if (service is AndroidServiceInstance) {
    await service.setAsForegroundService();
    final liveness = NodeLiveness();
    var title = 'Mesh node running';
    var content = 'The mesh node keeps running in the background.';
    Future<void> show() => service.setForegroundNotificationInfo(
        title: title, content: content);
    service.on('nodeStatus').listen((event) async {
      title = event?['title'] as String? ?? title;
      content = event?['content'] as String? ?? content;
      liveness.alive();
      await show();
    });
    service.on('nodeAlive').listen((_) async {
      if (liveness.alive()) await show();
    });
    final watch = Timer.periodic(NodeLiveness.interval, (_) async {
      if (!liveness.tick()) return;
      await service.setForegroundNotificationInfo(
          title: 'Mesh node stopped',
          content: 'PrivateLM was closed. Open it to start the node again.');
    });
    service.on('stopService').listen((_) => watch.cancel());
    // Image generation shares this isolate (see the class comment).
    service.on('progress').listen((event) async {
      final content = event?['content'] as String?;
      if (content == null || content.isEmpty) return;
      await service.setForegroundNotificationInfo(
          title: 'Image generation running', content: content);
    });
  }

  service.on('stopService').listen((event) {
    service.stopSelf();
  });
}
