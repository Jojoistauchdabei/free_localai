import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/controllers/agent_controller.dart';
import 'package:privatelm/controllers/settings_controller.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/core/theme.dart';
import 'package:privatelm/services/device_info_service.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/t3_agent_service.dart';
import 'package:privatelm/views/agent_view.dart';
import 'package:privatelm/views/settings_view.dart';

class _Hive extends HiveService {
  final values = <String, dynamic>{
    AppConstants.keyMaxTokens: 3000,
    AppConstants.keyContextSize: 100000,
  };
  @override
  T? getSetting<T>(String key, {T? defaultValue}) =>
      values[key] as T? ?? defaultValue;
  @override
  Future<void> setSetting(String key, dynamic value) async =>
      values[key] = value;
}

class _T3 extends GetxService implements T3AgentService {
  @override
  final settingsRevision = 0.obs;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Agent extends AgentController {
  @override
  void startShell() {}
  @override
  Future<void> stopShell() async {}
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

void main() {
  late _Hive hive;
  setUp(() {
    hive = Get.put<HiveService>(_Hive()) as _Hive;
    Get.put(SettingsController());
    Get.put(InferenceService());
    Get.put(DeviceInfoService());
    Get.put<T3AgentService>(_T3());
  });
  tearDown(Get.reset);

  Future<void> show(WidgetTester tester, Widget home) async {
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester
        .pumpWidget(GetMaterialApp(theme: AppTheme.lightTheme, home: home));
    await _settle(tester);
  }

  testWidgets('opening the model parameters keeps the saved values',
      (tester) async {
    await show(tester, const SettingsView());
    await tester.ensureVisible(find.text('Model parameters'));
    await tester.tap(find.text('Model parameters'));
    await _settle(tester);
    expect(find.text('3000'), findsOneWidget);
    expect(find.text('100000'), findsOneWidget);
    expect(hive.values[AppConstants.keyMaxTokens], 3000);
    expect(hive.values[AppConstants.keyContextSize], 100000);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 30));
  });

  testWidgets('the web address bar says why nothing opened', (tester) async {
    final agent = Get.put<AgentController>(_Agent());
    agent.setMode(2);
    await show(tester, const Scaffold(body: AgentView()));
    await tester.enterText(find.byType(TextField).hitTestable(), 'nonsense');
    await tester.tap(find.text('Open'));
    await _settle(tester);
    expect(find.text('Not shown in the app'), findsOneWidget);
    expect(find.textContaining('"nonsense" is neither'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 30));
  });
}
