import '../cloud_service.dart';
import '../generation_handle.dart';
import '../inference_service.dart';

/// The model that chooses the next step.
abstract class PhoneBrain {
  String get label;

  /// How many screen lines the model may read per step.
  int get screenLines;

  /// Whether switches show if they are on, which the trained format lacks.
  bool get switchStates;

  Future<String> next(String system, String user);
  void cancel();
}

/// The model loaded in PrivateLM. The screen never leaves the phone.
class LocalPhoneBrain implements PhoneBrain {
  LocalPhoneBrain(this._inference);
  final InferenceService _inference;
  GenerationHandle? _handle;

  @override
  String get label => _inference.loadedModelName.value;

  /// The length the Private Agent model was trained with.
  @override
  int get screenLines => 40;

  @override
  bool get switchStates => !label.toLowerCase().contains('private-agent');

  @override
  Future<String> next(String system, String user) async {
    final handle = _handle = GenerationHandle();
    final reply = await _inference.generate(
      prompt: user,
      systemPrompt: system,
      source: 'phone_agent',
      conversationId: '${DateTime.now().microsecondsSinceEpoch}',
      maxTokens: 512,
      temperature: 0.1,
      handle: handle,
    );
    if (reply.startsWith('ERROR:')) {
      throw StateError(reply.substring(6).trim());
    }
    return reply;
  }

  @override
  void cancel() => _handle?.cancel();
}

/// The provider and model selected in Models, including its sharing consent.
class CloudPhoneBrain implements PhoneBrain {
  CloudPhoneBrain(this._cloud);
  final CloudService _cloud;
  GenerationHandle? _handle;

  @override
  String get label => 'Cloud model from Models';
  @override
  int get screenLines => 100;
  @override
  bool get switchStates => true;

  @override
  Future<String> next(String system, String user) async {
    final handle = _handle = GenerationHandle();
    final reply = await _cloud.sendMessage(messages: [
      {'role': 'system', 'content': system},
      {'role': 'user', 'content': user},
    ], temperature: 0.1, maxTokens: 2048, handle: handle);
    if (reply.startsWith('ERROR:')) {
      throw StateError(reply.substring(6).trim());
    }
    return reply;
  }

  @override
  void cancel() => _handle?.cancel();
}
