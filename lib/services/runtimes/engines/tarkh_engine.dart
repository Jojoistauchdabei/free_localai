import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:get/get.dart';

import '../../../core/constants.dart';
import '../../generation_handle.dart';
import '../../hive_service.dart';
import '../../openai_compatible_endpoint.dart';
import '../../tarkh_discovery_service.dart';
import '../runtime_engine.dart';

typedef TarkhConnectionSnapshot = ({
  String baseUrl,
  String apiKey,
  String? modelId,
});

/// Runtime-Engine für einen Tarkh-Server (`quanta_core --server`).
///
/// Tarkh selbst läuft auf dem Gerät, das das Modell besitzt (Linux, Android,
/// iPad, Raspberry Pi, …) und stellt dort eine OpenAI-kompatible HTTP-API
/// bereit. Diese Engine ist der Client: sie prüft den Server, listet dessen
/// Modelle und benchmarkt sie. Dadurch können iPad und Android dasselbe
/// Modell nutzen, ohne es jeweils herunterzuladen – das Modell liegt nur
/// einmal auf dem Host-Gerät.
class TarkhEngine extends RuntimeEngine {
  /// Tells our DeepSeek backend that a `replacement` event is understood.
  static const revisionsHeader = 'x-privatelm-revisions';

  TarkhEngine({
    String? baseUrl,
    String? apiKey,
    this.generationTimeout = const Duration(minutes: 3),
  })  : _baseUrlOverride = baseUrl,
        _apiKeyOverride = apiKey;

  /// Longest time the server may stay silent before a chat gives up.
  final Duration generationTimeout;

  final String? _baseUrlOverride;
  final String? _apiKeyOverride;

  // The runtime manager and chat use the same instance, so traffic metrics
  // are real and cancelling a chat closes its actual HTTP connection.
  static final TarkhEngine shared = TarkhEngine();
  static final RxString localServerUrl = ''.obs;
  static final RxString localModelId = ''.obs;

  static const String defaultBaseUrl = 'http://127.0.0.1:8080';
  static const Duration _timeout = Duration(seconds: 5);

  /// Wird erhöht, wenn die Tarkh-Server-Einstellungen gespeichert wurden,
  /// damit abhängige UI-Bereiche (z. B. die Settings-Zeile) neu bauen.
  static final RxInt settingsRevision = 0.obs;

  /// Das Modell, das zuletzt über Tarkh geladen wurde (für die Modellliste).
  static final RxString loadedModelName = ''.obs;

  /// Gemessene Geschwindigkeit der letzten Tarkh-Generierung.
  static final RxDouble lastTokensPerSecond = 0.0.obs;

  int _bytesSent = 0;
  int _bytesReceived = 0;
  double _lastSpeed = 0;
  DateTime? _lastActivityAt;
  String? _lastError;
  DateTime? _lastErrorAt;
  int _activeConnections = 0;
  final _activeChats = <GenerationHandle>{};
  final _clock = Stopwatch()..start();
  Duration _lastProgress = Duration.zero;
  bool get isGenerating => _activeChats.isNotEmpty;

  HiveService? get _hive =>
      Get.isRegistered<HiveService>() ? Get.find<HiveService>() : null;

  static String normalizeBaseUrl(String raw) {
    final endpoint = OpenAICompatibleEndpoint.parse(raw);
    final path = endpoint.base.path.replaceFirst(RegExp(r'/v1$'), '');
    return endpoint.base
        .replace(path: path)
        .toString()
        .replaceFirst(RegExp(r'/+$'), '');
  }

  String get baseUrl {
    final raw = _baseUrlOverride ??
        (localServerUrl.value.isNotEmpty
            ? localServerUrl.value
            : _hive?.getSetting<String>(AppConstants.keyTarkhServerUrl) ?? '');
    if (raw.trim().isEmpty) return '';
    // A bad legacy setting is displayed as unavailable rather than crashing
    // every UI that reads baseUrl; requests still reject invalid URLs.
    try {
      return normalizeBaseUrl(raw);
    } on FormatException {
      return raw.trim();
    }
  }

  String get apiKey {
    // Explicit overrides are isolated from the saved server. In particular,
    // a local/test endpoint must never inherit credentials for a remote host.
    if (_apiKeyOverride != null || _baseUrlOverride != null) {
      return _apiKeyOverride?.trim() ?? '';
    }
    if (localServerUrl.value.isNotEmpty) return '';
    return _hive?.getSetting<String>(AppConstants.keyTarkhServerKey)?.trim() ??
        '';
  }

  String? get _selectedModelId {
    if (_baseUrlOverride != null) return null;
    final id = localServerUrl.value.isNotEmpty
        ? localModelId.value
        : _hive?.getSetting<String>(AppConstants.keyTarkhModelId) ?? '';
    return id.trim().isEmpty ? null : id.trim();
  }

  TarkhConnectionSnapshot get connectionSnapshot =>
      (baseUrl: baseUrl, apiKey: apiKey, modelId: _selectedModelId);

  /// Raw persisted tuple, independent of any temporarily loaded local model.
  static TarkhConnectionSnapshot savedRemoteConnection(HiveService hive) {
    final id = hive.getSetting<String>(AppConstants.keyTarkhModelId)?.trim();
    return (
      baseUrl: hive.getSetting<String>(AppConstants.keyTarkhServerUrl)?.trim() ?? '',
      apiKey: hive.getSetting<String>(AppConstants.keyTarkhServerKey)?.trim() ?? '',
      modelId: id == null || id.isEmpty ? null : id,
    );
  }

  @override
  String get id => 'tarkh';

  @override
  String get name => 'Tarkh';

  @override
  List<String> get platforms => const [
        'android',
        'ipados',
        'ios',
        'linux',
        'macos',
        'windows',
      ];

  @override
  RuntimeType get type => RuntimeType.text;

  @override
  String get version => 'quanta_core';

  Uri _uri(String path, {String? endpoint}) =>
      Uri.parse('${normalizeBaseUrl(endpoint ?? baseUrl)}$path');

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Duration timeout = _timeout,
    String? endpoint,
    String? credential,
  }) async {
    final url = endpoint ?? baseUrl;
    final key = credential ?? apiKey;
    if (url.isEmpty) {
      throw StateError('No Tarkh server configured.');
    }
    final uri = _uri(path, endpoint: url);
    final client = HttpClient()..connectionTimeout = timeout;
    _activeConnections++;
    try {
      final request = await client.openUrl(method, uri).timeout(timeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (key.isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
      }
      if (body != null) {
        final payload = utf8.encode(jsonEncode(body));
        request.headers.contentType = ContentType.json;
        request.contentLength = payload.length;
        request.add(payload);
        _bytesSent += payload.length;
      }
      final response = await request.close().timeout(timeout);
      final bytes = <int>[];
      await for (final chunk in response.timeout(timeout)) {
        bytes.addAll(chunk);
      }
      _bytesReceived += bytes.length;
      _lastActivityAt = DateTime.now();
      final text = utf8.decode(bytes, allowMalformed: true);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        _recordError('HTTP ${response.statusCode}: $text');
        throw HttpException('HTTP ${response.statusCode}: $text', uri: uri);
      }
      _lastError = null;
      _lastErrorAt = null;
      if (text.trim().isEmpty) return const <String, dynamic>{};
      final decoded = jsonDecode(text);
      return decoded is Map<String, dynamic>
          ? decoded
          : <String, dynamic>{'data': decoded};
    } catch (e) {
      _recordError('$e');
      rethrow;
    } finally {
      _activeConnections--;
      client.close(force: true);
    }
  }

  void _recordError(String message) {
    _lastError = message;
    _lastErrorAt = DateTime.now();
  }

  /// `/health` des Tarkh-Servers (Status, Modell, geladene Worker).
  Future<Map<String, dynamic>> health() => _request('GET', '/health');

  /// Stellt sicher, dass ein Tarkh-Server bekannt ist: erst die gespeicherte
  /// Adresse, sonst automatische Suche im lokalen Netz. Gibt die Basis-URL
  /// zurück oder null, wenn kein Server erreichbar ist.
  Future<String?> ensureServer({bool Function()? cancelled}) async {
    // Do not silently reroute a configured endpoint to another host (which
    // would also change where credentials and private prompts are sent).
    if (baseUrl.isNotEmpty) return baseUrl;
    final hive = _hive;
    if (_baseUrlOverride != null || hive == null) return null;
    final prior = savedRemoteConnection(hive);
    final peers = await TarkhDiscoveryService().scan();
    if (cancelled?.call() == true) return null;
    if (baseUrl.isNotEmpty) return baseUrl;
    if (savedRemoteConnection(hive) != prior || peers.length != 1) return null;
    final url = peers.single.url;
    await hive.settingsBox.putAll({
      AppConstants.keyTarkhServerKey: '',
      AppConstants.keyTarkhModelId: '',
      AppConstants.keyTarkhServerUrl: url,
    });
    if (baseUrl != url) return null;
    settingsRevision.value++;
    return url;
  }

  /// Alle Modelle, die der Tarkh-Host anbietet, inkl. solcher, die auf diesem
  /// Gerät gar nicht heruntergeladen sind.
  Future<List<String>> models({String? endpoint, String? credential}) async {
    final json = await _request(
      'GET',
      '/v1/models',
      endpoint: endpoint,
      credential: credential,
    );
    final data = json['data'];
    if (data is! List) return const <String>[];
    return data
        .whereType<Map>()
        .map((entry) => '${entry['id'] ?? ''}'.trim())
        .where((id) => id.isNotEmpty)
        .toSet()
        .toList();
  }

  @override
  Future<RuntimeAvailability> checkAvailability() async {
    final endpoint = baseUrl;
    final credential = apiKey;
    if (endpoint.isEmpty) {
      return const RuntimeAvailability.unavailable(
        'No Tarkh server configured (Settings → Tarkh server).',
      );
    }
    try {
      try {
        final json = await _request(
          'GET',
          '/health',
          endpoint: endpoint,
          credential: credential,
        );
        final status = '${json['status'] ?? ''}'.toLowerCase();
        if (json['loaded'] == false ||
            (status.isNotEmpty &&
                status != 'ok' &&
                status != 'ready' &&
                json['loaded'] != true)) {
          return RuntimeAvailability.unavailable(
            'Tarkh server is running, but its model is not ready ($status).',
          );
        }
        // Health alone can be publicly accessible even if inference needs
        // authorization. Verify the model endpoint below when available.
        if (json['loaded'] == true) {
          try {
            final available = await models(
              endpoint: endpoint,
              credential: credential,
            );
            if (available.isEmpty) {
              return const RuntimeAvailability.unavailable(
                'Tarkh does not offer a model yet.',
              );
            }
          } on HttpException catch (error) {
            if (!error.message.startsWith('HTTP 404')) rethrow;
          }
          return const RuntimeAvailability.available();
        }
      } on HttpException catch (error) {
        if (!error.message.startsWith('HTTP 404')) rethrow;
      }
      // Older compatible servers may have no /health. A nonempty model
      // listing confirms readiness; generic HTTP 200 /health does not.
      final available = await models(
        endpoint: endpoint,
        credential: credential,
      );
      return available.isNotEmpty
          ? const RuntimeAvailability.available()
          : const RuntimeAvailability.unavailable(
              'Tarkh does not offer a model yet.',
            );
    } catch (error) {
      return RuntimeAvailability.unavailable(
        'Tarkh server not reachable ($endpoint): $error',
      );
    }
  }

  @override
  Future<BenchmarkResult> benchmark({
    required String prompt,
    int maxTokens = 64,
  }) async {
    final availability = await checkAvailability();
    if (!availability.available) {
      return BenchmarkResult(
        success: false,
        error: availability.reason ?? 'Tarkh is not available',
      );
    }
    final endpoint = baseUrl;
    final credential = apiKey;
    String? model = _selectedModelId;
    try {
      final available = await models(
        endpoint: endpoint,
        credential: credential,
      );
      if (model == null && available.isNotEmpty) model = available.first;
    } catch (_) {
      // Modellliste ist optional; der Server nimmt auch den Standard.
    }
    final stopwatch = Stopwatch()..start();
    try {
      final json = await _request(
        'POST',
        '/v1/chat/completions',
        body: {
          if (model != null) 'model': model,
          'messages': [
            {'role': 'user', 'content': prompt},
          ],
          'max_tokens': maxTokens,
          'stream': false,
        },
        timeout: generationTimeout,
        endpoint: endpoint,
        credential: credential,
      );
      stopwatch.stop();
      final usage = json['usage'];
      final completionTokens =
          usage is Map ? (usage['completion_tokens'] as num?)?.toInt() ?? 0 : 0;
      final promptTokens =
          usage is Map ? (usage['prompt_tokens'] as num?)?.toInt() ?? 0 : 0;
      final seconds = stopwatch.elapsedMicroseconds / 1000000.0;
      _lastSpeed =
          seconds > 0 && completionTokens > 0 ? completionTokens / seconds : 0;
      lastTokensPerSecond.value = _lastSpeed;
      return BenchmarkResult(
        success: true,
        inputTokens: promptTokens,
        outputTokens: completionTokens,
        latencyMs: stopwatch.elapsedMilliseconds.toDouble(),
        tokensPerSecond: _lastSpeed,
        at: DateTime.now(),
      );
    } catch (e) {
      stopwatch.stop();
      return BenchmarkResult(
        success: false,
        error: 'Tarkh benchmark failed: $e',
        latencyMs: stopwatch.elapsedMilliseconds.toDouble(),
      );
    }
  }

  /// Bricht alle laufenden Chats ab und schließt ihre Verbindungen. Einzelne
  /// Chats werden über das an [chat] übergebene Handle beendet.
  void cancel() {
    for (final run in List.of(_activeChats)) {
      run.cancel();
    }
  }

  /// Time left for a chat sent at [sentAt]. The server may answer chats one
  /// after another, so progress of any chat counts for all of them; a server
  /// that is silent for everyone runs out of time for everyone.
  Duration _timeLeft(Duration sentAt) {
    final since = _lastProgress > sentAt ? _lastProgress : sentAt;
    return generationTimeout - (_clock.elapsed - since);
  }

  Future<T> _awaitTurn<T>(Future<T> future, Duration sentAt) async {
    while (true) {
      final left = _timeLeft(sentAt);
      try {
        return await future.timeout(left.isNegative ? Duration.zero : left);
      } on TimeoutException {
        if (_timeLeft(sentAt) <= Duration.zero) {
          throw TimeoutException('Tarkh did not respond', generationTimeout);
        }
      }
    }
  }

  /// Chat-Generierung über den Tarkh-Server (OpenAI-kompatibel, SSE).
  ///
  /// Das Modell kann auf diesem Gerät oder auf einem anderen Gerät im LAN
  /// liegen – der Aufrufer merkt keinen Unterschied. Mehrere Chats dürfen
  /// gleichzeitig laufen; [handle] beendet nur diesen einen.
  Future<String> chat({
    required String prompt,
    String systemPrompt = '',
    List<Map<String, String>> history = const [],
    String? modelId,
    int maxTokens = 512,
    double temperature = 0.7,
    void Function(String token)? onToken,
    GenerationHandle? handle,
  }) async {
    final run = GenerationHandle();
    final unregister = handle?.onCancel(run.cancel);
    _activeChats.add(run);
    try {
      return await _chat(
        run: run,
        prompt: prompt,
        systemPrompt: systemPrompt,
        history: history,
        modelId: modelId,
        maxTokens: maxTokens,
        temperature: temperature,
        onToken: (token) {
          handle?.countToken();
          onToken?.call(token);
        },
        onTruncated: () => handle?.truncated = true,
      );
    } finally {
      unregister?.call();
      _activeChats.remove(run);
    }
  }

  Future<String> _chat({
    required GenerationHandle run,
    required String prompt,
    required String systemPrompt,
    required List<Map<String, String>> history,
    required String? modelId,
    required int maxTokens,
    required double temperature,
    required void Function(String token) onToken,
    required void Function() onTruncated,
  }) async {
    final endpoint = baseUrl;
    final credential = apiKey;
    if (endpoint.isEmpty) {
      throw StateError(
        'No Tarkh server selected. Settings → Tarkh server.',
      );
    }
    String? model = modelId?.trim();
    if (model == null || model.isEmpty) model = _selectedModelId;
    if (model == null) {
      try {
        final available = await models(
          endpoint: endpoint,
          credential: credential,
        );
        if (available.length == 1) {
          model = available.single;
        } else if (available.isNotEmpty) {
          throw StateError('Choose a Tarkh model first.');
        } else {
          throw StateError('Tarkh does not offer a model yet.');
        }
      } on HttpException catch (error) {
        // Older single-model servers can use their default when /models is
        // absent, but authorization and other failures must not be ignored.
        if (!error.message.startsWith('HTTP 404')) rethrow;
      }
    }
    if (run.isCancelled) {
      throw StateError('Tarkh request cancelled.');
    }
    final messages = <Map<String, String>>[
      if (systemPrompt.trim().isNotEmpty)
        {'role': 'system', 'content': systemPrompt},
      ...history,
      {'role': 'user', 'content': prompt},
    ];

    final uri = _uri('/v1/chat/completions', endpoint: endpoint);
    final client = HttpClient()..connectionTimeout = _timeout;
    run.onCancel(() => client.close(force: true));
    final stopwatch = Stopwatch()..start();
    final sentAt = _clock.elapsed;
    final buffer = StringBuffer();
    var tokenCount = 0;
    var finished = false;
    var truncated = false;
    _activeConnections++;
    try {
      final payload = utf8.encode(
        jsonEncode({
          if (model != null) 'model': model,
          'messages': messages,
          'max_tokens': maxTokens,
          'temperature': temperature,
          'stream': true,
        }),
      );
      Future<HttpClientResponse> send() async {
        final request = await client.postUrl(uri).timeout(_timeout);
        request.followRedirects = false;
        request.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
        request.headers.set(revisionsHeader, '1');
        if (credential.isNotEmpty) {
          request.headers.set(
            HttpHeaders.authorizationHeader,
            'Bearer $credential',
          );
        }
        request.headers.contentType = ContentType.json;
        request.contentLength = payload.length;
        request.add(payload);
        _bytesSent += payload.length;
        // A local model can spend much longer than 5 seconds prefilling.
        return _awaitTurn(request.close(), sentAt);
      }

      var response = await send();
      // Our own other chats keep a single-answer server busy: wait for them.
      while ((response.statusCode == HttpStatus.tooManyRequests ||
              response.statusCode == HttpStatus.serviceUnavailable) &&
          _activeChats.length > 1 &&
          _timeLeft(sentAt) > Duration.zero &&
          !run.isCancelled) {
        await response.drain<void>();
        await Future<void>.delayed(const Duration(seconds: 1));
        response = await send();
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final body = await utf8.decoder
            .bind(response)
            .join()
            .timeout(generationTimeout);
        throw HttpException('HTTP ${response.statusCode}: $body', uri: uri);
      }

      _lastProgress = _clock.elapsed;

      void addContent(dynamic content) {
        if (run.isCancelled) return;
        if (content is String && content.isNotEmpty) {
          tokenCount++;
          buffer.write(content);
          onToken(content);
        }
      }

      if (response.headers.contentType?.mimeType == 'application/json') {
        final body = await utf8.decoder
            .bind(response)
            .join()
            .timeout(generationTimeout);
        _bytesReceived += utf8.encode(body).length;
        final decoded = jsonDecode(body);
        if (decoded is Map && decoded['error'] != null) {
          throw StateError('Tarkh: ${decoded['error']}');
        }
        final choices = decoded is Map ? decoded['choices'] : null;
        final choice =
            choices is List && choices.isNotEmpty ? choices.first : null;
        final message = choice is Map ? choice['message'] : null;
        addContent(message is Map ? message['content'] : null);
        truncated = choice is Map && choice['finish_reason'] == 'length';
        finished = true;
      } else {
        final lines = StreamIterator(
          response.transform(utf8.decoder).transform(const LineSplitter()),
        );
        while (await _awaitTurn(lines.moveNext(), sentAt)) {
          final line = lines.current;
          _lastProgress = _clock.elapsed;
          if (run.isCancelled) break;
          _bytesReceived += utf8.encode(line).length;
          final trimmed = line.trim();
          if (!trimmed.startsWith('data:')) continue;
          final data = trimmed.substring(5).trim();
          if (data.isEmpty) continue;
          if (data == '[DONE]') {
            finished = true;
            break;
          }
          final decoded = jsonDecode(data);
          if (decoded is! Map) continue;
          final error = decoded['error'];
          if (error != null) throw StateError('Tarkh: $error');
          // Our DeepSeek backend revised text that it had already sent.
          if (decoded['replacement'] case final String text) {
            buffer
              ..clear()
              ..write(text);
            continue;
          }
          final choices = decoded['choices'];
          if (choices is! List || choices.isEmpty) continue;
          final choice = choices.first;
          if (choice is! Map) continue;
          if (choice['finish_reason'] != null) finished = true;
          if (choice['finish_reason'] == 'length') truncated = true;
          final delta = choice['delta'];
          addContent(delta is Map ? delta['content'] : null);
        }
      }
      if (run.isCancelled) {
        throw StateError('Tarkh request cancelled.');
      }
      if (buffer.isEmpty) {
        throw StateError('Tarkh returned no answer.');
      }
      _lastActivityAt = DateTime.now();
      _lastError = null;
      _lastErrorAt = null;
      final seconds = stopwatch.elapsedMicroseconds / 1000000.0;
      _lastSpeed = seconds > 0 && tokenCount > 0 ? tokenCount / seconds : 0;
      lastTokensPerSecond.value = _lastSpeed;
      if (truncated) {
        onTruncated();
        return '$buffer\n\n⚠️ The answer was cut off at the token limit.';
      }
      if (!finished) {
        onTruncated();
        return '$buffer\n\n⚠️ The answer was cut off.';
      }
      return buffer.toString();
    } catch (e) {
      if (run.isCancelled) {
        // The next waiting chat only gets its turn now.
        _lastProgress = _clock.elapsed;
      } else {
        _recordError('$e');
      }
      rethrow;
    } finally {
      _activeConnections--;
      client.close(force: true);
    }
  }

  @override
  Future<TrafficStats> getTraffic() async {
    const bytesPerToken = 4.5;
    return TrafficStats(
      bytesSent: _bytesSent,
      bytesReceived: _bytesReceived,
      liveSendBps: _lastSpeed * bytesPerToken,
      liveRecvBps: _lastSpeed * bytesPerToken,
      activeConnections: _activeConnections,
      lastActivityAt: _lastActivityAt,
    );
  }

  @override
  Future<List<CrashHost>> getCrashedHosts() async {
    final error = _lastError;
    final at = _lastErrorAt;
    if (error == null || at == null || baseUrl.isEmpty) return const [];
    // Nur aktuelle Fehler melden; alte Verbindungsabbrüche verfallen.
    if (DateTime.now().difference(at).inMinutes > 10) return const [];
    Uri uri;
    try {
      uri = _uri('/');
    } on FormatException {
      return const [];
    }
    return [
      CrashHost(
        host: uri.hasPort ? '${uri.host}:${uri.port}' : uri.host,
        name: 'Tarkh',
        lastCrashAt: at,
        message: error,
      ),
    ];
  }
}
