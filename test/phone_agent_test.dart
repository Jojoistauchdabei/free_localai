import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:privatelm/services/phone_agent/phone_agent.dart';
import 'package:privatelm/services/phone_agent/phone_brain.dart';
import 'package:privatelm/services/phone_agent/phone_device.dart';
import 'package:privatelm/services/phone_agent/phone_memory.dart';
import 'package:privatelm/services/phone_agent/phone_planner.dart';
import 'package:privatelm/services/phone_agent/phone_screen.dart';
import 'package:privatelm/services/phone_agent/phone_step.dart';
import 'package:privatelm/services/phone_agent/phone_telegram.dart';
import 'package:privatelm/services/phone_agent/phone_trace.dart';

ScreenNode button(int index, String text,
        {int y = 0,
        bool password = false,
        bool editable = false,
        bool focused = false,
        String description = ''}) =>
    ScreenNode(
        index: index,
        text: text,
        description: description,
        className: editable ? 'android.widget.EditText' : 'android.widget.Button',
        clickable: true,
        editable: editable,
        password: password,
        focused: focused,
        left: 0,
        top: y,
        right: 100,
        bottom: y + 50);

/// Shows one screen after another; a tap or an opened app moves on.
class FakePhone implements PhoneDevice {
  FakePhone(this.screens);
  final List<PhoneScreen> screens;
  final calls = <String>[];
  final shown = <PhoneStatus?>[];
  final buttons = StreamController<String>.broadcast(sync: true);
  int at = 0;
  bool on = true, own = false, scrolls = false;

  void _next() {
    if (at < screens.length - 1) at++;
  }

  @override
  Stream<String> get commands => buttons.stream;
  @override
  Future<bool> get enabled async => on;
  @override
  Future<bool> get showsOwnApp async => own;
  @override
  Future<void> hideOwnApp() async {
    calls.add('hide');
    own = false;
  }

  @override
  Future<PhoneScreen> screen() async => screens[at];
  @override
  Future<bool> tap(int x, int y) async {
    calls.add('tap $x $y');
    _next();
    return true;
  }

  @override
  Future<bool> type(String text) async {
    calls.add('type $text');
    return true;
  }

  @override
  Future<bool> scroll(String direction) async {
    calls.add('scroll $direction');
    if (scrolls) _next();
    return true;
  }

  @override
  Future<bool> swipe(String direction) async {
    calls.add('swipe $direction');
    return true;
  }

  @override
  Future<bool> key(String name) async {
    calls.add('key $name');
    if (name == 'home') own = false;
    return true;
  }

  @override
  Future<String?> openApp(String name) async {
    calls.add('open $name');
    if (name == 'Missing') return null;
    _next();
    return name;
  }

  @override
  Future<Uint8List?> screenshot() async => null;
  @override
  Future<void> show(PhoneStatus? status) async => shown.add(status);
  @override
  Future<void> speak(String text) async {}
}

class FakeBrain implements PhoneBrain {
  FakeBrain(this.replies);
  final List<String> replies;
  final prompts = <String>[];
  Completer<String>? hang;
  bool cancelled = false;
  @override
  String get label => 'Fake';
  @override
  int get screenLines => 40;
  @override
  bool switchStates = false;
  @override
  void cancel() => cancelled = true;
  @override
  Future<String> next(String system, String user) async {
    prompts.add(user);
    if (hang case final hang?) return hang.future;
    return replies[(prompts.length - 1).clamp(0, replies.length - 1)];
  }
}

class FakeStore implements PhoneStore {
  final values = <String, String>{};
  @override
  String? read(String key) => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

String act(String action, [Map<String, Object> params = const {}]) =>
    jsonEncode({
      'action': action,
      'params': params,
      'reasoning': '',
      'is_complete': false
    });
String tap(int number) => act('click_text', {'text': '#$number'});
const done = '{"action":"done","params":{},"reasoning":"Finished","is_complete":true}';

void main() {
  group('screen text', () {
    test('follows the format the model was trained with', () {
      const row = 'android.widget.LinearLayout', label = 'android.widget.TextView';
      final screen = PhoneScreen(const [
        ScreenNode(
            index: 0,
            className: 'androidx.recyclerview.widget.RecyclerView',
            scrollable: true,
            right: 1000,
            bottom: 2000),
        ScreenNode(
            index: 3, className: row, clickable: true, right: 1000, bottom: 100),
        ScreenNode(
            index: 4, className: label, text: 'Storage', right: 900, bottom: 50),
        ScreenNode(
            index: 5,
            className: label,
            text: '37% used',
            top: 50,
            right: 900,
            bottom: 100),
        ScreenNode(
            index: 6,
            className: 'android.widget.Switch',
            description: 'Wi-Fi',
            clickable: true,
            checkable: true,
            enabled: false,
            top: 100,
            right: 100,
            bottom: 150),
        ScreenNode(
            index: 7,
            className: 'android.widget.EditText',
            clickable: true,
            editable: true,
            top: 200,
            right: 100,
            bottom: 250),
      ]);
      expect(
          screen.describe('show storage'),
          '#0 list (scroll)\n'
          '#3 item "Storage" · "37% used"\n'
          '#6 toggle "Wi-Fi" (toggle, off)\n'
          '#7 field (input)');
    });

    test('keeps what fits the goal on long screens', () {
      final screen = PhoneScreen([
        for (var i = 0; i < 100; i++)
          button(i, i == 97 ? 'Battery saver' : 'Entry $i', y: i * 50),
      ]);
      final lines = screen.describe('turn on battery saver').split('\n');
      expect(lines, hasLength(40));
      expect(lines.last, '#97 button "Battery saver"');
    });
  });

  group('steps', () {
    test('are read from fenced replies and common other names', () {
      final step = PhoneStep.parse('<think>{"action":"done"}</think>Sure {ok}\n'
          '```json\n{"action":"tap","params":{"target":"#12"}}\n```');
      expect(step.action, 'click_text');
      expect(step.target, 12);
      expect(PhoneStep.parse(act('type_text', {'text': 'a } b'})).param('text'),
          'a } b');
    });

    test('are never guessed', () {
      for (final reply in [
        'I will tap Pay now',
        '{"action":"explode"}',
        '{"action":"click_text"}',
        '{"action":"scroll","params":{"direction":"sideways"}}',
        '{"action":"click_text"',
      ]) {
        expect(() => PhoneStep.parse(reply), throwsFormatException,
            reason: reply);
      }
    });
  });

  group('agent', () {
    late FakePhone phone;
    late FakeStore store;
    late PhoneAgent agent;
    final home = PhoneScreen([button(0, 'Clock')]);
    final clock = PhoneScreen([button(0, 'Back'), button(1, 'Timer', y: 100)]);

    void create(List<PhoneScreen> screens) {
      phone = FakePhone(screens);
      store = FakeStore();
      agent = PhoneAgent(device: phone, memory: PhoneMemory(store))
        ..settle = Duration.zero;
    }

    test('works step by step and saves the run', () async {
      create([home, clock]);
      phone.own = true;
      final brain = FakeBrain([
        act('open_app', {'app': 'Clock'}),
        tap(1),
        done
      ]);
      final run =
          await agent.run('Open the timer', brain, PhonePolicy.sensitive);
      expect(run!.outcome, PhoneOutcome.done);
      expect(run.result, 'Finished');
      expect(phone.calls, ['key home', 'open Clock', 'tap 50 125']);
      expect(
          brain.prompts[2],
          contains('PREVIOUS ACTIONS:\n1. open_app Clock -> ok\n'
              '2. click_text #1 "Timer" -> ok\n\nSCREEN:\n#0 button "Back"'));
      expect(phone.shown.last, isNull);
      expect(PhoneMemory(store).runs.single.goal, 'Open the timer');
    });

    test('repeats a remembered task without the model', () async {
      create([home, clock]);
      await agent.run('Open the timer',
          FakeBrain([tap(0), tap(1), done]), PhonePolicy.autonomous);
      expect(agent.memory.skills, isEmpty, reason: 'only the user decides');
      await agent.rememberSuggestion();
      phone
        ..at = 0
        ..calls.clear();
      final brain = FakeBrain([done]);
      final run =
          await agent.run(' open the  TIMER', brain, PhonePolicy.autonomous);
      expect(run!.outcome, PhoneOutcome.done);
      expect(brain.prompts, isEmpty);
      expect(phone.calls, ['tap 50 25', 'tap 50 125']);
      expect(agent.memory.skills.single.uses, 1);
    });

    test('finds a remembered row although its subtitle changed', () async {
      PhoneScreen row(String subtitle) => PhoneScreen([
            const ScreenNode(index: 0, clickable: true, right: 100, bottom: 100),
            const ScreenNode(index: 1, text: 'Storage', right: 90, bottom: 40),
            ScreenNode(
                index: 2, text: subtitle, top: 50, right: 90, bottom: 90),
          ]);
      create([row('78% used')]);
      await agent.run('x', FakeBrain([tap(0), done]), PhonePolicy.autonomous);
      await agent.rememberSuggestion();
      phone.screens[0] = row('79% used');
      final brain = FakeBrain([done]);
      await agent.run('x', brain, PhonePolicy.autonomous);
      expect(brain.prompts, isEmpty);
      expect(phone.calls, hasLength(2));
    });

    test('never replays the steps of a similar task', () async {
      create([home]);
      await agent.run('Send good morning to my friend Anna on WhatsApp',
          FakeBrain([tap(0), done]), PhonePolicy.autonomous);
      await agent.rememberSuggestion();
      expect(agent.memory.skills, hasLength(1));
      expect(
          agent.memory
              .skillFor('Send good morning to my friend Ben on WhatsApp'),
          isNull);
    });

    test('forgets remembered steps that no longer fit', () async {
      create([PhoneScreen([button(0, 'New design')])]);
      await agent.memory.remember(const PhoneSkill('Open the timer', [
        PhoneStep('click_text', params: {'text': 'Clock', 'label': 'Clock'})
      ]));
      final brain = FakeBrain([done]);
      final run =
          await agent.run('Open the timer', brain, PhonePolicy.autonomous);
      expect(run!.outcome, PhoneOutcome.done);
      expect(brain.prompts, hasLength(1));
      expect(agent.memory.skills, isEmpty);
    });

    test('asks before sensitive buttons and respects no', () async {
      for (final label in ['Send', 'Jetzt kaufen', 'Löschen', '']) {
        create([PhoneScreen([button(0, label)])]);
        final asked = <String>[];
        agent.onQuestion = (question) {
          asked.add(question);
          scheduleMicrotask(() => phone.buttons.add('deny'));
        };
        final brain = FakeBrain([tap(0), done]);
        await agent.run('x', brain, PhonePolicy.sensitive);
        expect(asked, hasLength(1), reason: label);
        expect(phone.calls, isEmpty, reason: label);
        expect(brain.prompts.last, contains('not allowed by the user'));
      }
    });

    test('does not ask before harmless buttons', () async {
      create([PhoneScreen([button(0, 'Absender'), button(1, 'Posture')])]);
      agent.onQuestion = (_) => fail('asked');
      await agent.run(
          'x', FakeBrain([tap(0), tap(1), done]), PhonePolicy.sensitive);
      expect(phone.calls, hasLength(2));
    });

    test('asks before Enter unless it searches', () async {
      create([PhoneScreen([button(0, '', editable: true, description: 'Search')])]);
      agent.onQuestion = (_) => fail('asked');
      await agent.run(
          'x', FakeBrain([act('press_enter'), done]), PhonePolicy.sensitive);
      expect(phone.calls, ['key enter']);

      create([PhoneScreen([button(0, '', editable: true, description: 'Message')])]);
      var asked = 0;
      agent.onQuestion = (_) {
        asked++;
        scheduleMicrotask(() => agent.answer(false));
      };
      await agent.run(
          'x', FakeBrain([act('press_enter'), done]), PhonePolicy.sensitive);
      expect(asked, 1);
      expect(phone.calls, isEmpty);
    });

    test('judges Enter by the focused field, not by what is typed', () async {
      Future<int> asked(List<ScreenNode> nodes) async {
        create([PhoneScreen(nodes)]);
        var count = 0;
        agent.onQuestion = (_) {
          count++;
          scheduleMicrotask(() => agent.answer(false));
        };
        await agent.run(
            'x', FakeBrain([act('press_enter'), done]), PhonePolicy.sensitive);
        return count;
      }

      ScreenNode field(int index, String text, String hint,
              {bool focused = false}) =>
          button(index, text,
              editable: true, focused: focused, description: hint);
      for (final typed in ['Besuchst du mich morgen?', "I'll find out"]) {
        expect(await asked([field(0, typed, 'Message')]), 1, reason: typed);
      }
      final search = field(0, '', 'Suchen');
      expect(await asked([search, field(1, 'Hi', 'Message', focused: true)]), 1);
      expect(await asked([search, field(1, 'Hi', 'Message')]), 1);
      expect(
          await asked([
            field(0, 'Tee', 'Suchen', focused: true),
            field(1, '', 'Message')
          ]),
          0);
    });

    test('asks before long labels and shows them in full', () async {
      const label = 'Mit einem Klick auf diese Schaltfläche jetzt '
          'kostenpflichtig bestellen';
      create([PhoneScreen([button(0, label)])]);
      final asked = <String>[];
      agent.onQuestion = (question) {
        asked.add(question);
        scheduleMicrotask(() => agent.answer(false));
      };
      await agent.run('x', FakeBrain([tap(0), done]), PhonePolicy.sensitive);
      expect(asked.single, contains(label));
      expect(phone.calls, isEmpty);
    });

    test('never taps where another button is by now', () async {
      for (final now in [
        button(0, 'Delete'),
        button(0, '', y: 300),
      ]) {
        create([PhoneScreen([button(0, now.text.isEmpty ? '' : 'Timer')]),
          PhoneScreen([now])]);
        final brain = FakeBrain([done])..hang = Completer<String>();
        final run = agent.run('x', brain, PhonePolicy.autonomous);
        await pumpEventQueue();
        agent.pause();
        phone.at = 1;
        brain.hang!.complete(tap(0));
        brain.hang = null;
        await pumpEventQueue();
        agent.resume();
        await run;
        expect(phone.calls, isEmpty);
        expect(brain.prompts.last, contains('-> FAILED'));
      }
    });

    test('follows a button that moved while the model was thinking', () async {
      create([PhoneScreen([button(0, 'Timer')]),
        PhoneScreen([button(0, 'News'), button(1, 'Timer', y: 100)])]);
      final brain = FakeBrain([done])..hang = Completer<String>();
      final run = agent.run('x', brain, PhonePolicy.sensitive);
      await pumpEventQueue();
      phone.at = 1;
      brain.hang!.complete(tap(0));
      brain.hang = null;
      await run;
      expect(phone.calls, ['tap 50 125']);
    });

    test('works again after a paused task was stopped', () async {
      create([home]);
      final brain = FakeBrain([])..hang = Completer<String>();
      final first = agent.run('x', brain, PhonePolicy.sensitive);
      await pumpEventQueue();
      agent
        ..pause()
        ..stop();
      expect((await first)!.outcome, PhoneOutcome.stopped);
      final second = await agent
          .run('y', FakeBrain([done]), PhonePolicy.sensitive)
          .timeout(const Duration(seconds: 2));
      expect(second!.outcome, PhoneOutcome.done);
    });

    test('does not tap when the screen changed during the question', () async {
      create([PhoneScreen([button(0, 'Send')]), PhoneScreen([button(0, 'Pay')])]);
      agent.onQuestion = (_) => scheduleMicrotask(() {
            phone.at = 1;
            agent.answer(true);
          });
      await agent.run('x', FakeBrain([tap(0), done]), PhonePolicy.sensitive);
      expect(phone.calls, isEmpty);
    });

    test('never types into password fields', () async {
      create([PhoneScreen([button(0, '', editable: true, password: true)])]);
      await agent.run(
          'x',
          FakeBrain([
            act('type_text', {'text': 'secret'}),
            done
          ]),
          PhonePolicy.autonomous);
      expect(phone.calls, isEmpty);
    });

    test('reports a scroll that moved nothing', () async {
      create([home]);
      final brain = FakeBrain([act('scroll', {'direction': 'down'}), done]);
      await agent.run('x', brain, PhonePolicy.sensitive);
      expect(phone.calls, ['scroll down', 'swipe down']);
      expect(brain.prompts.last, contains('scroll down -> no change'));
    });

    test('presses a switch only once in a row', () async {
      PhoneScreen toggle(bool on) => PhoneScreen([
            ScreenNode(
                index: 0,
                text: 'Dark theme',
                className: 'android.widget.Switch',
                clickable: true,
                checkable: true,
                checked: on,
                right: 100,
                bottom: 50),
          ]);
      create([toggle(false), toggle(true), toggle(false)]);
      final brain = FakeBrain([tap(0), tap(0), done])..switchStates = true;
      final run =
          await agent.run('Turn on dark mode', brain, PhonePolicy.autonomous);
      expect(run!.outcome, PhoneOutcome.done);
      expect(phone.calls, ['tap 50 25']);
      expect(brain.prompts.first, contains('"Dark theme" (toggle, not on)'));
      expect(brain.prompts.last, contains('"Dark theme" (toggle, on)'));
      expect(brain.prompts.last, contains('already switched'));
      expect(agent.suggestion!.steps, hasLength(1));
    });

    test('stops while the model is still thinking', () async {
      create([home]);
      final brain = FakeBrain([])..hang = Completer<String>();
      final run = agent.run('x', brain, PhonePolicy.sensitive);
      await pumpEventQueue();
      phone.buttons.add('stop');
      expect((await run)!.outcome, PhoneOutcome.stopped);
      expect(brain.cancelled, isTrue);
      expect(phone.calls, isEmpty);
      brain.hang!.complete(tap(0));
      await pumpEventQueue();
      expect(phone.calls, isEmpty);
    });

    test('pauses while PrivateLM is open and returns on resume', () async {
      create([home]);
      final brain = FakeBrain([done])..hang = Completer<String>();
      final run = agent.run('x', brain, PhonePolicy.sensitive);
      await pumpEventQueue();
      phone.own = true;
      brain.hang!.complete(done);
      brain.hang = null;
      await pumpEventQueue();
      expect(agent.paused, isTrue);
      agent.resume();
      expect((await run)!.outcome, PhoneOutcome.done);
      expect(phone.calls, ['hide']);
    });

    test('ends when the model repeats itself, rambles or never finishes',
        () async {
      create([home]);
      agent.maxSteps = 7;
      final stuck = await agent.run('x',
          FakeBrain([act('open_app', {'app': 'Missing'})]), PhonePolicy.sensitive);
      expect(stuck!.outcome, PhoneOutcome.failed);
      expect(stuck.result, 'Not finished after 7 steps.');
      expect(phone.calls, contains('swipe down'));
      expect(agent.memory.skills, isEmpty);

      final prose = await agent.run(
          'x', FakeBrain(['I would tap #0']), PhonePolicy.sensitive);
      expect(prose!.result, contains('no usable step'));

      phone.on = false;
      final off = await agent.run('x', FakeBrain([done]), PhonePolicy.sensitive);
      expect(off!.result, contains('Screen control is off'));
    });

    test('records training data only when asked', () async {
      final folder = await Directory.systemTemp.createTemp('phone_trace');
      addTearDown(() => folder.delete(recursive: true));
      phone = FakePhone([home]);
      agent = PhoneAgent(
          device: phone,
          memory: PhoneMemory(FakeStore()),
          trace: PhoneTrace(() async => folder))
        ..settle = Duration.zero;
      await agent.run('x', FakeBrain([done]), PhonePolicy.sensitive);
      expect(folder.listSync(), isEmpty);
      agent.recordTraces = true;
      await agent.run('x', FakeBrain([tap(0), done]), PhonePolicy.sensitive);
      final file = folder.listSync(recursive: true).whereType<File>().single;
      final lines = file.readAsLinesSync().map(jsonDecode).toList();
      expect(lines.map((line) => line['type']), ['step', 'step', 'outcome']);
      expect(lines.last['status'], 'success');
      expect(lines.first['messages'][0]['content'], PhoneAgent.systemPrompt);
    });
  });

  group('telegram', () {
    final now = DateTime(2026, 12, 30, 12);

    Future<(PhoneTelegram, List<String>, List<String>)> poll(
        List<(int chat, String text, Duration age)> messages,
        {String chat = '',
        String Function(PhoneTelegram)? code}) async {
      final received = <String>[], sent = <String>[];
      late final PhoneTelegram bot;
      var polls = 0;
      bot = PhoneTelegram(
          onMessage: (text) async => received.add(text),
          onPaired: (_) async {},
          now: () => now,
          client: () => MockClient((request) async {
                if (request.url.path.endsWith('sendMessage')) {
                  sent.add(jsonDecode(request.body)['text'] as String);
                  return http.Response('{}', 200);
                }
                if (polls++ > 0) return Completer<http.Response>().future;
                return http.Response(
                    jsonEncode({
                      'result': [
                        for (final (i, message) in messages.indexed)
                          {
                            'update_id': i,
                            'message': {
                              'chat': {'id': message.$1},
                              'date': now
                                      .subtract(message.$3)
                                      .millisecondsSinceEpoch ~/
                                  1000,
                              'text': message.$2 == 'CODE'
                                  ? bot.pairingCode
                                  : message.$2,
                            }
                          }
                      ]
                    }),
                    200);
              }));
      bot.start('token', chat);
      await pumpEventQueue();
      return (bot, received, sent);
    }

    test('pairs only with the code shown in the app', () async {
      final (bot, received, _) = await poll([
        (7, '/start', Duration.zero),
        (8, 'Open my photos', Duration.zero),
      ]);
      expect(bot.chat, isEmpty);
      expect(received, isEmpty);

      final (paired, tasks, _) = await poll([
        (7, 'CODE', Duration.zero),
        (8, 'Open my photos', Duration.zero),
        (7, 'Open the clock', Duration.zero),
      ]);
      expect(paired.chat, '7');
      expect(tasks, ['Open the clock']);
    });

    test('stops accepting codes after five wrong ones', () async {
      final (bot, _, _) = await poll([
        for (var i = 0; i < 5; i++) (9, '$i', Duration.zero),
        (9, 'CODE', Duration.zero),
      ]);
      expect(bot.chat, isEmpty);
    });

    test('does not count /start as a wrong code', () async {
      final (bot, _, _) = await poll([
        for (var i = 0; i < 6; i++) (7, '/start', Duration.zero),
        (7, 'CODE', Duration.zero),
      ]);
      expect(bot.chat, '7');
    });

    test('takes /stop while an answer is stuck, and starts over per bot',
        () async {
      final received = <String>[], polls = <String>[];
      late final PhoneTelegram bot;
      bot = PhoneTelegram(
          onMessage: (text) async {
            received.add(text);
            await bot.send('Starting');
          },
          onPaired: (_) async {},
          now: () => now,
          client: () => MockClient((request) async {
                if (!request.url.path.endsWith('getUpdates')) {
                  return Completer<http.Response>().future;
                }
                polls.add('${request.url.pathSegments.first} '
                    '${jsonDecode(request.body)['offset']}');
                if (polls.length > 1) return Completer<http.Response>().future;
                return http.Response(
                    jsonEncode({
                      'result': [
                        for (final (i, text) in ['Open the clock', '/stop'].indexed)
                          {
                            'update_id': 900 + i,
                            'message': {
                              'chat': {'id': 7},
                              'date': now.millisecondsSinceEpoch ~/ 1000,
                              'text': text,
                            }
                          }
                      ]
                    }),
                    200);
              }));
      bot.start('A', '7');
      await pumpEventQueue();
      expect(received, ['Open the clock', '/stop']);
      final code = bot.pairingCode;
      bot.start('B', '');
      await pumpEventQueue();
      expect(polls, ['botA 0', 'botA 902', 'botB 0']);
      expect(bot.pairingCode, isNot(code));
      bot.stop();
    });

    test('ignores tasks sent while the phone was away', () async {
      final (_, received, _) = await poll([
        (7, 'Send the mail', const Duration(hours: 3)),
        (7, '/status', const Duration(seconds: 5)),
      ], chat: '7');
      expect(received, ['/status']);
    });
  });

  test('planner sorts, finds, schedules and survives a restart', () async {
    final store = FakeStore();
    final scheduled = <String>[], cancelled = <int>[];
    PhonePlanner open() => PhonePlanner(store,
        schedule: (item) async {
          scheduled.add(item.title);
          return true;
        },
        cancel: (id) async => cancelled.add(id));
    final planner = open();
    await planner.add(PlannerKind.task, 'Later');
    await planner.add(PlannerKind.task, 'First', important: true);
    await planner.add(PlannerKind.note, 'Wi-Fi', body: 'Router in the hall');
    await planner.add(PlannerKind.reminder, 'Doctor',
        at: DateTime(2027, 1, 2, 9));
    expect(scheduled, ['Doctor']);

    final again = open();
    expect(again.of(PlannerKind.task).map((i) => i.title), ['First', 'Later']);
    expect(again.of(PlannerKind.note, search: 'router').single.title, 'Wi-Fi');
    final reminder = again.of(PlannerKind.reminder).single;
    expect(reminder.at, DateTime(2027, 1, 2, 9));
    await again.remove(reminder);
    expect(cancelled, [reminder.id]);
  });
}
