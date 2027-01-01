import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:privatelm/controllers/model_controller.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/models/ai_model.dart';
import 'package:privatelm/services/computer/computer_action.dart';
import 'package:privatelm/services/computer/computer_agent.dart';
import 'package:privatelm/services/computer/computer_brain.dart';
import 'package:privatelm/services/computer/desktop_notice.dart';
import 'package:privatelm/services/computer/linux_desktop.dart';
import 'package:privatelm/services/computer/local_brain.dart';
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/model_finder.dart';
import 'package:privatelm/services/computer/uinput_device.dart';
import 'package:privatelm/widgets/computer_button.dart';

final _pixel = img.encodePng(img.Image(width: 1, height: 1));

class FakeDesktop implements Desktop {
  final calls = <String>[];
  Completer<String>? hang;
  Completer<void>? moving;
  bool cancelled = false;

  @override
  Future<void> start() async => calls.add('start');
  @override
  Future<void> stop() async => calls.add('stop');
  @override
  Future<Uint8List> screenshot(ScreenRegion v) async => _pixel;
  @override
  Future<void> move(double x, double y) async {
    calls.add('move ${x.toStringAsFixed(3)} ${y.toStringAsFixed(3)}');
    await moving?.future;
  }

  @override
  Future<void> click({String button = 'left', int count = 1}) async =>
      calls.add('click $button $count');
  @override
  Future<void> drag(double x1, double y1, double x2, double y2) async =>
      calls.add('drag');
  @override
  Future<void> scroll(int notches, {bool horizontal = false}) async =>
      calls.add('scroll $notches');
  @override
  Future<void> type(String text) async => calls.add('type $text');
  @override
  Future<void> key(String chord) async => calls.add('key $chord');
  @override
  Future<String> open(String target) async => 'Opened $target.';
  @override
  Future<String> shell(String command) async {
    calls.add('shell $command');
    if (hang case final hang?) return hang.future;
    return 'Exit code 0.\nhello';
  }

  @override
  void cancel() => cancelled = true;
}

class FakeInput implements UinputDevice {
  final chords = <List<int>>[];
  @override
  Future<void> pressChord(List<int> codes) async => chords.add(codes);
  @override
  void close() {}
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

class FakeNotice implements ComputerNotice {
  String? choice;
  @override
  Future<String?> show(
          String title, String body, Map<String, String> actions) async =>
      actions.containsKey('allow') ? choice : null;
  @override
  Future<void> close() async {}
  @override
  Future<void> hideApp() async {}
}

class FakeStore extends HiveService {
  @override
  T? getSetting<T>(String key, {T? defaultValue}) => defaultValue;
  @override
  Future<void> setSetting(String key, dynamic value) async {}
}

class FakeInference extends InferenceService {
  String reply = done;
  Completer<String>? hang;
  GenerationHandle? handle;
  Map<String, dynamic>? schema;
  List<Map<String, String>>? history;
  String? prompt, system, image;
  List<int>? bytes;
  int reloads = 0;

  void load(int context) {
    isModelLoaded.value = true;
    loadedModelName.value = 'eyes.gguf';
    contextTokensTotal.value = context;
  }

  @override
  bool get ggufVisionLoaded => isModelLoaded.value;
  @override
  bool get supportsJsonSchema => true;
  @override
  Future<String> reloadModel() async {
    reloads++;
    load(LocalBrain.minContext);
    return 'ok';
  }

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
  }) async {
    this.prompt = prompt;
    system = systemPrompt;
    history = conversationHistory;
    image = imagePath;
    bytes = File(imagePath!).readAsBytesSync();
    schema = jsonSchema;
    this.handle = handle;
    if (hang case final hang?) return hang.future;
    return reply;
  }
}

class FakeModels extends GetxController implements ModelController {
  bool visionFile = true;
  String? loaded;
  @override
  final downloadedFiles = <String>[recommendedVisionFile].obs;
  @override
  final availableModels =
      AppConstants.availableModels.map(AiModel.fromMap).toList().obs;
  @override
  bool isDownloaded(String filename) => downloadedFiles.contains(filename);
  @override
  final foundModels = <String, FoundModel>{}.obs;
  @override
  FoundModel? foundModel(String filename) => foundModels[filename];
  @override
  bool isVisionFileReady(AiModel model) =>
      model.hasVisionProjector && visionFile;
  @override
  String modelSizeLabel(AiModel model) => '986 MB';
  @override
  String visionFileSizeLabel(AiModel model) => '710 MB';
  @override
  Future<void> loadModel(String filename, {bool askEngine = true}) async =>
      loaded = filename;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

class FakeBrain implements ComputerBrain {
  FakeBrain(this.replies);
  final List<String> replies;
  final seen = <List<Map<String, String>>>[];
  @override
  String get label => 'Fake';
  @override
  void cancel() {}
  @override
  Future<String> next(List<Map<String, String>> messages, Uint8List i) async {
    seen.add(messages);
    return replies[
        seen.length <= replies.length ? seen.length - 1 : replies.length - 1];
  }
}

class _WaitingBrain extends FakeBrain {
  _WaitingBrain(this.reply) : super(const []);
  final Completer<String> reply;
  @override
  Future<String> next(List<Map<String, String>> messages, Uint8List i) =>
      reply.future;
}

const done = '{"thought":"","action":"done","text":"Fertig"}';

void main() {
  late FakeDesktop desktop;
  late FakeNotice notice;
  late ComputerAgent agent;
  setUp(() {
    desktop = FakeDesktop();
    notice = FakeNotice();
    agent =
        ComputerAgent(desktop: desktop, notice: notice, settle: Duration.zero);
  });

  group('actions', () {
    test('are found in fenced or chatty replies', () {
      final action = ComputerAction.parse('Sure {ok}\n```json\n'
          '{"action":"type","text":"a } \\" b"}\n```');
      expect(action.string('text'), 'a } " b');
    });
    test('reject unknown names, missing fields and bad coordinates', () {
      for (final reply in [
        'hello',
        '{"action":"explode"}',
        '{"action":"click","x":5}',
        '{"action":"click","x":5,"y":1400}',
        '{"action":"shell","command":" "}',
      ]) {
        expect(() => ComputerAction.parse(reply), throwsFormatException,
            reason: reply);
      }
    });
  });

  group('key chords', () {
    test('follow the keyboard layout', () {
      expect(parseKeyChord('ctrl+z'), [29, 44]);
      expect(parseKeyChord('ctrl+z', layout: 'de,us'), [29, 21]);
      expect(parseKeyChord('Ctrl+A', layout: 'fr'), [29, 16]);
      expect(parseKeyChord('ctrl++', layout: 'de'), [29, 27]);
      expect(parseKeyChord('Return'), [28]);
    });
    test('name the unknown key', () {
      expect(
          () => parseKeyChord('ctrl+foo'),
          throwsA(isA<FormatException>()
              .having((e) => e.message, 'message', contains('foo'))));
    });
  });

  test('AppImage paths do not leak into host programs', () {
    expect(
        LinuxDesktop.hostEnvironment({
          'APPDIR': '/tmp/.mount_x',
          'LD_LIBRARY_PATH': '/tmp/.mount_x/lib',
          'PATH': '/tmp/.mount_x/bin:/usr/bin',
          'HOME': '/home/u',
        }),
        {'PATH': '/usr/bin', 'HOME': '/home/u'});
  });

  test('screenshots are cropped to the viewport and scaled down', () {
    final png = img.encodePng(img.Image(width: 2560, height: 1440));
    final full =
        img.decodeJpg(LinuxDesktop.encodeView(png, ScreenRegion.full))!;
    expect((full.width, full.height), (1280, 720));
    final corner = img.decodeJpg(
        LinuxDesktop.encodeView(png, ScreenRegion.around(1, 1, .25)))!;
    expect((corner.width, corner.height), (640, 360));
  });

  group('agent', () {
    test('zoomed coordinates map back to the desktop', () async {
      await agent.run(
          'x',
          FakeBrain([
            '{"action":"zoom","x":500,"y":500}',
            '{"action":"click","x":0,"y":1000}',
            '{"action":"click","x":0,"y":1000}',
            done,
          ]),
          ComputerPolicy.autonomous);
      expect(desktop.calls, [
        'start', 'move 0.333 0.667', 'click left 1', //
        'move 0.000 1.000', 'click left 1', 'stop',
      ]);
      expect(agent.result, 'Fertig');
      expect(agent.failed, isFalse);
    });

    test('a denied command never runs and the model is told', () async {
      notice.choice = 'deny';
      final brain =
          FakeBrain(['{"action":"shell","command":"rm -rf x"}', done]);
      await agent.run('x', brain, ComputerPolicy.commands);
      expect(desktop.calls, ['start', 'stop']);
      expect(brain.seen.last.last['content'], contains('declined'));
    });

    test('an approved command runs and its output reaches the model', () async {
      notice.choice = 'allow';
      final brain = FakeBrain(['{"action":"shell","command":"ls"}', done]);
      await agent.run('x', brain, ComputerPolicy.everyStep);
      expect(desktop.calls, ['start', 'shell ls', 'stop']);
      expect(brain.seen.last.last['content'], contains('hello'));
    });

    test('policies decide which steps wait for the user', () async {
      Future<bool> waits(String reply, ComputerPolicy policy) async {
        final agent = ComputerAgent(
            desktop: FakeDesktop(),
            notice: FakeNotice(),
            settle: Duration.zero);
        final run = agent.run('x', FakeBrain([reply, done]), policy);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final waiting = agent.pending != null;
        agent.stop();
        await run;
        return waiting;
      }

      const click = '{"action":"click","x":1,"y":1}';
      const shell = '{"action":"shell","command":"ls"}';
      expect(await waits(click, ComputerPolicy.everyStep), isTrue);
      expect(await waits(click, ComputerPolicy.commands), isFalse);
      expect(await waits(shell, ComputerPolicy.commands), isTrue);
      expect(await waits(shell, ComputerPolicy.autonomous), isFalse);
    });

    test('stop ends a running command and releases the input', () async {
      desktop.hang = Completer();
      final run = agent.run(
          'x',
          FakeBrain(['{"action":"shell","command":"sleep 99"}']),
          ComputerPolicy.autonomous);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      agent.stop();
      await run.timeout(const Duration(seconds: 2));
      expect(desktop.cancelled, isTrue);
      expect(desktop.calls.last, 'stop');
      expect(agent.result, 'Stopped.');
      expect(agent.running, isFalse);
    });

    test('a stopped step does not go on in the next task', () async {
      desktop.moving = Completer();
      final first = agent.run(
          'x',
          FakeBrain(['{"action":"click","x":1,"y":1}']),
          ComputerPolicy.autonomous);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      agent.stop();
      await first;
      final brain = Completer<String>();
      final second =
          agent.run('y', _WaitingBrain(brain), ComputerPolicy.autonomous);
      await pumpEventQueue();
      desktop.moving!.complete();
      await pumpEventQueue();
      brain.complete(done);
      await second;
      expect(desktop.calls.where((c) => c.startsWith('click')), isEmpty);
    });

    test('scrolling and waiting may repeat', () async {
      const step = '{"action":"scroll","direction":"down"}';
      final brain = FakeBrain([for (var i = 0; i < 6; i++) step, done]);
      await agent.run('x', brain, ComputerPolicy.autonomous);
      expect(agent.result, 'Fertig');
      expect(brain.seen.last.last['content'], isNot(contains('repeated')));
      expect(ComputerAction.parse('{"action":"wait"}').mayRepeat, isTrue);
    });

    test('gives up on unusable replies and endless repetition', () async {
      await agent.run('x', FakeBrain(['no json']), ComputerPolicy.autonomous);
      expect(agent.failed, isTrue);
      expect(agent.result, contains('stronger vision model'));
      await agent.run('x', FakeBrain(['{"action":"key","keys":"tab"}']),
          ComputerPolicy.autonomous);
      expect(agent.result, contains('kept repeating'));
      expect(desktop.calls.where((c) => c == 'key tab'), hasLength(4));
    });
  });

  group('host tools', () {
    late Directory dir;
    late FakeInput input;
    late LinuxDesktop desktop;
    String read(String name) => File('${dir.path}/$name').readAsStringSync();
    void tool(String name, String script) {
      final file = File('${dir.path}/bin/$name')
        ..createSync(recursive: true)
        ..writeAsStringSync('#!/bin/bash\ncd "${dir.path}"\n$script\n');
      Process.runSync('chmod', ['+x', file.path]);
    }

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('computer-test-');
      input = FakeInput();
      tool('localectl', 'echo "X11 Layout: us"');
      tool('wl-copy',
          r'[ "$1" = --primary ] && cat > primary || cat > clip; echo >> writes');
      tool('wl-paste', r'''
file=clip
[ "$1" = --primary ] && { file=primary; shift; }
if [ "$1" = --list-types ]; then
  echo "text/plain;charset=utf-8"
else
  cat $file
fi''');
      File('${dir.path}/clip').writeAsStringSync('mine');
      File('${dir.path}/primary').writeAsStringSync('selected');
      // The display does not exist, so the real tools could do nothing.
      desktop = LinuxDesktop(
          toolTimeout: const Duration(seconds: 2),
          environment: {
            'PATH': '${dir.path}/bin:/usr/bin:/bin',
            'HOME': dir.path,
            'WAYLAND_DISPLAY': 'computer-test',
          },
          createInput: () async => input);
      await desktop.start();
    });
    tearDown(() async {
      await desktop.stop();
      dir.deleteSync(recursive: true);
    });

    test('typing pastes and puts both clipboards back', () async {
      tool('wl-copy', r'''
file=clip
[ "$1" = --primary ] && file=primary
cat > $file
echo "$file $(cat $file)" >> log''');
      await desktop.type('hello\n');
      expect(read('log').trim().split('\n'),
          ['primary hello', 'clip hello', 'primary selected', 'clip mine']);
      expect(read('primary'), 'selected');
      expect(read('clip'), 'mine');
      expect(input.chords, [
        [42, 110],
        [28]
      ]);
    });

    test('stop while typing puts the clipboard back', () async {
      // Slow enough to stop in the middle of the step.
      tool('wl-copy', r'''
[ "$1" = --primary ] && exec cat > primary
cat > clip
[ "$(cat clip)" = hello ] && sleep 0.5
exit 0''');
      final typing = expectLater(desktop.type('hello'), throwsStateError);
      while (
          !File('${dir.path}/clip').existsSync() || read('clip') != 'hello') {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      await desktop.stop();
      await typing;
      expect(read('clip'), 'mine');
      expect(input.chords, isEmpty);
    });

    test('a hung tool is killed and a stopped step stays stopped', () async {
      tool('wl-paste', r'echo $$ > pid; exec sleep 30');
      final typing = expectLater(desktop.type('hello'), throwsStateError);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await desktop.stop();
      input = FakeInput(); // The next task uses a new device.
      await desktop.start();
      await typing;
      final pid = read('pid').trim();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(Directory('/proc/$pid').existsSync(), isFalse);
      expect(File('${dir.path}/writes').existsSync(), isFalse);
      expect(read('clip'), 'mine');
      expect(input.chords, isEmpty);
    });

    test('a stop while the process starts ends it', () async {
      for (final step in [
        () => desktop.shell('sleep 0.3; touch ran'),
        () => desktop.open('computer-test:x'),
      ]) {
        tool('xdg-open', 'sleep 0.3; touch ran');
        final stopped = expectLater(step(), throwsStateError);
        desktop.cancel(); // Process.start has not returned yet.
        await stopped;
      }
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(File('${dir.path}/ran').existsSync(), isFalse);
      // The next task is not affected.
      expect(await desktop.shell('echo ok'), contains('ok'));
    });

    test('only the beginning of a launcher error is kept', () async {
      tool('xdg-open', "head -c 5000000 /dev/zero | tr '\\0' x >&2; exit 1");
      final result = await desktop.open('computer-test:x');
      expect(result, startsWith('Could not open'));
      expect(result.length, lessThan(2100));
    });
  }, skip: !Platform.isLinux);

  group('model in PrivateLM', () {
    late FakeInference inference;
    setUp(() {
      Get.put<HiveService>(FakeStore());
      inference = FakeInference();
      Get.put<InferenceService>(inference);
    });
    tearDown(Get.reset);

    test('gets the screenshot and the action format', () async {
      inference.load(LocalBrain.minContext);
      final brain = LocalBrain(inference);
      final reply = await brain.next([
        {'role': 'system', 'content': 's'},
        {'role': 'user', 'content': 'goal'},
        {'role': 'assistant', 'content': 'a'},
        {'role': 'user', 'content': 'u'},
      ], Uint8List.fromList([1, 2]));
      expect(reply, done);
      expect((inference.system, inference.prompt), ('s', 'u'));
      expect(inference.history!.map((m) => m['content']), ['goal', 'a']);
      expect(inference.schema, ComputerAction.schema);
      expect(inference.bytes, [1, 2]);
      expect(File(inference.image!).parent.existsSync(), isFalse);

      inference.reply = 'ERROR: broken';
      await expectLater(
          brain.next([
            {'role': 'system', 'content': 's'},
            {'role': 'user', 'content': 'goal'},
          ], Uint8List(1)),
          throwsStateError);
    });

    test('stop cancels only its own request', () async {
      inference
        ..load(LocalBrain.minContext)
        ..hang = Completer();
      final run =
          agent.run('x', LocalBrain(inference), ComputerPolicy.autonomous);
      while (inference.handle == null) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      agent.stop();
      await run;
      expect(inference.handle!.isCancelled, isTrue);
      expect(agent.result, 'Stopped.');
      inference.hang!.complete('ERROR: Generation was stopped.');
    });

    test('old steps make room for the context window', () {
      final messages = [
        {'role': 'system', 'content': 's'},
        {'role': 'user', 'content': 'goal'},
        for (var i = 0; i < 20; i++) ...[
          {'role': 'assistant', 'content': 'a$i'},
          {'role': 'user', 'content': '$i ${'x' * 3000}'},
        ],
      ];
      final short = LocalBrain.fit(messages, LocalBrain.minContext);
      expect(short.length, lessThan(messages.length));
      expect(short.take(2), messages.take(2));
      expect(short[2]['role'], 'assistant');
      expect(short.last, messages.last);
      expect(LocalBrain.fit(messages, 1 << 20), messages);
    });

    test('says which model to download when there is none', () async {
      final local = await findLocalVision();
      expect(local.brain, isNull);
      expect(local.note, contains('Qwen2-VL'));
    });

    test('offers to load a vision model from disk, with its size', () async {
      final models = FakeModels();
      Get.put<ModelController>(models);
      final option = (await findLocalVision()).options.single;
      expect(option.label, contains('986 MB + 710 MB vision'));
      expect(models.loaded, isNull);
      await option.load();
      expect(models.loaded, recommendedVisionFile);

      models.visionFile = false;
      final missing = await findLocalVision();
      expect(missing.options, isEmpty);
      expect(missing.note, contains('Download the vision file of Qwen2-VL'));
    });

    test('offers a model whose vision file lies next to it on another drive',
        () async {
      final models = FakeModels()..visionFile = false;
      Get.put<ModelController>(models);
      void add(String name, {bool available = true, bool vision = true}) {
        models.downloadedFiles.add(name);
        models.availableModels.add(AiModel(
            name: name,
            filename: name,
            url: '',
            size: '',
            description: '',
            template: 'chatml'));
        models.foundModels[name] = FoundModel(
            name: name,
            path: '/nas/$name',
            size: 1,
            modified: DateTime(2027),
            location: 'NAS',
            available: available,
            companions: [if (vision) '/nas/mmproj-F16.gguf']);
      }

      add('eyes.gguf');
      add('offline.gguf', available: false);
      add('text.gguf', vision: false);
      final option = (await findLocalVision()).options.single;
      expect(option.label, contains('eyes.gguf'));
      await option.load();
      expect(models.loaded, 'eyes.gguf');
    });

    testWidgets('a small context is raised on request, then it comes first',
        (tester) async {
      inference.load(2048);
      final other = FakeBrain([done]);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: ComputerButton(
                  draft: TextEditingController(text: 'Say hi'),
                  agent: agent,
                  brains: () async => [other]))));
      await tester.tap(find.byTooltip('Use my computer'));
      await tester.pumpAndSettle();
      expect(find.text('Fake'), findsOneWidget);
      await tester.tap(find.text('Reload eyes.gguf'));
      await tester.pumpAndSettle();
      expect(inference.reloads, 1);
      expect(find.text('eyes.gguf (in PrivateLM)'), findsOneWidget);
      expect(find.text('Reload eyes.gguf'), findsNothing);
      expect(find.text('Ask before every step'), findsOneWidget);
    });
  });

  test('Ollama: lists vision models and sends the image last', () async {
    final models = await OllamaBrain.discover(
        client: MockClient((_) async => http.Response(
            jsonEncode({
              'models': [
                {
                  'name': 'see',
                  'capabilities': ['vision']
                },
                {
                  'name': 'blind',
                  'capabilities': ['completion']
                },
              ]
            }),
            200)));
    expect(models.map((m) => m.model), ['see']);

    HttpOverrides.global = null; // The widget binding blocks real requests.
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    late Map<String, dynamic> body;
    server.listen((request) async {
      body =
          jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;
      request.response.write(jsonEncode({
        'message': {'content': done}
      }));
      await request.response.close();
    });
    final reply =
        await OllamaBrain('see', base: 'http://127.0.0.1:${server.port}').next([
      {'role': 'system', 'content': 's'},
      {'role': 'user', 'content': 'u'}
    ], Uint8List.fromList([1, 2, 3]));
    expect(reply, done);
    expect(body['messages'][0].containsKey('images'), isFalse);
    expect(body['messages'][1]['images'], ['AQID']);
  });

  testWidgets('dialog asks before each step by default', (tester) async {
    final brain = FakeBrain(['{"action":"shell","command":"echo hi"}', done]);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: ComputerButton(
                draft: TextEditingController(text: 'Say hi'),
                agent: agent,
                brains: () async => [brain]))));
    await tester.tap(find.byTooltip('Use my computer'));
    await tester.pumpAndSettle();
    expect(find.text('Say hi'), findsOneWidget);
    await tester.tap(find.text('Start'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Allow this step?'), findsOneWidget);
    expect(find.text(r'$ echo hi'), findsWidgets);
    expect(desktop.calls, ['start']);
    await tester.tap(find.text('Allow'));
    await tester.pumpAndSettle();
    expect(desktop.calls, ['start', 'shell echo hi', 'stop']);
    expect(find.text('Fertig'), findsOneWidget);
    await tester.tap(find.text('New task'));
    await tester.pumpAndSettle();
    expect(find.text('Start'), findsOneWidget);
  });
}
