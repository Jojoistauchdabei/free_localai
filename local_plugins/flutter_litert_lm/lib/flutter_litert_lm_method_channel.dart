import 'dart:async';

import 'package:flutter/services.dart';

import 'flutter_litert_lm_platform_interface.dart';

class MethodChannelFlutterLitertLm extends FlutterLitertLmPlatform {
  static const _methodChannel = MethodChannel('flutter_litert_lm');
  static const _eventChannel = EventChannel('flutter_litert_lm/stream');

  // One shared stream for all answers: the native side has a single sink, and
  // ending one answer must not disconnect another. The timestamp keeps the ids
  // apart from those of answers that outlived a hot restart.
  static final Stream<Map<String, dynamic>> _events = _eventChannel
      .receiveBroadcastStream()
      .map((event) => Map<String, dynamic>.from(event as Map));
  static final _session = DateTime.now().microsecondsSinceEpoch;
  static int _requests = 0;

  @override
  Future<String> createEngine(Map<String, dynamic> config) async {
    final result = await _methodChannel.invokeMethod<String>(
      'createEngine',
      config,
    );
    return result!;
  }

  @override
  Future<void> disposeEngine(String engineId) async {
    await _methodChannel.invokeMethod('disposeEngine', {'engineId': engineId});
  }

  @override
  Future<String> createConversation(
    String engineId,
    Map<String, dynamic>? config,
  ) async {
    final result = await _methodChannel.invokeMethod<String>(
      'createConversation',
      {'engineId': engineId, if (config != null) 'config': config},
    );
    return result!;
  }

  @override
  Future<void> disposeConversation(String conversationId) async {
    await _methodChannel.invokeMethod(
      'disposeConversation',
      {'conversationId': conversationId},
    );
  }

  @override
  Future<void> cancelConversation(String conversationId) async {
    await _methodChannel.invokeMethod(
      'cancelConversation',
      {'conversationId': conversationId},
    );
  }

  @override
  Future<Map<String, dynamic>> sendMessage(
    String conversationId,
    List<Map<String, dynamic>> contents,
    Map<String, Object>? extraContext,
  ) async {
    final result = await _methodChannel.invokeMethod<Map>(
      'sendMessage',
      {
        'conversationId': conversationId,
        'contents': contents,
        if (extraContext != null) 'extraContext': extraContext,
      },
    );
    return Map<String, dynamic>.from(result!);
  }

  @override
  Stream<Map<String, dynamic>> sendMessageStream(
    String conversationId,
    List<Map<String, dynamic>> contents,
    Map<String, Object>? extraContext,
  ) {
    final requestId = '$_session-${_requests++}';
    final answer = StreamController<Map<String, dynamic>>();
    StreamSubscription<Map<String, dynamic>>? events;

    void fail(Object error, [StackTrace? stackTrace]) {
      if (answer.isClosed) return;
      answer.addError(error, stackTrace);
      answer.close();
    }

    answer.onListen = () async {
      // Listen first: the native side drops events nobody listens to.
      events = _events.listen((event) {
        if (event['requestId'] != requestId || answer.isClosed) return;
        if (event['error'] case final Map error) {
          fail(PlatformException(
            code: error['code'] as String,
            message: error['message'] as String?,
            details: error['details'],
          ));
        } else if (event['done'] == true) {
          answer.close();
        } else {
          answer.add(event);
        }
      }, onError: fail);
      try {
        await _methodChannel.invokeMethod('startMessageStream', {
          'requestId': requestId,
          'conversationId': conversationId,
          'contents': contents,
          if (extraContext != null) 'extraContext': extraContext,
        });
      } catch (error, stackTrace) {
        fail(error, stackTrace);
      }
    };
    answer.onCancel = () => events?.cancel();
    return answer.stream;
  }

  @override
  Future<int> countTokens(String engineId, String text) async {
    final result = await _methodChannel.invokeMethod<int>(
      'countTokens',
      {'engineId': engineId, 'text': text},
    );
    return result!;
  }
}
