import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/controllers/chat_controller.dart';
import 'package:privatelm/controllers/server_controller.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/local_network_access.dart';
import 'package:privatelm/services/system_ai_service.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:privatelm/controllers/cloud_model_controller.dart';
import 'package:privatelm/controllers/settings_controller.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/runtimes/engines/tarkh_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // These integration tests use only an HTTP server bound to localhost.
  // Flutter's widget test override intentionally returns 400 for every HTTP
  // request, so restore the platform client for this test isolate.
  final widgetHttpOverride = HttpOverrides.current;
  setUpAll(() {
    HttpOverrides.global = null;
  });
  tearDownAll(() {
    HttpOverrides.global = widgetHttpOverride;
  });
  late Directory dir;
  late HiveService hive;
  late SettingsController settings;
  late CloudModelController cloud;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('connection_credentials_test');
    Hive.init(dir.path);
    Get.testMode = true;
    hive = Get.put(await HiveService().init());
    settings = Get.put(SettingsController());
    cloud = Get.put(CloudModelController());
  });

  tearDown(() async {
    Get.reset();
    await Hive.close();
    await dir.delete(recursive: true);
  });

  test('chat requests speech access only after tapping the microphone',
      () async {
    const channel = MethodChannel('plugin.csdcorp.com/speech_to_text');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    final permission = Completer<bool>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'initialize') return permission.future;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final chat = Get.put(ChatController());
    await Future<void>.delayed(Duration.zero);
    expect(calls, isEmpty);
    final first = chat.toggleListening();
    await chat.toggleListening();
    await Future<void>.delayed(Duration.zero);
    expect(calls, ['initialize']);
    chat.cancelDictation();
    permission.complete(true);
    await first;
    expect(calls, isNot(contains('listen')));
    expect(chat.isListening.value, isFalse);
  });

  test('saved provider is selectable again after switching to local', () async {
    await cloud.selectModel('google', 'models/test', showSnackbar: false);
    expect(cloud.isActiveProvider('google'), isTrue);
    expect(cloud.activeModelFor('google'), 'test');
    await settings.setInferenceMode('local');
    expect(cloud.isActiveProvider('google'), isFalse);
    expect(cloud.activeProvider, 'google');
    await cloud.selectModel('google', 'test', showSnackbar: false);
    expect(cloud.isActiveProvider('google'), isTrue);
  });

  test('denied network permission leaves server access local', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const channel = MethodChannel('com.aichat.ai_chat/model_import');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final prompts = <bool>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'localNetworkAccess');
      prompts.add(call.arguments['prompt'] as bool);
      return false;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Get.put(InferenceService());
    final server = Get.put(ServerController());
    expect(await LocalNetworkAccess.ensure(prompt: false), isFalse);
    await server.setAllowNetwork(true);
    expect(prompts, [false, true]);
    expect(server.allowNetwork.value, isFalse);
    expect(server.lastError.value, LocalNetworkAccess.denied);
    expect(
        hive.getSetting<bool>(AppConstants.keyServerAllowNetwork), isNot(true));
  });

  test('server examples use the available model, including system AI',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final inference = Get.put(InferenceService());
    final system = Get.put(SystemAiService());
    final server = Get.put(ServerController());
    await Future<void>.delayed(Duration.zero);
    system.availability.value = const SystemAiAvailability(
        available: true, engineName: 'Apple Intelligence');
    expect(server.canServe, isTrue);
    expect(server.modelName, 'Apple Intelligence');
    expect(server.apiModelId, 'system-ai');
    inference.loadedModelName.value = 'local.gguf';
    inference.isModelLoaded.value = true;
    expect(server.apiModelId, 'local.gguf');
    expect(server.modelName, 'local.gguf');
  });

  test('unsaved API key remains only with the same canonical draft base', () {
    cloud.beginNewCustomProfile();
    cloud.customBaseUrlController.text = 'http://example.test/first/v1';
    cloud.customApiKeyController.text = 'fresh-unsaved-key';
    cloud.customModelController.text = 'first-model';
    cloud.customBaseUrlController.text =
        'http://example.test/first/v1/chat/completions/';
    expect(cloud.customApiKeyController.text, 'fresh-unsaved-key');
    expect(cloud.customModelController.text, 'first-model');

    // Reverse proxies may serve unrelated providers at different paths.
    cloud.customBaseUrlController.text = 'http://example.test/second/v1';
    expect(cloud.customApiKeyController.text, isEmpty);
    expect(cloud.customModelController.text, isEmpty);
  });

  test('changing an unsaved endpoint cannot send its token to another server',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    String? authorization;
    server.listen((request) async {
      authorization = request.headers.value(HttpHeaders.authorizationHeader);
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'data': [
          {'id': 'second-model'}
        ]
      }));
      await request.response.close();
    });
    cloud.beginNewCustomProfile();
    cloud.customBaseUrlController.text = 'http://example.test/first/v1';
    cloud.customApiKeyController.text = 'fresh-unsaved-key';
    cloud.customBaseUrlController.text = 'http://127.0.0.1:${server.port}/v1';
    await cloud.discoverCustomModels();
    expect(authorization, isNull);
    expect(cloud.customDiscoveredModels, ['second-model']);
  });

  test('saved custom profile switches URL and key together', () async {
    await settings.setCustomCloudConfig(
        name: 'A', baseUrl: 'http://a.test/v1', apiKey: 'key-a', model: 'a');
    settings.beginNewCustomCloudProfile();
    await settings.setCustomCloudConfig(
        name: 'B', baseUrl: 'http://b.test/v1', apiKey: 'key-b', model: 'b');

    final seen = <(String?, String?)>[];
    void readCurrent() => seen.add((
          hive.getSetting<String>(AppConstants.keyCustomCloudBaseUrl),
          hive.getSetting<String>(AppConstants.keyCustomCloudKey),
        ));
    final subscription = hive.settingsBox.watch().listen((_) => readCurrent());
    final switchProfile = settings.selectCustomCloudProfile(0);
    readCurrent();
    await switchProfile;
    readCurrent();
    await Future<void>.delayed(Duration.zero);
    await subscription.cancel();
    expect(seen, isNotEmpty);
    expect(
        seen.every((pair) =>
            pair == ('http://a.test/v1', 'key-a') ||
            pair == ('http://b.test/v1', 'key-b')),
        isTrue);
    expect(seen.last, ('http://a.test/v1', 'key-a'));
  });

  test('Tarkh model list keeps its captured credential during server switch',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final arrived = Completer<void>();
    final releaseResponse = Completer<void>();
    String? authorization;
    server.listen((request) async {
      authorization = request.headers.value(HttpHeaders.authorizationHeader);
      arrived.complete();
      await releaseResponse.future;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'data': [
          {'id': 'a'}
        ]
      }));
      await request.response.close();
    });
    final url = 'http://127.0.0.1:${server.port}';
    await hive.settingsBox.putAll({
      AppConstants.keyTarkhServerUrl: url,
      AppConstants.keyTarkhServerKey: 'key-a',
      AppConstants.keyTarkhModelId: 'a',
    });
    final initial = TarkhEngine.shared.connectionSnapshot;
    final probe = TarkhEngine(baseUrl: initial.baseUrl, apiKey: initial.apiKey);
    final listRequest = probe.models();
    await arrived.future.timeout(const Duration(seconds: 2));
    await hive.settingsBox.putAll({
      AppConstants.keyTarkhServerUrl: 'http://other.test:8080',
      AppConstants.keyTarkhServerKey: 'key-b',
      AppConstants.keyTarkhModelId: 'b',
    });
    releaseResponse.complete();
    expect(await listRequest, ['a']);
    expect(authorization, 'Bearer key-a');
    expect(TarkhEngine.shared.connectionSnapshot, isNot(initial));
    expect(TarkhEngine.savedRemoteConnection(hive).apiKey, 'key-b');
  });
}
