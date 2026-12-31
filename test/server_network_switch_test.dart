import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart' show Scrollable;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:privatelm/controllers/server_controller.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/server_monitor.dart';
import 'package:privatelm/views/server_view.dart';

/// Redirects every bind to a random loopback port. These tests can therefore
/// never touch a server the user is running or open a port to the network.
base class _LoopbackOnly extends IOOverrides {
  final requested = <(Object, int)>[];

  @override
  Future<ServerSocket> serverSocketBind(address, int port,
      {int backlog = 0, bool v6Only = false, bool shared = false}) {
    requested.add((address, port));
    return super.serverSocketBind(InternetAddress.loopbackIPv4, 0,
        backlog: backlog, v6Only: v6Only, shared: shared);
  }
}

/// Answers only when the test says so.
class _SlowInference extends InferenceService {
  final started = StreamController<void>.broadcast();
  var answer = Completer<String>();
  void Function(String)? emit;

  @override
  // ignore: must_call_super
  void onInit() {}

  @override
  Future<String> generate({
    required String prompt,
    String? systemPrompt,
    List<Map<String, String>>? conversationHistory,
    String source = 'chat',
    String? imagePath,
    String? audioPath,
    int? maxTokens,
    double? temperature,
    Map<String, dynamic>? jsonSchema,
    List<String> stopSequences = const [],
    void Function(String token)? onToken,
    GenerationHandle? handle,
    String? conversationId,
  }) {
    emit = onToken;
    started.add(null);
    return answer.future;
  }

  @override
  Future<void> stopGeneration() async {
    if (!answer.isCompleted) answer.complete('');
  }
}

class _ViewController extends ServerController {
  final decisions = <bool>[];

  @override
  Future<void> setAllowNetwork(bool enabled,
      {Future<bool> Function(int)? confirmRestart}) async {
    decisions.add(await confirmRestart!(2));
  }

  @override
  Future<void> toggleServer(bool enabled,
      {Future<bool> Function(int)? confirmStop}) async {
    decisions.add(await confirmStop!(1));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('switching network access', () {
    late Directory dir;
    late HiveService hive;
    late _SlowInference inference;
    late ServerController server;
    late HttpClient client;
    final net = _LoopbackOnly();
    final widgetHttp = HttpOverrides.current;

    const permission = MethodChannel('com.aichat.ai_chat/model_import');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    setUp(() async {
      messenger.setMockMethodCallHandler(permission, (call) async => true);
      HttpOverrides.global = null;
      IOOverrides.global = net;
      net.requested.clear();
      dir = await Directory.systemTemp.createTemp('server_network_switch');
      Hive.init(dir.path);
      Get.testMode = true;
      hive = Get.put(await HiveService().init());
      inference = _SlowInference();
      Get.put<InferenceService>(inference);
      inference.isModelLoaded.value = true;
      inference.loadedModelName.value = 'synthetic.gguf';
      client = HttpClient();
      server = Get.put(ServerController());
      await server.startServer();
      expect(server.isRunning.value, isTrue, reason: '${server.lastError}');
    });

    tearDown(() async {
      messenger.setMockMethodCallHandler(permission, null);
      client.close(force: true);
      await inference.stopGeneration();
      await server.stopServer();
      Get.reset();
      await Hive.close();
      await dir.delete(recursive: true);
      IOOverrides.global = null;
      HttpOverrides.global = widgetHttp;
    });

    Uri url(String path) => Uri.parse(
        'http://127.0.0.1:${Uri.parse(server.localUrl.value!).port}$path');

    Future<HttpClientResponse> chat({bool stream = false}) async {
      final request = await client.postUrl(url('/v1/chat/completions'));
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({
        'stream': stream,
        'messages': [
          {'role': 'user', 'content': 'synthetic'}
        ],
      }));
      return request.close();
    }

    Future<int> status(String path, {String? key}) async {
      final request = await client.getUrl(url(path));
      request.persistentConnection = false;
      if (key != null) request.headers.set('Authorization', 'Bearer $key');
      final response = await request.close();
      await response.drain<void>();
      return response.statusCode;
    }

    test('a running request finishes and nothing changes by default',
        () async {
      final started = inference.started.stream.first;
      final response = chat();
      await started;
      final before = server.localUrl.value;

      await server.setAllowNetwork(true);

      expect(server.allowNetwork.value, isFalse);
      expect(server.isRunning.value, isTrue);
      expect(server.localUrl.value, before);
      expect(server.apiKey.value, isEmpty);
      expect(server.lastError.value, contains('still answering'));
      expect(hive.getSetting<bool>(AppConstants.keyServerAllowNetwork),
          isNot(true));
      expect(net.requested, hasLength(1), reason: 'no second listener');

      inference.answer.complete('finished');
      final body = await (await response).transform(utf8.decoder).join();
      expect(body, contains('finished'));
    });

    test('declining keeps a running stream alive to its end', () async {
      final started = inference.started.stream.first;
      final response = await () async {
        final pending = chat(stream: true);
        await started;
        inference.emit!('first ');
        return pending;
      }();
      final asked = <int>[];

      await server.setAllowNetwork(true, confirmRestart: (active) async {
        asked.add(active);
        return false;
      });

      expect(asked, [1]);
      expect(server.monitor.active, hasLength(1));
      expect(server.allowNetwork.value, isFalse);
      inference.emit!('second');
      inference.answer.complete('first second');
      final body = await response.transform(utf8.decoder).join();
      expect(body, contains('second'));
      expect(body, contains('[DONE]'));
    });

    test('an explicit confirmation restarts with a key required', () async {
      final started = inference.started.stream.first;
      final response = chat();
      final cutOff = expectLater(response, throwsA(isA<Exception>()));
      await started;

      await server.setAllowNetwork(true, confirmRestart: (_) async => true);

      await cutOff;
      final shown = server.monitor.finished.single;
      expect(shown.phase, ServerRequestPhase.cancelled);
      expect(shown.reason, 'Server stopped');
      expect(server.monitor.active, isEmpty);
      expect(server.monitor.captureContent, isFalse);
      expect(server.allowNetwork.value, isTrue);
      expect(server.isRunning.value, isTrue);
      expect(await status('/v1/models'), 401);
      expect(await status('/v1/models', key: server.apiKey.value), 200);
    });

    test('an idle server rebinds both ways without asking', () async {
      expect(await status('/health'), 200);
      Future<bool> never(int _) async => fail('must not ask while idle');

      await server.setAllowNetwork(true, confirmRestart: never);
      expect(server.isRunning.value, isTrue);
      expect(net.requested.last.$1, InternetAddress.anyIPv4);
      expect(await status('/v1/models'), 401);
      expect(await status('/v1/models', key: server.apiKey.value), 200);

      await server.setAllowNetwork(false, confirmRestart: never);
      expect(server.isRunning.value, isTrue);
      expect(net.requested.last.$1, InternetAddress.loopbackIPv4);
      expect(await status('/v1/models'), 200);
    });

    test('a finished request no longer blocks switching', () async {
      final started = inference.started.stream.first;
      final response = chat();
      await started;
      inference.answer.complete('done');
      await (await response).drain<void>();

      await server.setAllowNetwork(true);
      expect(server.allowNetwork.value, isTrue);
    });

    test('stopping asks only while requests run and can be declined',
        () async {
      final started = inference.started.stream.first;
      final response = chat();
      await started;
      final asked = <int>[];
      final answer = Completer<bool>();
      Future<bool> confirm(int active) {
        asked.add(active);
        return answer.future;
      }

      final first = server.toggleServer(false, confirmStop: confirm);
      await server.toggleServer(false, confirmStop: confirm);
      expect(asked, [1], reason: 'one question at a time');
      answer.complete(false);
      await first;
      expect(server.isRunning.value, isTrue);

      inference.answer.complete('finished');
      final body = await (await response).transform(utf8.decoder).join();
      expect(body, contains('finished'));

      await server.toggleServer(false,
          confirmStop: (_) async => fail('must not ask while idle'));
      expect(server.isRunning.value, isFalse);
    });

    test('a confirmed stop cuts off the running request', () async {
      final started = inference.started.stream.first;
      final cutOff = expectLater(chat(), throwsA(isA<Exception>()));
      await started;
      await server.toggleServer(false, confirmStop: (_) async => true);
      await cutOff;
      expect(server.isRunning.value, isFalse);
      expect(server.monitor.finished.single.reason, 'Server stopped');
    });

    test('a stopped server switches without starting', () async {
      await server.stopServer();
      await server.setAllowNetwork(true);
      expect(server.allowNetwork.value, isTrue);
      expect(server.isRunning.value, isFalse);
      expect(net.requested, hasLength(1));
    });
  });

  testWidgets('the warning names the requests and cancels by default',
      (tester) async {
    Get.put(HiveService());
    Get.put<InferenceService>(_SlowInference());
    late _ViewController controller;
    await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('server_view');
      Hive.init(dir.path);
      await Get.find<HiveService>().init();
      addTearDown(() => tester.runAsync(() async {
            await Hive.close();
            await dir.delete(recursive: true);
          }));
    });
    addTearDown(Get.reset);
    controller = _ViewController();
    Get.put<ServerController>(controller);
    await tester.pumpWidget(const GetMaterialApp(home: ServerView()));
    // The switch sits below the live activity section.
    await tester.scrollUntilVisible(find.text('Allow network access'), 200,
        scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();

    Future<void> answer(Future<void> Function() act) async {
      await tester.tap(find.text('Allow network access'));
      await tester.pumpAndSettle();
      expect(find.textContaining('2 running requests'), findsOneWidget);
      await act();
      await tester.pumpAndSettle();
    }

    await answer(() => tester.tap(find.text('Cancel')));
    await answer(() => tester.tapAt(const Offset(5, 5)));
    await answer(() => tester.tap(find.text('Restart anyway')));
    expect(controller.decisions, [false, false, true]);

    controller.decisions.clear();
    controller.isRunning.value = true;
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Stop server'), -200,
        scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    for (final choice in ['Cancel', 'Stop anyway']) {
      await tester.tap(find.text('Stop server'));
      await tester.pumpAndSettle();
      expect(find.textContaining('cuts off 1 running request.'),
          findsOneWidget);
      await tester.tap(find.text(choice));
      await tester.pumpAndSettle();
    }
    expect(controller.decisions, [false, true]);
  });
}
