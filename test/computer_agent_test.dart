import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:privatelm/services/computer/computer_action.dart';
import 'package:privatelm/services/computer/computer_agent.dart';
import 'package:privatelm/services/computer/computer_brain.dart';
import 'package:privatelm/services/computer/desktop_notice.dart';
import 'package:privatelm/services/computer/linux_desktop.dart';
import 'package:privatelm/services/computer/uinput_device.dart';
import 'package:privatelm/widgets/computer_button.dart';

final _pixel = img.encodePng(img.Image(width: 1, height: 1));

class FakeDesktop implements Desktop {
  final calls = <String>[];
  Completer<String>? hang;
  bool cancelled = false;

  @override
  Future<void> start() async => calls.add('start');
  @override
  Future<void> stop() async => calls.add('stop');
  @override
  Future<Uint8List> screenshot(ScreenRegion v) async => _pixel;
  @override
  Future<void> move(double x, double y) async =>
      calls.add('move ${x.toStringAsFixed(3)} ${y.toStringAsFixed(3)}');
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
