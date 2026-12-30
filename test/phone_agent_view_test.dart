import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/phone_agent/phone_agent.dart';
import 'package:privatelm/services/phone_agent/phone_agent_service.dart';
import 'package:privatelm/services/phone_agent/phone_planner.dart';
import 'package:privatelm/views/phone_agent_settings_view.dart';
import 'package:privatelm/views/phone_agent_view.dart';
import 'package:privatelm/views/phone_planner_view.dart';

class _MemoryHive extends HiveService {
  final values = <String, dynamic>{};
  @override
  T? getSetting<T>(String key, {T? defaultValue}) =>
      (values[key] ?? defaultValue) as T?;
  @override
  Future<void> setSetting(String key, dynamic value) async =>
      values[key] = value;
}

void main() {
  const channel = MethodChannel('privatelm/phone_agent');
  late PhoneAgentService service;
  late List<String> calls;
  var enabled = false;

  setUp(() {
    GoogleFonts.config.allowRuntimeFetching = false;
    calls = [];
    enabled = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return call.method == 'isEnabled' ? enabled : null;
    });
    Get.put<HiveService>(_MemoryHive());
    service = Get.put(PhoneAgentService());
  });
  tearDown(Get.reset);

  Future<void> show(WidgetTester tester, Widget view,
      {double scale = 1}) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(GetMaterialApp(
        home: MediaQuery(
            data: MediaQueryData(
                size: const Size(360, 740), textScaler: TextScaler.linear(scale)),
            child: view)));
    await tester.pump();
  }

  testWidgets('leads to the accessibility settings until control is on',
      (tester) async {
    await show(tester, const PhoneAgentView(draft: 'Turn on dark mode'));
    expect(find.text('Turn on screen control'), findsOneWidget);
    await tester.tap(find.text('Open settings'));
    expect(calls, contains('openAccessibilitySettings'));

    enabled = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(find.text('Turn on screen control'), findsNothing);
    expect(find.text('Turn on dark mode'), findsWidgets);
  });

  testWidgets('settings fit a small screen with large text', (tester) async {
    await show(tester, const PhoneAgentSettingsView(), scale: 1.6);
    expect(service.policy, PhonePolicy.sensitive);
    await tester.tap(find.text(PhonePolicy.everyStep.label));
    await tester.pump();
    expect(service.policy, PhonePolicy.everyStep);
    await tester.scrollUntilVisible(find.text('Control by Telegram'), 300,
        scrollable: find.byType(Scrollable).first);
    expect(service.telegramOn, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('planner adds, completes and deletes a task', (tester) async {
    await show(tester, const PhonePlannerView());
    await tester.tap(find.byTooltip('Add'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Buy milk');
    await tester.pump();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle(const Duration(milliseconds: 500));
    expect(find.text('Buy milk'), findsOneWidget);
    await tester.tap(find.byType(Checkbox));
    await tester.pump();
    expect(service.planner.of(PlannerKind.task).single.done, isTrue);
    await tester.tap(find.byTooltip('Delete "Buy milk"'));
    await tester.pump();
    expect(find.text('Nothing here yet.'), findsOneWidget);
  });
}
