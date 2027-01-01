import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:get/get.dart';
import 'package:uuid/uuid.dart';

import '../core/constants.dart';
import '../models/agent_mesh_host.dart';
import '../models/agent_session.dart';
import 'agent_mesh_transcript.dart';
import 'app_log_service.dart';
import 'generation_handle.dart';
import 'hive_service.dart';

/// The narrow SSH client the mesh uses. [SshAgentMeshClient] adapts a real
/// [SSHClient]; tests inject a fake instead.
abstract class AgentMeshClient {
  Future<String> run(String command);
  Future<void> close();

  /// Completes (possibly with an error) when the connection is gone.
  Future<void> get done;
}

class _SshAgentMeshClient implements AgentMeshClient {
  _SshAgentMeshClient(this._client);
  final SSHClient _client;

  @override
  Future<String> run(String command) async {
    final result = await _client.runWithResult(command);
    // No exit code means the connection ended before the command did.
    if (result.exitCode != 0 || result.exitSignal != null) {
      // Do not mistake SSH stderr for successful agent output. Leave the
      // command itself (which may contain private prompts) out of the error.
      throw StateError(
        'Remote agent command failed (exit code ${result.exitCode ?? 'unknown'}).',
      );
    }
    return utf8.decode(result.stdout, allowMalformed: true).trimRight();
  }

  @override
  Future<void> close() => _client.close();

  @override
  Future<void> get done => _client.done;
}

typedef AgentMeshSshConnector = Future<AgentMeshClient> Function(
  AgentMeshHost host,
);

/// Agent Mesh — remote coding agents running as tmux sessions on an SSH host.
/// Commands reach the agents through the guest-side `agentctl` script:
/// `agentctl list`, `agentctl send <name> <base64-text>`,
/// `agentctl capture <name>`, `agentctl create <name> <cmd>`,
/// `agentctl kill <name>`.
class AgentMeshService extends GetxService {
  AgentMeshService({
    AgentMeshSshConnector? sshConnector,
    this.pollInterval = const Duration(seconds: 1),
    this.commandTimeout = const Duration(seconds: 30),
    this.reconnectDelay = const Duration(seconds: 2),
  }) : _sshConnector = sshConnector ?? AgentMeshService.defaultSshConnector;

  final Duration pollInterval;
  final Duration commandTimeout;
  final Duration reconnectDelay;

  // Limits of one turn in [ask], counted in polls (one per second).
  static const _quietPolls = 10;
  static const _quietPollsWhenIdle = 2;
  static const _quietPollsWithBusyHint = 60;
  static const _noAnswerPolls = 300;
  static const _maxPolls = 1800;
  static const _maxPollFailures = 5;

  // Linux accepts at most 128 KiB for one command line argument.
  static const _maxEncodedLength = 120000;

  static Future<AgentMeshClient> defaultSshConnector(AgentMeshHost host) async {
    const timeout = Duration(seconds: 15);
    final socket = await SSHSocket.connect(
      host.host,
      host.port,
      timeout: timeout,
    );
    var trusted = true;
    final client = SSHClient(
      socket,
      username: host.user,
      // Asked before the password is sent.
      onVerifyHostKey: (_, fingerprint) async => trusted =
          await trustHostKey(Get.find<HiveService>(), host, utf8.decode(fingerprint)),
      onPasswordRequest: () => host.password,
    );
    try {
      await client.authenticated.timeout(timeout);
      return _SshAgentMeshClient(client);
    } catch (_) {
      // An authentication timeout/failure must not leave the socket alive.
      socket.destroy();
      if (!trusted) {
        throw StateError(
          'Agent Mesh: The SSH host key of ${host.host}:${host.port} has '
          'changed. Someone may be intercepting the connection. If the server '
          'was reinstalled, remove the host here and add it again.',
        );
      }
      rethrow;
    }
  }

  static String _hostKeySetting(AgentMeshHost host) =>
      'agent_mesh_hostkey_${host.host}:${host.port}';

  /// Trust on first use: remembers the key of an unknown server and accepts
  /// only that one from then on.
  @visibleForTesting
  static Future<bool> trustHostKey(
    HiveService hive,
    AgentMeshHost host,
    String fingerprint,
  ) async {
    final known = hive.getSetting<String>(_hostKeySetting(host));
    if (known != null && known.isNotEmpty) return known == fingerprint;
    await hive.setSetting(_hostKeySetting(host), fingerprint);
    return true;
  }

  final HiveService _hive = Get.find<HiveService>();
  final AppLogService _log = Get.find<AppLogService>();
  final AgentMeshSshConnector _sshConnector;
  final _uuid = const Uuid();

  AgentMeshClient? _client;
  String? _connectedHostId;
  int _connectionEpoch = 0;

  /// The connection broke by itself, so [ask] may restore it mid-turn. False
  /// after the user disconnected or switched hosts.
  bool _lost = false;
  Future<void>? _restoring;
  final _gates = <String, GenerationGate>{};

  final isConnected = false.obs; // 'connecting' | 'connected' | ...
  final status = 'disconnected'.obs;
  final currentHostId = Rxn<String>();
  final activeAgentName = Rxn<String>();

  // ─── Hosts ─────────────────────────────────────────

  List<AgentMeshHost> get hosts => _hive.agentMeshHostsBox.values
      .whereType<Map>()
      .map(AgentMeshHost.fromMap)
      .toList();

  AgentMeshHost? get currentHost {
    final id = currentHostId.value;
    if (id == null) return null;
    for (final host in hosts) {
      if (host.id == id) return host;
    }
    return null;
  }

  @override
  void onInit() {
    super.onInit();
    final current = _hive.getSetting<String>(
      AppConstants.keyAgentMeshCurrentHost,
    );
    if (current != null && _hostById(current) != null) {
      currentHostId.value = current;
    }
    final active = _hive.getSetting<String>(
      AppConstants.keyAgentMeshActiveAgent,
    );
    if (currentHostId.value != null && active != null && active.isNotEmpty) {
      activeAgentName.value = active;
    }
  }

  Future<void> addHost({required AgentMeshHost host}) async {
    final id = host.id.trim().isEmpty ? _uuid.v4() : host.id.trim();
    final entry = AgentMeshHost(
      id: id,
      host: host.host,
      port: host.port,
      user: host.user,
      password: host.password,
      createdAt: host.createdAt,
    );
    final old = _hostById(id);
    if (currentHostId.value == id &&
        old != null &&
        (old.host != entry.host ||
            old.port != entry.port ||
            old.user != entry.user ||
            old.password != entry.password)) {
      // Editing connection details invalidates the old connection.
      await disconnect();
      await setActiveAgent(null);
    }
    await _hive.agentMeshHostsBox.put(id, entry.toMap());
    if (currentHostId.value == null) {
      await setCurrentHost(id);
    }
  }

  Future<void> removeHost(String id) async {
    if (currentHostId.value == id) {
      await setCurrentHost(null);
    }
    final removed = _hostById(id);
    await _hive.agentMeshHostsBox.delete(id);
    // Adding the host again is how the user accepts a new key.
    if (removed != null &&
        !hosts.any((h) => h.host == removed.host && h.port == removed.port)) {
      await _hive.setSetting(_hostKeySetting(removed), null);
    }
  }

  Future<void> setCurrentHost(String? id) async {
    final normalized = id == null || id.trim().isEmpty ? null : id.trim();
    if (normalized != null && _hostById(normalized) == null) {
      throw StateError('Agent Mesh: Unknown host: $normalized');
    }
    if (normalized == currentHostId.value) return;
    // Disconnect synchronously before publishing a different selection.
    final closing = disconnect();
    await _selectHost(normalized);
    await closing;
  }

  /// Updates the selected host without modifying the connection epoch.
  /// A session name belongs to one host; never carry it to another one.
  Future<void> _selectHost(String? id) async {
    final changed = currentHostId.value != id;
    currentHostId.value = id;
    if (changed) activeAgentName.value = null;
    await Future.wait([
      _hive.setSetting(AppConstants.keyAgentMeshCurrentHost, id ?? ''),
      if (changed) _hive.setSetting(AppConstants.keyAgentMeshActiveAgent, ''),
    ]);
  }

  Future<void> setActiveAgent(String? name) async {
    final normalized = name == null || name.trim().isEmpty ? null : name.trim();
    activeAgentName.value = normalized;
    await _hive.setSetting(
      AppConstants.keyAgentMeshActiveAgent,
      normalized ?? '',
    );
  }

  // ─── Connect / disconnect ──────────────────────────

  Future<void> connect(String hostId) async {
    final id = hostId.trim();
    final host = _hostById(id);
    if (host == null) {
      throw StateError('Agent Mesh: Unknown host: $hostId');
    }
    final epoch = ++_connectionEpoch;
    _lost = false;
    final oldClient = _client;
    _client = null;
    _connectedHostId = null;
    isConnected.value = false;
    status.value = 'connecting';
    try {
      await Future.wait([_selectHost(id), _closeClient(oldClient)]);
      if (epoch != _connectionEpoch) return;
      final client = await _sshConnector(host);
      if (epoch != _connectionEpoch) {
        // A later connect/disconnect owns the service now. Never publish a
        // stale SSH client or allow commands to reach the superseded host.
        if (!identical(_client, client)) await _closeClient(client);
        return;
      }
      _client = client;
      _connectedHostId = id;
      isConnected.value = true;
      status.value = 'connected';
      unawaited(
        client.done.then(
          (_) => _dropClient(client),
          onError: (_) => _dropClient(client),
        ),
      );
    } catch (e) {
      if (epoch != _connectionEpoch) return;
      _client = null;
      _connectedHostId = null;
      isConnected.value = false;
      status.value = 'error';
      _log.error('Agent Mesh connect failed', details: e);
      rethrow;
    }
  }

  Future<void> _closeClient(AgentMeshClient? client) async {
    if (client == null) return;
    try {
      await client.close().timeout(const Duration(seconds: 5));
    } catch (_) {}
  }

  /// The connection of [client] is gone or no longer answers.
  void _dropClient(AgentMeshClient client) {
    if (!identical(client, _client)) return;
    ++_connectionEpoch;
    _client = null;
    _connectedHostId = null;
    _lost = true;
    isConnected.value = false;
    status.value = 'disconnected';
    _log.warning('Agent Mesh connection lost');
    unawaited(_closeClient(client));
  }

  Future<void> disconnect() async {
    ++_connectionEpoch;
    _lost = false;
    final client = _client;
    _client = null;
    _connectedHostId = null;
    isConnected.value = false;
    status.value = 'disconnected';
    await _closeClient(client);
  }

  /// Reconnects to the current host, resuming it if it is configured.
  Future<void> reconnect() async {
    final hostId = currentHostId.value;
    if (hostId == null) {
      throw StateError('Agent Mesh: No host configured.');
    }
    for (var attempt = 0; attempt < 3; attempt++) {
      final epoch = _connectionEpoch + 1;
      try {
        await connect(hostId);
        return;
      } catch (_) {
        if (epoch != _connectionEpoch) return;
        if (attempt == 2) rethrow;
        await Future.delayed(reconnectDelay);
        if (epoch != _connectionEpoch || currentHostId.value != hostId) return;
      }
    }
  }

  @override
  void onClose() {
    unawaited(disconnect());
    super.onClose();
  }

  AgentMeshHost? _hostById(String id) {
    for (final host in hosts) {
      if (host.id == id) return host;
    }
    return null;
  }

  // ─── Guest commands (agentctl) ─────────────────────

  Future<String> _run(String command) async {
    final client = _client;
    final epoch = _connectionEpoch;
    if (client == null || _connectedHostId != currentHostId.value) {
      throw StateError('Agent Mesh: Not connected to the selected host.');
    }
    final String result;
    try {
      result = await client.run(command).timeout(commandTimeout);
    } on TimeoutException {
      _dropClient(client);
      throw StateError('Agent Mesh: The host does not answer.');
    }
    if (epoch != _connectionEpoch || !identical(client, _client)) {
      throw StateError('Agent Mesh: Connection changed during the command.');
    }
    return result;
  }

  /// Lists the tmux agents on the host as [AgentSession] entries
  /// (`agentctl list` output: one `<name>\t<status>` line per agent).
  Future<List<AgentSession>> list() async {
    final hostId = _connectedHostId;
    final output = await _run('agentctl list');
    final sessions = <AgentSession>[];
    for (final raw in output.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      final tab = line.indexOf('\t');
      final name = tab >= 0 ? line.substring(0, tab).trim() : line;
      final status = tab >= 0 ? line.substring(tab + 1).trim() : 'idle';
      if (name.isEmpty) continue;
      sessions.add(
        AgentSession(
          id: name,
          name: name,
          host: hostId ?? '',
          status: status.isEmpty ? 'idle' : status,
        ),
      );
    }
    return sessions;
  }

  /// Sends [text] to the agent [name] via `agentctl send`.
  Future<void> send(String name, String text) async {
    final encoded = base64Encode(utf8.encode(text));
    if (encoded.length > _maxEncodedLength) {
      throw StateError(
        'Agent Mesh: The message is too long (about 90 KB at most).',
      );
    }
    await _run('agentctl send ${_shellQuote(name)} ${_shellQuote(encoded)}');
  }

  /// Captures the current output of the agent [name] via `agentctl capture`.
  Future<String> capture(String name) async {
    return _run('agentctl capture ${_shellQuote(name)}');
  }

  /// Creates a new agent session [name] running [cmd] via `agentctl create`.
  Future<void> create(String name, String cmd) async {
    await _run('agentctl create ${_shellQuote(name)} ${_shellQuote(cmd)}');
  }

  /// Kills the agent session [name] via `agentctl kill`.
  Future<void> kill(String name) async {
    await _run('agentctl kill ${_shellQuote(name)}');
  }

  // ─── Chat ──────────────────────────────────────────

  /// Sends [text] to [agent] and returns what it writes until its turn is
  /// over. An empty [agent] means the active one, else the first on the host.
  ///
  /// [onToken] receives new text in append-only pieces as soon as lines have
  /// settled; the returned string is the complete answer. Cancelling [handle]
  /// returns '' at once. `agentctl` has no interrupt command, so the remote
  /// agent itself keeps working; the next message waits until it is idle.
  Future<String> ask(
    String agent,
    String text, {
    GenerationHandle? handle,
    void Function(String token)? onToken,
  }) async {
    final run = handle ?? GenerationHandle();
    final stopped = Completer<String>();
    final unregister = run.onCancel(() => stopped.complete(''));
    try {
      return await Future.any([
        _askInTurn(agent.trim(), text, run, onToken),
        stopped.future,
      ]);
    } finally {
      unregister();
    }
  }

  Future<String> _askInTurn(
    String agent,
    String text,
    GenerationHandle handle,
    void Function(String token)? onToken,
  ) async {
    await _ensureConnected();
    if (handle.isCancelled) return '';
    final hostId = currentHostId.value!;
    final name = agent.isEmpty ? await _defaultAgent() : agent;
    final key = '$hostId\n$name';
    final gate = _gates.putIfAbsent(key, GenerationGate.new);
    try {
      return await gate.run(
            handle,
            () => _runTurn(hostId, name, text, handle, onToken),
          ) ??
          '';
    } finally {
      if (gate.isIdle && identical(_gates[key], gate)) _gates.remove(key);
    }
  }

  Future<String> _defaultAgent() async {
    final active = activeAgentName.value;
    if (active != null && active.isNotEmpty) return active;
    final agents = await list();
    if (agents.isEmpty) {
      throw StateError('Agent Mesh: No agent is running on this host.');
    }
    await setActiveAgent(agents.first.name);
    return agents.first.name;
  }

  Future<void> _ensureConnected() async {
    if (!isConnected.value) {
      await (_restoring ??= reconnect().whenComplete(() => _restoring = null));
    }
    if (!isConnected.value) {
      throw StateError('Agent Mesh: Not connected to the selected host.');
    }
  }

  /// Reconnects unless the user disconnected on purpose.
  Future<void> _restoreIfLost() async {
    if (_lost || (!isConnected.value && status.value != 'disconnected')) {
      await _ensureConnected();
    }
  }

  Future<String> _runTurn(
    String hostId,
    String name,
    String text,
    GenerationHandle handle,
    void Function(String token)? onToken,
  ) async {
    // The connection may have dropped while this turn waited in line.
    _checkHost(hostId);
    await _restoreIfLost();

    // A stopped turn may still be running; its output is not our answer.
    var before = await _poll(name);
    for (var i = 0; before.busy || before.busyHint; i++) {
      if (i >= _maxPolls || (!before.busy && i >= _quietPollsWithBusyHint)) {
        break;
      }
      await Future.delayed(pollInterval);
      if (handle.isCancelled) return '';
      _checkHost(hostId);
      before = await _poll(name);
    }
    if (handle.isCancelled) return '';

    final transcript = AgentMeshTranscript(before.screen, text);
    // Never repeated after an error: the agent may have received it already.
    await send(name, text);

    var reply = '';
    var emitted = '';
    var quiet = 0;
    var failures = 0;
    var sawBusy = false;
    var lastScreen = before.screen;
    for (var i = 0; i < _maxPolls; i++) {
      await Future.delayed(pollInterval);
      if (handle.isCancelled) return '';
      _checkHost(hostId);
      final ({String screen, bool busy, bool busyHint}) now;
      try {
        await _restoreIfLost();
        now = await _poll(name);
        failures = 0;
      } catch (_) {
        // Reading is harmless to repeat, and the agent works on without us.
        // A user who disconnected on purpose ends the turn.
        if (handle.isCancelled) return '';
        final byUser = status.value == 'disconnected' && !_lost;
        if (byUser || ++failures >= _maxPollFailures) rethrow;
        continue;
      }
      if (handle.isCancelled) return '';

      quiet = now.screen == lastScreen ? quiet + 1 : 0;
      lastScreen = now.screen;
      sawBusy = sawBusy || now.busy || now.busyHint;
      final previous = reply;
      reply = transcript.update(now.screen);

      final settled = AgentMeshTranscript.settledPrefix(previous, reply);
      if (settled.length > emitted.length && settled.startsWith(emitted)) {
        onToken?.call(settled.substring(emitted.length));
        emitted = settled;
      }

      if (now.busy) continue;
      if (reply.isEmpty) {
        if (!now.busyHint && i + 1 >= _noAnswerPolls) {
          throw StateError(
            'Agent Mesh: "$name" has not answered. It may still be working.',
          );
        }
        continue;
      }
      final needed = now.busyHint
          ? _quietPollsWithBusyHint
          : sawBusy
              ? _quietPollsWhenIdle
              : _quietPolls;
      if (quiet >= needed) {
        if (reply.length > emitted.length && reply.startsWith(emitted)) {
          onToken?.call(reply.substring(emitted.length));
        }
        return reply;
      }
    }
    return '$reply\n\n[Stopped waiting: the agent is still working.]'.trim();
  }

  void _checkHost(String hostId) {
    if (currentHostId.value != hostId) {
      throw StateError('Agent Mesh: The host was changed during the answer.');
    }
  }

  static const _busyStatuses = {'busy', 'working', 'thinking', 'generating'};
  // Shown by Claude Code and Codex below the output while they work.
  static final _busyHint = RegExp(
    r'\b(esc|ctrl\+c) to interrupt\b',
    caseSensitive: false,
  );

  Future<({String screen, bool busy, bool busyHint})> _poll(String name) async {
    final agents = await list();
    if (!agents.any((a) => a.name == name)) {
      throw StateError('Agent Mesh: "$name" is not running on this host.');
    }
    // Read after the status, so an "idle" screen is the finished one.
    final screen = await capture(name);
    final lines = screen.split('\n');
    final footer = lines.skip(lines.length > 12 ? lines.length - 12 : 0);
    return (
      screen: screen,
      busy: agents.any(
        (a) => a.name == name && _busyStatuses.contains(a.status.toLowerCase()),
      ),
      busyHint: footer.any(_busyHint.hasMatch),
    );
  }

  static String _shellQuote(String value) =>
      "'${value.replaceAll("'", "'\\''")}'";
}
