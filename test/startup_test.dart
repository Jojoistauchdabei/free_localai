import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:privatelm/controllers/settings_controller.dart';
import 'package:privatelm/core/app_text_scaler.dart';
import 'package:privatelm/services/agent_mesh_service.dart';
import 'package:privatelm/services/app_log_service.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/instance_lock.dart';
import 'package:privatelm/views/startup_problem_view.dart';

/// Holds a lock on [path] in another process until the process is killed.
Future<Process> _lockElsewhere(Directory dir, String path) async {
  final script = File('${dir.path}/hold.dart')..writeAsStringSync('''
import 'dart:io';
void main(List<String> a) async {
  final f = await File(a[0]).open(mode: FileMode.append);
  await f.lock();
  print('locked');
  await stdin.drain<void>();
  await f.close();
}
''');
  final process = await Process.start(
      '${Platform.environment['FLUTTER_ROOT']}/bin/cache/dart-sdk/bin/dart',
      [script.path, path]);
  await process.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .firstWhere((l) => l == 'locked');
  return process;
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('startup_test'));
  tearDown(() async {
    await InstanceLock.release();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  // 'settings' stands for an older app version that only has Hive's locks.
  for (final name in ['privatelm', 'settings']) {
    test('a second start sees $name.lock and leaves it in place', () async {
      final path = '${dir.path}/$name.lock';
      final other = await _lockElsewhere(dir, path);
      addTearDown(other.kill);
      for (var i = 0; i < 3; i++) {
        expect(await InstanceLock.acquire(dir.path, boxes: ['settings']),
            isFalse);
        expect(File(path).existsSync(), isTrue);
      }
      await other.stdin.close();
      await other.exitCode;
      expect(
          await InstanceLock.acquire(dir.path, boxes: ['settings']), isTrue);
    }, skip: Platform.environment['FLUTTER_ROOT'] == null);
  }

  testWidgets('the problem screen fits a small window and its buttons work',
      (tester) async {
    tester.view.physicalSize = const Size(320, 300);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var closed = 0;
    await tester.pumpWidget(StartupProblemApp(
      title: 'PrivateLM is already running',
      message: 'Please use that window.',
      onClose: () => closed++,
    ));
    expect(tester.takeException(), isNull);
    expect(find.text('Try again'), findsNothing);
    await tester.tap(find.text('Close'));
    expect(closed, 1);
  });

  test('the system text size and the app slider are multiplied', () {
    const scaler = AppTextScaler(TextScaler.linear(1.5), 1.2);
    expect(scaler.scale(10), closeTo(18, 0.001));
    expect(const AppTextScaler(TextScaler.linear(2), 1.4).scale(10), 20);
    expect(scaler, const AppTextScaler(TextScaler.linear(1.5), 1.2));
  });

  group('settings', () {
    setUp(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      Hive.init(dir.path);
      Get.put(AppLogService());
      Get.put(await HiveService().init());
    });
    tearDown(() async {
      Get.reset();
      await Hive.close();
    });

    test('a stop sequence with a newline survives restart and save', () async {
      final first = Get.put(SettingsController());
      await first.setStopSequences('\\nUser:\n###', quiet: true);
      expect(first.stopSequences, ['\nUser:', '###']);
      await Get.delete<SettingsController>(force: true);

      final second = Get.put(SettingsController());
      expect(second.stopSequencesController.text, '\\nUser:\n###');
      await second.setStopSequences(second.stopSequencesController.text,
          quiet: true);
      expect(second.stopSequences, ['\nUser:', '###']);
      await second.setStopSequences('\\n\\n\n\n', quiet: true);
      expect(second.stopSequences, ['\n\n']);
    });

    test('Agent Mesh state follows the service, also after a failure',
        () async {
      final mesh = Get.put(AgentMeshService(
          sshConnector: (_) async => throw StateError('no route')));
      final settings = Get.put(SettingsController());
      mesh.isConnected.value = true;
      expect(settings.agentMeshConnected.value, isTrue);
      await expectLater(
          settings.connectAgentMeshHost('missing'), throwsStateError);
      expect(settings.agentMeshStatus.value, mesh.status.value);
      expect(settings.agentMeshConnected.value, mesh.isConnected.value);

      await settings.setInferenceMode('agentmesh');
      await Get.delete<SettingsController>(force: true);
      expect(Get.put(SettingsController()).inferenceMode.value, 'agentmesh');
    });
  });
}
