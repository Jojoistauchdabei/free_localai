import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'localmaxxer_engine.dart';

/// Local text backend for the PrivateLM Tarkh client. quanta_core cannot
/// decode deepseek41 tensors. LocalMaxxer owns both shards and the KV cache.
class TarkhDeepSeekBackend {
  TarkhDeepSeekBackend._(this.engine, this._server, this.model);
  final LocalMaxxerEngine engine;
  final HttpServer _server;
  final String model;
  int get port => _server.port;
  bool _busy = false;
  bool _closed = false;

  static Future<TarkhDeepSeekBackend> open(
      String path,
      LocalMaxxerHardware hardware,
      void Function(LocalMaxxerEngine) onStarted) async {
    final engine = await LocalMaxxerEngine.open(path, null, 262144,
        hardware: hardware, onStarted: onStarted);
    if (engine == null) throw StateError('LocalMaxxer is not installed.');
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final backend = TarkhDeepSeekBackend._(
          engine, server, File(path).uri.pathSegments.last);
      server.listen(backend._handle);
      return backend;
    } catch (_) {
      await engine.close();
      rethrow;
    }
  }

  Future<void> close() async {
    _closed = true;
    await _server.close(force: true);
    await engine.close();
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    var active = false;
    var streaming = false;
    void json(int status, Object body) {
      response.statusCode = status;
      response.headers.contentType = ContentType.json;
      response.write(jsonEncode(body));
    }

    void event(Object data) => response.write('data: ${jsonEncode(data)}\n\n');
    try {
      final path = request.uri.path;
      if (request.headers.value('origin') != null) {
        return json(403, {'error': 'Local clients only'});
      }
      if (_closed || engine.isDead) {
        return json(503, {'error': 'LocalMaxxer stopped'});
      }
      if (request.method == 'GET' && path == '/health') {
        return json(200, {
          'status': 'ok',
          'loaded': true,
          'backend': 'localmaxxer',
          'max_ctx': engine.context
        });
      }
      if (request.method == 'GET' && path == '/v1/models') {
        return json(200, {
          'object': 'list',
          'data': [
            {'id': model, 'object': 'model'}
          ]
        });
      }
      if (request.method != 'POST' || path != '/v1/chat/completions') {
        return json(404, {'error': 'Unknown route'});
      }
      if (_busy) return json(429, {'error': 'Generation in progress'});
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in request.timeout(const Duration(seconds: 30))) {
        if (bytes.length + chunk.length > 8 * 1024 * 1024) {
          return json(413, {'error': 'Request too large'});
        }
        bytes.add(chunk);
      }
      final body = jsonDecode(utf8.decode(bytes.takeBytes()));
      if (body is! Map ||
          body['messages'] is! List ||
          (body['messages'] as List).isEmpty ||
          body['tools'] != null ||
          (body['model'] != null && body['model'] != model)) {
        return json(
            400, {'error': 'Expected text messages for the loaded model'});
      }
      final messages = <Map<String, String>>[];
      for (final m in body['messages']) {
        if (m is! Map ||
            !const ['system', 'user', 'assistant'].contains(m['role']) ||
            m['content'] is! String) {
          return json(400, {'error': 'Only text messages are supported'});
        }
        messages.add({'role': m['role'], 'content': m['content']});
      }
      final limit = body['max_tokens'] ?? 1024;
      if (limit is! int || limit < 1 || limit > engine.context) {
        return json(400, {'error': 'Invalid max_tokens'});
      }
      if (_busy) return json(429, {'error': 'Generation in progress'});
      active = _busy = true;
      response.done.then<void>((_) {}, onError: (Object _) {
        if (active) unawaited(engine.stop());
      });
      streaming = body['stream'] == true;
      if (streaming) {
        response.headers.contentType =
            ContentType('text', 'event-stream', charset: 'utf-8');
        response.bufferOutput = false;
      }
      final meta = {
        'id': 'chatcmpl-${DateTime.now().microsecondsSinceEpoch}',
        'created': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        'model': model
      };
      void chunk(Map<String, String> delta, String? reason) {
        event({
          ...meta,
          'object': 'chat.completion.chunk',
          'choices': [
            {'index': 0, 'delta': delta, 'finish_reason': reason}
          ]
        });
      }

      final answer = await engine.generate(messages, limit,
          streaming ? (text) => chunk({'content': text}, null) : null);
      final usage = {
        'prompt_tokens': engine.promptTokens,
        'completion_tokens': engine.completionTokens,
        'total_tokens':
            (engine.promptTokens ?? 0) + (engine.completionTokens ?? 0)
      };
      final reason =
          (engine.completionTokens ?? 0) >= limit ? 'length' : 'stop';
      if (streaming) {
        chunk({}, reason);
        event({
          ...meta,
          'object': 'chat.completion.chunk',
          'choices': [],
          'usage': usage
        });
        response.write('data: [DONE]\n\n');
      } else {
        json(200, {
          ...meta,
          'object': 'chat.completion',
          'usage': usage,
          'choices': [
            {
              'index': 0,
              'message': {'role': 'assistant', 'content': answer},
              'finish_reason': reason
            }
          ]
        });
      }
    } catch (error) {
      try {
        if (streaming) {
          event({'error': error.toString()});
        } else {
          json(error is FormatException ? 400 : 500,
              {'error': error.toString()});
        }
      } on IOException {/* disconnected */}
    } finally {
      if (active) active = _busy = false;
      try {
        await response.close();
      } on IOException {/* disconnected */}
    }
  }
}
