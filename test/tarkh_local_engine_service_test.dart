import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/tarkh_local_engine_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.orailnoor.privatelm/tarkh_engine');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('start returns the native port and marks the engine running', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'start');
      final args = call.arguments as Map;
      expect(args['modelPath'], '/models/test.gguf');
      expect(args['threads'], 2);
      return {'port': 8091, 'binary': 'libquanta_core.so'};
    });
    final service = TarkhLocalEngineService();
    final port =
        await service.start(modelPath: '/models/test.gguf', threads: 2);
    expect(port, 8091);
    expect(service.running.value, isTrue);
    expect(service.port.value, 8091);
  });

  test('Android defaults to four shared-device workers', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'start');
      expect((call.arguments as Map)['threads'], 4);
      return {'port': 8091};
    });
    final service = TarkhLocalEngineService();
    expect(await service.start(modelPath: '/models/test.tarkh'), 8091);
  });

  test('Linux defaults to physical-core workers, capped at twelve', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    final expected = (Platform.numberOfProcessors ~/ 2).clamp(1, 12);
    expect(TarkhLocalEngineService.recommendedThreads, expected);
  });

  test('refresh reads the running state and engine output', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'status');
      return {'running': false, 'port': null, 'output': 'letzte Zeile'};
    });
    final service = TarkhLocalEngineService();
    await service.refresh();
    expect(service.running.value, isFalse);
    expect(service.port.value, isNull);
    expect(service.lastOutput.value, 'letzte Zeile');
  });

  test('stop clears the running state', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'stop');
      return true;
    });
    final service = TarkhLocalEngineService();
    await service.stop();
    expect(service.running.value, isFalse);
    expect(service.port.value, isNull);
  });

  test('a new session stops the engine left over from the last one', () async {
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return true;
    });
    TarkhLocalEngineService().onInit();
    await Future<void>.delayed(Duration.zero);
    expect(calls, ['stop']);
  });

  test('an Android engine that dies is reported once', () async {
    messenger.setMockMethodCallHandler(
        channel, (call) async => call.method == 'start' ? {'port': 18080} : true);
    var exits = 0;
    final service = TarkhLocalEngineService()
      ..onInit()
      ..onExit = () {
        exits++;
      };
    await service.start(modelPath: '/models/test.gguf');
    for (var i = 0; i < 2; i++) {
      await messenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(const MethodCall('exited', 'killed')),
          null);
    }
    expect(exits, 1);
    expect(service.running.value, isFalse);
    expect(service.lastOutput.value, 'killed');
  });

  test('Linux uses the drafter and reports only unexpected exits', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    final dir = Directory.systemTemp.createTempSync('tarkh_test');
    addTearDown(() {
      TarkhLocalEngineService.debugBinary = null;
      dir.deleteSync(recursive: true);
    });
    final fake = File('${dir.path}/quanta_core')
      ..writeAsStringSync('#!/bin/sh\necho "args: \$*"\nexec sleep 60\n');
    Process.runSync('chmod', ['+x', fake.path]);
    TarkhLocalEngineService.debugBinary = fake.path;
    var exits = 0;
    final service = TarkhLocalEngineService()
      ..onExit = () {
        exits++;
      };
    addTearDown(service.stop);
    Future<String> args() async {
      for (var i = 0; i < 100 && !service.lastOutput.value.contains('\n'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      return service.lastOutput.value;
    }

    await service.start(modelPath: '/m/a.tarkh', draftPath: '/m/x-dflash2.pack');
    final withDrafter = await args();
    expect(withDrafter, contains('--dflash2 /m/x-dflash2.pack'));
    expect(withDrafter, isNot(contains('--no-spec')));
    await service.start(modelPath: '/m/a.tarkh');
    expect(await args(), contains('--no-spec'));
    expect(exits, 0);

    fake.writeAsStringSync('#!/bin/sh\nexit 3\n');
    await service.start(modelPath: '/m/a.tarkh');
    for (var i = 0; i < 100 && exits == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(exits, 1);
    expect(service.running.value, isFalse);
    expect(service.lastError.value, contains('exit code 3'));
  }, skip: !Platform.isLinux);

  test('platform errors are surfaced', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'tarkh_start_failed', message: 'kaputt');
    });
    final service = TarkhLocalEngineService();
    final port = await service.start(modelPath: '/x');
    expect(port, isNull);
    expect(service.running.value, isFalse);
    expect(service.lastError.value, 'kaputt');
  });
}
