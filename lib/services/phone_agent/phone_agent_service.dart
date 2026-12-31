import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:get/get.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../core/distribution.dart';
import '../cloud_service.dart';
import '../hive_service.dart';
import '../inference_service.dart';
import 'phone_agent.dart';
import 'phone_brain.dart';
import 'phone_device.dart';
import 'phone_memory.dart';
import 'phone_planner.dart';
import 'phone_telegram.dart';
import 'phone_trace.dart';

class _HiveStore implements PhoneStore {
  _HiveStore(this._hive);
  final HiveService _hive;
  @override
  String? read(String key) => _hive.getSetting<String>(key);
  @override
  Future<void> write(String key, String value) => _hive.setSetting(key, value);
}

/// Settings and connections of the phone agent. Android only; store builds
/// leave it out because their rules do not allow this use of accessibility.
class PhoneAgentService extends GetxService {
  static bool get isSupported =>
      !kIsWeb && Platform.isAndroid && directDistribution;

  final HiveService _hive = Get.find<HiveService>();
  final device = AndroidPhoneDevice();
  final _notifications = FlutterLocalNotificationsPlugin();

  late final _store = _HiveStore(_hive);
  late final memory = PhoneMemory(_store);
  late final agent = PhoneAgent(
      device: device,
      memory: memory,
      trace: PhoneTrace(() async =>
          await getExternalStorageDirectory() ??
          await getApplicationDocumentsDirectory()))
    ..onQuestion = _askRemotely;
  late final planner =
      PhonePlanner(_store, schedule: _schedule, cancel: _notifications.cancel);
  late final telegram = PhoneTelegram(
      onMessage: _remoteMessage,
      onPaired: (chat) => _set('phone_agent_telegram_chat', chat));

  bool _remote = false;

  T _get<T>(String key, T fallback) => _hive.getSetting<T>(key) ?? fallback;
  Future<void> _set(String key, Object value) => _hive.setSetting(key, value);

  bool get useCloud => _get('phone_agent_cloud', false);
  set useCloud(bool value) => _set('phone_agent_cloud', value);
  PhonePolicy get policy =>
      PhonePolicy.values.asNameMap()[_get('phone_agent_policy', '')] ??
      PhonePolicy.sensitive;
  set policy(PhonePolicy value) => _set('phone_agent_policy', value.name);
  int get maxSteps => _get('phone_agent_steps', 15);
  set maxSteps(int value) => _set('phone_agent_steps', value);
  int get delayMs => _get('phone_agent_delay', 1200);
  set delayMs(int value) => _set('phone_agent_delay', value);
  bool get useMemory => _get('phone_agent_memory', true);
  set useMemory(bool value) => _set('phone_agent_memory', value);
  bool get speakResult => _get('phone_agent_speak', false);
  set speakResult(bool value) => _set('phone_agent_speak', value);
  bool get recordTraces => _get('phone_agent_traces', false);
  set recordTraces(bool value) => _set('phone_agent_traces', value);

  String get telegramToken => _get('phone_agent_telegram_token', '');
  bool get telegramOn => _get('phone_agent_telegram', false);

  @override
  void onInit() {
    super.onInit();
    if (telegramOn) _startTelegram();
  }

  @override
  void onClose() {
    agent.stop();
    telegram.stop();
    super.onClose();
  }

  void _startTelegram() =>
      telegram.start(telegramToken, _get('phone_agent_telegram_chat', ''));

  Future<void> setTelegram({required bool on, String? token}) async {
    if (token != null && token.trim() != telegramToken) {
      await _set('phone_agent_telegram_token', token.trim());
      await _set('phone_agent_telegram_chat', '');
    }
    await _set('phone_agent_telegram', on);
    on ? _startTelegram() : telegram.stop();
  }

  Future<void> unpairTelegram() async {
    await _set('phone_agent_telegram_chat', '');
    telegram.unpair();
  }

  /// Why no task can start right now, or null.
  String? get problem {
    if (useCloud) {
      return Get.find<CloudService>().isConfigured
          ? null
          : 'Set up a cloud model in Models first.';
    }
    return Get.find<InferenceService>().isModelLoaded.value
        ? null
        : 'Load a model in Models first. "Private Agent 1.5B" is made for '
            'this.';
  }

  /// Returns why the task did not start, or null when it ran.
  Future<String?> start(String goal, {bool remote = false}) async {
    if (agent.running) return 'Another task is running.';
    if (problem case final problem?) return problem;
    if (!await device.enabled) return 'Turn on screen control first.';
    if (useCloud) {
      final cloud = Get.find<CloudService>();
      // Ask for consent now, not once another app covers the question.
      if (remote ? cloud.requiresConsent : !await cloud.requestAccess()) {
        return 'Sending the screen to the cloud model was not allowed in the '
            'app.';
      }
    }
    // Another one may have started during the checks.
    if (agent.running) return 'Another task is running.';
    _remote = remote;
    agent
      ..maxSteps = maxSteps
      ..settle = Duration(milliseconds: delayMs)
      ..useMemory = useMemory
      ..recordTraces = recordTraces;
    final run = await agent.run(
        goal,
        useCloud
            ? CloudPhoneBrain(Get.find<CloudService>())
            : LocalPhoneBrain(Get.find<InferenceService>()),
        policy);
    if (run == null) return null;
    final title = switch (run.outcome) {
      PhoneOutcome.done => 'Phone task finished',
      PhoneOutcome.failed => 'Phone task failed',
      PhoneOutcome.stopped => 'Phone task stopped',
    };
    try {
      await _notifications.show(
          0x50A6, title, '${run.goal}\n${run.result}', _details);
      if (speakResult) await device.speak(run.result);
    } catch (error) {
      debugPrint('Phone agent: $error');
    }
    if (remote) {
      final text = '$title\n${run.goal}\n${run.result}';
      final image = await _screenshot();
      image == null
          ? await telegram.send(text)
          : await telegram.sendPhoto(image, text);
    }
    return null;
  }

  Future<Uint8List?> _screenshot() async {
    try {
      return await device.screenshot();
    } catch (error) {
      debugPrint('Phone agent screenshot: $error');
      return null;
    }
  }

  void _askRemotely(String question) {
    if (_remote) {
      unawaited(telegram.send('Allow this step?\n$question\n\n/allow or /deny'));
    }
  }

  Future<void> _remoteMessage(String text) async {
    switch (text.toLowerCase()) {
      case '/start':
      case '/status':
        await telegram.send(agent.running
            ? '${agent.goal}\nStep ${agent.step}/${agent.maxSteps}: '
                '${agent.status}'
            : 'Ready. Screen control is '
                '${await device.enabled ? 'on' : 'off'}.'
                '${problem == null ? '' : '\n$problem'}');
      case '/screenshot':
        final image = await _screenshot();
        image == null
            ? await telegram.send('No screenshot possible (Android 11 or '
                'newer and screen control needed).')
            : await telegram.sendPhoto(image, 'Current screen');
      case '/stop':
      case '/cancel':
        agent.stop();
        await telegram.send('Stopped.');
      case '/allow':
        agent.answer(true);
      case '/deny':
        agent.answer(false);
      default:
        if (text.startsWith('/')) {
          await telegram.send('Unknown command.');
          return;
        }
        if (!agent.running) unawaited(telegram.send('Starting: $text'));
        // Not awaited: /stop has to arrive while the task runs.
        unawaited(start(text, remote: true).then((problem) async {
          if (problem != null) await telegram.send(problem);
        }));
    }
  }

  static const _details = NotificationDetails(
      android: AndroidNotificationDetails(
          'phone_agent', 'Phone agent and reminders',
          importance: Importance.high, priority: Priority.high));

  Future<bool> _schedule(PlannerItem item) async {
    if (!await Permission.notification.request().isGranted) return false;
    // Without exact alarms Android may be most of an hour late.
    final android = _notifications.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    final exact = await android?.canScheduleExactNotifications() == true ||
        await android?.requestExactAlarmsPermission() == true;
    await _notifications.zonedSchedule(item.id, item.title, item.body,
        tz.TZDateTime.from(item.at!, tz.UTC), _details,
        androidScheduleMode: exact
            ? AndroidScheduleMode.exactAllowWhileIdle
            : AndroidScheduleMode.inexactAllowWhileIdle,
        uiLocalNotificationDateInterpretation:
            UILocalNotificationDateInterpretation.absoluteTime);
    return exact;
  }
}
