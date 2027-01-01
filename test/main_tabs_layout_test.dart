import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:google_fonts/google_fonts.dart';
// ignore: implementation_imports
import 'package:google_fonts/src/google_fonts_base.dart' as google_fonts;
import 'package:privatelm/controllers/agent_controller.dart';
import 'package:privatelm/controllers/chat_controller.dart';
import 'package:privatelm/controllers/cloud_model_controller.dart';
import 'package:privatelm/controllers/home_controller.dart';
import 'package:privatelm/controllers/model_controller.dart';
import 'package:privatelm/controllers/server_controller.dart';
import 'package:privatelm/controllers/settings_controller.dart';
import 'package:privatelm/core/theme.dart';
import 'package:privatelm/core/ui.dart';
import 'package:privatelm/services/device_info_service.dart';
import 'package:privatelm/services/download_service.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/local_image_service.dart';
import 'package:privatelm/services/model_finder.dart';
import 'package:privatelm/services/t3_agent_service.dart';
import 'package:privatelm/services/workspace_service.dart';
import 'package:privatelm/views/home_view.dart';

const _longName =
    'Qwen3-Coder-Next-80B-A3B-Instruct-Abliterated-Uncensored-Long-Q4_K_M.gguf';

class _T3 extends GetxService implements T3AgentService {
  @override
  final settingsRevision = 0.obs;
  @override
  final approvals = <T3ApprovalRequest>[].obs;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Hive extends HiveService {
  @override
  List<Map<dynamic, dynamic>> getAllSessions() => const [];
  @override
  List<Map<dynamic, dynamic>> getAllWorkspaces() => const [];
  @override
  T? getSetting<T>(String key, {T? defaultValue}) => defaultValue;
  @override
  Future<void> setSetting(String key, dynamic value) async {}
}

class _Agent extends AgentController {
  @override
  void startShell() {}
  @override
  Future<void> stopShell() async {}
}

class _Cloud extends CloudModelController {
  var gate = Completer<void>();
  @override
  bool canSelectModel(String provider) => true;
  @override
  Future<void> refreshModels(String provider) => gate.future;
}

class _Downloads extends DownloadService {
  _Downloads(this.path);
  final String path;
  @override
  Future<String> get modelsDir async => path;
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

Future<void> _open(WidgetTester tester, Size size,
    {double textScale = 1, bool dark = false}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final dir = Directory.systemTemp.createTempSync('main_tabs');
  addTearDown(() => dir.deleteSync(recursive: true));
  for (final name in ['Tiny.gguf', _longName]) {
    File('${dir.path}/$name').writeAsStringSync('x');
  }
  Get.put<HiveService>(_Hive());
  Get.put(SettingsController());
  Get.put<CloudModelController>(_Cloud());
  Get.put<DownloadService>(_Downloads(dir.path));
  Get.put(InferenceService());
  Get.put(LocalImageService());
  Get.put(HomeController());
  final models = Get.put(ModelController());
  Get.put<T3AgentService>(_T3());
  Get.put(DeviceInfoService());
  Get.put(WorkspaceService());
  Get.put(ChatController());
  Get.put(ServerController());
  Get.put<AgentController>(_Agent());
  addTearDown(Get.reset);
  bool ready() => {'Tiny.gguf', _longName}.every(
      (name) => models.availableModels.any((m) => m.filename == name));
  for (var i = 0; i < 100 && !ready(); i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  await tester.pumpWidget(RepaintBoundary(
    child: GetMaterialApp(
      debugShowCheckedModeBanner: false,
      theme: dark ? AppTheme.darkTheme : AppTheme.lightTheme,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: const HomeView(),
    ),
  ));
  await _settle(tester);
}

/// Lets toasts and timers of the closed app run out.
Future<void> _close(WidgetTester tester) async {
  // The engine reports fonts loaded by the first test a moment later, which
  // would leave a frame pending after its end.
  await tester.runAsync(() async {
    await GoogleFonts.pendingFonts();
    await Future<void>.delayed(const Duration(milliseconds: 100));
  });
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 30));
}

Future<void> _ctrl(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await _settle(tester);
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    google_fonts.assetManifest = _FontManifest();
    // Real glyph widths: the test font is far too wide for layout checks.
    final fonts =
        '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts';
    final font = File('$fonts/Roboto-Regular.ttf').readAsBytesSync();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler('flutter/assets', (message) async {
      final name = const StringCodec().decodeMessage(message) ?? '';
      if (name == 'AssetManifest.bin') {
        return const StandardMessageCodec().encodeMessage({});
      }
      if (name == 'assets/icons/appicon.png') {
        return ByteData.sublistView(File(name).readAsBytesSync());
      }
      return ByteData.sublistView(font);
    });
  });

  for (final (size, scale) in [
    (const Size(360, 740), 1.0),
    (const Size(360, 740), 1.3),
    (const Size(360, 740), 2.0),
    (const Size(740, 360), 1.0),
    (const Size(1920, 1080), 1.0),
  ]) {
    testWidgets('Models and Server fit at $size, text x$scale', (tester) async {
      await _open(tester, size, textScale: scale);
      final inference = Get.find<InferenceService>();
      inference.isModelLoaded.value = true;
      inference.loadedModelName.value = _longName;
      final home = Get.find<HomeController>()..changeTab(1);
      final models = Get.find<ModelController>();
      for (final scope in ['local', 'browse', 'online']) {
        models.modelScope.value = scope;
        await _settle(tester);
        expect(tester.takeException(), isNull, reason: scope);
      }
      home.changeTab(2);
      final server = Get.find<ServerController>();
      server.localUrl.value = 'http://192.168.178.123:8080';
      server.isRunning.value = true;
      await _settle(tester);
      for (var i = 0; i < 4; i++) {
        await tester.drag(find.byType(ListView).hitTestable().first,
            Offset(0, -size.height * 0.6));
        await _settle(tester);
      }
      expect(tester.takeException(), isNull, reason: 'server');
      server.isRunning.value = false;
      await _close(tester);
    });
  }

  testWidgets('wide windows centre the page and the tabs', (tester) async {
    await _open(tester, const Size(1920, 1080));
    Get.find<HomeController>().changeTab(1);
    await _settle(tester);
    final field = tester.getRect(find.byType(TextField).hitTestable());
    expect(field.center.dx, closeTo(960, 1));
    expect(field.width, lessThanOrEqualTo(1240));
    // Labels differ per platform; the outer tabs stay near the middle.
    expect(tester.getCenter(find.text('Chat').hitTestable().last).dx,
        greaterThan(500));
    // Two columns: both downloaded models start on the same line.
    expect(tester.getTopLeft(find.text('Tiny')).dy,
        closeTo(tester.getTopLeft(find.textContaining('Qwen3 Coder')).dy, 8));
    await _close(tester);
  });

  testWidgets('search finds models in My models and in every Browse type',
      (tester) async {
    await _open(tester, const Size(1280, 800));
    Get.find<HomeController>().changeTab(1);
    await _settle(tester);
    final field = find.byType(TextField).hitTestable();
    await tester.enterText(field, '  coder QWEN3 ');
    await _settle(tester);
    expect(find.textContaining('Qwen3 Coder'), findsOneWidget);
    expect(find.text('Tiny'), findsNothing);

    Get.find<ModelController>().modelScope.value = 'browse';
    await tester.enterText(field, 'cyberrealistic');
    await _settle(tester);
    expect(find.textContaining('CyberRealistic'), findsWidgets,
        reason: 'an image model, although the Chat type is selected');
    expect(find.text('Recommended'), findsNothing);
    await tester.enterText(field, 'no such model');
    await _settle(tester);
    expect(find.text('No matching models'), findsOneWidget);
    await tester.tap(find.byTooltip('Clear search'));
    await _settle(tester);
    expect(find.text('Recommended'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('models on other drives show their place and are only hidden',
      (tester) async {
    await _open(tester, const Size(360, 740));
    final models = Get.find<ModelController>();
    FoundModel at(String name, {bool available = true}) => FoundModel(
        name: name,
        path: '/mnt/nas/$name',
        size: 2 << 30,
        modified: DateTime(2026),
        location: 'NAS · Models',
        available: available);
    models.foundModels.assignAll({
      _longName: at(_longName, available: false),
      'Tiny.gguf': at('Tiny.gguf'),
    });
    Get.find<HomeController>().changeTab(1);
    await _settle(tester);
    expect(find.textContaining('Not available · '), findsOneWidget);
    expect(find.textContaining('NAS · Models'), findsWidgets);
    await tester.tap(find.text('Tiny'));
    await _settle(tester);
    expect(find.text('Delete model'), findsNothing);
    await tester.tap(find.text('Hide model'));
    await _settle(tester);
    expect(find.text('Hide model?'), findsOneWidget);
    expect(find.textContaining('stays where it is'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _close(tester);
  });

  testWidgets('Ctrl+number switches tabs, but not behind a sheet',
      (tester) async {
    await _open(tester, const Size(1280, 800));
    final home = Get.find<HomeController>();
    await _ctrl(tester, LogicalKeyboardKey.digit2);
    expect(home.currentTab.value, 1);
    await tester.tap(find.byType(TextField).hitTestable());
    await _ctrl(tester, LogicalKeyboardKey.digit3);
    expect(home.currentTab.value, 2);
    await _ctrl(tester, LogicalKeyboardKey.digit9);
    expect(home.currentTab.value, 2);
    unawaited(confirmSheet(tester.element(find.byType(HomeView)),
        title: 'Sure?', confirmLabel: 'Yes'));
    await _settle(tester);
    await _ctrl(tester, LogicalKeyboardKey.digit1);
    expect(home.currentTab.value, 2);
    await _close(tester);
  });

  testWidgets('a cloud provider opens its saved model list at once',
      (tester) async {
    await _open(tester, const Size(360, 740));
    final cloud = Get.find<CloudModelController>() as _Cloud;
    Get.find<ModelController>().modelScope.value = 'online';
    Get.find<HomeController>().changeTab(1);
    await _settle(tester);
    await tester.tap(find.text('OpenRouter').last);
    await _settle(tester);
    expect(find.text('Select OpenRouter model'), findsOneWidget);
    expect(find.text('anthropic/claude-3.5-sonnet'), findsOneWidget);

    cloud.errorByProvider['openrouter'] = 'offline';
    cloud.gate.complete();
    await _settle(tester);
    expect(find.text('anthropic/claude-3.5-sonnet'), findsOneWidget);
    await tester.tap(find.text('Update API key'));
    await _settle(tester);
    expect(find.text('Select OpenRouter model'), findsNothing);
    expect(find.text('OpenRouter API key'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _close(tester);
  });

  testWidgets('choices tell screen readers what is selected', (tester) async {
    final semantics = tester.ensureSemantics();
    const items = [(0, 'One'), (1, 'Two')];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Column(children: [
          AppSegmented<int>(items: items, selected: 0, onChanged: (_) {}),
          AppChips<int>(
              items: const [(0, 'Red'), (1, 'Blue')],
              selected: 1,
              onSelected: (_) {}),
          AppRow(title: 'Row', selected: true, onTap: () {}),
        ]),
      ),
    ));
    for (final (label, selected) in [
      ('One', true),
      ('Two', false),
      ('Red', false),
      ('Blue', true),
      ('Row', true),
    ]) {
      expect(
        tester.getSemantics(find.text(label)),
        isSemantics(label: label, isSelected: selected, hasTapAction: true),
        reason: label,
      );
    }
    semantics.dispose();
  });
}

class _FontManifest implements AssetManifest {
  @override
  List<String> listAssets() => [
        for (final weight in [
          'Thin', 'ExtraLight', 'Light', 'Regular', 'Medium', //
          'SemiBold', 'Bold', 'ExtraBold', 'Black',
        ])
          for (final family in ['Inter', 'FiraCode']) '$family-$weight.ttf',
      ];
  @override
  List<AssetMetadata>? getAssetVariants(String key) => null;
}
