import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../cloud_service.dart';
import '../generation_handle.dart';
import 'computer_action.dart';

/// A vision model that chooses the next step.
abstract class ComputerBrain {
  String get label;

  /// [image] belongs to the last message.
  Future<String> next(List<Map<String, String>> messages, Uint8List image);
  void cancel();
}

/// The provider and model selected in the app, including its sharing consent.
class CloudBrain implements ComputerBrain {
  CloudBrain(this._cloud);
  final CloudService _cloud;
  GenerationHandle? _handle;

  @override
  String get label => 'Cloud model from Models';

  @override
  Future<String> next(
      List<Map<String, String>> messages, Uint8List image) async {
    // Its own handle, so Stop leaves answers in the chats alone.
    final handle = _handle = GenerationHandle();
    final reply = await _cloud.sendMessage(
        handle: handle,
        messages: messages,
        imageBase64: base64Encode(image),
        temperature: 0,
        maxTokens: 1500);
    if (reply.startsWith('ERROR:')) {
      throw StateError(reply.substring(6).trim());
    }
    return reply;
  }

  @override
  void cancel() => _handle?.cancel();
}

/// A vision model served by Ollama on this computer. Screenshots stay local.
class OllamaBrain implements ComputerBrain {
  OllamaBrain(this.model, {this.base = defaultBase});

  static const defaultBase = 'http://127.0.0.1:11434';
  final String model, base;
  http.Client? _client;

  @override
  String get label => '$model (local)';

  /// Installed models that can read images; empty when Ollama is not running.
  static Future<List<OllamaBrain>> discover(
      {String base = defaultBase, http.Client? client}) async {
    final connection = client ?? http.Client();
    try {
      final response = await connection
          .get(Uri.parse('$base/api/tags'))
          .timeout(const Duration(seconds: 3));
      if (response.statusCode != 200) return const [];
      final models =
          (jsonDecode(utf8.decode(response.bodyBytes))['models'] as List?) ??
              const [];
      return [
        for (final model in models.cast<Map<String, dynamic>>())
          if ((model['capabilities'] as List?)?.contains('vision') ?? false)
            OllamaBrain(model['name'] as String, base: base),
      ];
    } catch (_) {
      return const [];
    } finally {
      if (client == null) connection.close();
    }
  }

  @override
  Future<String> next(
      List<Map<String, String>> messages, Uint8List image) async {
    final client = _client = http.Client();
    try {
      final response = await client
          .post(Uri.parse('$base/api/chat'),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({
                'model': model,
                'stream': false,
                'think': false,
                'format': ComputerAction.schema,
                'options': {
                  'temperature': 0,
                  'num_ctx': 16384,
                  'num_predict': 1500
                },
                'messages': [
                  ...messages.take(messages.length - 1),
                  {
                    ...messages.last,
                    'images': [base64Encode(image)],
                  },
                ],
              }))
          // Loading a large model from disk can take minutes the first time.
          .timeout(const Duration(minutes: 10));
      final text = utf8.decode(response.bodyBytes, allowMalformed: true);
      if (response.statusCode != 200) {
        throw StateError('Ollama ${response.statusCode}: $text');
      }
      final body = jsonDecode(text);
      return body['message']['content'] as String;
    } finally {
      client.close();
      if (identical(_client, client)) _client = null;
    }
  }

  @override
  void cancel() {
    _client?.close();
    _client = null;
  }
}
