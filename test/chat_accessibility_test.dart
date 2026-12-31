import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:privatelm/controllers/chat_controller.dart';
import 'package:privatelm/controllers/home_controller.dart';
import 'package:privatelm/controllers/model_controller.dart';
import 'package:privatelm/controllers/settings_controller.dart';
import 'package:privatelm/services/agent_mesh_service.dart';
import 'package:privatelm/services/app_log_service.dart';
import 'package:privatelm/services/cluster_service.dart';
import 'package:privatelm/services/download_service.dart';
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/local_image_service.dart';
import 'package:privatelm/services/workspace_service.dart';
import 'package:privatelm/views/chat_view.dart';
import 'package:privatelm/widgets/markdown_blocks.dart';

// The real screen on services that never start: no model, no network.
void main() {
  _wheelTest();
  testWidgets('chat buttons have a name for screen readers', (tester) async {
    await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('chat_a11y');
      Hive.init(dir.path);
      Get.put(await HiveService().init());
      addTearDown(() => tester.runAsync(() async {
            await Hive.close();
            await dir.delete(recursive: true);
          }));
    });
    addTearDown(Get.reset);
    Get.put(AppLogService());
    Get.put(WorkspaceService());
    Get.put<AgentMeshService>(_Mesh());
    final settings = Get.put(SettingsController());
    Get.put<InferenceService>(_Inference());
    Get.put<ClusterService>(_Cluster());
    Get.put<DownloadService>(_Download());
    Get.put<LocalImageService>(_Images());
    Get.put<ModelController>(_Models());
    Get.put(HomeController());
    final chat = Get.put(ChatController());
    settings.inferenceMode.value = 'cloud';

    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(const GetMaterialApp(home: ChatView()));
    await tester.pump();
    expect(find.byTooltip('Chats'), findsOneWidget);
    expect(find.bySemanticsLabel('Dictate message'), findsOneWidget);
    chat.inputText.value = 'draft';
    await tester.pump();
    expect(find.bySemanticsLabel('Send message'), findsOneWidget);
    expect(find.bySemanticsLabel('Add attachment'), findsOneWidget);

    // Tab reaches the attachment button, Enter opens it.
    bool focused() {
      final icon = find.byIcon(Icons.add_rounded).evaluate().single;
      return Focus.of(icon).hasPrimaryFocus;
    }

    for (var i = 0; i < 20 && !focused(); i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    expect(focused(), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('Photos'), findsOneWidget);
    semantics.dispose();
  });
}

// Reading back while an answer streams, with a mouse wheel or keys.
void _wheelTest() {
  testWidgets('scrolling up stops following, the end resumes it',
      (tester) async {
    await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('chat_a11y');
      Hive.init(dir.path);
      Get.put<HiveService>(await _Store().init());
      addTearDown(() => tester.runAsync(() async {
            await Hive.close();
            await dir.delete(recursive: true);
          }));
    });
    addTearDown(Get.reset);
    Get.put(AppLogService());
    Get.put(WorkspaceService());
    Get.put<AgentMeshService>(_Mesh());
    final settings = Get.put(SettingsController());
    final inference = Get.put<InferenceService>(_Inference()) as _Inference;
    Get.put<ClusterService>(_Cluster());
    Get.put<DownloadService>(_Download());
    Get.put<LocalImageService>(_Images());
    Get.put<ModelController>(_Models());
    Get.put(HomeController());
    final chat = Get.put(ChatController());
    settings.inferenceMode.value = 'local';

    tester.view.physicalSize = const Size(1600, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    chat.createNewChat();
    await tester.pumpWidget(const GetMaterialApp(home: ChatView()));
    chat.textController.text = 'q';
    unawaited(chat.sendMessage());
    await tester.pump(const Duration(milliseconds: 100));
    Future<void> token(String text) async {
      inference.onToken!(text);
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
    }

    for (var i = 0; i < 40; i++) {
      await token('line $i\n\n');
    }
    final position = chat.scrollController.position;
    expect(position.maxScrollExtent - position.pixels, lessThan(10));
    // Wide windows: full-width list, narrow text.
    expect(tester.getSize(find.byType(ListView)).width, 1600);
    expect(tester.getSize(find.byType(MarkdownBlocks).last).width,
        lessThan(820));

    final mouse = TestPointer(1, PointerDeviceKind.mouse)
      ..hover(tester.getCenter(find.byType(ListView)));
    await tester.sendEventToBinding(mouse.scroll(const Offset(0, -53)));
    await tester.pump();
    final read = position.pixels;
    await token('more\n\n');
    expect(position.pixels, read);

    await tester.sendEventToBinding(mouse.scroll(const Offset(0, 5000)));
    await token('more\n\nand more\n\n');
    expect(position.maxScrollExtent - position.pixels, lessThan(10));

    chat.stopGenerating();
    await tester.pump(const Duration(seconds: 1));

    // Small screen, large text: the model sheet scrolls instead of overflowing.
    tester.view.physicalSize = const Size(360, 400);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pump();
    await tester.tap(find.byIcon(Icons.expand_more_rounded));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.ensureVisible(find.text('Switch model'));
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('Switch model'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Switch model'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}

// Real Hive writes never finish in a widget test's fake time.
class _Store extends HiveService {
  @override
  Future<void> setSetting(String key, dynamic value) async {}
  @override
  Future<void> saveSession(String id, Map<String, dynamic> data) async {}
  @override
  Future<void> saveMessage(String id, Map<String, dynamic> data) async {}
}

class _Mesh extends AgentMeshService {
  @override
  // ignore: must_call_super
  void onInit() {}
}

class _Inference extends InferenceService {
  void Function(String token)? onToken;

  @override
  Future<String> generate({
    required String prompt,
    String? systemPrompt,
    List<Map<String, String>>? conversationHistory,
    String source = 'chat',
    String? conversationId,
    String? imagePath,
    String? audioPath,
    int? maxTokens,
    double? temperature,
    List<String> stopSequences = const [],
    void Function(String token)? onToken,
    GenerationHandle? handle,
    Map<String, dynamic>? jsonSchema,
  }) {
    this.onToken = onToken;
    final done = Completer<String>();
    handle!.onCancel(() => done.complete(''));
    return done.future;
  }

  @override
  // ignore: must_call_super
  void onInit() {}
}

class _Cluster extends ClusterService {
  @override
  // ignore: must_call_super
  void onInit() {}
}

class _Download extends DownloadService {
  @override
  // ignore: must_call_super
  void onInit() {}
}

class _Images extends LocalImageService {
  @override
  // ignore: must_call_super
  void onInit() {}
}

class _Models extends ModelController {
  @override
  // ignore: must_call_super
  void onInit() {}
}
