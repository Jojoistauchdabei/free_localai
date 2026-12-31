import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import 'phone_screen.dart';

/// What the floating control shows while the agent works in other apps.
class PhoneStatus {
  const PhoneStatus({
    required this.goal,
    required this.status,
    this.paused = false,
    this.question,
  });

  final String goal, status;
  final bool paused;

  /// A step that waits for the user's permission.
  final String? question;
}

/// Everything the agent can do on the phone.
abstract class PhoneDevice {
  /// Buttons of the floating control: stop, pause, resume, allow, deny.
  Stream<String> get commands;

  Future<bool> get enabled;
  Future<PhoneScreen> screen();
  Future<bool> tap(int x, int y);
  Future<bool> type(String text);
  Future<bool> scroll(String direction);
  Future<bool> swipe(String direction);

  /// back, home or enter.
  Future<bool> key(String name);

  /// The name of the started app, or null when none matches.
  Future<String?> openApp(String name);
  Future<Uint8List?> screenshot();
  Future<void> show(PhoneStatus? status);
  Future<void> speak(String text);

  /// The app itself is in front instead of the screen the task is about.
  Future<bool> get showsOwnApp;

  /// Returns to the app that was open before.
  Future<void> hideOwnApp();
}

/// Talks to PhoneAgentChannel.kt and the accessibility service behind it.
class AndroidPhoneDevice implements PhoneDevice {
  AndroidPhoneDevice() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'command') _commands.add(call.arguments as String);
    });
  }

  static const _channel = MethodChannel('privatelm/phone_agent');
  final _commands = StreamController<String>.broadcast();

  @override
  Stream<String> get commands => _commands.stream;

  Future<bool> _do(String method, [Map<String, Object?>? arguments]) async =>
      await _channel.invokeMethod<bool>(method, arguments) ?? false;

  /// Android reports no end when screen control is turned off meanwhile.
  Future<bool> _gesture(String method, Map<String, Object?> arguments) =>
      _do(method, arguments)
          .timeout(const Duration(seconds: 10), onTimeout: () => false);

  @override
  Future<bool> get enabled => _do('isEnabled');

  @override
  Future<bool> get showsOwnApp => _do('showsOwnApp');

  @override
  Future<void> hideOwnApp() => _channel.invokeMethod<void>('hideOwnApp');

  Future<void> openAccessibilitySettings() =>
      _channel.invokeMethod<void>('openAccessibilitySettings');

  /// Android 13+ blocks accessibility for sideloaded apps until "Allow
  /// restricted settings" is chosen here.
  Future<void> openAppInfo() => _channel.invokeMethod<void>('openAppInfo');

  Future<bool> openCalendar(String title, DateTime begin) => _do('openCalendar',
      {'title': title, 'begin': begin.millisecondsSinceEpoch});

  @override
  Future<PhoneScreen> screen() async {
    final nodes = await _channel.invokeListMethod<Object?>('screen');
    return PhoneScreen([
      for (final node in nodes ?? const <Object?>[])
        ScreenNode.fromMap(node as Map),
    ]);
  }

  @override
  Future<bool> tap(int x, int y) => _gesture('tap', {'x': x, 'y': y});
  @override
  Future<bool> type(String text) => _do('type', {'text': text});
  @override
  Future<bool> scroll(String direction) =>
      _do('scroll', {'direction': direction});
  @override
  Future<bool> swipe(String direction) =>
      _gesture('swipe', {'direction': direction});
  @override
  Future<bool> key(String name) => _do('key', {'name': name});

  @override
  Future<String?> openApp(String name) =>
      _channel.invokeMethod<String>('openApp', {'name': name});

  @override
  Future<Uint8List?> screenshot() async {
    final image = await _channel
        .invokeMethod<String>('screenshot')
        .timeout(const Duration(seconds: 10), onTimeout: () => null);
    return image == null ? null : base64Decode(image);
  }

  @override
  Future<void> show(PhoneStatus? status) => _channel.invokeMethod<void>(
      'show',
      status == null
          ? null
          : {
              'goal': status.goal,
              'status': status.status,
              'paused': status.paused,
              'question': status.question,
            });

  @override
  Future<void> speak(String text) =>
      _channel.invokeMethod<void>('speak', {'text': text});
}
