import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/server_monitor.dart';

void main() {
  late Duration now;
  late ServerMonitor monitor;

  setUp(() {
    now = Duration.zero;
    monitor = ServerMonitor(
        maxFinished: 3, maxEvents: 5, maxPreviewChars: 100, elapsed: () => now);
  });
  tearDown(() => monitor.dispose());

  void after(int ms) => now += Duration(milliseconds: ms);

  ServerRequest start(String id, {bool local = true}) => monitor.begin(
      id: id, endpoint: '/v1/chat/completions', fromThisDevice: local);

  void submit(ServerRequest r,
          {ServerEngine engine = ServerEngine.llama,
          String prompt = 'hi',
          bool merges = false}) =>
      r.submitted(
          engine: engine, model: 'm', prompt: prompt, mergesPieces: merges);

  test('measures waiting, prompt processing, first output and speed', () {
    final r = start('a');
    after(10);
    submit(r);
    expect(r.phase, ServerRequestPhase.waiting);
    after(500);
    expect(r.waitTime, const Duration(milliseconds: 500));
    r.engineStarted();
    after(1000);
    expect(r.phase, ServerRequestPhase.processing);
    expect(r.timeToFirstOutput, isNull);
    r.output('a');
    for (var i = 0; i < 10; i++) {
      after(100);
      r.output('b');
    }
    after(5000); // idle time afterwards must not lower the speed
    r.complete(status: 200);
    expect(r.waitTime, const Duration(milliseconds: 500));
    expect(r.processingTime, const Duration(seconds: 1));
    expect(r.timeToFirstOutput, const Duration(milliseconds: 1510));
    expect(r.outputTokens, 11);
    expect(r.tokensPerSecond, closeTo(10, 0.001));
    expect(r.duration, const Duration(milliseconds: 7510));
  });

  test('times each phase and keeps the one a cancelled request ended in', () {
    final r = start('a');
    after(20);
    expect(r.phaseTime, const Duration(milliseconds: 20));
    submit(r);
    after(40);
    expect(r.phaseTime, const Duration(milliseconds: 40));
    r.engineStarted();
    after(114500);
    expect(r.phaseTime, const Duration(milliseconds: 114500));
    expect(r.endedDuring, isNull);
    r.cancel('Client disconnected');
    after(60000);
    r
      ..engineStarted()
      ..output('late')
      ..complete();
    expect(r.phase, ServerRequestPhase.cancelled);
    expect(r.endedDuring, ServerRequestPhase.processing);
    expect(r.phaseTime, const Duration(milliseconds: 114500));
    expect(r.outputTokens, 0);
    expect(r.timeToFirstOutput, isNull);
    expect(monitor.active, isEmpty);
  });

  test('reports nothing it cannot measure', () {
    for (final engine in [
      ServerEngine.litert,
      ServerEngine.localmaxxer,
      ServerEngine.system,
      ServerEngine.mesh
    ]) {
      final r = start(engine.name);
      submit(r, engine: engine);
      after(10);
      r.output('one ');
      after(10);
      r.output('two ');
      expect(r.outputTokens, isNull);
      expect(r.tokensPerSecond, isNull);
      expect(r.outputChars, 8);
      if (!engine.observable) {
        expect(r.waitTime, isNull);
        expect(r.processingTime, isNull);
      }
    }
    final stops = start('stops');
    submit(stops, merges: true);
    stops.output('held back text');
    expect(stops.outputTokens, isNull, reason: 'pieces may hold many tokens');
  });

  test('keeps parallel requests apart and ends each one once', () {
    final a = start('a');
    final b = start('b');
    submit(a);
    submit(b, engine: ServerEngine.mesh);
    a.output('from a');
    b.output('from b');
    b.cancel('Client disconnected');
    b.output('late');
    b.complete();
    expect(monitor.active, [a]);
    expect(b.phase, ServerRequestPhase.cancelled);
    expect(b.outputChars, 6);
    expect(a.phase, ServerRequestPhase.generating);
  });

  test('history and events are bounded, newest first', () {
    for (var i = 0; i < 10; i++) {
      start('r$i').complete();
    }
    expect(monitor.finished.map((r) => r.id), ['r9', 'r8', 'r7']);
    expect(monitor.events, hasLength(5));
    final running = start('running');
    monitor.clearHistory();
    expect(monitor.finished, isEmpty);
    expect(monitor.events, isEmpty);
    expect(monitor.active, [running]);
  });

  group('content', () {
    test('is not recorded by default, not even hidden', () {
      final r = start('a');
      submit(r, prompt: 'private question');
      r.output('private answer');
      r.complete(text: 'private answer');
      monitor.captureContent = true;
      expect(r.promptPreview, isNull);
      expect(r.outputPreview, isNull);
      expect(monitor.events.map((e) => e.message).join(), isNot(contains('private')));
    });

    test('is never recorded for other devices', () {
      monitor.captureContent = true;
      final r = start('a', local: false);
      submit(r, prompt: 'private question');
      r.output('private answer');
      expect(r.promptPreview, isNull);
      expect(r.outputPreview, isNull);
    });

    test('is wiped when switched off', () {
      monitor.captureContent = true;
      final running = start('a');
      submit(running);
      running.output('text ');
      final done = start('b');
      submit(done);
      done.complete(text: 'done');
      monitor.captureContent = false;
      monitor.captureContent = true;
      expect([running.promptPreview, running.outputPreview], [null, null]);
      expect([done.promptPreview, done.outputPreview], [null, null]);
      running.output('later ');
      running.complete(text: 'text later ');
      expect(running.outputPreview, isNull);
      final next = start('c');
      submit(next);
      expect(next.promptPreview, 'hi', reason: 'new requests are recorded');
    });

    test('text from while it was off never appears later', () {
      final streamed = start('a');
      final single = start('b');
      submit(streamed, prompt: 'private question');
      submit(single, prompt: 'private question');
      streamed.output('private answer ');
      monitor.captureContent = true;
      streamed.output('more private ');
      streamed.complete();
      single.complete(text: 'private answer');
      for (final r in monitor.finished) {
        expect(r.promptPreview, isNull);
        expect(r.outputPreview, isNull);
      }
    });

    test('is truncated: prompt keeps its start, output its end', () {
      monitor.captureContent = true;
      final r = start('a');
      submit(r, prompt: 'begin ${'x ' * 5000}end');
      for (var i = 0; i < 2000; i++) {
        r.output('w$i ');
      }
      r.complete();
      expect(r.promptPreview, startsWith('begin'));
      expect(r.promptPreview!.length, lessThanOrEqualTo(100));
      expect(r.promptTruncated, isTrue);
      expect(r.outputPreview, endsWith('w1999 '));
      expect(r.outputPreview!.length, lessThanOrEqualTo(100));
      expect(r.outputTruncated, isTrue);
    });

    test('masks secrets, also when streamed in pieces or cut', () {
      monitor.captureContent = true;
      monitor.secrets = () => ['my own server key'];
      const secret = 'sk-abcdefghijklmnopqrstuvwxyz0123456789';
      for (var padding = 0; padding < 420; padding += 7) {
        final r = start('p$padding');
        submit(r);
        for (final c in '${'ab ' * padding}key $secret tail'.split('')) {
          r.output(c);
          expect(r.outputPreview, isNot(contains('abcdefgh')));
        }
        r.output(' ${'cd ' * 200}');
        expect(r.outputPreview, isNot(contains('0123456789')));
        r.complete();
      }
    });

    test('masks common credential and personal formats', () {
      final masked = maskPreview(
        'Passwort: geheim123! password is hunter22 api_key="k-1234" '
        'ghp_abcdefghijklmnop AKIAABCDEFGHIJKLMNOP someone@example.org '
        'https://user:hunter22@host/ DE89 3704 0044 0532 0130 00 '
        '4111 1111 1111 1111 Bearer abc.def my own server key\n'
        '-----BEGIN PRIVATE KEY-----\nMIIabc\n-----END PRIVATE KEY-----',
        secrets: ['my own server key'],
      );
      for (final leak in [
        'geheim123', 'hunter22', 'k-1234', 'abcdefghijklmnop',
        'ABCDEFGHIJKLMNOP', 'someone', '3704', '1111', 'abc.def',
        'own server', 'MIIabc', //
      ]) {
        expect(masked, isNot(contains(leak)));
      }
      const plain = 'The token count is 512 and max_tokens: 100. Hello!';
      expect(maskPreview(plain), plain);
    });
  });

  testWidgets('batches output notifications, reports phases at once',
      (tester) async {
    var notified = 0;
    monitor.addListener(() => notified++);
    final r = start('a');
    submit(r);
    r.engineStarted();
    r.output('x');
    notified = 0;
    for (var i = 0; i < 100; i++) {
      r.output('x');
    }
    expect(notified, 0);
    await tester.pump(const Duration(milliseconds: 300));
    expect(notified, 1);
    r.complete();
    expect(notified, 2);
  });
}
