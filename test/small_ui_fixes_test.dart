import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:privatelm/controllers/cloud_model_controller.dart';
import 'package:privatelm/controllers/model_controller.dart';
import 'package:privatelm/controllers/settings_controller.dart';
import 'package:privatelm/core/ui.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/views/model_view.dart';
import 'package:privatelm/widgets/send_shortcut.dart';

void main() {
  testWidgets('tab labels shrink instead of being cut off', (tester) async {
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(1.5)),
        child: Scaffold(
          body: AppSegmented<int>(
            items: const [(0, 'My models'), (1, 'Browse'), (2, 'Cloud')],
            selected: 0,
            onChanged: (_) {},
          ),
        ),
      ),
    ));
    expect(tester.takeException(), isNull);
    final label = tester.getRect(find.text('My models'));
    expect(label.width, lessThanOrEqualTo(320 / 3));
    expect(label.height, lessThan(30), reason: 'one line, not two');
  });

  testWidgets('Ctrl/Cmd+Enter sends, plain Enter does not', (tester) async {
    var sent = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SendShortcut(
            onSend: () => sent++, child: const TextField(maxLines: 5)),
      ),
    ));
    await tester.enterText(find.byType(TextField), 'draft');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(sent, 0);
    for (final modifier in [
      LogicalKeyboardKey.controlLeft,
      LogicalKeyboardKey.metaLeft,
    ]) {
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(modifier);
    }
    expect(sent, 2);
  });

  testWidgets('pull to refresh reloads the active cloud provider',
      (tester) async {
    late _Cloud cloud;
    await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('small_ui_fixes');
      Hive.init(dir.path);
      Get.put(await HiveService().init());
      addTearDown(() => tester.runAsync(() async {
            await Hive.close();
            await dir.delete(recursive: true);
          }));
    });
    addTearDown(Get.reset);
    Get.put(SettingsController());
    cloud = _Cloud();
    Get.put<CloudModelController>(cloud);
    final models = _Models();
    Get.put<ModelController>(models);
    await tester.pumpWidget(const GetMaterialApp(home: ModelView()));
    await tester.pump();

    Future<void> pull() async {
      await tester.fling(find.byType(ListView).first, const Offset(0, 400), 1000);
      await tester.pumpAndSettle();
    }

    await pull();
    expect(cloud.refreshed, [cloud.activeProvider]);
    expect(models.refreshes, 0);
  });
}

class _Cloud extends CloudModelController {
  final refreshed = <String>[];

  @override
  // ignore: must_call_super
  void onInit() {}

  @override
  Future<void> refreshModels(String provider) async => refreshed.add(provider);
}

class _Models extends GetxController implements ModelController {
  int refreshes = 0;
  @override
  final modelScope = 'online'.obs;
  @override
  final isImporting = false.obs;
  @override
  Future<void> refreshDownloaded() async => refreshes++;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
