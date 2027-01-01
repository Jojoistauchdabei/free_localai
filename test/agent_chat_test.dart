import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:privatelm/controllers/agent_controller.dart';
import 'package:privatelm/controllers/settings_controller.dart';
import 'package:privatelm/models/chat_message.dart';
import 'package:privatelm/services/apps_service.dart';
import 'package:privatelm/services/cloud_service.dart';
import 'package:privatelm/services/execution_service.dart';
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/views/agent_view.dart';
import 'package:xterm/xterm.dart';

class _Hive extends HiveService {
  final values = <String, dynamic>{};

  @override
  T? getSetting<T>(String key, {T? defaultValue}) =>
      (values[key] ?? defaultValue) as T?;

  @override
  Future<void> setSetting(String key, dynamic value) async =>
      values[key] = value;
}

class _Cloud extends CloudService {
  final requests = <List<Map<String, String>>>[];
  final replies = <String>[];
  bool truncated = false;

  @override
  Future<String> sendMessage({
    required List<Map<String, String>> messages,
    String? imageBase64,
    double? temperature,
    int? maxTokens,
    void Function(String token)? onToken,
    GenerationHandle? handle,
  }) async {
    requests.add(messages);
    handle?.truncated = truncated;
    return replies.isEmpty ? 'ok' : replies.removeAt(0);
  }
}

/// Pauses right before or right after the app file is replaced.
class _Apps extends AppsService {
  _Apps(Directory dir) : super(rootDirectory: dir);
  final reached = Completer<void>();
  final go = Completer<void>();
  bool pauseAfter = false;

  @override
  // ignore: must_call_super
  void onInit() {}

  @override
  Future<String?> save(String name, String html,
      {bool overwrite = true,
      bool Function()? isCancelled,
      void Function()? onSaved}) async {
    if (!pauseAfter) {
      reached.complete();
      await go.future;
    }
    return super.save(name, html,
        overwrite: overwrite, isCancelled: isCancelled, onSaved: onSaved);
  }

  @override
  Future<void> load() async {
    if (pauseAfter) {
      reached.complete();
      await go.future;
    }
    await super.load();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  GoogleFonts.config.allowRuntimeFetching = false;
  late _Hive hive;
  late _Cloud cloud;
  late AgentController agent;

  setUp(() {
    hive = Get.put<HiveService>(_Hive()) as _Hive;
    Get.put<InferenceService>(InferenceService());
    cloud = Get.put<CloudService>(_Cloud()) as _Cloud;
    Get.put(SettingsController()).inferenceMode.value = 'cloud';
    agent = Get.put(AgentController());
  });
  tearDown(Get.reset);

  List<Map<String, String>> sent(int i) => cloud.requests[i].skip(1).toList();

  test('a step that was cut off is not run', () async {
    cloud.truncated = true;
    cloud.replies.add('CMD: rm -r build/tem');
    await agent.send('Clean up');
    expect(cloud.requests, hasLength(1));
    expect(agent.messages.any((m) => m.isCommand), isFalse);
    expect(agent.messages.last.content, contains('was not run'));
  });

  test('a chat remembers earlier turns, but no errors or reasoning', () async {
    cloud.replies.addAll(['<think>hm</think>Hi Jo', 'ERROR: offline', 'Jo']);
    await agent.send('My name is Jo');
    await agent.send('Hello?');
    await agent.send('What is my name?');
    expect(sent(2), [
      {'role': 'user', 'content': 'My name is Jo'},
      {'role': 'assistant', 'content': 'Hi Jo'},
      {'role': 'user', 'content': 'Hello?\n\nWhat is my name?'},
    ]);
  });

  test('the conversation survives a restart until a new one is started',
      () async {
    await agent.send('My name is Jo');
    final again = AgentController()..onInit();
    expect(again.messages.map((m) => m.content), ['My name is Jo', 'ok']);
    again.newConversation();
    expect(again.messages, isEmpty);
    expect((AgentController()..onInit()).messages, isEmpty);
  });

  test('a mode of the Chat tab never falls through to the cloud', () async {
    Get.find<SettingsController>().inferenceMode.value = 't3code';
    await agent.send('Hi');
    expect(cloud.requests, isEmpty);
    expect(agent.messages.last.content, contains('Chat tab'));
    expect(agent.isRunning.value, isFalse);
  });

  test('fitTurns keeps the goal and the latest step', () {
    Map<String, String> turn(String role, String text) =>
        {'role': role, 'content': text};
    final fitted = AgentController.fitTurns(
      [for (var i = 0; i < 40; i++) turn(i.isEven ? 'user' : 'assistant', 'h')],
      turn('user', 'goal'),
      [
        for (var i = 0; i < 12; i++) ...[
          turn('assistant', 'step$i'),
          turn('user', 'x' * 8000),
        ]
      ],
      2000,
    );
    expect(fitted.length, lessThanOrEqualTo(15));
    expect(fitted.any((t) => t['content']!.contains('goal')), isTrue);
    expect(fitted[fitted.length - 2]['content'], 'step11');
    expect(fitted.fold(0, (sum, t) => sum + t['content']!.length),
        lessThan(2000));
    for (var i = 0; i < fitted.length; i++) {
      expect(fitted[i]['role'], i.isEven ? 'user' : 'assistant');
    }
  });

  test('fitTurns shortens a goal and a step that are too long together', () {
    Map<String, String> turn(String role, String text) =>
        {'role': role, 'content': text};
    for (final (goal, call, output) in [
      (2000, 1000, 1000),
      (5000, 20, 20),
      (20, 5000, 5000),
      (5000, 5000, 5000),
    ]) {
      final fitted = AgentController.fitTurns(
        [turn('user', 'h' * 300)],
        turn('user', 'GOAL${'a' * goal}ASK'),
        [turn('assistant', 'b' * call), turn('user', '${'c' * output}END')],
        2000,
      );
      expect(fitted.fold(0, (sum, t) => sum + t['content']!.length),
          lessThanOrEqualTo(2000));
      expect(fitted, hasLength(3));
      expect(fitted[0]['content'], allOf(contains('GOAL'), endsWith('ASK')));
      expect(fitted[2]['content'], endsWith('END'));
    }
    final alone =
        AgentController.fitTurns([], turn('user', '\u{1F600}' * 3000), [], 2000);
    expect(alone.single['content']!.length, lessThanOrEqualTo(2000));
    expect(utf8.decode(utf8.encode(alone.single['content']!)),
        alone.single['content']);
  });

  int goals(List<Map<String, String>> turns) =>
      'ORIGINAL_GOAL'.allMatches(turns.map((t) => t['content']).join()).length;

  test('"continue" keeps the original goal exactly once, also after restarts',
      () async {
    var current = agent;
    Future<void> use() async {
      // More rounds than the 100 saved messages can hold.
      for (var round = 0; round < 10; round++) {
        cloud.replies.addAll([
          for (var i = 0; i < AgentController.maxAgentSteps; i++)
            'APP: save x$i', // without html: a step without side effects
        ]);
        await current.send(round == 0 ? 'ORIGINAL_GOAL' : 'continue');
        expect(goals(sent(cloud.requests.length - 1)), 1, reason: '$round');
        current = AgentController()..onInit();
      }
    }

    await use();
    await current.send('continue');
    expect(goals(sent(cloud.requests.length - 1)), 1);
    expect(sent(cloud.requests.length - 1).last['content'],
        endsWith('continue'));
    expect(jsonDecode(hive.values['agent_messages'] as String),
        hasLength(lessThanOrEqualTo(100)));

    // That one was answered, so the next question stands for itself.
    await current.send('Something else');
    expect(sent(cloud.requests.length - 1).last['content'], 'Something else');
  });

  group('stopping while an app is saved', () {
    late Directory dir;
    late _Apps apps;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('agent-app-');
      apps = Get.put<AppsService>(_Apps(dir)) as _Apps;
    });
    tearDown(() => dir.deleteSync(recursive: true));

    Future<void> saveAndStop() async {
      cloud.replies.add('APP: save Demo\n```html\n<p>new</p>\n```');
      final run = agent.send('Build it');
      await apps.reached.future;
      agent.stop();
      apps.go.complete();
      await run;
    }

    test('before the change leaves the old app', () async {
      File('${dir.path}/Demo/index.html')
        ..createSync(recursive: true)
        ..writeAsStringSync('old');
      await saveAndStop();
      expect(File('${dir.path}/Demo/index.html').readAsStringSync(), 'old');
      expect(Directory('${dir.path}/Demo').listSync(), hasLength(1));
      expect(agent.messages.last.cmdOutput, 'Stopped by the user.');
    });

    test('after the change says that the app was saved', () async {
      apps.pauseAfter = true;
      await saveAndStop();
      expect(File('${dir.path}/Demo/index.html').readAsStringSync(),
          contains('new'));
      expect(agent.messages.last.content, 'APP: save Demo');
      expect(agent.messages.last.cmdOutput, startsWith('Saved app "Demo"'));
    });
  });

  group('view', () {
    Future<void> pump(WidgetTester tester) async {
      // Without npx on the path the shell only reports that it is missing.
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      agent.modeIndex.value = 1;
      await tester.pumpWidget(const GetMaterialApp(home: Scaffold(body: AgentView())));
      await tester.pump(const Duration(milliseconds: 1));
    }

    testWidgets('the shell gets what is typed and its size', (tester) async {
      await pump(tester);
      final terminal = tester
          .widget<TerminalView>(find.byType(TerminalView, skipOffstage: false))
          .terminal;
      expect(terminal.onOutput, isNotNull);
      expect(terminal.onResize, isNotNull);
      expect(find.textContaining('Booting', skipOffstage: false),
          findsOneWidget);
      agent.shellStatus.value = 'Running';
      await tester.pump();
      expect(find.textContaining('Running', skipOffstage: false),
          findsOneWidget);
    }, skip: !Platform.isLinux);

    testWidgets('cloud can chat; Ctrl+Enter sends; text stays narrow',
        (tester) async {
      await pump(tester);
      final field = find.byType(TextField);
      expect(tester.widget<TextField>(field).enabled, isTrue);
      expect(tester.getSize(field).width, lessThanOrEqualTo(820));
      await tester.enterText(field, 'Hi there');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.pump();
      expect(sent(0).single['content'], 'Hi there');
      expect(find.byTooltip('New conversation'), findsOneWidget);
    });

    testWidgets('a writing command waits for Allow', (tester) async {
      await pump(tester);
      cloud.replies.addAll([
        '<think>clean up</think>\nCMD: rm -rf /host/x',
        'CMD: touch a',
        'done',
      ]);
      final run = agent.send('Clean up');
      await tester.pump();
      await tester.pump();
      final ran = <String>[];
      ExecutionService.ensure().setCommandRunner((command) async {
        ran.add(command);
        return 'ran';
      });
      expect(find.text('rm -rf /host/x'), findsOneWidget);
      expect(ran, isEmpty);
      await tester.tap(find.text('Deny'));
      await tester.pump();
      await tester.pump();
      expect(ran, isEmpty);
      expect(find.text('touch a'), findsWidgets);
      await tester.tap(find.text('Allow'));
      await tester.pump();
      await run;
      await tester.pump();
      expect(ran, ['touch a']);
      expect(find.text('Allow'), findsNothing);
      expect(agent.messages.last.content, 'done');
    }, skip: !Platform.isLinux);

    testWidgets('stopping while a command waits runs nothing', (tester) async {
      await pump(tester);
      cloud.replies.add('CMD: rm x');
      final run = agent.send('Clean up');
      await tester.pump();
      agent.stop();
      await run;
      await tester.pump();
      expect(find.text('Allow'), findsNothing);
      expect(agent.isRunning.value, isFalse);
      expect(agent.messages.last.cmdOutput, 'Stopped by the user.');
    }, skip: !Platform.isLinux);

    testWidgets('the mouse wheel stops auto-follow', (tester) async {
      agent.messages.addAll([
        for (var i = 0; i < 60; i++)
          ChatMessage(id: '$i', chatId: '', role: 'user', content: 'line $i')
      ]);
      await pump(tester);
      agent.isRunning.value = true;
      agent.streamingResponse.value = 'a';
      await tester.pump();
      final scroll = agent.scrollController;
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pump();
      final pointer = TestPointer(1, PointerDeviceKind.mouse)
        ..hover(tester.getCenter(find.byType(ListView)));
      await tester.sendEventToBinding(pointer.scroll(const Offset(0, -300)));
      await tester.pump();
      agent.resumeStreamingFollowIfNearBottom();
      expect(agent.followsStream, isFalse);
      await tester.sendEventToBinding(pointer.scroll(const Offset(0, 3000)));
      await tester.pump();
      expect(agent.followsStream, isTrue);
      agent.isRunning.value = false;
    });
  });

  test('the saved conversation stays small', () async {
    agent.messages.addAll([
      for (var i = 0; i < 300; i++)
        ChatMessage(
            id: '$i',
            chatId: '',
            role: 'assistant',
            content: 'ls',
            isCommand: true,
            cmdOutput: 'x' * 8000)
    ]);
    await agent.send('hi');
    final raw = hive.values['agent_messages'] as String;
    expect(jsonDecode(raw), hasLength(100));
    expect(raw.length, lessThan(300000));
  });
}
