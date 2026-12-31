import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/controllers/chat_controller.dart';
import 'package:privatelm/controllers/settings_controller.dart';
import 'package:privatelm/services/app_log_service.dart';
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/local_image_service.dart';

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
