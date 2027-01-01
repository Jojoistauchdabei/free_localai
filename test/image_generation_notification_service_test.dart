import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_background_service_platform_interface/flutter_background_service_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/image_generation_notification_service.dart';

/// Like the Android service: it runs as soon as it was asked to start, but
/// drops everything sent to it until its isolate listens.
class _FakeService extends FlutterBackgroundServicePlatform {
  bool running = false;
  bool listening = false;
  int starts = 0;

  @override
  Future<bool> configure({
    required IosConfiguration iosConfiguration,
    required AndroidConfiguration androidConfiguration,
  }) async =>
      true;

  @override
  Future<bool> start() async {
    starts++;
    return running = true;
  }

  @override
  Future<bool> isServiceRunning() async => running;

  @override
  void invoke(String method, [Map<String, dynamic>? args]) {
    if (listening && method == 'stopService') running = false;
  }

  @override
  Stream<Map<String, dynamic>?> on(String method) => const Stream.empty();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const plugin = MethodChannel('dexterous.com/flutter/local_notifications');
  const permissions = MethodChannel('flutter.baseflow.com/permissions/methods');
  late _FakeService background;
  late Completer<void> dialog;
  late List<String> calls;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    background = _FakeService();
    FlutterBackgroundServicePlatform.instance = background;
    dialog = Completer<void>();
    calls = [];
    messenger.setMockMethodCallHandler(plugin, (call) async {
      calls.add(call.method);
      if (call.method == 'requestNotificationsPermission') await dialog.future;
      return call.method == 'initialize' ||
              call.method == 'requestNotificationsPermission'
          ? true
          : null;
    });
    messenger.setMockMethodCallHandler(permissions, (_) async => {17: 1});
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(plugin, null);
    messenger.setMockMethodCallHandler(permissions, null);
  });

  Future<void> start(ImageGenerationNotificationService service) =>
      service.start(
          modelName: 'm', backend: 'CPU', steps: 4, sizeLabel: '512x512');

  test('a stop before the service listens still ends it', () async {
    dialog.complete();
    final service = ImageGenerationNotificationService();
    await start(service);
    expect(background.running, isTrue);
    final ended = service.cancel();
    await Future.delayed(const Duration(milliseconds: 50));
    background.listening = true;
    await ended;
    expect(background.running, isFalse);
  });

  test('a stop during the permission dialog starts no service', () async {
    final service = ImageGenerationNotificationService();
    final starting = start(service);
    await Future.delayed(const Duration(milliseconds: 20));
    await service.cancel();
    dialog.complete();
    await starting;
    expect(background.starts, 0);
    expect(calls, isNot(contains('show')));
  });

  test('a new image keeps the service the last one is giving up', () async {
    dialog.complete();
    final service = ImageGenerationNotificationService();
    await start(service);
    final ended = service.cancel();
    await start(service);
    background.listening = true;
    await ended;
    await Future.delayed(const Duration(milliseconds: 600));
    expect(background.running, isTrue);
    await service.complete(durationMs: 1);
    expect(background.running, isFalse);
  });
}
