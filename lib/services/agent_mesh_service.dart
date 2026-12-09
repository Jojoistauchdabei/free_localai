import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:get/get.dart';
import 'package:uuid/uuid.dart';

import '../core/constants.dart';
import '../models/agent_mesh_host.dart';
import '../models/agent_session.dart';
import 'app_log_service.dart';
import 'hive_service.dart';

/// The narrow SSH client the mesh uses. [SshAgentMeshClient] adapts a real
/// [SSHClient]; tests inject a fake instead.
abstract class AgentMeshClient {
  Future<String> run(String command);
  Future<void> close();
}

class _SshAgentMeshClient implements AgentMeshClient {
  _SshAgentMeshClient(this._client);
  final SSHClient _client;

  @override
  Future<String> run(String command) async {
    final result = await _client.runWithResult(command);
    return utf8.decode(result.output, allowMalformed: true).trim();
  }

  @override
  Future<void> close() => _client.close();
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
  AgentMeshService({AgentMeshSshConnector? sshConnector})
    : _sshConnector = sshConnector ?? AgentMeshService.defaultSshConnector;

  static Future<AgentMeshClient> defaultSshConnector(AgentMeshHost host) async {
    final socket = await SSHSocket.connect(host.host, host.port);
    final client = SSHClient(
      socket,
      username: host.user,
      onPasswordRequest: () => host.password,
    );
    await client.authenticated;
    return _SshAgentMeshClient(client);
  }

  final HiveService _hive = Get.find<HiveService>();
  final AppLogService _log = Get.find<AppLogService>();
  final AgentMeshSshConnector _sshConnector;
  final _uuid = const Uuid();

  AgentMeshClient? _client;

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
    if (current != null && current.isNotEmpty) currentHostId.value = current;
    final active = _hive.getSetting<String>(
      AppConstants.keyAgentMeshActiveAgent,
    );
    if (active != null && active.isNotEmpty) activeAgentName.value = active;
  }

  Future<void> addHost({required AgentMeshHost host}) async {
    final id = host.id.trim().isEmpty ? _uuid.v4() : host.id.trim();
    final entry = AgentMeshHost(
      id: id,
      host: host.host,
      port: host.port,
      user: host.user,
      password: host.password,
    );
    _hive.agentMeshHostsBox.put(id, entry.toMap());
    if (currentHostId.value == null) {
      await setCurrentHost(id);
    }
  }

  Future<void> removeHost(String id) async {
    await _hive.agentMeshHostsBox.delete(id);
    if (currentHostId.value == id) {
      await setCurrentHost(null);
    }
  }

  Future<void> setCurrentHost(String? id) async {
    final normalized = id == null || id.trim().isEmpty ? null : id.trim();
    currentHostId.value = normalized;
    await _hive.setSetting(
      AppConstants.keyAgentMeshCurrentHost,
      normalized ?? '',
    );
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
    final host = _hostById(hostId);
    if (host == null) {
      throw StateError('Agent Mesh: Unknown host: $hostId');
    }
    await setCurrentHost(hostId);
    final oldClient = _client;
    _client = null;
    isConnected.value = false;
    status.value = 'connecting';
    if (oldClient != null) {
      try {
        await oldClient.close();
      } catch (_) {}
    }
    try {
      final client = await _sshConnector(host);
      _client = client;
      isConnected.value = true;
      status.value = 'connected';
    } catch (e) {
      _client = null;
      status.value = 'error';
      _log.error('Agent Mesh connect failed', details: e);
      rethrow;
    }
  }

  Future<void> disconnect() async {
    final client = _client;
    _client = null;
    isConnected.value = false;
    status.value = 'disconnected';
    if (client != null) {
      try {
        await client.close();
      } catch (_) {}
    }
  }

  /// Reconnects to the current host, resuming it if it is configured.
  Future<void> reconnect() async {
    final hostId = currentHostId.value;
    if (hostId == null) {
      throw StateError('Agent Mesh: No host configured.');
    }
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        await connect(hostId);
        return;
      } catch (e) {
        if (attempt == 2) rethrow;
        await Future.delayed(const Duration(seconds: 2));
      }
    }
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
    if (client == null) {
      throw StateError('Agent Mesh: Not connected.');
    }
    return client.run(command);
  }

  /// Lists the tmux agents on the host as [AgentSession] entries
  /// (`agentctl list` output: one `<name>\t<status>` line per agent).
  Future<List<AgentSession>> list() async {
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
          host: currentHostId.value ?? '',
          status: status.isEmpty ? 'idle' : status,
        ),
      );
    }
    return sessions;
  }

  /// Sends [text] to the agent [name] via `agentctl send`.
  Future<void> send(String name, String text) async {
    final encoded = base64Encode(utf8.encode(text));
    await _run('agentctl send ${_shellQuote(name)} $encoded');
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

  static String _shellQuote(String value) =>
      "'${value.replaceAll("'", "'\\''")}'";
}
