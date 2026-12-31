import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/system_ai_notification_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const plugin = MethodChannel('dexterous.com/flutter/local_notifications');
  const permissions = MethodChannel('flutter.baseflow.com/permissions/methods');
  late Completer<void> dialog;
  late List<MethodCall> calls;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    dialog = Completer<void>();
    calls = [];
    messenger.setMockMethodCallHandler(plugin, (call) async {
      calls.add(call);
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

  Iterable<MethodCall> shown() => calls.where((call) => call.method == 'show');

  test('an answer that ends during the permission dialog shows nothing',
      () async {
    final service = SystemAiNotificationService();
    final starting = service.start(engineName: 'Gemini Nano');
    await Future.delayed(const Duration(milliseconds: 20));
    await service.complete();
    dialog.complete();
    await starting;
    expect(shown(), isEmpty);
  });

  test('running answers are ongoing, failures can be swiped away', () async {
    dialog.complete();
    final service = SystemAiNotificationService();
    await service.start(engineName: 'Gemini Nano');
    await service.failed(reason: 'test');
    expect(
      [
        for (final call in shown())
          (call.arguments as Map)['platformSpecifics']['ongoing'],
      ],
      [true, false],
    );
  });
}
