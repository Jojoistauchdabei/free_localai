import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/services/app_log_service.dart';
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/t3_agent_service.dart';

class _Thread {
  _Thread(this.id, this.mode);
  final String id;
  final String mode;
  final events = <Map>[];
  final runs = <String, Map>{};
  final messages = <String, Map>{};
  final items = <String, Map>{};
  final requests = <String, Map>{};
}

/// Follows the rules of the real T3 server (0.1.19 nightly): a thread stream
/// stops after 8 unacknowledged chunks, a cursor at the newest event yields no
/// first chunk, a cursor behind it replays the events in between, and a
/// repeated command id is not executed twice.
class _Server {
  final threads = <String, _Thread>{};
  final commands = <Map>[];
  final sockets = <_Socket>[];
  final commandIds = <String>{};
  void Function(_Thread thread, Map message)? onMessage;

  /// Drop the socket after accepting a message, before confirming it.
  bool dropOnDispatch = false;

  Iterable<Map> of(String type) => commands.where((c) => c['type'] == type);

  void emit(_Thread t, String type, Map payload) {
    final store = switch (type) {
      'run.created' || 'run.updated' => t.runs,
      'message.updated' => t.messages,
      'turn-item.updated' => t.items,
      _ => t.requests,
    };
    final id = payload['id'] as String;
    final record = {...?store[id], ...payload};
    store[id] = record;
    t.events.add({
      'kind': 'event',
      'sequence': t.events.length + 1,
      'event': {'threadId': t.id, 'type': type, 'payload': record},
    });
    for (final socket in sockets) {
      socket.push(t, t.events.last);
    }
  }

  String startRun(_Thread t, Map message, {String status = 'running'}) {
    final run = 'run-${t.runs.length + 1}-${t.id}';
    emit(t, 'message.updated',
        {'id': message['messageId'], 'role': 'user', 'runId': run});
    emit(t, 'run.created',
        {'id': run, 'userMessageId': message['messageId'], 'status': status});
    return run;
  }

  void say(_Thread t, String run, String item, String text) =>
      emit(t, 'turn-item.updated', {
        'id': item,
        'runId': run,
        'type': 'assistant_message',
        'text': text,
      });

  void end(_Thread t, String run, [String status = 'completed']) =>
      emit(t, 'run.updated', {'id': run, 'status': status});

  Map snapshot(_Thread t) => {
        'kind': 'snapshot',
        'snapshotSequence': t.events.length,
        'projection': projection(t),
      };

  Map projection(_Thread t) => {
        'thread': {'id': t.id, 'projectId': 'p', 'runtimeMode': t.mode},
        'runs': [...t.runs.values],
        'messages': [...t.messages.values],
        'turnItems': [...t.items.values],
        'runtimeRequests': [...t.requests.values],
      };
}

class _Stream {
  _Stream(this.thread);
  final _Thread thread;
  final queue = <Map>[];
  int unacked = 0;
}

class _Socket implements T3WsChannel {
  _Socket(this.server);
  final _Server server;
  final _out = StreamController<String>.broadcast();
  final streams = <int, _Stream>{};

  @override
  Future<void> get ready => Future.value();
  @override
  Stream<String> get messages => _out.stream;
  @override
  Future<void> close() async {
    streams.clear();
    if (!_out.isClosed) await _out.close();
  }

  void push(_Thread t, Map item) {
    for (final MapEntry(:key, :value) in streams.entries) {
      if (value.thread != t) continue;
      value.queue.add(item);
      _flush(key, value);
    }
  }

  void _flush(int id, _Stream stream) {
    while (stream.queue.isNotEmpty && stream.unacked < 8) {
      stream.unacked++;
      _write({
        '_tag': 'Chunk',
        'requestId': id,
        'values': [stream.queue.removeAt(0)],
      });
    }
  }

  void _write(Map frame) {
    if (!_out.isClosed) _out.add(jsonEncode(frame));
  }

  @override
  void send(String message) {
    if (_out.isClosed) return;
    final frame = jsonDecode(message) as Map;
    switch (frame['_tag']) {
      case 'Ping':
        _write({'_tag': 'Pong'});
      case 'Ack':
        final stream = streams[frame['requestId']];
        if (stream == null) return;
        stream.unacked--;
        _flush(frame['requestId'] as int, stream);
      case 'Interrupt':
        streams.remove(frame['requestId']);
      case 'Request':
        _request(frame['id'] as int, '${frame['tag']}', frame['payload'] as Map);
    }
  }

  void _request(int id, String tag, Map payload) {
    void exit(Map exit) => _write({'_tag': 'Exit', 'requestId': id, 'exit': exit});
    void ok(Object value) => exit({'_tag': 'Success', 'value': value});
    void failed(String message) => exit({
          '_tag': 'Failure',
          'cause': [
            {
              '_tag': 'Fail',
              'error': {'message': message},
            },
          ],
        });
    final thread = server.threads[payload['threadId']];
    if (tag != 'orchestration.launchThread' && thread == null) {
      return failed('no such thread');
    }
    switch (tag) {
      case 'orchestration.launchThread':
        final id = 't${server.threads.length + 1}';
        server.threads[id] = _Thread(id, payload['runtimeMode'] as String);
        ok({'threadId': id});
      case 'orchestration.getThreadProjection':
        ok(server.projection(thread!));
      case 'orchestration.subscribeThread':
        final stream = streams[id] = _Stream(thread!);
        final after = payload['afterSequence'] as int?;
        stream.queue.addAll(
            after == null ? [server.snapshot(thread)] : thread.events.skip(after));
        _flush(id, stream);
      case 'orchestration.dispatchCommand':
        final fresh = server.commandIds.add(payload['commandId'] as String);
        if (fresh) server.commands.add(payload);
        if (fresh && payload['type'] == 'message.dispatch') {
          server.onMessage?.call(thread!, payload);
          if (server.dropOnDispatch) {
            server.dropOnDispatch = false;
            unawaited(close());
            return;
          }
        }
        ok({'sequence': thread!.events.length});
        if (payload['type'] == 'run.interrupt') {
          server.end(thread, payload['runId'] as String, 'interrupted');
        }
        if (payload['type'] == 'runtime-request.respond') {
          server.emit(thread, 'runtime-request.updated',
              {'id': payload['requestId'], 'status': 'resolved'});
        }
    }
  }
}

void main() {
  late Directory dir;
  late _Server server;
  late T3AgentService service;
  const settle = Future<void>.delayed;
  const tick = Duration(milliseconds: 40);

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('t3_session_protocol');
    Hive.init(dir.path);
    final hive = await HiveService().init();
    Get.put(hive);
    Get.put(AppLogService());
    await hive.settingsBox.putAll({
      AppConstants.keyT3ServerUrl: 'http://127.0.0.1:1',
      AppConstants.keyT3Token: 'token',
      AppConstants.keyT3ProjectId: 'p',
      AppConstants.keyT3ProviderInstanceId: 'opencode',
      AppConstants.keyT3ModelId: 'opencode/m',
    });
    server = _Server();
    service = Get.put(T3AgentService(
      connectSocket: (_) async {
        final socket = _Socket(server);
        server.sockets.add(socket);
        return socket;
      },
      httpClient:
          MockClient((_) async => http.Response('{"ticket":"x"}', 200)),
      startAutomatically: false,
    ));
  });

  tearDown(() async {
    await service.disconnect();
    Get.reset();
    await Hive.deleteFromDisk();
    await dir.delete(recursive: true);
  });

  void echo() => server.onMessage = (t, m) {
        final run = server.startRun(t, m);
        server.say(t, run, 'i-$run', 'answer to ${m['text']}');
        server.end(t, run);
      };

  test('a long answer streams completely, text of several steps included',
      () async {
    server.onMessage = (t, m) {
      final run = server.startRun(t, m);
      for (var i = 1; i <= 50; i++) {
        server.say(t, run, 'a', 'x' * i);
      }
      server.say(t, run, 'b', 'done');
      server.end(t, run);
    };
    final tokens = StringBuffer();
    final reply = await service
        .sendMessage(text: 'q', chatId: 'c', onToken: tokens.write)
        .timeout(const Duration(seconds: 5));
    expect(reply, '${'x' * 50}\n\ndone');
    expect(tokens.toString(), reply);
  });

  test('every message gets its own answer on the same thread', () async {
    echo();
    for (final text in ['one', 'two', 'three']) {
      expect(
        await service
            .sendMessage(text: text, chatId: 'c')
            .timeout(const Duration(seconds: 5)),
        'answer to $text',
      );
    }
    expect(server.threads, hasLength(1));
  });

  test('each chat has its own thread and chats run in parallel', () async {
    final open = <String, void Function()>{};
    server.onMessage = (t, m) {
      final run = server.startRun(t, m);
      open['${m['text']}'] = () {
        server.say(t, run, 'i', 'answer to ${m['text']}');
        server.end(t, run);
      };
    };
    final a = service.sendMessage(text: 'a', chatId: 'A');
    final b = service.sendMessage(text: 'b', chatId: 'B');
    await settle(tick);
    expect(open.keys, unorderedEquals(['a', 'b']));
    open['b']!();
    expect(await b, 'answer to b');
    open['a']!();
    expect(await a, 'answer to a');
    expect(server.threads, hasLength(2));

    await service.forgetChat('A');
    echo();
    await service.sendMessage(text: 'again', chatId: 'A');
    await service.sendMessage(text: 'again', chatId: 'B');
    expect(server.threads, hasLength(3));
  });

  test('stop interrupts the run and its late text stays out of the next answer',
      () async {
    late String first;
    server.onMessage = (t, m) {
      first = server.startRun(t, m);
      server.say(t, first, 'i1', 'partial');
    };
    final handle = GenerationHandle();
    final stopped =
        service.sendMessage(text: 'one', chatId: 'c', handle: handle);
    await settle(tick);
    handle.cancel();
    expect(await stopped, 'partial');

    server.onMessage = (t, m) {
      final run = server.startRun(t, m);
      server.say(t, first, 'i1', 'partial and late');
      server.say(t, run, 'i2', 'second');
      server.end(t, run);
    };
    final tokens = <String>[];
    expect(
      await service.sendMessage(
          text: 'two', chatId: 'c', onToken: tokens.add),
      'second',
    );
    expect(tokens, ['second']);
    expect(server.of('run.interrupt').single['runId'], first);
  });

  test('stop before the server reported the run still interrupts it', () async {
    late void Function() start;
    server.onMessage = (t, m) => start = () => server.startRun(t, m);
    final handle = GenerationHandle();
    final stopped =
        service.sendMessage(text: 'one', chatId: 'c', handle: handle);
    await settle(tick);
    handle.cancel();
    expect(await stopped, '');
    expect(server.of('run.interrupt'), isEmpty);
    start();
    await settle(tick);
    expect(server.of('run.interrupt'), hasLength(1));
  });

  test('a message waits behind a run that is still active', () async {
    echo();
    await service.sendMessage(text: 'one', chatId: 'c');
    final thread = server.threads.values.single;
    server.emit(thread, 'run.created',
        {'id': 'other', 'userMessageId': 'elsewhere', 'status': 'running'});
    expect(await service.sendMessage(text: 'two', chatId: 'c'),
        'answer to two');
    expect(server.of('message.dispatch').map((c) => c['dispatchMode']['type']),
        ['start_immediately', 'queue_after_active']);
  });

  test('an answer finished during a connection loss is not lost', () async {
    server.onMessage = (t, m) {
      final run = server.startRun(t, m);
      server.say(t, run, 'i', 'half');
      Timer(tick, () {
        unawaited(server.sockets.last.close());
        server.say(t, run, 'i', 'half and the rest');
        server.end(t, run);
      });
    };
    final tokens = <String>[];
    final reply = await service
        .sendMessage(text: 'q', chatId: 'c', onToken: tokens.add)
        .timeout(const Duration(seconds: 10));
    expect(reply, 'half and the rest');
    expect(tokens, ['half', ' and the rest']);
    expect(server.of('message.dispatch'), hasLength(1));
  });

  test('a drop while sending does not run the message twice', () async {
    echo();
    server.dropOnDispatch = true;
    expect(
      await service
          .sendMessage(text: 'q', chatId: 'c')
          .timeout(const Duration(seconds: 10)),
      'answer to q',
    );
    expect(server.threads.values.single.runs, hasLength(1));
  });

  test('a failed run reports the reason', () async {
    server.onMessage = (t, m) {
      final run = server.startRun(t, m);
      server.emit(t, 'turn-item.updated', {
        'id': 'e',
        'runId': run,
        'type': 'error',
        'failure': {'message': 'Usage limit reached'},
      });
      server.end(t, run, 'failed');
    };
    await expectLater(
      service.sendMessage(text: 'q', chatId: 'c'),
      throwsA(predicate((e) => '$e' == 'T3 Code: Usage limit reached')),
    );
  });

  group('approvals', () {
    late String run;
    late _Thread thread;

    Future<void> ask(Map item, {String kind = 'command'}) async {
      server.onMessage = (t, m) {
        thread = t;
        run = server.startRun(t, m, status: 'waiting');
        server.emit(t, 'runtime-request.updated',
            {'id': 'r1', 'kind': kind, 'status': 'pending'});
        server.emit(t, 'turn-item.updated',
            {'id': 'i1', 'runId': run, 'requestId': 'r1', ...item});
      };
    }

    test('are shown and only answered by the user', () async {
      await ask({'type': 'approval_request', 'prompt': 'rm -rf build'});
      final reply = service.sendMessage(text: 'q', chatId: 'c');
      await settle(tick);
      final request = service.approvals.single;
      expect(request.chatId, 'c');
      expect(request.details, 'rm -rf build');
      expect(request.canApprove, isTrue);
      expect(server.of('runtime-request.respond'), isEmpty);

      await request.approve();
      expect(service.approvals, isEmpty);
      final sent = server.of('runtime-request.respond').single;
      expect(sent['decision'], 'accept');
      expect(sent['requestId'], 'r1');
      await expectLater(request.approve(), throwsA(isA<T3Exception>()));

      server.say(thread, run, 'a', 'ok');
      server.end(thread, run);
      expect(await reply, 'ok');
    });

    test('deny declines, stop removes them', () async {
      await ask({'type': 'approval_request', 'prompt': 'ls'});
      final handle = GenerationHandle();
      final reply =
          service.sendMessage(text: 'q', chatId: 'c', handle: handle);
      await settle(tick);
      await service.approvals.single.deny();
      expect(server.of('runtime-request.respond').single['decision'], 'decline');
      server.emit(thread, 'runtime-request.updated',
          {'id': 'r2', 'kind': 'command', 'status': 'pending'});
      await settle(tick);
      expect(service.approvals.single.id, 'r2');
      handle.cancel();
      await reply;
      expect(service.approvals, isEmpty);
    });

    test('nothing is approved blindly or for longer than once', () async {
      await ask({
        'type': 'approval_request',
        'prompt': 'git push',
        'options': [
          {'decision': 'acceptForSession', 'label': 'Always'},
          {'decision': 'cancel', 'label': 'Cancel'},
        ],
      });
      final reply = service.sendMessage(text: 'q', chatId: 'c');
      await settle(tick);
      server.emit(thread, 'runtime-request.updated',
          {'id': 'r2', 'kind': 'command', 'status': 'pending'});
      await settle(tick);
      expect(service.approvals.map((a) => a.canApprove), [false, false]);
      await expectLater(
          service.approvals.first.approve(), throwsA(isA<T3Exception>()));
      expect(server.of('runtime-request.respond'), isEmpty);
      await service.approvals.first.deny();
      expect(server.of('runtime-request.respond').single['decision'], 'cancel');
      server.end(thread, run);
      await reply;
      expect(service.approvals, isEmpty);
    });
  });
}
