import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/controllers/chat_controller.dart';
import 'package:privatelm/controllers/settings_controller.dart';
import 'package:privatelm/services/app_log_service.dart';
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/image_generation_notification_service.dart';
import 'package:privatelm/services/local_image_service.dart';
import 'package:privatelm/services/mesh_service.dart';

class _Store extends HiveService {
  final sessions = <String, Map<String, dynamic>>{};
  final messages = <String, Map<String, dynamic>>{};
  @override
  T? getSetting<T>(String key, {T? defaultValue}) => defaultValue;
  @override
  Future<void> setSetting(String key, dynamic value) async {}
  @override
  List<Map<dynamic, dynamic>> getAllSessions() => sessions.values.toList();
  @override
  Future<void> saveSession(String id, Map<String, dynamic> data) async =>
      sessions[id] = data;
  @override
  Future<void> deleteSession(String id, {int? atMs}) async {
    sessions.remove(id);
    messages.removeWhere((_, m) => m['chatId'] == id);
  }

  @override
  Future<void> saveMessage(String id, Map<String, dynamic> data) async =>
      messages[id] = data;
  @override
  Future<void> deleteMessage(String id, {String? chatId, int? atMs}) async {
    await Future<void>.delayed(Duration.zero);
    messages.remove(id);
  }

  @override
  List<Map<dynamic, dynamic>> getMessagesForChat(String chatId) =>
      [for (final m in messages.values) if (m['chatId'] == chatId) m];
}

class _Call {
  _Call(this.prompt, this.conversationId, this.onToken, this.handle);
  final String prompt;
  final String? conversationId;
  final void Function(String)? onToken;
  final GenerationHandle handle;
  final done = Completer<String>();
  String? audioPath;
}

class _Inference extends InferenceService {
  final calls = <_Call>[];
  _Call call(String prompt) => calls.firstWhere((c) => c.prompt == prompt);

  @override
  Future<String> generate({
    required String prompt,
    String? systemPrompt,
    List<Map<String, String>>? conversationHistory,
    String source = 'chat',
    String? conversationId,
    String? imagePath,
    String? audioPath,
    int? maxTokens,
    double? temperature,
    List<String> stopSequences = const [],
    void Function(String token)? onToken,
    GenerationHandle? handle,
    Map<String, dynamic>? jsonSchema,
  }) {
    final call = _Call(prompt, conversationId, onToken, handle!)
      ..audioPath = audioPath;
    calls.add(call);
    handle.onCancel(() {
      if (!call.done.isCompleted) call.done.complete('cut');
    });
    return call.done.future;
  }
}

class _Images extends LocalImageService {
  final prompts = <String>[];
  @override
  Future<Uint8List?> generateImage({
    required String prompt,
    int? size,
    void Function(int step, int totalSteps)? onProgress,
  }) async {
    prompts.add(prompt);
    return Uint8List.fromList([prompts.length]);
  }
}

class _Notifications implements ImageGenerationNotificationService {
  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

/// Another device that hosts a model.
class _Mesh extends MeshClusterService {
  List<Map<String, String>>? history;
  GenerationHandle? handle;
  List<String> tokens = [];

  @override
  // ignore: must_call_super
  void onInit() {}
  @override
  bool shouldAnswerLocally(String modelName) => false;

  @override
  Future<String> generateRemoteTo({
    required String nodeId,
    required bool systemMode,
    String? modelName,
    required String prompt,
    String? systemPrompt,
    List<Map<String, String>>? conversationHistory,
    int? maxTokens,
    void Function(String token)? onToken,
    GenerationHandle? handle,
  }) async {
    history = conversationHistory;
    this.handle = handle;
    for (final token in tokens) {
      if (handle!.isCancelled) throw StateError('Chat stopped');
      onToken!(token);
    }
    return tokens.join();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Store store;
  late _Inference inference;
  late ChatController chat;

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (_) async => null);
    store = Get.put<HiveService>(_Store()) as _Store;
    Get.put(AppLogService());
    inference = Get.put<InferenceService>(_Inference()) as _Inference;
    Get.put(LocalImageService());
    Get.put(SettingsController()).inferenceMode.value = 'local';
    chat = Get.put(ChatController());
  });
  tearDown(Get.reset);

  Future<String> ask(String prompt) async {
    chat.createNewChat();
    chat.textController.text = prompt;
    unawaited(chat.sendMessage());
    await pumpEventQueue();
    return chat.currentSessionId.value;
  }

  List<String> stored(String chatId) => [
        for (final m in store.getMessagesForChat(chatId))
          '${m['role']}: ${m['content']}',
      ];

  test('two chats generate at once and keep their answers apart', () async {
    final a = await ask('eins');
    inference.call('eins').onToken!('A1 ');
    final b = await ask('zwei');

    expect(inference.call('eins').handle.isCancelled, isFalse);
    expect(inference.calls.map((c) => c.conversationId), [a, b]);
    expect(chat.generatingSessions, {a, b});

    inference.call('zwei').onToken!('B1 ');
    inference.call('eins').onToken!('A2');
    expect(chat.streamingResponse.value, 'B1 ');

    // Going back shows everything the chat produced in the background.
    chat.openChat(a);
    expect(chat.isStreaming.value, isTrue);
    expect(chat.streamingResponse.value, 'A1 A2');

    // The background chat finishes without touching the open one.
    inference.call('zwei').done.complete('B1 fertig');
    await pumpEventQueue();
    expect(chat.isLoading.value, isTrue);
    expect(chat.messages.map((m) => m.content), ['eins']);
    expect(stored(b), ['user: zwei', 'assistant: B1 fertig']);

    inference.call('eins').done.complete('A1 A2');
    await pumpEventQueue();
    expect(chat.isLoading.value, isFalse);
    expect(chat.messages.map((m) => m.content), ['eins', 'A1 A2']);
    expect(chat.generatingSessions, isEmpty);
  });

  test('stop ends only the open chat and keeps its partial answer', () async {
    final a = await ask('eins');
    final b = await ask('zwei');
    inference.call('zwei').onToken!('halb');
    chat.stopGenerating();
    await pumpEventQueue();

    expect(inference.call('zwei').handle.isCancelled, isTrue);
    expect(inference.call('eins').handle.isCancelled, isFalse);
    expect(stored(b), ['user: zwei', 'assistant: halb']);
    expect(chat.generatingSessions, {a});
    expect(chat.isLoading.value, isFalse);
  });

  test('an answer moves its chat to the top of the list', () async {
    final a = await ask('eins');
    final b = await ask('zwei');
    expect(chat.sessions.map((s) => s.id), [b, a]);
    await Future<void>.delayed(const Duration(milliseconds: 2));
    inference.call('eins').done.complete('antwort');
    await pumpEventQueue();
    expect(chat.sessions.map((s) => s.id), [a, b]);
  });

  test('a model on another device gets the question once', () async {
    final mesh = Get.put<MeshClusterService>(_Mesh()) as _Mesh;
    final settings = Get.find<SettingsController>();
    settings.inferenceMode.value = 'mesh';
    settings.meshModelIsSystem.value = true;
    mesh.tokens = ['ok'];
    final a = await ask('eins');
    expect(mesh.history, isEmpty);
    chat.textController.text = 'zwei';
    await chat.sendMessage();
    expect(mesh.history!.map((m) => m['content']), ['eins', 'ok']);
    expect(stored(a).last, 'assistant: ok');
  });

  test('stop sequences also end the answer of another device', () async {
    final mesh = Get.put<MeshClusterService>(_Mesh()) as _Mesh;
    final settings = Get.find<SettingsController>();
    settings.inferenceMode.value = 'mesh';
    settings.stopSequences.value = ['END'];
    mesh.tokens = ['eins ', 'E', 'ND', ' mehr'];
    final a = await ask('x');
    expect(stored(a).last, 'assistant: eins ');
    expect(mesh.handle!.isCancelled, isTrue);
    mesh.tokens = ['zwei', ' E'];
    final b = await ask('y');
    expect(stored(b).last, 'assistant: zwei E');
  });

  group('image series', () {
    late _Images images;
    setUp(() {
      Get.delete<LocalImageService>(force: true);
      images = Get.put<LocalImageService>(_Images()) as _Images;
      images.isModelLoaded.value = true;
      Get.put<ImageGenerationNotificationService>(_Notifications());
    });
    Future<void> reach(int count) async {
      for (var i = 0; i < 200 && images.prompts.length < count; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await pumpEventQueue();
      expect(images.prompts, hasLength(count));
    }

    test('ends in the pause when another chat starts its own', () async {
      chat.createNewChat();
      final a = chat.currentSessionId.value;
      chat.batchPrompts.addAll(['a1', 'a2']);
      final first = chat.generateBatch();
      await reach(1);
      chat.createNewChat();
      final b = chat.currentSessionId.value;
      chat.batchPrompts.addAll(['b1', 'b2']);
      await Future.wait([first, chat.generateBatch()]);
      expect(images.prompts, ['a1', 'b1', 'b2']);
      List<String> asked(String id) =>
          stored(id).where((m) => m.startsWith('user')).toList();
      expect(asked(a), ['user: a1']);
      expect(asked(b), ['user: b1', 'user: b2']);
      expect(chat.lastBatchImagesBase64, hasLength(2));
    });

    test('leaves the composer alone and can be stopped in the pause', () async {
      chat.createNewChat();
      chat.batchPrompts.addAll(['a1', 'a2']);
      final run = chat.generateBatch();
      await reach(1);
      chat.textController.text = 'Entwurf';
      await reach(2).timeout(const Duration(seconds: 5));
      expect(chat.textController.text, 'Entwurf');
      await run;

      chat.batchPrompts.addAll(['b1', 'b2']);
      final stopped = chat.generateBatch();
      await reach(3);
      chat.stopGenerating();
      await stopped;
      expect(images.prompts, ['a1', 'a2', 'b1']);
    });
  });

  test('deleting a chat stops it for good', () async {
    final a = await ask('eins');
    inference.call('eins').onToken!('x');
    await ask('zwei');
    chat.deleteChat(a);
    await pumpEventQueue();
    expect(inference.call('eins').handle.isCancelled, isTrue);
    expect(inference.call('zwei').handle.isCancelled, isFalse);
    expect(store.messages.values.where((m) => m['chatId'] == a), isEmpty);
    expect(store.sessions.containsKey(a), isFalse);
  });

  test('a chat takes one question at a time', () async {
    await ask('eins');
    chat.textController.text = 'noch eine';
    await chat.sendMessage();
    expect(inference.calls, hasLength(1));
  });

  test('unloading the model ends the chat and keeps the partial answer',
      () async {
    final a = await ask('eins');
    inference.call('eins').onToken!('halb');
    final b = await ask('zwei');
    // What InferenceService.stopGeneration() does.
    for (final call in inference.calls) {
      call.handle.cancel();
    }
    await pumpEventQueue();
    expect(chat.isLoading.value, isFalse);
    expect(chat.generatingSessions, isEmpty);
    expect(stored(a), ['user: eins', 'assistant: halb']);
    expect(stored(b).last, contains('The model was unloaded'));
  });

  test('an error keeps the text that already arrived', () async {
    final a = await ask('eins');
    inference.call('eins').onToken!('<think>lange');
    inference.call('eins').done.completeError(StateError('connection lost'));
    await pumpEventQueue();
    expect(stored(a).last,
        'assistant: <think>lange\n</think>\n\n❌ Error: connection lost');

    final b = await ask('zwei');
    inference.call('zwei').onToken!('halb');
    inference.call('zwei').done.complete('ERROR: weg');
    await pumpEventQueue();
    expect(stored(b).last, 'assistant: halb\n\nERROR: weg');
  });

  test('regenerating never touches another chat', () async {
    final other = await ask('alt');
    inference.call('alt').done.complete('alte antwort');
    await pumpEventQueue();
    final a = await ask('eins');
    inference.call('eins').done.complete('antwort');
    await pumpEventQueue();
    unawaited(chat.regenerateLast());
    chat.openChat(other);
    await pumpEventQueue();
    expect(stored(other), ['user: alt', 'assistant: alte antwort']);
    expect(inference.calls.last.conversationId, a);
    expect(stored(a), ['user: eins']);
  });

  test('regenerating keeps the attachment', () async {
    chat.createNewChat();
    chat.selectedFileName.value = 'x.wav';
    chat.selectedFilePath.value = '/x.wav';
    chat.selectedFileType.value = 'audio';
    unawaited(chat.sendMessage());
    await pumpEventQueue();
    inference.calls.first.done.complete('text');
    await pumpEventQueue();
    unawaited(chat.regenerateLast());
    await pumpEventQueue();
    expect(inference.calls.map((c) => c.audioPath), ['/x.wav', '/x.wav']);

    chat.createNewChat();
    chat.textController.text = 'lies';
    chat.selectedFileName.value = 'a.txt';
    chat.selectedFileType.value = 'text';
    chat.selectedFileContent.value = 'inhalt';
    unawaited(chat.sendMessage());
    await pumpEventQueue();
    inference.calls.last.done.complete('ok');
    await pumpEventQueue();
    unawaited(chat.regenerateLast());
    await pumpEventQueue();
    final prompts = inference.calls.skip(2).map((c) => c.prompt).toList();
    expect(prompts, hasLength(2));
    expect(prompts.first, prompts.last);
  });

  test("removing an image keeps the user's file", () async {
    final dir = Directory.systemTemp.createTempSync('chat_image');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/photo.png')..writeAsBytesSync([1]);
    chat.selectedImagePath.value = file.path;
    chat.clearImage();
    expect(file.existsSync(), isTrue);
  });
}
