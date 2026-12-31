import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:get/get.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../core/constants.dart';
import '../core/server_endpoint.dart';
import 'app_log_service.dart';
import 'generation_handle.dart';
import 'hive_service.dart';
import 'runtimes/runtime_engine.dart' show TrafficStats;
import 't3_code_ws_io.dart' if (dart.library.html) 't3_code_ws_web.dart'
    as t3ws;
import 't3_lan_interfaces_io.dart'
    if (dart.library.html) 't3_lan_interfaces_web.dart' as t3lan;

/// Channel to the T3 Code server.
///
/// Inject one via [T3AgentService(connectSocket: ...)] in tests to fake the
/// WebSocket.
abstract class T3WsChannel {
  Future<void> get ready;
  Stream<String> get messages;
  void send(String message);
  Future<void> close();
}

typedef T3WsConnector = Future<T3WsChannel> Function(Uri url);

/// A project exposed by the server (`GET /api/projects`).
class T3ProjectOption {
  const T3ProjectOption({
    required this.id,
    required this.title,
    this.workspaceRoot = '',
  });

  final String id;
  final String title;
  final String workspaceRoot;
}

/// A provider instance exposed by the server (`GET /api/provider`).
class T3ProviderOption {
  const T3ProviderOption({required this.id, required this.name});

  final String id;
  final String name;
}

/// A model exposed by the server (`GET /api/model`).
class T3ModelOption {
  const T3ModelOption({
    required this.id,
    required this.providerId,
    required this.name,
  });

  final String id;
  final String providerId;
  final String name;

  /// Model id as the orchestration expects it: provider-prefixed when the
  /// server returned a bare model id.
  String get selectionId =>
      id.contains('/') ? id : (providerId.isEmpty ? id : '$providerId/$id');
}

/// What the T3 settings UI needs to pick a launch target.
class T3ServerConfig {
  const T3ServerConfig({
    this.projects = const [],
    this.providers = const [],
    this.models = const [],
  });

  final List<T3ProjectOption> projects;
  final List<T3ProviderOption> providers;
  final List<T3ModelOption> models;

  T3ProjectOption? projectById(String id) {
    for (final project in projects) {
      if (project.id == id) return project;
    }
    return null;
  }

  T3ProviderOption? providerById(String id) {
    for (final provider in providers) {
      if (provider.id == id) return provider;
    }
    return null;
  }

  T3ModelOption? modelById(String id) {
    for (final model in models) {
      if (model.id == id || model.selectionId == id) return model;
    }
    return null;
  }

  List<T3ModelOption> modelsForProvider(String providerId) => providerId.isEmpty
      ? models
      : models.where((model) => model.providerId == providerId).toList();
}

/// A T3 failure whose text can be shown to the user as it is.
class T3Exception extends StateError {
  T3Exception(super.message);

  @override
  String toString() => message;
}

/// Something a running T3 agent asks the user. Nothing is ever answered
/// automatically: only [approve] and [deny] send a decision.
class T3ApprovalRequest {
  T3ApprovalRequest._({
    required this.id,
    required this.chatId,
    required this.title,
    required this.details,
    required this.canApprove,
    required Future<void> Function(bool approved) answer,
  }) : _answer = answer;

  final String id;

  /// The chat whose T3 thread waits for the answer.
  final String chatId;
  final String title;

  /// What exactly is requested, e.g. the command line.
  final String details;

  /// False for questions, and when the server sent nothing to judge or offers
  /// no one-time approval. Such requests can only be denied here.
  final bool canApprove;

  final Future<void> Function(bool approved) _answer;

  /// Allows this one action, once.
  Future<void> approve() async {
    if (!canApprove) {
      throw T3Exception('Open T3 Code to answer this request.');
    }
    await _answer(true);
  }

  Future<void> deny() => _answer(false);
}

/// T3 Code agent — runs the user's messages on a T3 Code server through its
/// orchestration RPC.
class T3AgentService extends GetxService {
  T3AgentService({
    T3WsConnector? connectSocket,
    http.Client? httpClient,
    bool startAutomatically = true,
  })  : _connectSocket =
            connectSocket ?? ((url) async => t3ws.RealT3WsChannel(url)),
        _http = httpClient ?? http.Client(),
        _ownsHttpClient = httpClient == null,
        _startAutomatically = startAutomatically;

  final T3WsConnector _connectSocket;
  final http.Client _http;
  final bool _ownsHttpClient;

  /// Runs the startup auto-connect/discovery pass. Tests turn this off.
  final bool _startAutomatically;
  final HiveService _hive = Get.find<HiveService>();
  final AppLogService _log = Get.find<AppLogService>();
  final _uuid = const Uuid();

  /// Default port of the T3 Code server.
  static const int defaultPort = 3773;

  /// Per-host budget during LAN discovery; unreachable hosts must not stall
  /// the scan.
  static const Duration probeTimeout = Duration(milliseconds: 300);

  final status = 'disconnected'.obs; // 'connected', 'disconnected', 'resuming'
  final currentSessionTitle = ''.obs;
  final currentSessionState = ''.obs;
  final isConnected = false.obs;

  /// Last connection error, for the settings UI.
  final lastError = ''.obs;

  /// Bumped when the T3 settings in Hive change, so open UI can refresh.
  final settingsRevision = 0.obs;

  /// Background LAN search state: 'idle', 'searching', 'found' or 'none'.
  final discoveryState = 'idle'.obs;

  /// Base URLs found by the last [discoverServers] run, best first.
  final discoveredServers = <String>[].obs;

  void notifySettingsChanged() => settingsRevision.value++;

  static const Set<String> _terminalRunStatuses = {
    'completed',
    'failed',
    'cancelled',
    'interrupted',
    'rolled_back',
  };
  static const Duration _ticketTimeout = Duration(seconds: 10);
  static const Duration _httpTimeout = Duration(seconds: 15);
  static const Duration _connectTimeout = Duration(seconds: 20);
  static const Duration _resumeWindow = Duration(minutes: 2);

  /// Settings entry: chat id → {thread, mode}.
  static const String _chatThreadsKey = 't3_chat_threads';
  static const Duration _minReconnectDelay = Duration(seconds: 2);
  static const Duration _maxReconnectDelay = Duration(seconds: 30);

  _T3WsRpc? _rpc;
  String? _connectedBase;
  String? _connectedToken;
  Future<void>? _connecting;
  Future<List<String>>? _discovery;
  DateTime? _lastAutoConnectAt;
  Object? _connectionToken;
  final List<_T3Turn> _turns = [];
  final Map<String, GenerationGate> _chatGates = {};

  /// Open questions of all running turns; filter by chat id.
  final approvals = <T3ApprovalRequest>[].obs;

  Timer? _reconnectTimer;
  StreamSubscription? _settingsWatch;
  int _reconnectAttempts = 0;
  bool _disposed = false;
  bool _stopping = false;
  bool _savingSettings = false;
  int _targetGeneration = 0;

  String get serverUrl =>
      (_hive.getSetting<String>(AppConstants.keyT3ServerUrl) ?? '').trim();
  String get token =>
      (_hive.getSetting<String>(AppConstants.keyT3Token) ?? '').trim();
  String? get cachedThreadId {
    final id = _hive.getSetting<String>(AppConstants.keyT3ThreadId);
    return id == null || id.isEmpty ? null : id;
  }

  String get projectId =>
      (_hive.getSetting<String>(AppConstants.keyT3ProjectId) ?? '').trim();
  String get providerInstanceId =>
      (_hive.getSetting<String>(AppConstants.keyT3ProviderInstanceId) ?? '')
          .trim();
  String get modelId =>
      (_hive.getSetting<String>(AppConstants.keyT3ModelId) ?? '').trim();

  /// Least privilege for new threads; full access is an explicit opt-in.
  String get runtimeMode =>
      _hive.getSetting<String>(AppConstants.keyT3RuntimeMode) == 'full-access'
          ? 'full-access'
          : 'approval-required';

  /// Whether T3 connects to an explicitly configured server in the background.
  /// LAN discovery only suggests addresses, never rebinds a credential.
  bool get autoConnectEnabled =>
      _hive.getSetting<bool>(AppConstants.keyT3AutoConnect) ?? true;

  Future<void> setAutoConnect(bool value) async {
    await _hive.setSetting(AppConstants.keyT3AutoConnect, value);
    if (!value) _cancelReconnectTimer();
    notifySettingsChanged();
  }

  /// Update the connection tuple together. Stop the old socket before changing
  /// endpoints, so a partially written setting cannot authenticate to a new
  /// host with the preceding host's credential.
  Future<void> saveConnectionSettings({
    required String url,
    required String accessToken,
    required String project,
    required String provider,
    required String model,
    required String mode,
  }) async {
    if (_savingSettings) throw StateError('Settings are already being saved.');
    final normalized = normalizeServerUrl(url);
    final newToken = accessToken.trim();
    if (normalized.isEmpty && newToken.isNotEmpty) {
      throw const FormatException('Set the server URL before its token.');
    }
    final newMode = mode == 'full-access' ? 'full-access' : 'approval-required';
    if (newMode == 'full-access' &&
        (project.trim().isEmpty || provider.trim().isEmpty || model.trim().isEmpty)) {
      throw const FormatException(
        'Choose a project, provider and model before enabling full access.',
      );
    }
    final endpointChanged = normalized != serverUrl || newToken != token;
    final targetChanged = endpointChanged ||
        project.trim() != projectId ||
        provider.trim() != providerInstanceId ||
        model.trim() != modelId ||
        newMode != runtimeMode;
    if (!targetChanged) return;
    _savingSettings = true;
    try {
      // A launch or projection RPC can be pending before a stream session
      // exists. Invalidate every asynchronous operation before any await.
      _targetGeneration++;
      await disconnect();
      try {
        await _connecting;
      } catch (_) {
        // A stopped attempt must not prevent saving the new settings.
      }
      _lastAutoConnectAt = null;
      currentSessionTitle.value = '';
      currentSessionState.value = '';
      lastError.value = '';
      await _hive.settingsBox.putAll({
        AppConstants.keyT3ServerUrl: normalized,
        AppConstants.keyT3Token: newToken,
        AppConstants.keyT3ProjectId: project.trim(),
        AppConstants.keyT3ProviderInstanceId: provider.trim(),
        AppConstants.keyT3ModelId: model.trim(),
        AppConstants.keyT3RuntimeMode: newMode,
        AppConstants.keyT3ThreadId: '',
        AppConstants.keyT3ThreadRuntimeMode: '',
        _chatThreadsKey: <String, dynamic>{},
      });
      notifySettingsChanged();
    } finally {
      _savingSettings = false;
    }
  }

  @override
  void onInit() {
    super.onInit();
    if (!_startAutomatically) return;
    // The inference mode lives in Hive; watching the box lets the service
    // connect when the user switches to T3 without touching the controller.
    _settingsWatch = _hive.settingsBox.watch().listen((event) {
      if (event.key == AppConstants.keyInferenceMode &&
          event.value == 't3code') {
        unawaited(_autoConnectForMode());
      }
    });
    // Never block startup: discovery and the connection attempt run in the
    // background and report through the observables above.
    unawaited(_autoStartInBackground());
  }

  /// Connects (searching first when unconfigured) after T3 was selected.
  Future<void> _autoConnectForMode() async {
    try {
      if (!autoConnectEnabled) return;
      if (serverUrl.isEmpty) {
        await discoverServers();
        return;
      }
      if (await maybeAutoConnect()) await ensureLaunchDefaults();
    } catch (e) {
      _log.warning('T3 Code mode auto-connect failed', details: e);
    }
  }

  Future<void> _autoStartInBackground() async {
    try {
      if (!autoConnectEnabled) return;
      if (serverUrl.isNotEmpty && token.isNotEmpty) {
        if (await maybeAutoConnect()) await ensureLaunchDefaults();
        return;
      }
      if (serverUrl.isNotEmpty) return; // Token missing: the user must add it.
      // Only scan when T3 is actually the chosen inference mode, so local and
      // cloud users do not get a LAN scan on every start.
      final mode = _hive.getSetting<String>(AppConstants.keyInferenceMode);
      if (mode != 't3code') return;
      await discoverServers();
    } catch (e) {
      _log.warning('T3 Code background start failed', details: e);
    }
  }

  TrafficStats get traffic => TrafficStats(
        bytesSent: _rpc?.bytesSent ?? 0,
        bytesReceived: _rpc?.bytesReceived ?? 0,
        activeConnections: isConnected.value ? 1 : 0,
        lastActivityAt: isConnected.value ? DateTime.now() : null,
      );

  // ─── Connection ─────────────────────────────────

  /// Connects once; concurrent callers share the same attempt.
  Future<void> connect() {
    if (_savingSettings) {
      return Future<void>.error(StateError('T3 settings are being saved.'));
    }
    if (isConnected.value) return Future<void>.value();
    return _connecting ??= _connect().whenComplete(() => _connecting = null);
  }

  Future<void> _connect() async {
    _cancelReconnectTimer();
    _stopping = false;
    status.value = 'resuming';
    lastError.value = '';
    try {
      final base = _endpointBase;
      final accessToken = this.token;
      final ticket = await _issueTicket(base, accessToken);
      if (_disposed || _stopping) return;
      if (base != _endpointBase || accessToken != this.token) {
        throw StateError('T3 settings changed during connection.');
      }
      final token = Object();
      _connectionToken = token;
      final connecting = _T3WsRpc.connect(
        _connectSocket,
        wsUrlFor(base, ticket),
        onClosed: () => _onSocketClosed(token),
        onFrame: (frame) {
          if (identical(token, _connectionToken) && !_savingSettings) {
            _handleStreamFrame(frame);
          }
        },
      );
      _T3WsRpc? rpc;
      try {
        rpc = await connecting.timeout(_connectTimeout);
      } on TimeoutException {
        // The socket may still come up after the timeout: close it then.
        unawaited(connecting.then((late) => late.close(), onError: (_) {}));
        rethrow;
      }
      if (_disposed ||
          _stopping ||
          rpc.isClosed ||
          base != _endpointBase ||
          accessToken != this.token) {
        await rpc.close();
        if (!_disposed && !_stopping) {
          throw StateError('T3 WebSocket closed during connect.');
        }
        return;
      }
      _rpc = rpc;
      _connectedBase = base;
      _connectedToken = accessToken;
      isConnected.value = true;
      status.value = 'connected';
      _reconnectAttempts = 0;
    } catch (e) {
      _log.error('T3 Code connect failed', details: e);
      lastError.value = '$e';
      status.value = 'disconnected';
      isConnected.value = false;
      rethrow;
    }
  }

  Future<void> disconnect() async {
    _cancelReconnectTimer();
    _reconnectAttempts = 0;
    _connectionToken = null;
    _stopping = true;
    status.value = 'disconnected';
    isConnected.value = false;
    for (final turn in List.of(_turns)) {
      turn.fail(T3Exception('Disconnected from T3 Code.'));
    }
    final rpc = _rpc;
    _rpc = null;
    _connectedBase = null;
    _connectedToken = null;
    if (rpc != null) await rpc.close();
  }

  /// Replaces the connection. Running turns resubscribe on their own.
  Future<void> reconnect() async {
    final old = _rpc;
    _rpc = null;
    isConnected.value = false;
    if (old != null) await old.close();
    await connect();
  }

  /// Connects in the background when auto-connect is on and URL plus token
  /// are configured. Returns whether a connection is open afterwards.
  ///
  /// Never throws: every caller is a UI or startup path. A failed attempt is
  /// retried after a cooldown instead of on every rebuild.
  Future<bool> maybeAutoConnect() async {
    if (!autoConnectEnabled || _savingSettings) return isConnected.value;
    if (isConnected.value) return true;
    if (serverUrl.isEmpty || token.isEmpty) return false;
    if (status.value == 'resuming') return false;
    final now = DateTime.now();
    final last = _lastAutoConnectAt;
    if (last != null && now.difference(last) < const Duration(seconds: 30)) {
      return false;
    }
    _lastAutoConnectAt = now;
    try {
      await connect();
      return isConnected.value;
    } catch (e) {
      _log.warning('T3 Code auto-connect failed', details: e);
      return false;
    }
  }

  void _onSocketClosed([Object? token]) {
    if (token != null && !identical(token, _connectionToken)) return;
    if (_stopping || _disposed) return;
    _connectionToken = null;
    isConnected.value = false;
    status.value = 'disconnected';
    final rpc = _rpc;
    _rpc = null;
    if (rpc != null) unawaited(rpc.close());
    _scheduleReconnect();
  }

  void _cancelReconnectTimer() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
  }

  /// Backoff for reconnect attempt [attempt] (0-based): 2s, 4s, 8s, … 30s.
  @visibleForTesting
  static Duration reconnectDelayFor(int attempt) {
    final capped = attempt.clamp(0, 6);
    final delay = _minReconnectDelay * (1 << capped);
    return delay > _maxReconnectDelay ? _maxReconnectDelay : delay;
  }

  /// Exposed for tests: how many automatic reconnect attempts are pending.
  @visibleForTesting
  int get reconnectAttempts => _reconnectAttempts;

  void _scheduleReconnect() {
    if (_disposed || _stopping || !autoConnectEnabled) return;
    _reconnectTimer?.cancel();
    final delay = reconnectDelayFor(_reconnectAttempts);
    _reconnectAttempts++;
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      if (_disposed || _stopping || !autoConnectEnabled || isConnected.value) {
        return;
      }
      unawaited(
        reconnect().catchError((Object e, StackTrace st) {
          _log.error('T3 Code reconnect failed', details: e);
          _scheduleReconnect();
        }),
      );
    });
  }

  Future<String> _issueTicket(String base, String accessToken) async {
    if (base.isEmpty) {
      throw T3Exception('Set the T3 server URL in Settings.');
    }
    if (accessToken.isEmpty) {
      throw T3Exception('Set the T3 token in Settings.');
    }
    final headers = {'Authorization': 'Bearer $accessToken'};
    try {
      final response = await _requestWithoutRedirect(
        'POST',
        '$base/api/auth/websocket-ticket/rpc',
        headers: headers,
        timeout: _ticketTimeout,
      );
      if (response.statusCode == 200) {
        final ticket = _ticketOf(response.body);
        if (ticket != null) return ticket;
        throw T3Exception('T3 Code returned no ticket.');
      }
    } catch (_) {
      // Older servers only expose the bare endpoint.
    }
    final response = await _requestWithoutRedirect(
      'POST',
      '$base/api/auth/websocket-ticket',
      headers: headers,
      timeout: _ticketTimeout,
    );
    if (response.statusCode != 200) {
      throw T3Exception('T3 Code refused the connection: HTTP ${response.statusCode}');
    }
    final ticket = _ticketOf(response.body);
    if (ticket == null) throw T3Exception('T3 Code returned no ticket.');
    return ticket;
  }

  String? _ticketOf(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        final ticket = decoded['ticket'];
        if (ticket is String && ticket.isNotEmpty) return ticket;
      }
    } catch (_) {}
    return null;
  }

  /// Base address without a trailing slash, with `http://` assumed when the
  /// user leaves the scheme out.
  String get _endpointBase => normalizeServerUrl(serverUrl);

  static String normalizeServerUrl(String raw) => normalizeServerEndpoint(raw);

  /// WebSocket URL for [serverUrl], keeping any path prefix and the scheme
  /// (https → wss, ws/wss as given).
  @visibleForTesting
  static Uri wsUrlFor(String serverUrl, String ticket) {
    final httpUrl = serverUrl.trim().replaceFirstMapped(
      RegExp(r'^wss?://', caseSensitive: false),
      (match) => match[0]!.toLowerCase() == 'wss://' ? 'https://' : 'http://',
    );
    final base = normalizeServerUrl(httpUrl);
    final parsed = Uri.parse(base);
    final scheme = switch (parsed.scheme.toLowerCase()) {
      'https' || 'wss' => 'wss',
      _ => 'ws',
    };
    final prefix = parsed.path.replaceAll(RegExp(r'/+$'), '');
    return Uri(
      scheme: scheme,
      host: parsed.host,
      port: parsed.hasPort ? parsed.port : null,
      path: prefix.isEmpty ? '/ws' : '$prefix/ws',
      queryParameters: {'wsTicket': ticket, 'orchestrationProtocol': '2'},
    );
  }

  // ─── LAN discovery ──────────────────────────────

  /// Hosts of the /24 network around [address], excluding [address] itself.
  static List<String> subnetHostsOf(String address) {
    final parts = address.split('.');
    if (parts.length != 4) return const [];
    for (final part in parts) {
      final octet = int.tryParse(part);
      if (octet == null || octet < 0 || octet > 255) return const [];
    }
    return [
      for (var i = 1; i <= 254; i++)
        if ('${parts[0]}.${parts[1]}.${parts[2]}.$i' != address)
          '${parts[0]}.${parts[1]}.${parts[2]}.$i',
    ];
  }

  /// Probe order for discovery: the saved URL, loopback, then this device and
  /// its /24 neighbours on [port]. De-duplicated, saved URL first.
  static List<String> discoveryCandidates({
    String savedUrl = '',
    Iterable<String> localAddresses = const [],
    int port = defaultPort,
  }) {
    final result = <String>[];
    void add(String url) {
      if (url.isNotEmpty && !result.contains(url)) result.add(url);
    }

    try {
      add(normalizeServerUrl(savedUrl));
    } on FormatException {
      // Ignore an invalid saved address and continue unauthenticated probes.
    }
    add('http://127.0.0.1:$port');
    for (final address in localAddresses) {
      add('http://$address:$port');
      for (final host in subnetHostsOf(address)) {
        add('http://$host:$port');
      }
    }
    return result;
  }

  /// True when [baseUrl] answers `GET /` with HTTP 200 quickly, which is how
  /// the T3 Code server identifies itself on the LAN.
  Future<bool> probeT3Host(
    String baseUrl, {
    Duration timeout = probeTimeout,
  }) async {
    try {
      final base = normalizeServerUrl(baseUrl);
      if (base.isEmpty) return false;
      final response = await _requestWithoutRedirect(
        'GET',
        '$base/',
        timeout: timeout,
      );
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Searches the saved URL, loopback and the local /24 subnets for a T3
  /// Code server on [defaultPort]. Concurrent calls share one scan.
  ///
  /// [localAddresses] overrides the interface lookup (tests); [batchSize]
  /// caps how many hosts are probed at once.
  Future<List<String>> discoverServers({
    Duration timeout = probeTimeout,
    int batchSize = 32,
    List<String>? localAddresses,
  }) {
    return _discovery ??= _discoverServers(
      timeout: timeout,
      batchSize: batchSize,
      localAddresses: localAddresses,
    ).whenComplete(() => _discovery = null);
  }

  Future<List<String>> _discoverServers({
    required Duration timeout,
    required int batchSize,
    List<String>? localAddresses,
  }) async {
    discoveryState.value = 'searching';
    discoveredServers.clear();
    final found = <String>[];
    final probed = <String>{};
    Future<bool> probe(String url) async {
      if (!probed.add(url)) return false;
      return probeT3Host(url, timeout: timeout);
    }

    try {
      // A broken saved address must not prevent unauthenticated discovery.
      final saved = discoveryCandidates(savedUrl: serverUrl).first;
      if (serverUrl.isNotEmpty && await probe(saved)) found.add(saved);
      const loopback = 'http://127.0.0.1:$defaultPort';
      if (found.isEmpty && await probe(loopback)) found.add(loopback);
      if (found.isEmpty) {
        final addresses = localAddresses ?? await t3lan.localIpv4Addresses();
        final targets = discoveryCandidates(localAddresses: addresses);
        final size = batchSize > 0 ? batchSize : targets.length;
        for (var i = 0; i < targets.length; i += size) {
          final batch = targets.skip(i).take(size).toList();
          final hits = await Future.wait(batch.map(probe));
          for (var j = 0; j < batch.length; j++) {
            if (hits[j]) found.add(batch[j]);
          }
          if (found.isNotEmpty) break;
          if (i + size < targets.length) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        }
      }
    } catch (e) {
      _log.warning('T3 Code LAN discovery failed', details: e);
    } finally {
      discoveredServers.assignAll(found);
      discoveryState.value = found.isEmpty ? 'none' : 'found';
    }
    return List<String>.unmodifiable(found);
  }

  // ─── Server discovery ───────────────────────────

  /// Reads projects, provider instances and models from the server.
  ///
  /// Projects are required; provider/model routes only exist on newer servers,
  /// so their absence just leaves the free-text pickers in place.
  Future<T3ServerConfig> fetchServerConfig() async {
    final generation = _targetGeneration;
    if (_savingSettings) throw StateError('T3 settings are being saved.');
    final base = _endpointBase;
    if (base.isEmpty) throw T3Exception('Set the T3 server URL in Settings.');
    final accessToken = token;
    if (accessToken.isEmpty) throw T3Exception('Set the T3 token in Settings.');
    final projects = await _getJson('$base/api/projects', accessToken);
    final providers = await _getJsonOrNull('$base/api/provider', accessToken);
    final models = await _getJsonOrNull('$base/api/model', accessToken);
    if (generation != _targetGeneration ||
        _savingSettings ||
        base != _endpointBase ||
        accessToken != token) {
      throw StateError('T3 settings changed during discovery; refresh again.');
    }
    return T3ServerConfig(
      projects: _parseProjects(projects),
      providers: _parseProviders(providers),
      models: _parseModels(models),
    );
  }

  /// Fetches the server list when the launch target is incomplete and fills
  /// empty project/provider/model settings from it. Returns the fetched
  /// config, or null when nothing was fetched.
  Future<T3ServerConfig?> ensureLaunchDefaults() async {
    if (projectId.isNotEmpty &&
        providerInstanceId.isNotEmpty &&
        modelId.isNotEmpty) {
      return null;
    }
    if (serverUrl.isEmpty || token.isEmpty) return null;
    final generation = _targetGeneration;
    try {
      final config = await fetchServerConfig();
      if (_savingSettings || generation != _targetGeneration) return null;
      await applyServerDefaults(config);
      return config;
    } catch (e) {
      _log.warning('T3 Code server config fetch failed', details: e);
      return null;
    }
  }

  /// Fills empty launch settings with the first server entries and persists
  /// them. Existing values are never overwritten.
  Future<void> applyServerDefaults(T3ServerConfig config) async {
    if (_savingSettings) throw StateError('T3 settings are being saved.');
    // Full access is approved for the exact explicit launch target.
    if (runtimeMode == 'full-access') return;
    var project = projectId;
    var instance = providerInstanceId;
    var model = modelId;
    if (project.isEmpty && config.projects.isNotEmpty) {
      project = config.projects.first.id;
    }
    if (instance.isEmpty && config.providers.isNotEmpty) {
      instance = config.providers.first.id;
    }
    if (model.isEmpty) {
      final models = config.modelsForProvider(instance);
      if (models.isNotEmpty) {
        model = models.first.selectionId;
      } else if (config.models.isNotEmpty) {
        model = config.models.first.selectionId;
      }
    }
    final updates = <String, String>{
      if (project.isNotEmpty && project != projectId)
        AppConstants.keyT3ProjectId: project,
      if (instance.isNotEmpty && instance != providerInstanceId)
        AppConstants.keyT3ProviderInstanceId: instance,
      if (model.isNotEmpty && model != modelId)
        AppConstants.keyT3ModelId: model,
    };
    if (updates.isNotEmpty) {
      await _hive.settingsBox.putAll(updates);
      notifySettingsChanged();
    }
  }

  /// Saves nothing; connects with the current Hive settings and reads the
  /// server configuration. Used by the settings "Test" button.
  Future<T3ServerConfig> testConnection() async {
    if (isConnected.value || _connecting != null) {
      await disconnect();
      try {
        await _connecting;
      } catch (_) {}
    }
    await connect();
    return fetchServerConfig();
  }

  Future<http.Response> _requestWithoutRedirect(
    String method,
    String url, {
    Map<String, String> headers = const {},
    required Duration timeout,
  }) {
    final request = http.Request(method, Uri.parse(url))
      ..followRedirects = false
      ..headers.addAll(headers);
    return _http.send(request).then(http.Response.fromStream).timeout(timeout);
  }

  Future<dynamic> _getJson(String url, String accessToken) async {
    final response = await _requestWithoutRedirect(
      'GET',
      url,
      headers: {'Authorization': 'Bearer $accessToken'},
      timeout: _httpTimeout,
    );
    if (response.statusCode != 200) {
      throw Exception('T3 ${Uri.parse(url).path}: HTTP ${response.statusCode}');
    }
    return jsonDecode(response.body);
  }

  Future<dynamic> _getJsonOrNull(String url, String accessToken) async {
    try {
      return await _getJson(url, accessToken);
    } catch (_) {
      return null;
    }
  }

  List<T3ProjectOption> _parseProjects(dynamic decoded) => _wireList(decoded)
      .map(
        (project) => T3ProjectOption(
          id: project['id']?.toString() ?? '',
          title:
              project['title']?.toString() ?? project['id']?.toString() ?? '',
          workspaceRoot: project['workspaceRoot']?.toString() ?? '',
        ),
      )
      .where((project) => project.id.isNotEmpty)
      .toList();

  List<T3ProviderOption> _parseProviders(dynamic decoded) => _wireList(decoded)
      .map(
        (provider) => T3ProviderOption(
          id: provider['id']?.toString() ?? '',
          name:
              provider['name']?.toString() ?? provider['id']?.toString() ?? '',
        ),
      )
      .where((provider) => provider.id.isNotEmpty)
      .toList();

  List<T3ModelOption> _parseModels(dynamic decoded) => _wireList(decoded)
      .where((model) => model['enabled'] != false)
      .map((model) {
        final id =
            model['id']?.toString() ?? model['modelID']?.toString() ?? '';
        return T3ModelOption(
          id: id,
          providerId: model['providerID']?.toString() ?? '',
          name: model['name']?.toString() ?? id,
        );
      })
      .where((model) => model.id.isNotEmpty)
      .toList();

  /// Accepts a bare array, `{data: [...]}`, `{projects: [...]}` or
  /// `{data: {projects: [...]}}` — the server has used both shapes.
  List<Map<String, dynamic>> _wireList(dynamic decoded) {
    var value = decoded;
    for (var depth = 0; depth < 3; depth++) {
      if (value is! Map) break;
      if (value['data'] != null) {
        value = value['data'];
      } else {
        final listKey = const ['projects', 'providers', 'models'].firstWhere(
          (key) => value is Map && value[key] is List,
          orElse: () => '',
        );
        if (listKey.isEmpty) break;
        value = value[listKey];
      }
    }
    if (value is! List) return const [];
    return value
        .whereType<Map>()
        .map((entry) => Map<String, dynamic>.from(entry))
        .toList();
  }

  // ─── Threads & Messages ──────────────────────────

  /// Reject a launch, projection or dispatch whose settings/connection were
  /// replaced while waiting for an RPC reply. A stale operation must never
  /// repopulate the cache or send work with the new connection.
  ({String projectId, String providerInstanceId, String model})
      get _launchSettings => (
            projectId: projectId,
            providerInstanceId: providerInstanceId,
            model: modelId,
          );

  void _requireCurrentTarget(
    _T3WsRpc rpc,
    int generation,
    String mode, {
    ({String projectId, String providerInstanceId, String model})? target,
  }) {
    if (_savingSettings ||
        generation != _targetGeneration ||
        !identical(rpc, _rpc) ||
        rpc.isClosed ||
        _connectedBase != _endpointBase ||
        _connectedToken != token ||
        runtimeMode != mode ||
        (target != null && target != _launchSettings)) {
      throw T3Exception('T3 connection or settings changed. Please retry.');
    }
  }

  /// Stored thread of [chatId] and the permissions it was launched with.
  ({String id, String? mode})? _threadOf(String? chatId) {
    if (chatId == null) {
      final id = cachedThreadId;
      if (id == null) return null;
      return (
        id: id,
        mode: _hive.getSetting<String>(AppConstants.keyT3ThreadRuntimeMode),
      );
    }
    final stored = _hive.settingsBox.get(_chatThreadsKey);
    final entry = stored is Map ? stored[chatId] : null;
    if (entry is! Map || entry['thread'] is! String) return null;
    return (id: entry['thread'] as String, mode: entry['mode']?.toString());
  }

  Future<void> _storeThread(String? chatId, String threadId, String mode) {
    if (chatId == null) {
      return _hive.settingsBox.putAll({
        AppConstants.keyT3ThreadId: threadId,
        AppConstants.keyT3ThreadRuntimeMode: mode,
      });
    }
    final stored = _hive.settingsBox.get(_chatThreadsKey);
    return _hive.settingsBox.put(_chatThreadsKey, <String, dynamic>{
      if (stored is Map) ...Map<String, dynamic>.from(stored),
      chatId: {'thread': threadId, 'mode': mode},
    });
  }

  /// Drops the link between a deleted chat and its T3 thread.
  Future<void> forgetChat(String chatId) async {
    final stored = _hive.settingsBox.get(_chatThreadsKey);
    if (stored is! Map || !stored.containsKey(chatId)) return;
    await _hive.settingsBox.put(
      _chatThreadsKey,
      Map<String, dynamic>.from(stored)..remove(chatId),
    );
  }

  /// Thread of [chatId] (or of the app when null). A stored thread is checked
  /// with the server first; otherwise a new one is launched and remembered
  /// together with the permissions that launched it.
  Future<String> openThread({String? chatId}) async {
    final rpc = _rpc;
    if (rpc == null) {
      throw T3Exception('T3 Code is not connected.');
    }
    final generation = _targetGeneration;
    final mode = runtimeMode;
    final opened = await _openThread(rpc, generation, mode, chatId);
    _requireCurrentTarget(rpc, generation, mode, target: opened.target);
    return opened.threadId;
  }

  Future<({
    String threadId,
    ({String projectId, String providerInstanceId, String model}) target
  })> _openThread(
    _T3WsRpc rpc,
    int generation,
    String mode,
    String? chatId,
  ) async {
    _requireCurrentTarget(rpc, generation, mode);
    final cached = _threadOf(chatId);
    if (cached != null) {
      final target = _launchSettings;
      dynamic projection;
      try {
        projection = await rpc.request(
          'orchestration.getThreadProjection',
          {
            'threadId': cached.id,
            'fields': ['runs'],
          },
        );
      } on TimeoutException {
        // A slow server still has the thread; do not lose its context.
        throw T3Exception('T3 Code did not answer in time. Please retry.');
      } catch (_) {
        // The thread is gone; launch a new one below only if this
        // connection and permission scope are still current.
      }
      _requireCurrentTarget(rpc, generation, mode, target: target);
      final thread = projection is Map ? projection['thread'] : null;
      // Do not infer the scope of a legacy cached thread or a missing project.
      if (thread is Map &&
          target.projectId.isNotEmpty &&
          thread['projectId']?.toString() == target.projectId &&
          thread['deletedAt'] == null &&
          thread['archivedAt'] == null &&
          (thread['runtimeMode']?.toString() ?? cached.mode) == mode) {
        currentSessionTitle.value = thread['title']?.toString() ?? '';
        return (threadId: cached.id, target: target);
      }
    }
    final target = await _resolveLaunchTarget();
    _requireCurrentTarget(rpc, generation, mode, target: target);
    final result = await rpc.request(
      'orchestration.launchThread',
      _launchPayload(target, mode),
    );
    _requireCurrentTarget(rpc, generation, mode, target: target);
    final threadId =
        (result is Map ? result['threadId']?.toString() : null) ?? '';
    if (threadId.isEmpty) throw T3Exception('T3 server returned no thread ID.');
    await _storeThread(chatId, threadId, mode);
    _requireCurrentTarget(rpc, generation, mode, target: target);
    return (threadId: threadId, target: target);
  }

  /// Fills missing launch settings from the server and persists what it finds.
  Future<({String projectId, String providerInstanceId, String model})>
      _resolveLaunchTarget() async {
    var project = projectId;
    var instance = providerInstanceId;
    var model = modelId;
    if (project.isEmpty || instance.isEmpty || model.isEmpty) {
      try {
        final config = await fetchServerConfig();
        await applyServerDefaults(config);
        project = projectId;
        instance = providerInstanceId;
        model = modelId;
      } catch (e) {
        _log.warning('T3 Code discovery failed', details: e);
      }
    }
    if (project.isEmpty) {
      throw T3Exception(
        'Choose a T3 project in Settings.',
      );
    }
    if (instance.isEmpty) {
      throw T3Exception(
        'Choose a T3 provider in Settings.',
      );
    }
    if (model.isEmpty) {
      throw T3Exception(
        'Choose a T3 model in Settings.',
      );
    }
    return (projectId: project, providerInstanceId: instance, model: model);
  }

  Map<String, dynamic> _launchPayload(
    ({String projectId, String providerInstanceId, String model}) target,
    String mode,
  ) =>
      {
        'commandId': _commandId(),
        'projectId': target.projectId,
        'title': 'Free LocalAI Chat',
        'modelSelection': {
          'instanceId': target.providerInstanceId,
          'model': target.model,
        },
        'runtimeMode': mode,
        'interactionMode': 'default',
        'workspaceStrategy': {'type': 'root'},
      };

  String _commandId() => 'free-localai-${_uuid.v4()}';

  /// Sends [text] on the T3 thread of [chatId] and returns the whole answer.
  ///
  /// [onToken] only receives new text. Messages of one chat run one after the
  /// other, different chats in parallel. Cancelling [handle] interrupts the
  /// run on the server and completes with the text received so far. A dropped
  /// connection is resumed; failures throw with a readable message.
  Future<String> sendMessage({
    required String text,
    String? chatId,
    GenerationHandle? handle,
    void Function(String token)? onToken,
  }) async {
    if (_savingSettings) throw StateError('T3 settings are being saved.');
    final request = handle ?? GenerationHandle();
    final key = chatId ?? '';
    final gate = _chatGates.putIfAbsent(key, GenerationGate.new);
    try {
      return await gate.run(request, () async {
            final turn = _T3Turn(
              chatId: key,
              messageId: _uuid.v4(),
              onToken: onToken,
            );
            _turns.add(turn);
            final unregister = request.onCancel(() {
              turn.cancel();
              _syncApprovals(turn);
            });
            unawaited(_drive(turn, text, chatId));
            try {
              return await turn.done.future;
            } finally {
              unregister();
              _syncApprovals(turn);
            }
          }) ??
          '';
    } finally {
      if (gate.isIdle && identical(_chatGates[key], gate)) {
        _chatGates.remove(key);
      }
    }
  }

  /// Runs [turn] to its end on the server, across dropped connections. A
  /// cancelled turn stays here until its run is interrupted.
  Future<void> _drive(_T3Turn turn, String text, String? chatId) async {
    final generation = _targetGeneration;
    final mode = runtimeMode;
    ({String projectId, String providerInstanceId, String model})? target;
    Map<String, dynamic>? message;
    var accepted = false;
    DateTime? lostAt;
    var retries = 0;
    try {
      while (!turn.ended.isCompleted) {
        _T3WsRpc? rpc;
        try {
          await connect();
          rpc = _rpc;
          if (rpc == null) throw T3Exception('T3 Code is not connected.');
          if (turn.isCancelled && message == null) return;
          _requireCurrentTarget(rpc, generation, mode, target: target);
          if (turn.threadId == null) {
            final opened = await _openThread(rpc, generation, mode, chatId);
            turn.threadId = opened.threadId;
            target = opened.target;
          }
          if (turn.isCancelled && message == null) return;
          final lost = (await _subscribeTurn(rpc, turn)).lost;
          if (turn.ended.isCompleted) return;
          _requireCurrentTarget(rpc, generation, mode, target: target);
          lostAt = null;
          retries = 0;
          if (turn.runId != null) accepted = true;
          if (!accepted) {
            if (turn.isCancelled) return; // It never reached the server.
            // Repeating the same command after a drop is safe: the server
            // recognises its id.
            message ??= _dispatchPayload(turn, text);
            await rpc.request('orchestration.dispatchCommand', message);
            accepted = true;
          }
          await Future.any([turn.ended.future, turn.cancelled.future, lost]);
          if (turn.ended.isCompleted) return;
          await _interruptRun(rpc, turn, lost);
          return;
        } catch (e) {
          if (turn.ended.isCompleted) return;
          final dropped = rpc?.isClosed ?? lostAt != null;
          if (message == null ||
              !dropped ||
              _disposed ||
              _stopping ||
              _savingSettings ||
              generation != _targetGeneration) {
            rethrow;
          }
          lostAt ??= DateTime.now();
          if (DateTime.now().difference(lostAt) > _resumeWindow) {
            if (_reconnectTimer == null) _scheduleReconnect();
            throw T3Exception(
              'Lost the connection to T3 Code. The task may still be running '
              'there.',
            );
          }
        }
        turn.releaseStream();
        await Future.any([
          turn.ended.future,
          Future<void>.delayed(reconnectDelayFor(retries++)),
        ]);
      }
    } catch (e) {
      turn.fail(e is TimeoutException
          ? T3Exception('T3 Code did not answer in time. Please retry.')
          : e);
    } finally {
      turn.releaseStream();
      turn.end();
      _turns.remove(turn);
      _syncApprovals(turn);
    }
  }

  /// Follows the thread of [turn]. The returned `lost` future fails when the stream
  /// ends. No cursor is sent: the server then always starts with a snapshot,
  /// while an up-to-date cursor would yield nothing until the next event.
  Future<({Future<void> lost})> _subscribeTurn(
    _T3WsRpc rpc,
    _T3Turn turn,
  ) async {
    final stream = rpc.requestStream(
      'orchestration.subscribeThread',
      {'threadId': turn.threadId},
    );
    turn.onRelease = stream.cancel;
    await stream.opened.future.timeout(_T3WsRpc.requestTimeout);
    final lost = stream.closed.future.then<void>(
      (_) => throw T3Exception('T3 Code ended the thread stream.'),
    );
    lost.ignore();
    return (lost: lost);
  }

  Future<void> _interruptRun(
    _T3WsRpc rpc,
    _T3Turn turn,
    Future<void> lost,
  ) async {
    await Future.any([turn.runKnown.future, turn.ended.future, lost])
        .timeout(_T3WsRpc.requestTimeout);
    if (turn.ended.isCompleted) return;
    final commands = ['run.interrupt', 'queued-run.cancel'];
    // A queued run may start while it is being cancelled, so try both.
    for (final type
        in turn.runStatus == 'queued' ? commands.reversed : commands) {
      try {
        await rpc.request('orchestration.dispatchCommand', {
          'type': type,
          'commandId': _commandId(),
          'threadId': turn.threadId,
          'runId': turn.runId,
        });
        return;
      } on T3Exception catch (e) {
        if (rpc.isClosed) rethrow;
        _log.warning('T3 Code could not stop the run', details: e);
      }
    }
  }

  Map<String, dynamic> _dispatchPayload(_T3Turn turn, String text) => {
        'type': 'message.dispatch',
        'commandId': _commandId(),
        'threadId': turn.threadId,
        'messageId': turn.messageId,
        'text': text,
        'attachments': <String>[],
        'createdBy': 'user',
        'creationSource': 'web',
        'dispatchMode': {
          'type': turn.threadIsBusy ? 'queue_after_active' : 'start_immediately',
        },
      };

  // ─── Stream handling ─────────────────────────────

  void _handleStreamFrame(Map item) {
    Object? threadId;
    if (item['kind'] == 'snapshot') {
      final projection = item['projection'];
      final thread = projection is Map ? projection['thread'] : null;
      threadId = thread is Map ? thread['id'] : null;
    } else if (item['kind'] == 'event') {
      final event = item['event'];
      if (event is! Map) return;
      final payload = event['payload'];
      threadId =
          event['threadId'] ?? (payload is Map ? payload['threadId'] : null);
    }
    if (threadId == null) return;
    for (final turn in List.of(_turns)) {
      if (turn.threadId != threadId) continue;
      if (turn.apply(item)) _syncApprovals(turn);
      if (turn.runStatus.isNotEmpty) currentSessionState.value = turn.runStatus;
    }
  }

  void _syncApprovals(_T3Turn turn) {
    final open = turn.done.isCompleted
        ? const <T3ApprovalRequest>[]
        : [
            for (final request in turn.pendingRequests)
              turn.describe(
                request,
                (approved) => _answerRequest(turn, request, approved),
              ),
          ];
    final others = approvals.where((a) => !turn.shown.contains(a)).toList();
    if (open.isEmpty && others.length == approvals.length) return;
    turn.shown = open;
    approvals.assignAll([...others, ...open]);
  }

  Future<void> _answerRequest(_T3Turn turn, Map request, bool approved) async {
    final rpc = _rpc;
    if (rpc == null || rpc.isClosed) {
      throw T3Exception('T3 Code is not connected. Please retry.');
    }
    if (turn.done.isCompleted ||
        !turn.pendingRequests.any((r) => r['id'] == request['id'])) {
      throw T3Exception('This request is no longer open.');
    }
    await rpc.request('orchestration.dispatchCommand', {
      'type': 'runtime-request.respond',
      'commandId': _commandId(),
      'threadId': turn.threadId,
      'requestId': request['id'],
      'decision': approved ? 'accept' : turn.refusalFor(request),
      'createdBy': 'user',
      'creationSource': 'web',
    });
    turn.requests.remove(request['id']);
    _syncApprovals(turn);
  }

  @override
  void onClose() {
    _disposed = true;
    unawaited(_settingsWatch?.cancel());
    unawaited(disconnect());
    if (_ownsHttpClient) _http.close();
    super.onClose();
  }
}

/// One user message and the run that answers it.
class _T3Turn {
  _T3Turn({required this.chatId, required this.messageId, this.onToken}) {
    done.future.ignore();
  }

  final String chatId;
  final String messageId;
  final void Function(String)? onToken;
  String? threadId;

  /// What the caller waits for.
  final done = Completer<String>();

  /// Nothing is left to do on the server.
  final ended = Completer<void>();
  final cancelled = Completer<void>();
  final runKnown = Completer<void>();
  void Function()? onRelease;

  String? runId;
  String runStatus = '';
  final _runs = <String, String>{};

  /// Current and already forwarded text per answer item, in order.
  final _items = <String, String>{};
  final _emitted = <String, String>{};
  String _lastMessage = '';
  String? _failure;

  /// Open requests and the items describing them, by request id.
  final requests = <String, Map>{};
  final _prompts = <String, Map>{};
  List<T3ApprovalRequest> shown = const [];

  bool get isCancelled => cancelled.isCompleted;
  bool get threadIsBusy => _runs.values.any(
        (s) => s.isNotEmpty && !T3AgentService._terminalRunStatuses.contains(s),
      );

  String get text {
    final parts = _items.values.where((t) => t.trim().isNotEmpty);
    return parts.isEmpty ? _lastMessage : parts.join('\n\n');
  }

  void releaseStream() {
    final release = onRelease;
    onRelease = null;
    release?.call();
  }

  void end() {
    if (!ended.isCompleted) ended.complete();
  }

  void complete() {
    if (!done.isCompleted) done.complete(text);
    end();
  }

  void fail(Object error) {
    if (!done.isCompleted) done.completeError(error);
    end();
  }

  void cancel() {
    if (!done.isCompleted) done.complete(text);
    if (!cancelled.isCompleted) cancelled.complete();
  }

  /// Applies a stream item; true when the open requests may have changed.
  bool apply(Map item) {
    if (ended.isCompleted) return false;
    if (item['kind'] == 'event') {
      final event = item['event'] as Map;
      final payload = event['payload'];
      final changed = payload is Map && _applyRecord('${event['type']}', payload);
      _checkEnd();
      return changed;
    }
    final projection = item['projection'] as Map;
    _runs.clear();
    requests.clear();
    _prompts.clear();
    for (final (key, type) in const [
      ('runs', 'run.updated'),
      ('messages', 'message.updated'),
      ('turnItems', 'turn-item.updated'),
      ('runtimeRequests', 'runtime-request.updated'),
    ]) {
      final records = projection[key];
      if (records is! List) continue;
      for (final record in records.whereType<Map>()) {
        _applyRecord(type, record);
      }
    }
    _checkEnd();
    return true;
  }

  bool _applyRecord(String type, Map record) {
    final id = record['id']?.toString() ?? '';
    switch (type) {
      case 'run.created':
      case 'run.updated':
        final status = record['status']?.toString() ?? '';
        _runs[id] = status;
        if (record['userMessageId'] == messageId) _setRun(id);
        if (id == runId) runStatus = status;
      case 'message.updated':
        final run = record['runId']?.toString();
        if (id == messageId && run != null) _setRun(run);
        if (record['role'] == 'assistant' && run != null && run == runId) {
          _lastMessage = record['text']?.toString() ?? _lastMessage;
        }
      case 'turn-item.updated':
        final requestId = record['requestId']?.toString();
        if (requestId != null) {
          _prompts[requestId] = record;
          return true;
        }
        if (runId == null || record['runId']?.toString() != runId) break;
        if (record['type'] == 'error') {
          final failure = record['failure'];
          if (failure is Map) _failure = failure['message']?.toString();
        } else if (record['type'] == 'assistant_message') {
          final text = record['text'];
          if (text is String) _setText(id, text);
        }
      case 'runtime-request.updated':
        // Other kinds are handled between the server and the provider.
        const userKinds = {
          'command',
          'file-read',
          'file-change',
          'mcp-elicitation',
          'permission',
          'user_input',
        };
        if (record['status'] == 'pending' &&
            userKinds.contains(record['kind'])) {
          requests[id] = record;
        } else {
          requests.remove(id);
        }
        return true;
      case 'thread.deleted':
        fail(T3Exception('The T3 thread was deleted.'));
    }
    return false;
  }

  void _setRun(String id) {
    runId = id;
    runStatus = _runs[id] ?? runStatus;
    if (!runKnown.isCompleted) runKnown.complete();
  }

  void _setText(String id, String text) {
    _items[id] = text;
    if (done.isCompleted) return;
    final sent = _emitted[id];
    // Forwarded text cannot be taken back, so only additions to the newest
    // item are streamed; the final answer has every correction.
    if (sent == null) {
      if (text.isEmpty) return;
      final separator = _emitted.isEmpty ? '' : '\n\n';
      _emitted[id] = text;
      onToken?.call('$separator$text');
    } else if (_emitted.keys.last == id &&
        text.length > sent.length &&
        text.startsWith(sent)) {
      _emitted[id] = text;
      onToken?.call(text.substring(sent.length));
    }
  }

  void _checkEnd() {
    if (runId == null ||
        !T3AgentService._terminalRunStatuses.contains(runStatus)) {
      return;
    }
    if (runStatus == 'failed') {
      fail(T3Exception('T3 Code: ${_failure ?? 'The run failed.'}'));
    } else if (runStatus != 'completed' && text.isEmpty) {
      fail(T3Exception('The task was stopped in T3 Code.'));
    } else {
      complete();
    }
  }

  Iterable<Map> get pendingRequests => requests.values;

  Iterable<Map> _optionsOf(Map request) {
    final options = _prompts[request['id']]?['options'];
    return options is List ? options.whereType<Map>() : const [];
  }

  /// The mildest refusal the provider offers.
  String refusalFor(Map request) {
    if (request['kind'] == 'user_input') return 'cancel';
    final options = _optionsOf(request);
    return options.isEmpty || options.any((o) => o['decision'] == 'decline')
        ? 'decline'
        : 'cancel';
  }

  T3ApprovalRequest describe(
    Map request,
    Future<void> Function(bool approved) answer,
  ) {
    final prompt = _prompts[request['id']] ?? const {};
    final isQuestion = request['kind'] == 'user_input';
    final options = _optionsOf(request);
    final once = options.where((o) => o['decision'] == 'accept');
    final lines = <String>[];
    void add(Object? line) {
      final text = line?.toString().trim() ?? '';
      if (text.isNotEmpty) lines.add(text);
    }

    if (isQuestion) {
      final questions = prompt['questions'];
      if (questions is List) {
        for (final question in questions.whereType<Map>()) {
          add(question['question']);
        }
      }
    } else {
      add(prompt['prompt']);
      add(prompt['reason']);
      // Approving a push also runs the hooks of the repository.
      final hooks = prompt['pushHooks'];
      final commands = hooks is Map ? hooks['commands'] : null;
      if (commands is List) {
        for (final command in commands.whereType<Map>()) {
          add('Also runs: ${command['command']}');
        }
      }
    }
    final canApprove = !isQuestion &&
        lines.isNotEmpty &&
        (options.isEmpty || once.isNotEmpty);
    if (canApprove) {
      for (final option in once) {
        add(option['warning']);
      }
    }
    final app = prompt['appName']?.toString() ?? '';
    final title = switch (request['kind']) {
      'command' => 'Run a command?',
      'file-read' => 'Read files?',
      'file-change' => 'Change files?',
      'user_input' => 'The agent has a question',
      _ => 'Allow this action?',
    };
    return T3ApprovalRequest._(
      id: request['id'].toString(),
      chatId: chatId,
      title: app.isEmpty ? title : '$app: $title',
      details: lines.join('\n'),
      canApprove: canApprove,
      answer: answer,
    );
  }
}

class _RpcCall {
  _RpcCall(this.completer);
  final Completer<dynamic> completer;
}

class _RpcStream {
  _RpcStream(this.cancel) {
    // The closed future is observed by the service; keep errors handled for
    // streams nobody listens to.
    closed.future.then((_) {}, onError: (Object _, StackTrace __) {});
  }

  final void Function() cancel;
  final opened = Completer<void>();
  final closed = Completer<void>();

  void onChunk() {
    if (!opened.isCompleted) opened.complete();
  }

  void onSuccess() {
    if (!opened.isCompleted) opened.complete();
    if (!closed.isCompleted) closed.complete();
  }

  void onError(Object error, [StackTrace? stackTrace]) {
    if (!opened.isCompleted) opened.completeError(error, stackTrace);
    if (!closed.isCompleted) closed.completeError(error, stackTrace);
  }
}

/// Minimal Effect RPC-over-WebSocket client. Frames use the same envelopes as
/// `RpcSerialization.layerJson` (see effect's `rpc/RpcMessage.ts`).
class _T3WsRpc {
  _T3WsRpc._(this._onFrame, this._onDisconnected);

  static const Duration _pingInterval = Duration(seconds: 5);
  static const Duration _pingTimeout = Duration(seconds: 30);
  static const Duration requestTimeout = Duration(seconds: 30);

  final void Function(Map frame) _onFrame;
  final void Function() _onDisconnected;

  T3WsChannel? _channel;
  StreamSubscription? _sub;
  Timer? _pingTimer;
  DateTime _lastActivity = DateTime.now();
  int _nextId = 0;
  final Map<int, _RpcCall> _pending = {};
  final Map<int, _RpcStream> _streams = {};
  bool _closed = false;
  bool _failed = false;

  int bytesSent = 0;
  int bytesReceived = 0;

  bool get isClosed => _closed;

  static Future<_T3WsRpc> connect(
    T3WsConnector connector,
    Uri url, {
    required void Function() onClosed,
    required void Function(Map frame) onFrame,
  }) async {
    final rpc = _T3WsRpc._(onFrame, onClosed);
    rpc._channel = await connector(url);
    await rpc._channel!.ready;
    rpc._sub = rpc._channel!.messages.listen(rpc._onFrames,
        onDone: rpc._onChannelClosed, onError: (_) => rpc._onChannelClosed());
    rpc._pingTimer = Timer.periodic(_pingInterval, (_) {
      if (rpc._closed) return;
      if (DateTime.now().difference(rpc._lastActivity) > _pingTimeout) {
        // Dead socket: fail pending work, close and let the service reconnect.
        unawaited(rpc.close().whenComplete(rpc._onDisconnected));
        return;
      }
      rpc._sendFrame({'_tag': 'Ping'});
    });
    return rpc;
  }

  Future<T> request<T>(String tag, [Map? payload]) {
    if (_closed) {
      return Future<T>.error(T3Exception('T3 connection closed.'));
    }
    final id = _nextId++;
    final call = _RpcCall(Completer<dynamic>());
    _pending[id] = call;
    _sendFrame({
      '_tag': 'Request',
      'id': id,
      'tag': tag,
      'payload': payload ?? const {},
      'headers': const [],
    });
    return call.completer.future.timeout(requestTimeout, onTimeout: () {
      _pending.remove(id);
      throw TimeoutException('T3 request $tag timed out', requestTimeout);
    }) as Future<T>;
  }

  _RpcStream requestStream(String tag, Map payload) {
    final id = _nextId++;
    final stream = _RpcStream(() => _cancelStream(id));
    if (_closed) {
      stream.onError(T3Exception('T3 connection closed.'));
      return stream;
    }
    _streams[id] = stream;
    _sendFrame({
      '_tag': 'Request',
      'id': id,
      'tag': tag,
      'payload': payload,
      'headers': const [],
    });
    return stream;
  }

  void _cancelStream(int id) {
    if (_streams.remove(id) == null) return;
    _sendFrame({'_tag': 'Interrupt', 'requestId': id});
  }

  void _sendFrame(Map frame) {
    if (_closed) return;
    final encoded = jsonEncode(frame);
    bytesSent += encoded.length;
    _channel?.send(encoded);
  }

  void _onFrames(String data) {
    _lastActivity = DateTime.now();
    try {
      bytesReceived += data.length;
      final decoded = jsonDecode(data);
      for (final frame in (decoded is List ? decoded : [decoded])) {
        _handleFrame(frame);
      }
    } catch (_) {}
  }

  void _handleFrame(dynamic frame) {
    if (frame is! Map) return;
    final tag = frame['_tag'];
    if (tag == 'Chunk') {
      final id = frame['requestId'];
      try {
        if (id is int) _streams[id]?.onChunk();
        final values = frame['values'];
        if (values is List) {
          for (final value in values) {
            if (value is Map) _onFrame(value);
          }
        }
      } finally {
        // The server stops a stream after a few unacknowledged chunks.
        if (_streams.containsKey(id)) {
          _sendFrame({'_tag': 'Ack', 'requestId': id});
        }
      }
    } else if (tag == 'Exit') {
      final id = frame['requestId'];
      final exit = frame['exit'];
      if (id is! int || exit is! Map) return;
      final call = _pending.remove(id);
      if (call != null) {
        if (exit['_tag'] == 'Success') {
          if (!call.completer.isCompleted) {
            call.completer.complete(exit['value']);
          }
        } else if (!call.completer.isCompleted) {
          call.completer.completeError(_errorOf(exit));
        }
      }
      final stream = _streams.remove(id);
      if (stream != null) {
        if (exit['_tag'] == 'Success') {
          stream.onSuccess();
        } else {
          stream.onError(_errorOf(exit));
        }
      }
    } else if (tag == 'Defect') {
      _failAll('Server-Defect: ${frame['defect']}');
      _onDisconnected();
    } else if (tag == 'Ping') {
      final requestId = frame['requestId'];
      _sendFrame({
        '_tag': 'Pong',
        if (requestId != null) 'requestId': requestId,
      });
    }
  }

  Object _errorOf(Map exit) {
    final cause = exit['cause'];
    if (cause is List) {
      for (final item in cause.whereType<Map>()) {
        final error = item['error'] ?? item['defect'];
        final message = error is Map ? error['message'] : error;
        if (message != null) return T3Exception('T3 Code: $message');
      }
    }
    return T3Exception('T3 Code rejected the request.');
  }

  void _failAll(String reason) {
    if (_failed) return;
    _failed = true;
    _closed = true;
    _pingTimer?.cancel();
    for (final call in _pending.values) {
      if (!call.completer.isCompleted) {
        call.completer.completeError(T3Exception(reason));
      }
    }
    _pending.clear();
    final streams = List<_RpcStream>.of(_streams.values);
    _streams.clear();
    for (final stream in streams) {
      stream.onError(T3Exception(reason));
    }
  }

  void _onChannelClosed() {
    if (_closed) return;
    _failAll('T3 Code connection lost.');
    _onDisconnected();
  }

  Future<void> close() async {
    _pingTimer?.cancel();
    await _sub?.cancel();
    _failAll('T3 Code connection lost.');
    await _channel?.close();
  }
}
