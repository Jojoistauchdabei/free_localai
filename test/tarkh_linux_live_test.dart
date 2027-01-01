import 'package:flutter/foundation.dart';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/tarkh_local_engine_service.dart';
import 'package:privatelm/services/runtimes/engines/tarkh_engine.dart';
import 'package:privatelm/controllers/agent_controller.dart';

void main() {
  const deep = String.fromEnvironment('TARKH_DEEPSEEK_GGUF');
  test('Tarkh DeepSeek backend serves agent turns and unloads', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final local = TarkhLocalEngineService();
    addTearDown(local.stop);
    final port = await local.start(modelPath: deep);
    expect(port, isNotNull);
    final engine = TarkhEngine(baseUrl: 'http://127.0.0.1:$port', apiKey: '');
    expect((await engine.checkAvailability()).available, isTrue);
    final id = (await engine.models()).single;
    expect(id, File(deep).uri.pathSegments.last);
    TarkhEngine.localServerUrl.value = engine.baseUrl;
    TarkhEngine.localModelId.value = id;
    addTearDown(() {
      TarkhEngine.localServerUrl.value = '';
      TarkhEngine.localModelId.value = '';
    });
    final output = StringBuffer();
    final reply = await AgentController().askTarkh([
      {'role': 'user', 'content': 'Reply exactly READY.'}
    ], maxTokens: 64, onToken: output.write);
    expect(reply.trim(), isNotEmpty);
    expect(output.toString(), isNotEmpty);
    print('DeepSeek ready at $port');
    const hold = int.fromEnvironment('TARKH_SOAK_SECONDS');
    if (hold > 0) await Future<void>.delayed(const Duration(seconds: hold));
    await local.stop();
    expect(local.running.value, isFalse);
    expect(local.port.value, isNull);
  },
      skip: !Platform.isLinux || deep.isEmpty,
      timeout: const Timeout(Duration(minutes: 12)));

  const dir = String.fromEnvironment('QWEN4_MODELS');
  const appEndpoint = String.fromEnvironment('TARKH_LIVE_URL');
  test('Embedded Qwen4 responds to the PrivateLM agent prompt', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final local = TarkhLocalEngineService();
    addTearDown(local.stop);
    final port = await local.start(
      modelPath: '$dir/Qwen4-35B-A3B-Tarkh-v2-M.tarkh',
      plePath: '$dir/qwen4_ple.tarkh',
    );
    expect(port, isNotNull);
    final engine = TarkhEngine(baseUrl: 'http://127.0.0.1:$port', apiKey: '');
    for (var i = 0; i < 180; i++) {
      if (!local.running.value) fail(local.lastOutput.value);
      if ((await engine.checkAvailability()).available) break;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    expect(
      local.lastOutput.value,
      contains('${TarkhLocalEngineService.recommendedThreads} threads'),
      reason: 'The Linux app service should use its calibrated worker count.',
    );
    try {
      final id = (await engine.models()).single;
      final output = StringBuffer();
      TarkhEngine.localServerUrl.value = engine.baseUrl;
      TarkhEngine.localModelId.value = id;
      addTearDown(() {
        TarkhEngine.localServerUrl.value = '';
        TarkhEngine.localModelId.value = '';
      });
      final reply = await AgentController().askTarkh([
        {
          'role': 'user',
          'content':
              'Answer directly without tools. What is 17 plus 25? Reply with the number only.'
        },
      ], maxTokens: 64, onToken: output.write);
      print('Tarkh $id: $reply');
      expect(reply, contains('42'));
      expect(output.toString(), contains('42'));
    } catch (_) {
      print(local.lastOutput.value);
      rethrow;
    }
    await local.stop();
    expect(local.running.value, isFalse);
  },
      skip: !Platform.isLinux || dir.isEmpty,
      timeout: const Timeout(Duration(minutes: 4)));

  test('AgentController uses the Tarkh endpoint started by the app', () async {
    final engine = TarkhEngine(baseUrl: appEndpoint, apiKey: '');
    final availability = await engine.checkAvailability();
    expect(availability.available, isTrue, reason: availability.reason);
    final modelId = (await engine.models()).single;
    TarkhEngine.localServerUrl.value = appEndpoint;
    TarkhEngine.localModelId.value = modelId;
    addTearDown(() {
      TarkhEngine.localServerUrl.value = '';
      TarkhEngine.localModelId.value = '';
    });

    final output = StringBuffer();
    final reply = await AgentController().askTarkh([
      {
        'role': 'user',
        'content':
            'Answer directly without tools. What is 17 plus 25? Reply with the number only.'
      },
    ], maxTokens: 64, onToken: output.write);
    expect(reply, contains('42'));
    expect(output.toString(), contains('42'));
  },
      skip: !Platform.isLinux || appEndpoint.isEmpty,
      timeout: const Timeout(Duration(minutes: 1)));
}
