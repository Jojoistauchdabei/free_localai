import 'dart:io';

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
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/local_image_service.dart';
import 'package:privatelm/services/workspace_service.dart';
import 'package:privatelm/views/chat_view.dart';

// The real screen on services that never start: no model, no network.
void main() {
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

class _Mesh extends AgentMeshService {
  @override
  // ignore: must_call_super
  void onInit() {}
}

class _Inference extends InferenceService {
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
