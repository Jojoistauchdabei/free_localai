import 'dart:io';
import 'dart:typed_data';

import '../generation_handle.dart';
import '../inference_service.dart';
import 'computer_action.dart';
import 'computer_brain.dart';

/// The vision model loaded in PrivateLM. Screenshots never leave the computer.
class LocalBrain implements ComputerBrain {
  LocalBrain(this._inference);

  /// Room for the instructions, one screenshot, recent steps and the reply.
  static const minContext = 8192;
  static const _imageTokens = 1500, _replyTokens = 1024;

  final InferenceService _inference;
  final _conversation = 'computer-${DateTime.now().microsecondsSinceEpoch}';
  GenerationHandle? _handle;

  /// Whether the loaded model can see and is held to the action format.
  static bool canUse(InferenceService inference) =>
      inference.isModelLoaded.value &&
      inference.ggufVisionLoaded &&
      inference.supportsJsonSchema;

  @override
  String get label => '${_inference.loadedModelName.value} (in PrivateLM)';

  @override
  Future<String> next(
      List<Map<String, String>> messages, Uint8List image) async {
    if (!canUse(_inference)) {
      throw StateError('The vision model is no longer loaded.');
    }
    final handle = _handle = GenerationHandle();
    final fitting = fit(messages, _inference.contextTokensTotal.value);
    final temp = await Directory.systemTemp.createTemp('privatelm-screen-');
    try {
      final file = File('${temp.path}/screen.jpg');
      await file.writeAsBytes(image);
      final reply = await _inference.generate(
        prompt: fitting.last['content']!,
        systemPrompt: fitting.first['content'],
        conversationHistory: fitting.sublist(1, fitting.length - 1),
        source: 'computer_agent',
        conversationId: _conversation,
        imagePath: file.path,
        maxTokens: _replyTokens,
        temperature: 0,
        handle: handle,
        jsonSchema: ComputerAction.schema,
      );
      if (reply.startsWith('ERROR:')) {
        throw StateError(reply.substring(6).trim());
      }
      return reply;
    } finally {
      await temp.delete(recursive: true);
    }
  }

  /// Drops the oldest steps, but never the instructions, the goal or the
  /// latest result. Assumes a cautious three characters per token.
  static List<Map<String, String>> fit(
      List<Map<String, String>> messages, int context) {
    var room = (context - _imageTokens - _replyTokens) * 3;
    for (final message in messages) {
      room -= message['content']!.length;
    }
    final result = List.of(messages);
    // system, goal, then pairs of (model reply, step result).
    while (room < 0 && result.length > 4) {
      room += result[2]['content']!.length + result[3]['content']!.length;
      result.removeRange(2, 4);
    }
    return result;
  }

  @override
  void cancel() => _handle?.cancel();
}

/// What PrivateLM itself can offer for computer use.
class LocalVision {
  const LocalVision({this.brain, this.note = '', this.options = const []});

  /// Set when a suitable model is loaded.
  final LocalBrain? brain;

  /// Otherwise what is missing, with the ways to fix it.
  final String note;
  final List<LocalVisionOption> options;
}

class LocalVisionOption {
  const LocalVisionOption(this.label, this.load);
  final String label;
  final Future<void> Function() load;
}
