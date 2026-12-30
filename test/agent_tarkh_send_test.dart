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
