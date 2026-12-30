import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
// ignore: implementation_imports
import 'package:google_fonts/src/google_fonts_base.dart' as google_fonts;
import 'package:privatelm/controllers/server_controller.dart';
import 'package:privatelm/services/engine_turn_status.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/localmaxxer_engine.dart';
import 'package:privatelm/views/server_view.dart';
import 'package:privatelm/widgets/engine_turn_panel.dart';

/// Synthetic counters and a mock clock only; no model is involved.
void main() {
  var now = Duration.zero;
  late EngineTurnStatus status;
  void after(int ms) => now += Duration(milliseconds: ms);

  setUp(() {
    now = Duration.zero;
    status = EngineTurnStatus(elapsed: () => now);
  });

  test('ignores impossible counters and late reports', () {
    status.progress(1, 2);
    expect(status.phase, EngineTurnPhase.idle);
    status.begin();
    for (final (read, total) in [
      (null, 9),
      (3, null),
      (-1, 9),
      (10, 9),
      ('1', 9)
    ]) {
      status.progress(read, total);
    }
    expect(status.phase, EngineTurnPhase.starting);
    expect(status.total, isNull);
    status.progress(4, 9);
    status.stopping();
    status.progress(5, 9);
    status.answering();
    expect(status.phase, EngineTurnPhase.stopping);
    expect(status.read, 5);
    after(70);
    status.end(stopped: true);
    after(1000);
    status
      ..progress(6, 9)
      ..answering()
      ..end();
    expect(status.phase, EngineTurnPhase.stopped);
    expect((status.read, status.answered), (5, false));
    expect(status.duration, const Duration(milliseconds: 70));
    status.begin();
    expect((status.read, status.total), (null, null), reason: 'a new turn');
  });

  test('follows the counters of the engine up to a stop and a reply', () async {
    // max_tokens 1: reads until cancelled. 2: answers. 3: fails.
    final child = await Process.start('python3', [
      '-I',
      '-c',
      r'''
import json, struct, sys
while header := sys.stdin.buffer.read(4):
    req = json.loads(sys.stdin.buffer.read(int.from_bytes(header, "little")))
    if req["type"] == "shutdown":
        break
    def send(kind, **kwargs):
        raw = json.dumps(dict(type=kind, id=req["id"], **kwargs)).encode()
        sys.stdout.buffer.write(struct.pack("<I", len(raw)) + raw)
        sys.stdout.buffer.flush()
    if req["type"] == "generate":
        send("gen_start", prompt_tokens=12610, prefilled_tokens=1)
        send("gen_progress", read=6000, total=12610)
        if req["max_tokens"] == 1:
            continue
        if req["max_tokens"] == 3:
            send("error", message="synthetic")
            continue
        send("tokens", text="O")
        send("tokens", text="K")
    send("done", stats=dict(context_used=9, tokens=0, ttft_ms=1, tok_s=0))
'''
    ]);
    final engine = LocalMaxxerEngine.fromProcess(
        child, 'deepseek-v4.1-flash', 262144,
        status: status);
    addTearDown(engine.close);
    final seen = <(EngineTurnPhase, int?, int?)>[];
    final reading = Completer<void>();
    status.addListener(() {
      seen.add((status.phase, status.read, status.total));
      if (status.read == 6000 && !reading.isCompleted) reading.complete();
    });
    Future<String> ask(int limit) => engine.generate([
          {'role': 'user', 'content': 'synthetic'}
        ], limit, null);

    final cancelled = ask(1);
    await reading.future;
    after(114500);
    await engine.stop();
    expect(await cancelled, isEmpty);
    expect(seen, [
      (EngineTurnPhase.starting, null, null),
      (EngineTurnPhase.reading, 1, 12610),
      (EngineTurnPhase.reading, 6000, 12610),
      (EngineTurnPhase.stopping, 6000, 12610),
      (EngineTurnPhase.stopped, 6000, 12610),
    ]);
    expect(status.duration, const Duration(milliseconds: 114500));

    seen.clear();
    expect(await ask(2), 'OK');
    expect(seen.map((s) => s.$1), [
      EngineTurnPhase.starting,
      EngineTurnPhase.reading,
      EngineTurnPhase.reading,
      EngineTurnPhase.answering,
      EngineTurnPhase.idle,
    ]);

    await expectLater(ask(3), throwsStateError);
    expect(status.phase, EngineTurnPhase.idle, reason: 'nothing gets stuck');
  }, skip: !Platform.isLinux, timeout: const Timeout(Duration(seconds: 10)));

  group('Server tab', () {
    // The app downloads its fonts at runtime; tests use the test font.
    setUpAll(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      google_fonts.assetManifest = _FontManifest();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler('flutter/assets', (_) async => ByteData(1));
    });
    tearDown(Get.reset);

    /// [panelOnly]: other rows of the tab overflow on narrow screens already.
    Future<void> show(WidgetTester tester,
        {Size size = const Size(800, 2400),
        double scale = 1,
        bool panelOnly = false}) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final original = EngineTurnStatus.current;
      EngineTurnStatus.current = status;
      addTearDown(() => EngineTurnStatus.current = original);
      Get.put<HiveService>(_Hive());
      Get.put<InferenceService>(_Inference());
      Get.put(ServerController()).isRunning.value = true;
      await tester.pumpWidget(GetMaterialApp(
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!),
        home: panelOnly
            ? Scaffold(
                body: ListView(children: [EngineTurnPanel(status: status)]))
            : const ServerView(),
      ));
      // Let the fake fonts finish loading, which schedules one more frame.
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }

    // The panel redraws the running time twice a second.
    Future<void> wait(WidgetTester tester, int ms) async {
      after(ms);
      await tester.pump(const Duration(milliseconds: 500));
    }

    Future<void> close(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    }

    testWidgets('shows counters while reading and where a stop hit',
        (tester) async {
      await show(tester);
      expect(find.textContaining('so far'), findsNothing);

      status.begin();
      await wait(tester, 3000);
      expect(find.text('Waiting for the engine'), findsOneWidget);
      expect(find.text('3.0 s so far'), findsOneWidget);

      status.progress(1, 12610);
      status.progress(6000, 12610);
      await wait(tester, 111500);
      expect(find.text('Processing prompt'), findsOneWidget);
      expect(
          find.text('6,000 of 12,610 prompt tokens read · 1 min 54 s so far'),
          findsOneWidget);
      expect(find.textContaining('%'), findsNothing);
      expect(find.textContaining(RegExp('remaining|left|ETA')), findsNothing);

      status.stopping();
      await tester.pump();
      expect(find.text('Stopping'), findsOneWidget);
      status.end(stopped: true);
      await wait(tester, 60000);
      expect(find.text('Last request was stopped'), findsOneWidget);
      expect(
          find.text('6,000 of 12,610 prompt tokens read · no reply started · '
              'after 1 min 54 s'),
          findsOneWidget);
      await close(tester);
    });

    testWidgets('switches to the reply and disappears when it is done',
        (tester) async {
      await show(tester);
      status
        ..begin()
        ..progress(12610, 12610)
        ..answering();
      await wait(tester, 5000);
      expect(find.text('Writing a reply'), findsOneWidget);
      expect(find.text('Prompt read · 5.0 s so far'), findsOneWidget);
      status.end();
      await tester.pump();
      expect(find.text('Writing a reply'), findsNothing);
      expect(find.textContaining('so far'), findsNothing);
      await close(tester);
    });

    testWidgets('fits a narrow screen with large text', (tester) async {
      await show(tester,
          size: const Size(320, 800), scale: 1.5, panelOnly: true);
      status
        ..begin()
        ..progress(6000, 262144);
      await wait(tester, 1000);
      expect(find.text('Processing prompt'), findsOneWidget);
      status.end();
      await close(tester);
    });
  });
}

class _Hive extends GetxService implements HiveService {
  @override
  T? getSetting<T>(String key, {T? defaultValue}) => defaultValue;
  @override
  Future<void> setSetting(String key, dynamic value) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Inference extends GetxService implements InferenceService {
  @override
  final isModelLoaded = true.obs;
  @override
  final loadedModelName = 'local-model'.obs;
  @override
  final generationSource = ''.obs;
  @override
  final isGenerating = false.obs;
  @override
  final isLoadingModel = false.obs;
  @override
  final loadingModelName = ''.obs;
  @override
  final modelLoadProgress = 0.0.obs;
  @override
  final contextTokensUsed = 0.obs;
  @override
  final contextTokensTotal = 0.obs;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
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
