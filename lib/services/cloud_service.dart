import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpClient;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:get/get.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../core/constants.dart';
import 'generation_handle.dart';
import 'hive_service.dart';
import 'app_log_service.dart';
import 'openai_compatible_endpoint.dart';

/// Cloud API service supporting native and OpenAI-compatible providers.
class CloudService extends GetxService {
  CloudService({this.confirmSharing, http.Client Function()? newClient})
      : _newClient = newClient ?? _defaultClient;

  final http.Client Function() _newClient;

  static http.Client _defaultClient() => kIsWeb
      ? http.Client()
      : IOClient(HttpClient()..connectionTimeout = _connectTimeout);

  final Future<bool> Function(String destination)? confirmSharing;
  final allowedDestination = RxnString();
  Future<bool>? _confirming;
  int _revision = 0;

  String get _destination => _provider == 'custom'
      ? OpenAICompatibleEndpoint.parse(
          _hive.getSetting<String>(AppConstants.keyCustomCloudBaseUrl) ?? '',
        ).base.toString()
      : _providerLabel;

  bool get requiresConsent =>
      confirmSharing != null &&
      isConfigured &&
      allowedDestination.value != _destination;

  void revokeAccess() {
    _revision++;
    allowedDestination.value = null;
    cancel();
  }

  Future<bool> requestAccess() async {
    if (!isConfigured || _confirming != null) return false;
    if (!requiresConsent) return true;
    try {
      return await (_confirming = _askConsent());
    } finally {
      _confirming = null;
    }
  }

  Future<bool> _askConsent() async {
    final destination = _destination;
    final revision = _revision;
    if (!await confirmSharing!(destination) ||
        revision != _revision ||
        !isConfigured ||
        destination != _destination) {
      return false;
    }
    allowedDestination.value = destination;
    return true;
  }

  final HiveService _hive = Get.find<HiveService>();

  String get _provider =>
      _hive.getSetting(
        AppConstants.keyCloudProvider,
        defaultValue: 'openrouter',
      ) ??
      'openrouter';

  String get _apiKey {
    switch (_provider) {
      case 'anthropic':
        return _hive.getSetting(AppConstants.keyAnthropicKey) ?? '';
      case 'google':
        return _hive.getSetting(AppConstants.keyGoogleKey) ?? '';
      case 'kimi':
        return _hive.getSetting(AppConstants.keyKimiKey) ?? '';
      case 'stability':
        return _hive.getSetting(AppConstants.keyStabilityKey) ?? '';
      case 'nvidia':
        return _hive.getSetting(AppConstants.keyNvidiaKey) ?? '';
      case 'openrouter':
        return _hive.getSetting(AppConstants.keyOpenRouterKey) ?? '';
      case 'deepseek':
        return _hive.getSetting(AppConstants.keyDeepSeekKey) ?? '';
      case 'custom':
        return _hive.getSetting(AppConstants.keyCustomCloudKey) ?? '';
      default:
        return _hive.getSetting(AppConstants.keyOpenaiKey) ?? '';
    }
  }

  String get _model {
    switch (_provider) {
      case 'anthropic':
        return _hive.getSetting(AppConstants.keyAnthropicModel) ??
            'claude-sonnet-4-6';
      case 'google':
        return _hive.getSetting(AppConstants.keyGoogleModel) ??
            'gemini-2.5-flash';
      case 'kimi':
        return _hive.getSetting(AppConstants.keyKimiModel) ?? 'kimi-k2.6';
      case 'stability':
        return _hive.getSetting(AppConstants.keyStabilityModel) ??
            'sd3.5-flash';
      case 'nvidia':
        return _hive.getSetting(AppConstants.keyNvidiaModel) ??
            'meta/llama-3.1-8b-instruct';
      case 'openrouter':
        return _hive.getSetting(AppConstants.keyOpenRouterModel) ??
            'openai/gpt-4o-mini';
      case 'deepseek':
        return _hive.getSetting(AppConstants.keyDeepSeekModel) ??
            'deepseek-v4-flash';
      case 'custom':
        return _hive.getSetting(AppConstants.keyCustomCloudModel) ?? '';
      default:
        return _hive.getSetting(AppConstants.keyOpenaiModel) ?? 'gpt-5.2';
    }
  }

  bool get isConfigured {
    if (_provider == 'custom') {
      final baseUrl =
          _hive.getSetting(AppConstants.keyCustomCloudBaseUrl) ?? '';
      try {
        OpenAICompatibleEndpoint.parse(baseUrl.toString());
        return _model.trim().isNotEmpty;
      } on FormatException {
        return false;
      }
    }
    return _apiKey.isNotEmpty;
  }

  /// One connection per running answer; chats may overlap.
  final _activeClients = <http.Client>{};

  // Without timeouts a stalled connection (captive Wi-Fi, a hung custom
  // endpoint) leaves the chat loading forever.
  static const _connectTimeout = Duration(seconds: 30);
  static const _responseTimeout = Duration(seconds: 120);

  /// Own servers may read a long prompt, or write the whole answer, before
  /// they send a single byte.
  Duration get _firstByteTimeout => _provider == 'custom'
      ? const Duration(minutes: 10)
      : _responseTimeout;

  /// Max gap between streamed chunks. Not const so tests can shorten it.
  static Duration streamIdleTimeout = const Duration(seconds: 60);

  Future<http.Response> _post(
    Uri url, {
    Map<String, String>? headers,
    Object? body,
    GenerationHandle? handle,
  }) =>
      _withClient(
        handle,
        (client) => client
            .post(url, headers: headers, body: body)
            .timeout(_responseTimeout),
      );

  /// Runs one request on its own connection. Cancelling [handle], [cancel]
  /// and a timeout all close it, so the provider stops generating.
  Future<T> _withClient<T>(
    GenerationHandle? handle,
    Future<T> Function(http.Client client) body,
  ) async {
    final client = _newClient();
    _activeClients.add(client);
    final unregister = handle?.onCancel(client.close);
    try {
      return await body(client);
    } finally {
      unregister?.call();
      _activeClients.remove(client);
      client.close();
    }
  }

  /// Aborts every response in progress. Closing a client drops the
  /// connection, so the provider stops generating (and billing). To stop one
  /// answer, cancel the handle passed to [sendMessage].
  void cancel() {
    final clients = List.of(_activeClients);
    _activeClients.clear();
    for (final client in clients) {
      client.close();
    }
  }

  /// Send a message to the cloud API. Returns the response text.
  /// [messages] is a list of {role, content} maps forming the conversation.
  /// [imageBase64] is optional for multimodal requests.
  Future<String> sendMessage({
    required List<Map<String, String>> messages,
    String? imageBase64,
    double? temperature,
    int? maxTokens,
    void Function(String token)? onToken,
    GenerationHandle? handle,
  }) async {
    if (!isConfigured) {
      return _provider == 'custom'
          ? 'ERROR: Configure a valid custom API base URL and model ID in Models.'
          : 'ERROR: No API key configured for $_provider. Go to Settings.';
    }

    // Requests that arrive while the question is open share its answer.
    if (requiresConsent && !await (_confirming ?? requestAccess())) {
      return 'ERROR: Cloud sharing was not approved.';
    }
    if (!isConfigured || requiresConsent)
      return 'ERROR: Cloud settings changed.';
    if (handle?.isCancelled ?? false) return _stopped;

    try {
      if (onToken != null && _supportsStreaming) {
        return await _streamOpenAICompatible(
          endpoint: _openAICompatibleEndpoint,
          providerLabel: _providerLabel,
          messages: messages,
          imageBase64: imageBase64,
          temperature: temperature,
          maxTokens: maxTokens,
          extraHeaders: _openAICompatibleExtraHeaders,
          onToken: onToken,
          handle: handle,
        );
      }

      switch (_provider) {
        case 'anthropic':
          return await _sendAnthropic(
            messages,
            imageBase64,
            temperature,
            maxTokens,
            handle,
          );
        case 'google':
          return await _sendGoogle(
            messages,
            imageBase64,
            temperature,
            maxTokens,
            handle,
          );
        case 'kimi':
          return await _sendKimi(
            messages,
            imageBase64,
            temperature,
            maxTokens,
            handle,
          );
        case 'stability':
          return await _sendStability(messages, handle);
        case 'nvidia':
          return await _sendNvidia(
            messages,
            imageBase64,
            temperature,
            maxTokens,
            handle,
          );
        case 'openrouter':
          return await _sendOpenRouter(
            messages,
            imageBase64,
            temperature,
            maxTokens,
            handle,
          );
        case 'deepseek':
          return await _sendDeepSeek(
            messages,
            imageBase64,
            temperature,
            maxTokens,
            handle,
          );
        case 'custom':
          return await _sendCustomOpenAICompatible(
            messages,
            imageBase64,
            temperature,
            maxTokens,
            handle,
          );
        default:
          return await _sendOpenAI(
            messages,
            imageBase64,
            temperature,
            maxTokens,
            handle,
          );
      }
    } on TimeoutException {
      if (handle?.isCancelled ?? false) return _stopped;
      Get.find<AppLogService>().warning('Cloud API request timed out');
      return "ERROR: $_providerLabel didn't respond in time. Check your "
          'connection and try again.';
    } catch (e) {
      if (handle?.isCancelled ?? false) return _stopped;
      Get.find<AppLogService>().error('Cloud API request failed', details: e);
      return 'ERROR: Cloud API request failed — $e';
    }
  }

  static const _stopped = 'ERROR: Stopped.';

  bool get _supportsStreaming =>
      _provider == 'openai' ||
      _provider == 'nvidia' ||
      _provider == 'openrouter' ||
      _provider == 'deepseek' ||
      _provider == 'custom' ||
      _provider == 'kimi';

  String get _openAICompatibleEndpoint {
    switch (_provider) {
      case 'nvidia':
        return '${AppConstants.nvidiaEndpoint}/chat/completions';
      case 'openrouter':
        return '${AppConstants.openRouterEndpoint}/chat/completions';
      case 'deepseek':
        return '${AppConstants.deepSeekEndpoint}/chat/completions';
      case 'custom':
        final baseUrl =
            _hive.getSetting<String>(AppConstants.keyCustomCloudBaseUrl) ?? '';
        return OpenAICompatibleEndpoint.parse(baseUrl)
            .chatCompletions
            .toString();
      case 'kimi':
        return AppConstants.kimiEndpoint;
      default:
        return AppConstants.openaiEndpoint;
    }
  }

  /// OpenAI's reasoning models reject `max_tokens`. Compatible services often
  /// only know the old name.
  static String _tokenLimitField(String endpoint) =>
      Uri.parse(endpoint).host == 'api.openai.com'
          ? 'max_completion_tokens'
          : 'max_tokens';

  String get _providerLabel {
    switch (_provider) {
      case 'nvidia':
        return 'NVIDIA NIM';
      case 'anthropic':
        return 'Anthropic';
      case 'google':
        return 'Google Gemini';
      case 'stability':
        return 'Stability AI';
      case 'openrouter':
        return 'OpenRouter';
      case 'deepseek':
        return 'DeepSeek';
      case 'custom':
        return _hive.getSetting(AppConstants.keyCustomCloudName) ??
            'Custom API';
      case 'kimi':
        return 'Kimi';
      default:
        return 'OpenAI';
    }
  }

  Map<String, String> get _openAICompatibleExtraHeaders {
    if (_provider == 'openrouter') {
      return const {
        'HTTP-Referer': 'https://ai-chat.local',
        'X-Title': 'AI Chat',
      };
    }
    return const {};
  }

  // ─── OpenAI ─────────────────────────────────────

  Future<String> _sendOpenAI(
    List<Map<String, String>> messages,
    String? imageBase64,
    double? temperature,
    int? maxTokens,
    GenerationHandle? handle,
  ) async {
    final apiMessages = <Map<String, dynamic>>[];

    for (final msg in messages) {
      if (msg['role'] == 'user' &&
          imageBase64 != null &&
          msg == messages.last) {
        apiMessages.add({
          'role': 'user',
          'content': [
            {'type': 'text', 'text': msg['content']},
            {
              'type': 'image_url',
              'image_url': {'url': 'data:image/jpeg;base64,$imageBase64'},
            },
          ],
        });
      } else {
        apiMessages.add({'role': msg['role'], 'content': msg['content']});
      }
    }

    final response = await _post(
      handle: handle,
      Uri.parse(AppConstants.openaiEndpoint),
      headers: {
        'Authorization': 'Bearer $_apiKey',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'model': _model,
        'messages': apiMessages,
        'temperature': temperature ?? AppConstants.defaultTemperature,
        _tokenLimitField(AppConstants.openaiEndpoint):
            maxTokens ?? AppConstants.defaultMaxTokens,
      }),
    );

    if (response.statusCode != 200) {
      return 'ERROR: OpenAI returned ${response.statusCode} — ${response.body}';
    }

    final data = jsonDecode(response.body);
    return data['choices'][0]['message']['content'] ?? '';
  }

  // ─── Anthropic ──────────────────────────────────

  Future<String> _sendAnthropic(
    List<Map<String, String>> messages,
    String? imageBase64,
    double? temperature,
    int? maxTokens,
    GenerationHandle? handle,
  ) async {
    // Extract system message
    String? systemMsg;
    final apiMessages = <Map<String, dynamic>>[];

    for (final msg in messages) {
      if (msg['role'] == 'system') {
        systemMsg = msg['content'];
        continue;
      }

      if (msg['role'] == 'user' &&
          imageBase64 != null &&
          msg == messages.last) {
        apiMessages.add({
          'role': 'user',
          'content': [
            {
              'type': 'image',
              'source': {
                'type': 'base64',
                'media_type': 'image/jpeg',
                'data': imageBase64,
              },
            },
            {'type': 'text', 'text': msg['content']},
          ],
        });
      } else {
        apiMessages.add({'role': msg['role'], 'content': msg['content']});
      }
    }

    final body = <String, dynamic>{
      'model': _model,
      'messages': apiMessages,
      'max_tokens': maxTokens ?? AppConstants.defaultMaxTokens,
      'temperature': temperature ?? AppConstants.defaultTemperature,
    };
    if (systemMsg != null) body['system'] = systemMsg;

    final response = await _post(
      handle: handle,
      Uri.parse(AppConstants.anthropicEndpoint),
      headers: {
        'x-api-key': _apiKey,
        'anthropic-version': '2023-06-01',
        'Content-Type': 'application/json',
      },
      body: jsonEncode(body),
    );

    if (response.statusCode != 200) {
      return 'ERROR: Anthropic returned ${response.statusCode} — ${response.body}';
    }

    final data = jsonDecode(response.body);
    final content = data['content'] as List;
    return content.isNotEmpty ? content[0]['text'] ?? '' : '';
  }

  // ─── Google Gemini ──────────────────────────────

  Future<String> _sendGoogle(
    List<Map<String, String>> messages,
    String? imageBase64,
    double? temperature,
    int? maxTokens,
    GenerationHandle? handle,
  ) async {
    final parts = <Map<String, dynamic>>[];

    // Combine all messages into parts
    for (final msg in messages) {
      parts.add({'text': '${msg['role']}: ${msg['content']}'});
    }

    // Add image if present
    if (imageBase64 != null) {
      parts.add({
        'inline_data': {'mime_type': 'image/jpeg', 'data': imageBase64},
      });
    }

    // Key goes in a header, not the URL, so it can't leak via exception
    // messages (http's ClientException includes the full URI).
    final url = '${AppConstants.googleEndpoint}/$_model:generateContent';

    final response = await _post(
      handle: handle,
      Uri.parse(url),
      headers: {'Content-Type': 'application/json', 'x-goog-api-key': _apiKey},
      body: jsonEncode({
        'contents': [
          {'parts': parts},
        ],
        'generationConfig': {
          'temperature': temperature ?? AppConstants.defaultTemperature,
          'maxOutputTokens': maxTokens ?? AppConstants.defaultMaxTokens,
        },
      }),
    );

    if (response.statusCode != 200) {
      return 'ERROR: Google returned ${response.statusCode} — ${response.body}';
    }

    final data = jsonDecode(response.body);
    // `parts` is missing when thinking used up the limit or a filter stopped
    // the answer.
    final candidates = data['candidates'];
    final candidate =
        candidates is List && candidates.isNotEmpty ? candidates.first : null;
    final answer = candidate is Map ? candidate['content'] : null;
    final answerParts = answer is Map ? answer['parts'] : null;
    final text = answerParts is List
        ? answerParts.map((p) => p['text'] ?? '').join()
        : '';
    if (text.isNotEmpty) return text;
    final reason = candidate is Map
        ? candidate['finishReason']
        : data['promptFeedback']?['blockReason'];
    if (reason == 'MAX_TOKENS') {
      return 'ERROR: Google reached the token limit before it answered. '
          'Raise the maximum tokens in Settings.';
    }
    return 'ERROR: Google returned an empty response'
        '${reason == null ? '' : ' ($reason)'}.';
  }

  // ─── Kimi (Moonshot AI — OpenAI-compatible) ─────

  Future<String> _sendKimi(
    List<Map<String, String>> messages,
    String? imageBase64,
    double? temperature,
    int? maxTokens,
    GenerationHandle? handle,
  ) async {
    final apiMessages = <Map<String, dynamic>>[];

    for (final msg in messages) {
      apiMessages.add({'role': msg['role'], 'content': msg['content']});
    }

    final response = await _post(
      handle: handle,
      Uri.parse(AppConstants.kimiEndpoint),
      headers: {
        'Authorization': 'Bearer $_apiKey',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'model': _model,
        'messages': apiMessages,
        'temperature': temperature ?? AppConstants.defaultTemperature,
        'max_tokens': maxTokens ?? AppConstants.defaultMaxTokens,
      }),
    );

    if (response.statusCode != 200) {
      return 'ERROR: Kimi returned ${response.statusCode} — ${response.body}';
    }

    final data = jsonDecode(response.body);
    return data['choices'][0]['message']['content'] ?? '';
  }

  Future<String> _sendNvidia(
    List<Map<String, String>> messages,
    String? imageBase64,
    double? temperature,
    int? maxTokens,
    GenerationHandle? handle,
  ) async {
    final apiMessages = <Map<String, dynamic>>[];

    for (final msg in messages) {
      if (msg['role'] == 'user' &&
          imageBase64 != null &&
          msg == messages.last) {
        apiMessages.add({
          'role': 'user',
          'content': [
            {'type': 'text', 'text': msg['content']},
            {
              'type': 'image_url',
              'image_url': {'url': 'data:image/jpeg;base64,$imageBase64'},
            },
          ],
        });
      } else {
        apiMessages.add({'role': msg['role'], 'content': msg['content']});
      }
    }

    final response = await _post(
      handle: handle,
      Uri.parse('${AppConstants.nvidiaEndpoint}/chat/completions'),
      headers: {
        'Authorization': 'Bearer $_apiKey',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'model': _model,
        'messages': apiMessages,
        'temperature': temperature ?? AppConstants.defaultTemperature,
        'max_tokens': maxTokens ?? AppConstants.defaultMaxTokens,
      }),
    );

    if (response.statusCode != 200) {
      return 'ERROR: NVIDIA NIM returned ${response.statusCode} — ${response.body}';
    }

    final data = jsonDecode(response.body);
    return data['choices'][0]['message']['content'] ?? '';
  }

  Future<String> _sendOpenRouter(
    List<Map<String, String>> messages,
    String? imageBase64,
    double? temperature,
    int? maxTokens,
    GenerationHandle? handle,
  ) async {
    return _sendOpenAICompatible(
      handle: handle,
      endpoint: '${AppConstants.openRouterEndpoint}/chat/completions',
      providerLabel: 'OpenRouter',
      messages: messages,
      imageBase64: imageBase64,
      temperature: temperature,
      maxTokens: maxTokens,
      extraHeaders: const {
        'HTTP-Referer': 'https://ai-chat.local',
        'X-Title': 'AI Chat',
      },
    );
  }

  Future<String> _sendDeepSeek(
    List<Map<String, String>> messages,
    String? imageBase64,
    double? temperature,
    int? maxTokens,
    GenerationHandle? handle,
  ) async {
    return _sendOpenAICompatible(
      handle: handle,
      endpoint: '${AppConstants.deepSeekEndpoint}/chat/completions',
      providerLabel: 'DeepSeek',
      messages: messages,
      imageBase64: imageBase64,
      temperature: temperature,
      maxTokens: maxTokens,
    );
  }

  Future<String> _sendCustomOpenAICompatible(
    List<Map<String, String>> messages,
    String? imageBase64,
    double? temperature,
    int? maxTokens,
    GenerationHandle? handle,
  ) async {
    return _sendOpenAICompatible(
      handle: handle,
      endpoint: _openAICompatibleEndpoint,
      providerLabel:
          _hive.getSetting(AppConstants.keyCustomCloudName) ?? 'Custom API',
      messages: messages,
      imageBase64: imageBase64,
      temperature: temperature,
      maxTokens: maxTokens,
    );
  }

  Future<String> _sendOpenAICompatible({
    required String endpoint,
    required String providerLabel,
    required List<Map<String, String>> messages,
    required String? imageBase64,
    required double? temperature,
    required int? maxTokens,
    required GenerationHandle? handle,
    Map<String, String> extraHeaders = const {},
  }) async {
    final apiMessages = <Map<String, dynamic>>[];

    apiMessages.addAll(_buildOpenAICompatibleMessages(messages, imageBase64));

    final request = http.Request('POST', Uri.parse(endpoint))
      ..followRedirects = false;
    request.headers.addAll({
      if (_apiKey.trim().isNotEmpty)
        'Authorization': 'Bearer ${_apiKey.trim()}',
      'Content-Type': 'application/json',
      ...extraHeaders,
    });
    request.body = jsonEncode({
      'model': _model,
      'messages': apiMessages,
      'temperature': temperature ?? AppConstants.defaultTemperature,
      _tokenLimitField(endpoint): maxTokens ?? AppConstants.defaultMaxTokens,
    });
    final timeout = _firstByteTimeout;
    return _withClient(handle, (client) async {
      final response = await client.send(request).timeout(timeout);
      final body = await response.stream.bytesToString().timeout(timeout);
      if (response.statusCode != 200) {
        return 'ERROR: $providerLabel returned ${response.statusCode} — $body';
      }
      return _parseCompatibleReply(body, providerLabel);
    });
  }

  Future<String> _streamOpenAICompatible({
    required String endpoint,
    required String providerLabel,
    required List<Map<String, String>> messages,
    required String? imageBase64,
    required double? temperature,
    required int? maxTokens,
    required void Function(String token) onToken,
    Map<String, String> extraHeaders = const {},
    GenerationHandle? handle,
  }) async {
    final request = http.Request('POST', Uri.parse(endpoint))
      ..followRedirects = false;
    request.headers.addAll({
      if (_apiKey.trim().isNotEmpty)
        'Authorization': 'Bearer ${_apiKey.trim()}',
      'Content-Type': 'application/json',
      'Accept': 'text/event-stream',
      ...extraHeaders,
    });
    request.body = jsonEncode({
      'model': _model,
      'messages': _buildOpenAICompatibleMessages(messages, imageBase64),
      'temperature': temperature ?? AppConstants.defaultTemperature,
      _tokenLimitField(endpoint): maxTokens ?? AppConstants.defaultMaxTokens,
      'stream': true,
    });

    final firstByteTimeout = _firstByteTimeout;
    return _withClient(handle, (client) async {
      // Completes with the headers, which some servers only send together
      // with the first token.
      final response = await client.send(request).timeout(firstByteTimeout);
      if (response.statusCode != 200) {
        final body = await response.stream.bytesToString().timeout(
              streamIdleTimeout,
            );
        return 'ERROR: $providerLabel returned ${response.statusCode} — $body';
      }

      // Some local OpenAI-compatible servers ignore stream:true and return
      // the normal JSON completion. Reuse that response; never retry (bill twice).
      if ((response.headers['content-type'] ?? '').contains(
        'application/json',
      )) {
        final body = await response.stream.bytesToString().timeout(
              firstByteTimeout,
            );
        final reply = _parseCompatibleReply(body, providerLabel);
        if (!reply.startsWith('ERROR:')) onToken(reply);
        return reply;
      }
      final buffer = StringBuffer();
      final lines = StreamIterator(
        response.stream
            .transform(utf8.decoder)
            .transform(const LineSplitter()),
      );

      // Providers can fail after the 200 (rate limits, moderation, upstream
      // errors) by sending an error event, or just drop the connection. Track
      // both so they aren't shown as a normal, complete reply.
      var finished = false;
      var started = false;
      String? streamError;

      try {
        while (await lines
            .moveNext()
            .timeout(started ? streamIdleTimeout : firstByteTimeout)) {
          final trimmed = lines.current.trim();
          if (trimmed.isEmpty || !trimmed.startsWith('data:')) continue;

          started = true;
          final payload = trimmed.substring(5).trim();
          if (payload == '[DONE]') {
            finished = true;
            break;
          }

          Map? data;
          try {
            final decoded = jsonDecode(payload);
            if (decoded is Map) data = decoded;
          } catch (_) {
            continue; // Malformed keep-alive chunk.
          }
          if (data == null) continue;

          final error = data['error'];
          if (error != null) {
            streamError = error is Map
                ? '${error['message'] ?? error['code'] ?? error}'
                : '$error';
            break;
          }

          final choices = data['choices'];
          final choice =
              choices is List && choices.isNotEmpty ? choices.first : null;
          if (choice is! Map) continue;
          if (choice['finish_reason'] != null) finished = true;
          if (choice['finish_reason'] == 'length') handle?.truncated = true;
          final delta = choice['delta'];
          final token = delta is Map ? delta['content']?.toString() : null;
          if (token != null && token.isNotEmpty) {
            buffer.write(token);
            onToken(token);
          }
        }
      } catch (e) {
        // Keep the text the user has already read; it is marked as cut off.
        if (buffer.isEmpty || (handle?.isCancelled ?? false)) rethrow;
        Get.find<AppLogService>()
            .warning('Cloud API stream was cut off', details: e);
      } finally {
        unawaited(lines.cancel().catchError((_) {}));
      }

      final text = buffer.toString();
      if (streamError != null) {
        return text.isEmpty
            ? 'ERROR: $providerLabel returned an error — $streamError'
            : '$text\n\n⚠️ $providerLabel stopped with an error: $streamError';
      }
      if (text.isEmpty) {
        return 'ERROR: $providerLabel returned an empty response.';
      }
      if (!finished) {
        handle?.truncated = true;
        return '$text\n\n⚠️ The response was cut off before it finished.';
      }
      return text;
    });
  }

  String _parseCompatibleReply(String body, String label) {
    final data = jsonDecode(body);
    if (data is! Map) return 'ERROR: $label returned an invalid response.';
    if (data['error'] != null) {
      return 'ERROR: $label returned an error — ${data['error']}';
    }
    final choices = data['choices'];
    final choice = choices is List && choices.isNotEmpty ? choices.first : null;
    final message = choice is Map ? choice['message'] : null;
    final content = message is Map ? message['content'] : null;
    return content is String && content.isNotEmpty
        ? content
        : 'ERROR: $label returned an empty response.';
  }

  List<Map<String, dynamic>> _buildOpenAICompatibleMessages(
    List<Map<String, String>> messages,
    String? imageBase64,
  ) {
    final apiMessages = <Map<String, dynamic>>[];

    for (final msg in messages) {
      if (msg['role'] == 'user' &&
          imageBase64 != null &&
          msg == messages.last) {
        apiMessages.add({
          'role': 'user',
          'content': [
            {'type': 'text', 'text': msg['content']},
            {
              'type': 'image_url',
              'image_url': {'url': 'data:image/jpeg;base64,$imageBase64'},
            },
          ],
        });
      } else {
        apiMessages.add({'role': msg['role'], 'content': msg['content']});
      }
    }

    return apiMessages;
  }

  // ─── Stability AI (Image Generation) ────────────

  Future<String> _sendStability(
    List<Map<String, String>> messages,
    GenerationHandle? handle,
  ) async {
    // Extract the latest user prompt for the image generation
    final userMessages = messages.where((m) => m['role'] == 'user').toList();
    if (userMessages.isEmpty) {
      return 'ERROR: No user prompt found for image generation.';
    }

    final prompt = userMessages.last['content'] ?? '';

    // Create a multipart request since stability AI v2beta uses multipart/form-data
    var request = http.MultipartRequest(
      'POST',
      Uri.parse(AppConstants.stabilityEndpoint),
    );
    request.headers.addAll({
      'Authorization': 'Bearer $_apiKey',
      'Accept': 'application/json',
    });

    request.fields['prompt'] = prompt;
    request.fields['model'] = _model;
    request.fields['output_format'] = 'jpeg';

    final response = await _withClient(
      handle,
      (client) => client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(_responseTimeout),
    );
    final responseBody = response.body;

    if (response.statusCode != 200) {
      return 'ERROR: Stability AI returned ${response.statusCode} — $responseBody';
    }

    final data = jsonDecode(responseBody);
    final base64Image = data['image'];
    if (base64Image != null) {
      return '[IMAGE_BASE64]$base64Image';
    }

    return 'ERROR: No image generated.';
  }
}
