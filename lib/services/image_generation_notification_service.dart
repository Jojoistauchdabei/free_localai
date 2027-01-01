import 'dart:async';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:get/get.dart';
import 'package:permission_handler/permission_handler.dart';

import '../core/distribution.dart';
import 'node_background_service.dart';

class ImageGenerationNotificationService {
  static const int _progressNotificationId = 4201;
  static const int _foregroundNotificationId = 4202;
  static const String _channelId = 'image_generation_progress';
  static const String _channelName = 'Image generation';

  final FlutterLocalNotificationsPlugin _notifications =
      FlutterLocalNotificationsPlugin();
  bool _initialized = false;

  /// Counts up with every start and every end, so that a start notices when
  /// its image ended meanwhile, and a stop when a new image began.
  int _run = 0;
  Future<void> _released = Future.value();

  static bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Future<void> init() async {
    if (_initialized) return;
    const android = AndroidInitializationSettings('@mipmap/ic_launcher');
    const darwin = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );
    const settings = InitializationSettings(android: android, iOS: darwin);
    await _notifications.initialize(settings);
    await _notifications
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(
          const AndroidNotificationChannel(
            _channelId,
            _channelName,
            description: 'Progress updates for local image generation',
            importance: Importance.low,
          ),
        );
    _initialized = true;
  }

  Future<void> configureBackgroundService() async {
    if (!_isAndroid) return;
    await FlutterBackgroundService().configure(
      androidConfiguration: AndroidConfiguration(
        onStart: imageGenerationBackgroundStart,
        autoStart: false,
        autoStartOnBoot: false,
        isForegroundMode: true,
        notificationChannelId: _channelId,
        initialNotificationTitle: 'Image generation running',
        initialNotificationContent:
            'You can leave the app. We will notify you when it finishes.',
        foregroundServiceNotificationId: _foregroundNotificationId,
        foregroundServiceTypes: const [AndroidForegroundType.specialUse],
      ),
      iosConfiguration: IosConfiguration(autoStart: false),
    );
  }

  Future<void> ensurePermission() async {
    if (!_isAndroid) return;
    await _notifications
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.requestNotificationsPermission();
    await Permission.notification.request();
    if (directDistribution) {
      await Permission.ignoreBatteryOptimizations.request();
    }
  }

  Future<void> start({
    required String modelName,
    required String backend,
    required int steps,
    required String sizeLabel,
  }) async {
    if (!_isAndroid) return;
    final run = ++_run;
    await init();
    await ensurePermission();
    final details =
        '$backend · $sizeLabel · $steps ${steps == 1 ? "step" : "steps"}';
    final service = FlutterBackgroundService();
    await _released; // the last image's service may still be shutting down
    final running = await service.isRunning();
    if (run != _run) return; // ended meanwhile, e.g. during the dialog
    if (!running) {
      await service.startService();
      if (run != _run) return;
    }
    service.invoke('progress', {'content': details});
    await _showProgress(
      title: 'Image generation running',
      body: '0% · Step 0 of $steps',
      progress: 0,
      maxProgress: steps <= 0 ? 100 : steps,
      indeterminate: steps <= 0,
    );
  }

  Future<void> update({
    required int step,
    required int total,
    required int etaSeconds,
    required int elapsedSeconds,
  }) async {
    if (!_isAndroid) return;
    final percent = total > 0 ? ((step / total) * 100).clamp(0, 100).round() : 0;
    final eta = etaSeconds > 0 ? ' · ~${_formatEta(etaSeconds)} left' : '';
    final elapsed = ' · ${_formatEta(elapsedSeconds)} elapsed';
    final body = total > 0
        ? '$percent% · Step $step of $total$elapsed$eta'
        : 'Working$elapsed';
    FlutterBackgroundService().invoke('progress', {'content': body});
    await _showProgress(
      title: 'Image generation running',
      body: body,
      progress: total > 0 ? step.clamp(0, total).toInt() : 0,
      maxProgress: total <= 0 ? 100 : total,
      indeterminate: total <= 0,
    );
  }

  Future<void> decoding() async {
    if (!_isAndroid) return;
    FlutterBackgroundService().invoke('progress', {'content': 'Decoding image...'});
    await _showProgress(
      title: 'Finishing image',
      body: 'Decoding image...',
      progress: 100,
      maxProgress: 100,
      indeterminate: true,
    );
  }

  Future<void> complete({required int durationMs}) async {
    if (!_isAndroid) return;
    final run = ++_run;
    await _notifications.show(
      _progressNotificationId,
      'Image ready',
      'Generation finished in ${_formatDuration(durationMs)}.',
      const NotificationDetails(
        android: AndroidNotificationDetails(
          _channelId,
          _channelName,
          channelDescription: 'Progress updates for local image generation',
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
          onlyAlertOnce: true,
        ),
      ),
    );
    await (_released = _releaseService(run));
  }

  Future<void> failed() async {
    if (!_isAndroid) return;
    final run = ++_run;
    await _notifications.show(
      _progressNotificationId,
      'Image generation failed',
      'Open PrivateLM to check the error and try again.',
      const NotificationDetails(
        android: AndroidNotificationDetails(
          _channelId,
          _channelName,
          channelDescription: 'Progress updates for local image generation',
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
          onlyAlertOnce: true,
        ),
      ),
    );
    await (_released = _releaseService(run));
  }

  Future<void> cancel() async {
    if (!_isAndroid) return;
    final run = ++_run;
    await _notifications.cancel(_progressNotificationId);
    await (_released = _releaseService(run));
  }

  /// The background mesh node shares this service, so it must survive an image.
  Future<void> _releaseService(int run) async {
    if (run != _run) return;
    await _notifications.cancel(_foregroundNotificationId);
    final service = FlutterBackgroundService();
    // A service that is still starting has nobody listening yet and drops the
    // request, so repeat it until the service is gone.
    for (var attempt = 0; attempt < 60 && run == _run; attempt++) {
      if (Get.isRegistered<NodeBackgroundService>() &&
          Get.find<NodeBackgroundService>().enabled.value) {
        Get.find<NodeBackgroundService>()
            .setStatus('The mesh node keeps running in the background.');
        return;
      }
      service.invoke('stopService');
      await Future.delayed(const Duration(milliseconds: 250));
      if (!await service.isRunning()) return;
    }
  }

  Future<void> _showProgress({
    required String title,
    required String body,
    required int progress,
    required int maxProgress,
    required bool indeterminate,
  }) async {
    await _notifications.show(
      _foregroundNotificationId,
      title,
      body,
      NotificationDetails(
        android: AndroidNotificationDetails(
          _channelId,
          _channelName,
          channelDescription: 'Progress updates for local image generation',
          importance: Importance.low,
          priority: Priority.low,
          ongoing: true,
          autoCancel: false,
          onlyAlertOnce: true,
          showProgress: true,
          maxProgress: maxProgress,
          progress: progress,
          indeterminate: indeterminate,
        ),
      ),
    );
  }

  String _formatEta(int seconds) {
    if (seconds < 60) return '${seconds}s';
    final minutes = seconds ~/ 60;
    final rest = seconds % 60;
    return rest == 0 ? '${minutes}m' : '${minutes}m ${rest}s';
  }

  String _formatDuration(int ms) {
    final seconds = (ms / 1000).round();
    if (seconds < 60) return '${seconds}s';
    final minutes = seconds ~/ 60;
    final rest = seconds % 60;
    return rest == 0 ? '${minutes}m' : '${minutes}m ${rest}s';
  }
}

@pragma('vm:entry-point')
void imageGenerationBackgroundStart(ServiceInstance service) async {
  DartPluginRegistrant.ensureInitialized();

  if (service is AndroidServiceInstance) {
    await service.setAsForegroundService();
    service.on('progress').listen((event) {
      final content = event?['content'] as String? ??
          'You can leave the app. We will notify you when it finishes.';
      service.setForegroundNotificationInfo(
        title: 'Image generation running',
        content: content,
      );
    });
    // The node may be switched on while an image is still being made.
    service.on('nodeStatus').listen((event) {
      service.setForegroundNotificationInfo(
        title: event?['title'] as String? ?? 'Mesh node running',
        content: event?['content'] as String? ??
            'The mesh node keeps running in the background.',
      );
    });
  }

  service.on('stopService').listen((event) {
    service.stopSelf();
  });
}
