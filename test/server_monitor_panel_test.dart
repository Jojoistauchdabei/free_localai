import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
// ignore: implementation_imports
import 'package:google_fonts/src/google_fonts_base.dart' as google_fonts;
import 'package:privatelm/controllers/server_controller.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/server_monitor.dart';
import 'package:privatelm/views/server_view.dart';
import 'package:privatelm/widgets/server_monitor_panel.dart';

/// Drives the real Server tab with a synthetic feed.
void main() {
  late _Inference inference;
  late ServerController controller;
  late ServerMonitor monitor;

  // The app downloads its fonts at runtime; tests fall back to the test font.
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    google_fonts.assetManifest = _FontManifest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler('flutter/assets', (_) async => ByteData(1));
  });

  setUp(() {
    Get.put<HiveService>(_Hive());
    inference = _Inference();
    Get.put<InferenceService>(inference);
    controller = Get.put(ServerController());
    monitor = controller.monitor;
    controller.isRunning.value = true;
  });
  tearDown(Get.reset);

  void screenTest(String name, Future<void> Function(WidgetTester) body,
          {Size size = const Size(1280, 2400),
          double textScale = 1,
          bool panelOnly = false,
          Duration Function()? clock}) =>
      testWidgets(name, (tester) async {
        if (clock != null) {
          monitor = ServerMonitor(elapsed: clock);
          addTearDown(monitor.dispose);
        }
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(_App(textScale,
            panelOnly
                ? Scaffold(
                    body: ListView(children: [
                      ServerMonitorPanel(
                          monitor: monitor,
                          activity: const ServerActivity(running: true)),
                    ]),
                  )
                : const ServerView()));
        await tester.pump();
        await body(tester);
        // The engine delivers font-change notifications outside fake time.
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pumpWidget(const SizedBox());
      });

  ServerRequest start(String id,
      {ServerEngine engine = ServerEngine.llama,
      String model = 'local-model',
      String prompt = 'synthetic prompt',
      bool local = true}) {
    final r = monitor.begin(
        id: id, endpoint: '/v1/chat/completions', fromThisDevice: local)
      ..bodyRead(streaming: true)
      ..submitted(engine: engine, model: model, prompt: prompt);
    return r;
  }

  Finder card(String id) => find.byKey(ValueKey(id));
  Finder inCard(String id, String text) =>
      find.descendant(of: card(id), matching: find.textContaining(text));

  screenTest('explains the idle, stopped, loading and busy states',
      (tester) async {
    expect(find.text('Ready'), findsWidgets);
    expect(find.text('No requests yet'), findsOneWidget);

    inference.isLoadingModel.value = true;
    inference.loadingModelName.value = 'next-model';
    inference.modelLoadProgress.value = 0.4;
    await tester.pump();
    expect(find.text('Loading model'), findsOneWidget);
    expect(find.text('next-model · 40 %'), findsOneWidget);
    inference.isLoadingModel.value = false;

    inference.isGenerating.value = true;
    inference.generationSource.value = 'chat';
    await tester.pump();
    expect(find.text('Model in use'), findsOneWidget);
    inference.isGenerating.value = false;

    controller.isRunning.value = false;
    await tester.pump();
    expect(find.text('The server is not accepting requests.'), findsOneWidget);
    controller.lastError.value = 'Port in use';
    await tester.pump();
    expect(find.text('Not running'), findsOneWidget);
    expect(find.text('Port in use'), findsOneWidget);
  });

  screenTest('shows waiting, processing, streaming and the result live',
      (tester) async {
    final r = start('chatcmpl-1');
    await tester.pump();
    expect(find.text('Waiting for the model'), findsNWidgets(2));
    r.engineStarted();
    await tester.pump();
    expect(find.text('Processing prompt'), findsWidgets);
    r.output('hello ');
    await tester.pump();
    expect(find.text('Writing a reply'), findsOneWidget);
    expect(inCard('chatcmpl-1', 'Streaming'), findsOneWidget);
    r.complete();
    await tester.pump();
    expect(inCard('chatcmpl-1', 'Completed'), findsOneWidget);
    expect(find.text('The last request was completed.'), findsOneWidget);
  });

  group('while there is no output', () {
    var now = Duration.zero;
    setUp(() => now = Duration.zero);

    // The panel redraws running times twice a second.
    Future<void> after(WidgetTester tester, Duration time) async {
      now += time;
      await tester.pump(const Duration(milliseconds: 500));
    }

    void expectNoGuesses() {
      expect(find.textContaining('%'), findsNothing);
      expect(find.textContaining(RegExp('remaining|left|ETA')), findsNothing);
      expect(find.byType(ProgressIndicator), findsNothing);
    }

    screenTest('shows the phase and its time, then where it was cancelled',
        (tester) async {
      final r = start('chatcmpl-1');
      await after(tester, const Duration(seconds: 3));
      expect(find.text('Waiting for the model'), findsNWidgets(2));
      expect(find.text('3.0 s so far'), findsOneWidget);

      r.engineStarted();
      await after(tester, const Duration(milliseconds: 114500));
      expect(find.text('Processing prompt'), findsWidgets);
      expect(find.text('1 min 54 s so far · progress not reported'),
          findsOneWidget);
      expect(find.text('Writing a reply'), findsNothing);
      expectNoGuesses();

      r.cancel('Client disconnected');
      await after(tester, const Duration(minutes: 1));
      expect(find.textContaining('so far'), findsNothing);
      expect(inCard('chatcmpl-1', 'Cancelled'), findsOneWidget);
      expect(
          inCard('chatcmpl-1',
              'Ended during prompt processing, before any reply text'),
          findsOneWidget);
      expect(inCard('chatcmpl-1', '1 min 57 s'), findsOneWidget,
          reason: 'the time stops with the request');
      expect(tester.binding.hasScheduledFrame, isFalse);
    }, panelOnly: true, clock: () => now);

    screenTest('the time disappears with the first output', (tester) async {
      final r = start('chatcmpl-1')..engineStarted();
      await after(tester, const Duration(seconds: 5));
      expect(find.textContaining('5.0 s so far'), findsOneWidget);
      r.output('x');
      await tester.pump();
      expect(find.text('Writing a reply'), findsOneWidget);
      expect(find.textContaining('so far'), findsNothing);
      r.cancel('Client disconnected');
      await tester.pump();
      expect(inCard('chatcmpl-1', 'Ended while writing the reply'),
          findsOneWidget);
    }, panelOnly: true, clock: () => now);

    screenTest('does not claim prompt processing it cannot see',
        (tester) async {
      final r = start('chatcmpl-1', engine: ServerEngine.mesh);
      await after(tester, const Duration(seconds: 5));
      expect(find.text('Waiting for first output'), findsWidgets);
      expect(find.text('Processing prompt'), findsNothing);
      expect(find.text('5.0 s so far · progress not reported'), findsOneWidget);
      expectNoGuesses();
      r.cancel('Client disconnected');
      await tester.pump();
      expect(
          inCard('chatcmpl-1', 'Ended before any reply text'), findsOneWidget);
    }, panelOnly: true, clock: () => now);
  });

  screenTest('two parallel requests keep their own values and text',
      (tester) async {
    monitor.captureContent = true;
    final a = start('chatcmpl-a', prompt: 'question A')..engineStarted();
    final b = start('chatcmpl-b',
        engine: ServerEngine.mesh, model: 'remote', prompt: 'question B');
    a.output('answer A ');
    b.output('answer B ');
    await tester.pump();
    expect(find.text('2 requests are running.'), findsOneWidget);
    await tester.tap(card('chatcmpl-a'));
    await tester.pump();
    await tester.tap(inCard('chatcmpl-b', 'remote'));
    await tester.pump();
    expect(inCard('chatcmpl-a', 'question A'), findsOneWidget);
    expect(inCard('chatcmpl-a', 'answer A'), findsOneWidget);
    expect(inCard('chatcmpl-a', 'answer B'), findsNothing);
    expect(inCard('chatcmpl-a', '1 token'), findsWidgets);
    expect(inCard('chatcmpl-b', 'answer B'), findsOneWidget);
    expect(inCard('chatcmpl-b', 'Tokens not reported'), findsOneWidget);
    a.complete();
    b.complete();
    await tester.pump();
  });

  screenTest('filters by outcome', (tester) async {
    start('chatcmpl-ok').complete();
    start('chatcmpl-bad').fail('engine failed', status: 503);
    start('chatcmpl-gone').cancel('Client disconnected');
    await tester.pump();
    await tester.tap(find.text('Failed 1'));
    await tester.pump();
    expect(card('chatcmpl-bad'), findsOneWidget);
    expect(inCard('chatcmpl-bad', 'engine failed'), findsOneWidget);
    expect(card('chatcmpl-ok'), findsNothing);
    await tester.tap(find.text('Cancelled 1'));
    await tester.pump();
    expect(card('chatcmpl-gone'), findsOneWidget);
    await tester.tap(find.text('Active 0'));
    await tester.pump();
    expect(find.text('No request matches this filter.'), findsOneWidget);
    await tester.tap(find.text('Clear history'));
    await tester.pump();
    expect(find.text('No requests yet'), findsOneWidget);
    expect(find.text('All 0'), findsOneWidget);
  });

  screenTest('text appears only after opting in and vanishes again',
      (tester) async {
    start('chatcmpl-1', prompt: 'confidential one')
        .complete(text: 'confidential reply');
    await tester.pump();
    await tester.tap(card('chatcmpl-1'));
    await tester.pump();
    expect(find.textContaining('confidential'), findsNothing);
    expect(inCard('chatcmpl-1', 'Text is hidden'), findsOneWidget);

    await tester.tap(find.text('Show prompts and replies'));
    await tester.pump();
    expect(find.textContaining('confidential'), findsNothing,
        reason: 'earlier text was never stored');
    start('chatcmpl-2', prompt: 'mine').complete(text: 'the reply');
    start('chatcmpl-3', prompt: 'theirs', local: false).complete(text: 'x');
    await tester.pump();
    await tester.tap(card('chatcmpl-2'));
    await tester.pump();
    expect(inCard('chatcmpl-2', 'the reply'), findsOneWidget);
    await tester.ensureVisible(card('chatcmpl-3'));
    await tester.pump();
    await tester.tap(card('chatcmpl-3'));
    await tester.pump();
    expect(find.text('theirs'), findsNothing);
    expect(inCard('chatcmpl-3', 'other devices'), findsOneWidget);

    await tester.ensureVisible(find.text('Show prompts and replies'));
    await tester.pump();
    await tester.tap(find.text('Show prompts and replies'));
    await tester.pump();
    expect(find.text('the reply'), findsNothing);
  });

  screenTest('history starts short and stays bounded', (tester) async {
    for (var i = 0; i < 80; i++) {
      start('chatcmpl-$i').complete();
    }
    await tester.pump();
    expect(find.text('All 50'), findsOneWidget);
    expect(card('chatcmpl-79'), findsOneWidget);
    expect(card('chatcmpl-60'), findsNothing);
    await tester.tap(find.text('Show all 50'));
    await tester.pump();
    expect(card('chatcmpl-60'), findsOneWidget);
    expect(card('chatcmpl-29'), findsNothing);
  }, size: const Size(1280, 9000));

  screenTest('leaving the tab, coming back and resizing keep everything',
      (tester) async {
    final r = start('chatcmpl-1')..engineStarted();
    await tester.pump();
    await tester.tap(card('chatcmpl-1'));
    await tester.pump();
    _App.tab.value = 1;
    await tester.pump();
    // Hidden: updates must not schedule any frames.
    r.output('x');
    await tester.pump(const Duration(seconds: 1));
    expect(tester.binding.hasScheduledFrame, isFalse);
    _App.tab.value = 0;
    await tester.pump();
    expect(r.isFinished, isFalse);
    expect(inCard('chatcmpl-1', 'Time to first output'), findsOneWidget);
    expect(inCard('chatcmpl-1', 'Streaming'), findsOneWidget);
    tester.view.physicalSize = const Size(393, 2400);
    await tester.pump();
    expect(inCard('chatcmpl-1', 'Time to first output'), findsOneWidget);
    r.complete();
    await tester.pump();
  });

  for (final (width, scale) in [(320.0, 1.0), (320.0, 1.5), (393.0, 1.5)]) {
    screenTest('panel fits $width px at ${scale}x text without overflow',
        (tester) async {
      monitor.captureContent = true;
      final long = 'a-very-long-model-name-' * 4;
      start('chatcmpl-live', model: long)
        ..engineStarted()
        ..output('word ' * 200);
      start('chatcmpl-bad', model: long).fail('reason ' * 20);
      await tester.pump();
      await tester.tap(inCard('chatcmpl-bad', 'Failed'));
      await tester.pump();
      await tester.tap(inCard('chatcmpl-live', 'Streaming'));
      await tester.pump();
      expect(inCard('chatcmpl-live', 'Reply so far'), findsOneWidget);
      monitor.cancelActive('end');
      await tester.pump();
    }, size: Size(width, 6000), textScale: scale, panelOnly: true);
  }
}

class _App extends StatelessWidget {
  _App(this.textScale, this.child) {
    tab.value = 0;
  }
  static final tab = ValueNotifier(0);
  final double textScale;
  final Widget child;

  @override
  Widget build(BuildContext context) => GetMaterialApp(
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!),
        home: ValueListenableBuilder(
          valueListenable: tab,
          builder: (_, index, __) => IndexedStack(
              index: index, children: [child, const SizedBox()]),
        ),
      );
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
  final isGenerating = false.obs;
  @override
  final isLoadingModel = false.obs;
  @override
  final loadingModelName = ''.obs;
  @override
  final modelLoadProgress = 0.0.obs;
  @override
  final loadedModelName = 'local-model'.obs;
  @override
  final generationSource = ''.obs;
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
