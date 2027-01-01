import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/controllers/agent_controller.dart';
import 'package:privatelm/controllers/settings_controller.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/runtimes/engines/tarkh_engine.dart';
import 'package:privatelm/services/tarkh_context.dart';
import 'package:privatelm/services/execution_service.dart';
import 'package:privatelm/services/agent_webview_service.dart';

class _HiveStore extends HiveService {
  @override
  T? getSetting<T>(String key, {T? defaultValue}) => defaultValue;

  @override
  Future<void> setSetting(String key, dynamic value) async {}
}

class _Inference extends InferenceService {
  @override
  Future<void> stopGeneration() async {}
}

class _RealHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the context is the one the loaded engine reports', () async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = _RealHttpOverrides();
    addTearDown(() => HttpOverrides.global = previousOverrides);
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    addTearDown(() {
      TarkhEngine.localServerUrl.value = '';
      TarkhEngine.localModelId.value = '';
    });
    Object health = {'status': 'ok', 'max_ctx': 262144};
    var asked = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      asked++;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(health));
      await request.response.close();
    });

    expect(TarkhContext.tokens, 2048, reason: 'unknown server');
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    TarkhEngine.localServerUrl.value = 'http://127.0.0.1:${server.port}';
    TarkhEngine.localModelId.value = 'deepseek';
    expect(TarkhContext.tokens, 4096);
    await TarkhContext.refresh();
    await TarkhContext.refresh();
    expect(TarkhContext.tokens, 262144);
    expect(asked, 1);

    health = {'status': 'ok'};
    TarkhEngine.localModelId.value = 'quanta';
    expect(TarkhContext.tokens, 4096, reason: 'another model');
    await TarkhContext.refresh();
    expect(TarkhContext.tokens, 4096);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(TarkhContext.tokens, 2048);
  });

  test('a long goal is only shortened for a small context', () async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = _RealHttpOverrides();
    addTearDown(() => HttpOverrides.global = previousOverrides);
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    addTearDown(() {
      TarkhEngine.localServerUrl.value = '';
      TarkhEngine.localModelId.value = '';
    });
    var context = 262144;
    late String prompt;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final response = request.response;
      if (request.uri.path == '/health') {
        response.headers.contentType = ContentType.json;
        response.write(jsonEncode({'max_ctx': context}));
      } else {
        prompt = ((jsonDecode(body) as Map)['messages'] as List).last['content']
            as String;
        response.headers.contentType =
            ContentType('text', 'event-stream', charset: 'utf-8');
        response.write('data: {"choices":[{"delta":{"content":"ok"}}]}\n\n'
            'data: [DONE]\n\n');
      }
      await response.close();
    });
    Get.put<HiveService>(_HiveStore());
    Get.put<InferenceService>(_Inference());
    Get.put(SettingsController()).inferenceMode.value = 'tarkh';
    TarkhEngine.localServerUrl.value = 'http://127.0.0.1:${server.port}';
    final controller = Get.put(AgentController());
    addTearDown(Get.reset);

    TarkhEngine.localModelId.value = 'large';
    await controller.send('x' * 50000);
    expect(prompt.length, 50000);

    controller.newConversation();
    context = 4096;
    TarkhEngine.localModelId.value = 'small';
    await controller.send('x' * 50000);
    expect(prompt.length, lessThan(4096 * 3));

    controller.newConversation();
    context = 1024;
    TarkhEngine.localModelId.value = 'tiny';
    await controller.send('hi');
    expect(controller.messages.last.content, contains('too small'));
  });

  test('AgentController.send uses the selected embedded Tarkh runtime',
      () async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = _RealHttpOverrides();
    addTearDown(() => HttpOverrides.global = previousOverrides);
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    addTearDown(() {
      TarkhEngine.localServerUrl.value = '';
      TarkhEngine.localModelId.value = '';
    });

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      if (request.uri.path != '/v1/chat/completions') {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      await utf8.decoder.bind(request).join();
      request.response.headers.contentType =
          ContentType('text', 'event-stream', charset: 'utf-8');
      request.response.write(
        'data: ${jsonEncode({
              'choices': [
                {
                  'index': 0,
                  'delta': {'content': '42'}
                }
              ]
            })}\n\n',
      );
      request.response.write('data: [DONE]\n\n');
      await request.response.close();
    });

    Get.put<HiveService>(_HiveStore());
    Get.put<InferenceService>(_Inference());
    final settings = Get.put(SettingsController());
    settings.inferenceMode.value = 'tarkh';
    TarkhEngine.localServerUrl.value = 'http://127.0.0.1:${server.port}';
    TarkhEngine.localModelId.value = 'quanta-local';
    final controller = Get.put(AgentController());
    addTearDown(Get.reset);

    await controller.send('What is 17 plus 25? Reply with only the number.');

    expect(Get.isRegistered<ExecutionService>(), isTrue);
    expect(Get.isRegistered<AgentWebviewService>(), isFalse);
    expect(controller.isRunning.value, isFalse);
    expect(controller.messages.map((message) => message.content),
        ['What is 17 plus 25? Reply with only the number.', '42']);
  });
}
