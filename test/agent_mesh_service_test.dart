import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:privatelm/models/agent_mesh_host.dart';
import 'package:privatelm/services/agent_mesh_service.dart';
import 'package:privatelm/services/app_log_service.dart';
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/hive_service.dart';

class FakeAgentMeshClient implements AgentMeshClient {
  final Map<String, String> responses;
  final List<String> commands = [];
  int closeCount = 0;

  FakeAgentMeshClient({Map<String, String> responses = const {}})
      : responses = Map.of(responses);

  @override
  Future<String> run(String command) async {
    commands.add(command);
    for (final entry in responses.entries) {
      if (command.contains(entry.key)) return entry.value;
    }
    return '';
  }

  final _done = Completer<void>();

  @override
  Future<void> get done => _done.future;

  /// The connection breaks without anyone closing it.
  void drop() => _done.complete();

  @override
  Future<void> close() async {
    closeCount++;
  }
}

/// An agent in a terminal: after a message, each capture shows the next of
/// [frames]; the last one stays.
class FakeTerminal extends FakeAgentMeshClient {
  FakeTerminal(this.before, this.frames, {this.statuses = const []});
  final String before;
  final List<String> frames;
  final List<String> statuses;
  int sent = 0;
  int shown = 0;
  bool hang = false;
  void Function()? onCapture;

  @override
  Future<String> run(String command) async {
    commands.add(command);
    if (hang) return Completer<String>().future;
    if (command == 'agentctl list') {
      return 'brain\t${shown < statuses.length && sent > 0 ? statuses[shown] : 'running'}';
    }
    if (command.startsWith('agentctl send')) {
      sent++;
      shown = 0;
      return '';
    }
    onCapture?.call();
    if (sent == 0) return before;
    return frames[shown < frames.length ? shown++ : frames.length - 1];
  }
}

void main() {
  late Directory dir;
  late AgentMeshService mesh;
  late FakeAgentMeshClient fake;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('agent_mesh_test');
    Hive.init(dir.path);
    final hive = await HiveService().init();
    Get.put(hive);
    Get.put(AppLogService());

    fake = FakeAgentMeshClient();
    mesh = AgentMeshService(sshConnector: (host) async => fake);
    Get.put(mesh);
    await mesh.addHost(
      host: AgentMeshHost(id: 'host-1', host: 'vm.lan', port: 22, user: 'root'),
    );
    await mesh.connect('host-1');
  });

  tearDown(() async {
    Get.reset();
    await Hive.deleteFromDisk();
    await dir.delete(recursive: true);
  });

  test('a server keeps the host key of its first connection', () async {
    final hive = Get.find<HiveService>();
    AgentMeshHost at(int port) => AgentMeshHost(
        id: 'host-$port', host: 'vm.lan', port: port, user: 'root');
    Future<bool> trust(int port, String key) =>
        AgentMeshService.trustHostKey(hive, at(port), key);
    expect(await trust(22, 'SHA256:a'), isTrue);
    expect(await trust(22, 'SHA256:a'), isTrue);
    expect(await trust(22, 'SHA256:b'), isFalse);
    expect(await trust(22, 'SHA256:a'), isTrue, reason: 'b was not stored');
    expect(await trust(2222, 'SHA256:b'), isTrue, reason: 'another server');

    await mesh.addHost(
        host: AgentMeshHost(
            id: 'second-user', host: 'vm.lan', port: 22, user: 'me'));
    await mesh.removeHost('second-user');
    expect(await trust(22, 'SHA256:b'), isFalse, reason: 'host-1 still uses it');
    await mesh.removeHost('host-1');
    expect(await trust(22, 'SHA256:b'), isTrue);
  });

  test(
    'connect marks the host connected and sets it as current host',
    () async {
      await mesh.connect('host-1');
      expect(mesh.isConnected.value, isTrue);
      expect(mesh.status.value, 'connected');
      expect(mesh.currentHostId.value, 'host-1');
      expect(mesh.currentHost?.host, 'vm.lan');
    },
  );

  test(
    'disconnect clears isConnected and reconnect resumes the current host',
    () async {
      await mesh.connect('host-1');
      expect(mesh.isConnected.value, isTrue);

      await mesh.disconnect();
      expect(mesh.isConnected.value, isFalse);
      expect(mesh.status.value, 'disconnected');
      expect(mesh.currentHostId.value, 'host-1');

      await mesh.reconnect();
      expect(mesh.isConnected.value, isTrue);
      expect(mesh.status.value, 'connected');
    },
  );

  test('list parses the agentctl output', () async {
    fake.responses['agentctl list'] = 'web\tidle\nbrain\trunning';
    final sessions = await mesh.list();
    expect(sessions.map((s) => s.id), ['web', 'brain']);
    expect(sessions.map((s) => s.name), ['web', 'brain']);
    expect(sessions.map((s) => s.status), ['idle', 'running']);
    expect(sessions.map((s) => s.host), ['host-1', 'host-1']);
  });

  test('send runs agentctl send with the base64 message', () async {
    await mesh.send('web', 'hello there');
    expect(fake.commands, hasLength(1));
    expect(fake.commands.single, startsWith("agentctl send 'web' "));
    expect(
      fake.commands.single,
      contains(base64Encode(utf8.encode('hello there'))),
    );
  });

  test('capture returns the agentctl output', () async {
    fake.responses['agentctl capture'] = 'agent says hi';
    expect(await mesh.capture('web'), 'agent says hi');
    expect(fake.commands.single, "agentctl capture 'web'");
  });

  group('ask', () {
    AgentMeshService serviceFor(List<FakeAgentMeshClient> clients) {
      var next = 0;
      final service = AgentMeshService(
        sshConnector: (_) async => clients[next++],
        pollInterval: const Duration(milliseconds: 1),
        commandTimeout: const Duration(milliseconds: 200),
        reconnectDelay: Duration.zero,
      );
      service.currentHostId.value = 'host-1';
      return service;
    }

    test('waits for the answer and returns only new text', () async {
      final terminal = FakeTerminal('old answer\n\n> \n? for help', [
        'old answer\n\n> 2+2?\n\n* Thinking 1\n\n> \n? for help',
        'old answer\n\n> 2+2?\n\nFour.\n\n* Thinking 2\n\n> \n? for help',
        'old answer\n\n> 2+2?\n\nFour.\nReally.\n\n> \n? for help',
      ]);
      final service = serviceFor([terminal]);
      final tokens = StringBuffer();
      final reply = await service.ask('', '2+2?', onToken: tokens.write);
      expect(reply, 'Four.\nReally.');
      expect(tokens.toString(), reply);
      expect(service.activeAgentName.value, 'brain');
      expect(terminal.sent, 1);
    });

    test('a silent agent is not done while it reports busy', () async {
      final service = serviceFor([
        FakeTerminal(r'$', [
          for (var i = 0; i < 40; i++) '\$ go\nworking on it',
          '\$ go\nworking on it\ndone\n\$',
        ], statuses: [
          for (var i = 0; i < 40; i++) 'busy'
        ]),
      ]);
      expect(await service.ask('brain', 'go'), 'working on it\ndone');
    });

    test('keeps lines that scrolled off the screen', () async {
      final all = ['> list', for (var i = 1; i <= 200; i++) 'line $i'];
      final service = serviceFor([
        FakeTerminal('hello\n>', [
          for (var end = 5; end <= all.length; end += 7)
            '${all.sublist(end > 20 ? end - 20 : 0, end).join('\n')}\n>',
          '${all.sublist(all.length - 20).join('\n')}\n>',
        ]),
      ]);
      expect(await service.ask('brain', 'list'), all.skip(1).join('\n'));
    });

    test('goes on reading after a lost connection, sends once', () async {
      final first = FakeTerminal('ready', ['ready\nhi']);
      final second = FakeTerminal('', ['ready\nhi\nanswer'])..sent = 1;
      first.onCapture = () {
        if (first.sent > 0) first.drop();
      };
      final service = serviceFor([first, second]);
      expect(await service.ask('brain', 'hi'), 'answer');
      expect(first.sent, 1);
      expect(second.commands.where((c) => c.contains(' send ')), isEmpty);
      expect(service.isConnected.value, isTrue);
    });

    test('stop returns at once and frees the agent', () async {
      final terminal = FakeTerminal('ready', ['ready\nhi']);
      final service = serviceFor([terminal]);
      final handle = GenerationHandle();
      final reply = service.ask('brain', 'hi', handle: handle);
      await Future.delayed(const Duration(milliseconds: 20));
      handle.cancel();
      expect(await reply, '');
      terminal
        ..sent = 0
        ..frames[0] = 'ready\nhi\nsecond';
      final next = service.ask('brain', 'hi');
      expect(await next, 'second');
    });

    test('questions to one agent run one after the other', () async {
      final terminal = FakeTerminal('ready', ['ready\nhi\nanswer']);
      final service = serviceFor([terminal]);
      final waiting = <bool>[];
      final one = service.ask('brain', 'hi');
      final two = service.ask(
        'brain',
        'hi',
        handle: GenerationHandle()..onWaiting = waiting.add,
      );
      expect(await one, 'answer');
      expect(waiting, contains(true));
      await service.disconnect();
      await expectLater(two, throwsStateError);
    });

    test('a host that stops answering ends in an error', () async {
      final service = serviceFor([
        FakeTerminal('', [''])..hang = true
      ]);
      await expectLater(service.ask('brain', 'hi'), throwsStateError);
      expect(service.isConnected.value, isFalse);
    });
  });

  test('a dropped connection is no longer shown as connected', () async {
    fake.drop();
    await Future.delayed(Duration.zero);
    expect(mesh.isConnected.value, isFalse);
    expect(mesh.status.value, 'disconnected');
    expect(fake.closeCount, 1);
  });

  test('a message above the command line limit is refused', () async {
    await expectLater(mesh.send('web', 'a' * 100000), throwsStateError);
    expect(fake.commands, isEmpty);
  });

  test('send and capture address the same agent', () async {
    await mesh.send('brain', 'question');
    expect(fake.commands.single, startsWith("agentctl send 'brain' "));
    fake.responses['agentctl capture'] = 'the answer';
    expect(await mesh.capture('brain'), 'the answer');
  });

  test('create and kill run the guest commands', () async {
    await mesh.create('new-agent', 'claude --all');
    expect(fake.commands.single, "agentctl create 'new-agent' 'claude --all'");
    await mesh.kill('new-agent');
    expect(fake.commands[1], "agentctl kill 'new-agent'");
  });

  test('addHost auto-selects the first host', () async {
    expect(mesh.currentHostId.value, 'host-1');
    expect(mesh.hosts, hasLength(1));
    expect(mesh.hosts.first.id, 'host-1');
  });

  test('hosts survive a new service instance', () async {
    final mesh2 = AgentMeshService(sshConnector: (host) async => fake);
    expect(mesh2.hosts, hasLength(1));
    expect(mesh2.hosts.first.id, 'host-1');
    expect(mesh2.hosts.first.host, 'vm.lan');
  });
  test(
    'changing selected host closes the old SSH client and clears its agent',
    () async {
      await mesh.setActiveAgent('brain');
      await mesh.addHost(
        host: AgentMeshHost(
          id: 'host-2',
          host: 'other.lan',
          port: 22,
          user: 'user',
        ),
      );
      final before = fake.closeCount;
      await mesh.setCurrentHost('host-2');
      expect(mesh.currentHostId.value, 'host-2');
      expect(mesh.activeAgentName.value, isNull);
      expect(mesh.isConnected.value, isFalse);
      expect(fake.closeCount, before + 1);
      await expectLater(mesh.send('brain', 'wrong host'), throwsStateError);
      expect(fake.commands, isEmpty);
    },
  );

  test(
    'removing the connected host disconnects and clears selection',
    () async {
      await mesh.setActiveAgent('brain');
      final before = fake.closeCount;
      await mesh.removeHost('host-1');
      expect(mesh.currentHostId.value, isNull);
      expect(mesh.activeAgentName.value, isNull);
      expect(mesh.isConnected.value, isFalse);
      expect(fake.closeCount, before + 1);
      await expectLater(mesh.capture('brain'), throwsStateError);
    },
  );

  test(
    'editing the connected host invalidates its old SSH connection',
    () async {
      await mesh.addHost(
        host: AgentMeshHost(
          id: 'host-1',
          host: 'new-host.lan',
          port: 22,
          user: 'root',
        ),
      );
      expect(mesh.currentHost?.host, 'new-host.lan');
      expect(mesh.isConnected.value, isFalse);
      await expectLater(mesh.send('brain', 'wrong host'), throwsStateError);
    },
  );

  test(
    'late connection cannot override a newer selected and connected host',
    () async {
      await mesh.addHost(
        host: AgentMeshHost(
          id: 'host-2',
          host: 'other.lan',
          port: 22,
          user: 'user',
        ),
      );
      final started = Completer<void>();
      final first = Completer<AgentMeshClient>();
      final old = FakeAgentMeshClient();
      final newer = FakeAgentMeshClient();
      final service = AgentMeshService(
        sshConnector: (host) {
          if (host.id == 'host-1') {
            started.complete();
            return first.future;
          }
          return Future.value(newer);
        },
      );
      final one = service.connect('host-1');
      await started.future;
      await service.connect('host-2');
      first.complete(old);
      await one;
      expect(old.closeCount, 1);
      expect(service.currentHostId.value, 'host-2');
      expect(service.isConnected.value, isTrue);
      await service.send('brain', 'right host');
      expect(newer.commands, hasLength(1));
      expect(old.commands, isEmpty);
      await service.disconnect();
    },
  );

  test('disconnect while connecting closes a late SSH client', () async {
    final started = Completer<void>();
    final pending = Completer<AgentMeshClient>();
    final lateClient = FakeAgentMeshClient();
    final service = AgentMeshService(
      sshConnector: (_) {
        started.complete();
        return pending.future;
      },
    );
    final connection = service.connect('host-1');
    await started.future;
    await service.disconnect();
    pending.complete(lateClient);
    await connection;
    expect(lateClient.closeCount, 1);
    expect(service.isConnected.value, isFalse);
    expect(service.status.value, 'disconnected');
  });

  test('empty agent input retains its explicit shell argument', () async {
    await mesh.send('brain', '');
    expect(fake.commands.single, "agentctl send 'brain' ''");
  });
}
