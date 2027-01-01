import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'localmaxxer_engine.dart';
import 'runtimes/engines/tarkh_engine.dart';

/// Local text backend for the PrivateLM Tarkh client. quanta_core cannot
/// decode deepseek41 tensors. LocalMaxxer owns both shards and the KV cache.
class TarkhDeepSeekBackend {
  TarkhDeepSeekBackend._(
      this.engine, this._server, this.model, this._keepAliveInterval);
  final LocalMaxxerEngine engine;
  final HttpServer _server;
  final String model;
  int get port => _server.port;
  final Duration _keepAliveInterval;

  /// The request that owns the engine.
  Object? _busy;
  bool _closed = false;

  static Future<TarkhDeepSeekBackend> open(
      String path,
      LocalMaxxerHardware hardware,
      void Function(LocalMaxxerEngine) onStarted) async {
    final engine = await LocalMaxxerEngine.open(path, null, 262144,
        hardware: hardware, onStarted: onStarted);
    if (engine == null) throw StateError('LocalMaxxer is not installed.');
    try {
      return await serve(engine, File(path).uri.pathSegments.last);
    } catch (_) {
      await engine.close();
      rethrow;
    }
  }

  @visibleForTesting
  static Future<TarkhDeepSeekBackend> serve(
      LocalMaxxerEngine engine, String model,
      {Duration keepAliveInterval = const Duration(seconds: 15)}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final backend =
        TarkhDeepSeekBackend._(engine, server, model, keepAliveInterval);
    server.listen(backend._handle);
    return backend;
  }

  Future<void> close() async {
    _closed = true;
    await _server.close(force: true);
    await engine.close();
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    final turn = Object();
    Socket? client;
    var gone = false;
    Timer? keepAlive;
    var streaming = false;
    void json(int status, Object body) {
      final socket = client;
      if (gone) return;
      if (socket != null) {
        final bytes = utf8.encode(jsonEncode(body));
        final reason = status == 200 ? 'OK' : 'Error';
        socket.add(ascii.encode('HTTP/1.1 $status $reason\r\n'
            'Content-Type: application/json; charset=utf-8\r\n'
            'Content-Length: ${bytes.length}\r\n'
            'Connection: close\r\n\r\n'));
        socket.add(bytes);
        return;
      }
      response.statusCode = status;
      response.headers.contentType = ContentType.json;
      response.write(jsonEncode(body));
    }

    void send(String text) {
      if (!gone) client!.add(utf8.encode(text));
    }

    void event(Object data) => send('data: ${jsonEncode(data)}\n\n');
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
      if (_busy != null) return json(429, {'error': 'Generation in progress'});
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
      if (_busy != null) return json(429, {'error': 'Generation in progress'});
      _busy = turn;
      streaming = body['stream'] == true;
      if (streaming) {
        response.headers.contentType =
            ContentType('text', 'event-stream', charset: 'utf-8');
        // The body ends when the connection closes.
        response.headers.chunkedTransferEncoding = false;
        response.headers.set(HttpHeaders.connectionHeader, 'close');
      }
      // dart:io never reports a client that hangs up during a response, so
      // the socket itself is watched.
      final socket =
          client = await response.detachSocket(writeHeaders: streaming);
      void hungUp() {
        gone = true;
        keepAlive?.cancel();
        if (!identical(_busy, turn)) return;
        // The engine lets the next turn wait until this one has ended.
        _busy = null;
        unawaited(engine.stop());
      }

      socket.listen((_) {},
          onDone: hungUp, onError: (Object _) => hungUp(), cancelOnError: true);
      unawaited(socket.done
          .then<void>((_) => hungUp(), onError: (Object _) => hungUp()));
      if (streaming) {
        // Reading a long prompt takes minutes, in which clients would give up
        // on a silent server. Comments are ignored by them. A stuck engine
        // still ends the turn: [LocalMaxxerEngine.stallLimit].
        send(': keep-alive\n\n');
        keepAlive = Timer.periodic(
            _keepAliveInterval, (_) => send(': keep-alive\n\n'));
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

      // The engine may rewrite its reply until the end, but sent text cannot be
      // taken back. Only clients that accept a correction get it live.
      final live = streaming &&
          request.headers.value(TarkhEngine.revisionsHeader) != null;
      final sent = StringBuffer();
      final answer = await engine.generate(
          messages,
          limit,
          live
              ? (text) {
                  sent.write(text);
                  chunk({'content': text}, null);
                }
              : null);
      final usage = {
        'prompt_tokens': engine.promptTokens,
        'completion_tokens': engine.completionTokens,
        'total_tokens':
            (engine.promptTokens ?? 0) + (engine.completionTokens ?? 0)
      };
      final reason =
          (engine.completionTokens ?? 0) >= limit ? 'length' : 'stop';
      if (streaming) {
        if (!live) {
          if (answer.isNotEmpty) chunk({'content': answer}, null);
        } else if ('$sent' != answer) {
          event({...meta, 'choices': [], 'replacement': answer});
        }
        chunk({}, reason);
        event({
          ...meta,
          'object': 'chat.completion.chunk',
          'choices': [],
          'usage': usage
        });
        send('data: [DONE]\n\n');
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
      keepAlive?.cancel();
      if (identical(_busy, turn)) _busy = null;
      try {
        // Enough for a slow reader to collect the rest of its answer.
        await (client ?? response).close().timeout(const Duration(seconds: 30));
      } catch (_) {/* disconnected */}
      client?.destroy();
    }
  }
}
