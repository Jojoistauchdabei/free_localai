import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
// ignore: implementation_imports
import 'package:google_fonts/src/google_fonts_base.dart' as google_fonts;
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/controllers/chat_controller.dart';
import 'package:privatelm/controllers/home_controller.dart';
import 'package:privatelm/controllers/server_controller.dart';
import 'package:privatelm/controllers/model_controller.dart';
import 'package:privatelm/controllers/settings_controller.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/services/device_info_service.dart';
import 'package:privatelm/services/download_service.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/local_image_service.dart';
import 'package:privatelm/services/runtimes/engines/tarkh_engine.dart';
import 'package:privatelm/services/runtimes/runtime_engine.dart';
import 'package:privatelm/services/tarkh_local_engine_service.dart';
import 'package:privatelm/services/t3_agent_service.dart';
import 'package:privatelm/services/workspace_service.dart';
import 'package:privatelm/views/home_view.dart';
import 'package:privatelm/views/model_view.dart';

class _OfflineAgent extends GetxService implements T3AgentService {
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
  T? getSetting<T>(String key, {T? defaultValue}) =>
      key == AppConstants.keyTarkhServerUrl
          ? 'https://fixture.invalid' as T
          : defaultValue;
  @override
  Future<void> setSetting(String key, dynamic value) async {
    if (failModeWrite &&
        key == AppConstants.keyInferenceMode &&
        (failModeValue == null || failModeValue == value)) {
      throw const FileSystemException('Synthetic storage failure');
    }
  }

  bool failModeWrite = false;
  String? failModeValue;
}

class _Downloads extends DownloadService {
  _Downloads(this.path);
  final String path;
  @override
  Future<String> get modelsDir async => path;
}

class _Probe extends TarkhEngine {
  var readiness = Completer<RuntimeAvailability>();
  List<String> ids = ['local-alias'];
  @override
  Future<RuntimeAvailability> checkAvailability() => readiness.future;
  @override
  Future<List<String>> models({String? endpoint, String? credential}) async =>
      ids;
}

class _Models extends ModelController {
  _Models(this.probe);
  final _Probe probe;
  @override
  TarkhEngine tarkhProbe(String url, String key) => probe;
}

class _Engine extends TarkhLocalEngineService {
  bool started = false;
  var result = Completer<int?>();
  final probe = _Probe();
  /// Stops since the last start; cleanup before a start does not count.
  int stops = 0;
  @override
  Future<int?> start({
    required String modelPath,
    String? plePath,
    String? draftPath,
    int preferredPort = 8080,
    int? threads,
  }) {
    started = true;
    stops = 0; // count only what happens after the start
    stops = 0;
    return result.future;
  }

  /// Like the real service: a load in progress ends with an error.
  bool stopEndsStart = false;

  @override
  Future<void> stop() async {
    stops++;
    if (stopEndsStart && started && !result.isCompleted) {
      result.completeError(StateError('Load cancelled'));
    }
  }
}

Future<_Engine> _openModels(WidgetTester tester, List<String> files,
    {bool fromHome = false}) async {
  final engine = _Engine();
  final dir = Directory.systemTemp.createTempSync('tarkh_ui');
  addTearDown(() => dir.deleteSync(recursive: true));
  for (final name in files) {
    File('${dir.path}/$name').writeAsStringSync('fixture');
  }
  Get.put<HiveService>(_Hive());
  Get.put(SettingsController());
  Get.put<DownloadService>(_Downloads(dir.path));
  Get.put(InferenceService());
  Get.put(LocalImageService());
  Get.put<TarkhLocalEngineService>(engine);
  final home = Get.put(HomeController());
  final models = Get.put<ModelController>(_Models(engine.probe));
  addTearDown(() {
    Get.reset();
    TarkhEngine.localServerUrl.value = '';
    TarkhEngine.localModelId.value = '';
    TarkhEngine.loadedModelName.value = '';
  });
  await _pumpUntil(tester, () => models.localFilter.value.isNotEmpty);
  if (fromHome) {
    Get.put<T3AgentService>(_OfflineAgent());
    Get.put(DeviceInfoService());
    Get.put(WorkspaceService());
    Get.put(ChatController());
    Get.put(ServerController());
    await tester.pumpWidget(const GetMaterialApp(home: HomeView()));
    await tester.tap(find.text('Models'));
    await tester.pumpAndSettle();
  } else {
    home.changeTab(1);
    await tester.pumpWidget(const GetMaterialApp(home: ModelView()));
  }
  await tester.pump();
  engine.stops = 0;
  return engine;
}

// Let real fixture file I/O complete between simulated frames.
Future<void> _pumpUntil(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 100 && !ready(); i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(ready(), isTrue);
}

Future<void> _dismissToast(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 10));
  await tester.pumpAndSettle();
}

void main() {
  // The app downloads its fonts at runtime; tests fall back to the test font.
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    google_fonts.assetManifest = _FontManifest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler('flutter/assets', (message) async {
      final name = const StringCodec().decodeMessage(message);
      if (name == 'AssetManifest.bin') {
        return const StandardMessageCodec().encodeMessage({});
      }
      if (name == 'assets/icons/appicon.png') {
        return ByteData.sublistView(File(name!).readAsBytesSync());
      }
      return ByteData(1);
    });
  });

  testWidgets(
      'cancelling while waiting discards late readiness and allows retry',
      (tester) async {
    final engine = await _openModels(tester, ['Tiny.tarkh'], fromHome: true);
    await tester.tap(find.text('Load'));
    await _pumpUntil(tester, () => engine.started);
    engine.result.complete(8081);
    await tester.pump();
    expect(find.text('Waiting for Tarkh to be ready…'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(engine.stops, 1);
    expect(find.text('Load'), findsOneWidget);

    final stale = engine.probe.readiness;
    engine.probe.readiness = Completer<RuntimeAvailability>();
    engine.result = Completer<int?>();
    engine.started = false;
    await tester.tap(find.text('Load'));
    await _pumpUntil(tester, () => engine.started);
    engine.result.complete(8082);
    stale.complete(const RuntimeAvailability.available());
    await tester.pump();
    expect(TarkhEngine.localServerUrl.value, isEmpty);
    engine.probe.readiness.complete(const RuntimeAvailability.available());
    await tester.pumpAndSettle();
    expect(TarkhEngine.localServerUrl.value, 'http://127.0.0.1:8082');
    expect(TarkhEngine.loadedModelName.value, 'Tiny.tarkh');
    expect(TarkhEngine.localModelId.value, 'local-alias');
    expect(find.text('Loaded'), findsOneWidget);
    await tester.tap(find.text('Use in chat'));
    await tester.pump();
    expect(Get.find<SettingsController>().inferenceMode.value, 'tarkh');
    expect(Get.find<HomeController>().currentTab.value, 0);
    expect(find.text('Tarkh · On-device'), findsWidgets);
    await _dismissToast(tester);
  });

  testWidgets('exact filename wins over a different format with the same stem',
      (tester) async {
    final engine = await _openModels(tester, ['Tiny.tarkh']);
    await tester.tap(find.text('Load'));
    await _pumpUntil(tester, () => engine.started);
    engine.probe.ids = ['Tiny.gguf', 'Tiny.tarkh'];
    engine.result.complete(8081);
    engine.probe.readiness.complete(const RuntimeAvailability.available());
    await tester.pumpAndSettle();
    expect(TarkhEngine.localModelId.value, 'Tiny.tarkh');
    await _dismissToast(tester);
  });

  testWidgets('GGUF via Tarkh recovers when the selected model is ambiguous',
      (tester) async {
    final engine = await _openModels(tester, ['Tiny.gguf']);
    await tester.tap(find.text('Load'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Tarkh'));
    await _pumpUntil(tester, () => engine.started);
    engine.probe.ids = ['a/Tiny', 'b/Tiny'];
    engine.result.complete(8081);
    engine.probe.readiness.complete(const RuntimeAvailability.available());
    await tester.pumpAndSettle();
    expect(find.textContaining('could not identify Tiny.gguf'), findsOneWidget);
    expect(engine.stops, 1);
    expect(TarkhEngine.loadedModelName.value, isEmpty);
    expect(find.text('Load'), findsOneWidget);
    await _dismissToast(tester);
  });

  testWidgets('unload leaves Tarkh mode after a local session', (tester) async {
    final engine = await _openModels(tester, ['Tiny.tarkh']);
    final settings = Get.find<SettingsController>();
    settings.inferenceMode.value = 'tarkh';
    TarkhEngine.localServerUrl.value = 'http://127.0.0.1:8081';
    TarkhEngine.loadedModelName.value = 'Tiny.tarkh';
    await tester.pump();
    await tester.tap(find.text('Unload'));
    await tester.pumpAndSettle();
    expect(engine.stops, 1);
    expect(settings.inferenceMode.value, 'local');
    expect(TarkhEngine.loadedModelName.value, isEmpty);
    expect(find.text('Load'), findsOneWidget);
  });

  testWidgets('dismissing the server key prompt restores Load without an error',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      final engine = await _openModels(tester, ['Tiny.tarkh']);
      engine.probe.readiness
          .complete(const RuntimeAvailability.unavailable('HTTP 401'));
      await tester.tap(find.text('Load'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.descendant(
          of: find.byType(AlertDialog), matching: find.text('Cancel')));
      await tester.pumpAndSettle();
      expect(find.text('Load'), findsOneWidget);
      expect(find.textContaining('HTTP 401'), findsNothing);
      expect(engine.started, isFalse);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('an empty file leaves the current model in place',
      (tester) async {
    final engine = await _openModels(tester, ['Tiny.tarkh']);
    final path = await Get.find<DownloadService>().modelPath('Tiny.tarkh');
    File(path).writeAsBytesSync([]);
    TarkhEngine.localServerUrl.value = 'http://127.0.0.1:8081';
    TarkhEngine.loadedModelName.value = 'Previous.tarkh';
    await tester.tap(find.text('Load'));
    await tester.pump();
    await _pumpUntil(tester,
        () => engine.started || !Get.find<ModelController>().isLoadingTarkh);
    expect(engine.started, isFalse);
    expect(engine.stops, 0);
    expect(TarkhEngine.loadedModelName.value, 'Previous.tarkh');
    await tester.pumpAndSettle();
    await _dismissToast(tester);
  });

  testWidgets(
      'failed activation restores chat mode and stops the temporary engine',
      (tester) async {
    final engine = await _openModels(tester, ['Tiny.tarkh']);
    (Get.find<HiveService>() as _Hive).failModeWrite = true;
    await tester.tap(find.text('Load'));
    await _pumpUntil(tester, () => engine.started);
    engine.result.complete(8081);
    engine.probe.readiness.complete(const RuntimeAvailability.available());
    await tester.pumpAndSettle();
    expect(engine.stops, 1);
    expect(Get.find<SettingsController>().inferenceMode.value, 'local');
    expect(TarkhEngine.localServerUrl.value, isEmpty);
    expect(find.text('Load'), findsOneWidget);
    await _dismissToast(tester);
  });

  testWidgets('a local generation blocks a Tarkh switch', (tester) async {
    final engine = await _openModels(tester, ['Tiny.tarkh']);
    final inference = Get.find<InferenceService>();
    inference.isModelLoaded.value = true;
    inference.loadedModelName.value = 'Busy.gguf';
    inference.isGenerating.value = true;
    await tester.pump();
    await tester.tap(find.text('Load'));
    await _pumpUntil(tester,
        () => find.textContaining('Wait for generation').evaluate().isNotEmpty);
    expect(engine.started, isFalse);
    expect(inference.loadedModelName.value, 'Busy.gguf');
    await tester.pumpAndSettle();
    await _dismissToast(tester);
  });

  testWidgets('a failed Tarkh start offers a retry without switching modes',
      (tester) async {
    final engine = await _openModels(tester, ['Tiny.tarkh']);
    await tester.tap(find.text('Load'));
    await _pumpUntil(tester, () => engine.started);
    engine.lastError.value = 'Synthetic startup failure';
    engine.result.complete(null);
    await tester.pumpAndSettle();
    expect(find.textContaining('Synthetic startup failure'), findsOneWidget);
    expect(find.text('Load'), findsOneWidget);
    expect(Get.find<SettingsController>().inferenceMode.value, 'local');
    expect(Get.find<ModelController>().loadingTarkhModelName.value, isEmpty);
    await _dismissToast(tester);
  });

  testWidgets('cancelling the GGUF switch preserves the active Tarkh model',
      (tester) async {
    final engine = await _openModels(tester, ['Tiny.gguf']);
    TarkhEngine.localServerUrl.value = 'http://127.0.0.1:8081';
    TarkhEngine.localModelId.value = 'alias';
    TarkhEngine.loadedModelName.value = 'Previous.tarkh';
    await tester.pump();
    await tester.tap(find.text('Load'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('llama.cpp'));
    await _pumpUntil(tester, () => find.text('Cancel').evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(engine.stops, 0);
    expect(TarkhEngine.loadedModelName.value, 'Previous.tarkh');
  });

  testWidgets('My models lists main files and hides companions',
      (tester) async {
    await _openModels(
        tester, ['Example.tarkh', 'Tiny.TARKH', 'qwen4_ple.tarkh']);
    expect(Get.find<ModelController>().downloadedFiles,
        unorderedEquals(['Example.tarkh', 'Tiny.TARKH']));
    expect(find.text('Load'), findsNWidgets(2));
  });

  testWidgets('unload still stops the engine when saving chat mode fails',
      (tester) async {
    final engine = await _openModels(tester, ['Tiny.tarkh']);
    final settings = Get.find<SettingsController>();
    settings.inferenceMode.value = 'tarkh';
    TarkhEngine.localServerUrl.value = 'http://127.0.0.1:8081';
    TarkhEngine.loadedModelName.value = 'Tiny.tarkh';
    (Get.find<HiveService>() as _Hive)
      ..failModeWrite = true
      ..failModeValue = 'local';
    await tester.pump();
    await tester.tap(find.text('Unload'));
    await tester.pumpAndSettle();
    // Drain the test font-change notification queued outside fake time.
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    expect(engine.stops, 1);
    expect(settings.inferenceMode.value, 'local');
    expect(TarkhEngine.localServerUrl.value, isEmpty);
    expect(TarkhEngine.loadedModelName.value, isEmpty);
    expect(find.text('Load'), findsOneWidget);
  });

  testWidgets('cancelling on Linux ends a load that is still starting',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    TarkhLocalEngineService.debugBinary = Platform.resolvedExecutable;
    try {
      final engine = await _openModels(tester, ['Tiny.tarkh'])
        ..stopEndsStart = true;
      await tester.tap(find.text('Load'));
      await _pumpUntil(tester, () => engine.started);
      expect(engine.stops, 0);
      // The start never returns by itself here.
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await tester.pumpAndSettle();
      expect(engine.stops, greaterThanOrEqualTo(1));
      expect(Get.find<ModelController>().isLoadingTarkh, isFalse);
      expect(find.text('Load'), findsOneWidget);
    } finally {
      debugDefaultTargetPlatformOverride = null;
      TarkhLocalEngineService.debugBinary = null;
    }
  });

  testWidgets('Load shows progress and allows cancelling a pending start',
      (tester) async {
    final engine = await _openModels(tester, ['Tiny.tarkh']);
    await tester.tap(find.text('Load'));
    await _pumpUntil(tester, () => engine.started);
    expect(Get.find<ModelController>().isLoadingTarkh, isTrue);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('Load'), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    expect(find.text('Cancelling…'), findsOneWidget);
    engine.result.complete(8081);
    await tester.pumpAndSettle();
    expect(engine.stops, 1);
    expect(TarkhEngine.localServerUrl.value, isEmpty);
    expect(find.text('Load'), findsOneWidget);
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
