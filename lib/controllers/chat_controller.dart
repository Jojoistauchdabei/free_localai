import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show compute, kIsWeb;
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:get/get.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;
import 'package:uuid/uuid.dart';
import 'package:gal/gal.dart';
import '../controllers/settings_controller.dart';
import '../core/constants.dart';
import '../core/ui.dart';
import '../models/chat_message.dart';
import '../models/chat_session.dart';
import '../models/workspace.dart';
import '../ffi/sd_ffi_bindings.dart';
import '../services/generation_handle.dart';
import '../services/hive_service.dart';
import '../services/inference_service.dart';
import '../services/mesh/chat_sync.dart';
import '../services/mesh_service.dart';
import '../services/cloud_service.dart';
import '../services/agent_mesh_service.dart';
import '../services/runtimes/engines/tarkh_engine.dart';
import '../services/stop_sequence_filter.dart';
import '../services/system_ai_service.dart';
import '../services/system_ai_notification_service.dart';
import '../services/t3_agent_service.dart';
import '../services/tarkh_context.dart';
import '../services/local_image_service.dart';
import '../services/app_log_service.dart';
import '../services/image_generation_notification_service.dart';
import '../services/document_extractor_service.dart';
import '../services/workspace_service.dart';
import '../utils/thought_parser.dart';

const int _visionImageMaxSide = 768;
const int _visionImageJpegQuality = 72;
const int _maxImageAttachmentBytes = 20 * 1024 * 1024;
const int _maxAudioAttachmentBytes = 25 * 1024 * 1024;

Uint8List? _resizeVisionImageBytes(Map<String, dynamic> args) {
  final bytes = args['bytes'] as Uint8List;
  final decoded = img.decodeImage(bytes);
  if (decoded == null) return null;

  final longestSide =
      decoded.width > decoded.height ? decoded.width : decoded.height;
  if (longestSide <= _visionImageMaxSide) {
    return bytes;
  }

  final resized = img.copyResize(
    decoded,
    width: decoded.width >= decoded.height ? _visionImageMaxSide : null,
    height: decoded.height > decoded.width ? _visionImageMaxSide : null,
    interpolation: img.Interpolation.average,
  );
  return Uint8List.fromList(
    img.encodeJpg(resized, quality: _visionImageJpegQuality),
  );
}

/// One answer being generated. Every chat can have its own at the same time.
class _ChatRun {
  _ChatRun(this.sessionId);

  final String sessionId;
  final handle = GenerationHandle();
  final text = StringBuffer();
  bool streaming = false;
  bool waiting = false;
  String? attachmentType;

  // Notifications this answer owns and has to clear when it is stopped.
  bool imageNotification = false;
  bool systemNotification = false;

  int imageStep = 0;
  int imageTotal = 0;
  int imageEtaSecs = 0;
  DateTime? imageStart;
  bool imageDecoding = false;

  double? get tokensPerSecond =>
      handle.tokensPerSecond > 0 ? handle.tokensPerSecond : null;
}

/// One series of images. It belongs to the chat it was started in.
class _BatchRun {
  _BatchRun(this.sessionId);
  final String sessionId;
  bool cancelled = false;
}

class ChatController extends GetxController {
  final HiveService _hive = Get.find<HiveService>();
  final _uuid = const Uuid();

  // State
  final sessions = <ChatSession>[].obs;
  final messages = <ChatMessage>[].obs;
  final currentSessionId = ''.obs;

  /// Workspace assigned to the open chat (shared files + instructions).
  final currentWorkspaceId = Rxn<String>();
  Workspace? get activeWorkspace {
    if (!Get.isRegistered<WorkspaceService>()) return null;
    return Get.find<WorkspaceService>().byId(currentWorkspaceId.value);
  }

  // Answers in progress, by chat. The observables below always mirror the
  // open chat; the others keep generating in the background.
  final _runs = <String, _ChatRun>{};

  /// Chats that are generating right now (shown in the chat list).
  final generatingSessions = <String>{}.obs;

  // Images render one at a time.
  final _imageGate = GenerationGate();

  final isLoading = false.obs;
  final inputText = ''.obs;
  final selectedImagePath = Rxn<String>();
  final selectedImageBase64 = Rxn<String>();
  final selectedFileName = Rxn<String>();
  final selectedFileContent = Rxn<String>();
  final selectedFilePath = Rxn<String>();
  final selectedFileType = Rxn<String>();
  final selectedFileSize = 0.obs;

  // Batch Image Generation
  final batchPrompts = <String>[].obs;
  final batchModeAccepted = false.obs;
  final lastBatchImagesBase64 = <String>[].obs;

  // Real-time streaming state — the AI response as it's being generated
  final streamingResponse = ''.obs;
  final isStreaming = false.obs;
  final streamingTokensPerSecond = 0.0.obs;

  /// The open chat's answer waits until the model is free.
  final isWaitingForModel = false.obs;
  final streamingAttachmentType = Rxn<String>();

  // Image generation progress (lightweight, replaces text-heavy updates)
  final imageGenStep = 0.obs;
  final imageGenTotal = 0.obs;
  final imageGenEstimatedSecs = 0.obs;
  final imageGenStartTime = Rxn<DateTime>();
  final imageGenDecoding = false.obs;

  // Speech-to-text
  final isListening = false.obs;
  final sttAvailable = false.obs;
  final _speech = stt.SpeechToText();
  bool _speechPending = false;
  int _speechSession = 0;

  final textController = TextEditingController();
  final inputFocus = FocusNode();
  final scrollController = ScrollController();
  Timer? _scrollTimer;
  bool _followStreaming = true;
  ScrollPosition? _lastScrollPosition;
  double _lastScrollPixels = 0;
  bool _scrollListenerAttached = false;
  _BatchRun? _batch;

  /// Scaled copies made by the app. Only these may be deleted: on desktop the
  /// pickers return the user's original file.
  final _tempImages = <String>{};

  @override
  void onInit() {
    super.onInit();
    scrollController.addListener(_handleUserScroll);
    _scrollListenerAttached = true;
    batchModeAccepted.value = _hive.getSetting<bool>(
            AppConstants.keyBatchModeWarningAccepted,
            defaultValue: false) ??
        false;
    loadSessions();
    if (Get.isRegistered<MeshClusterService>()) {
      Get.find<MeshClusterService>().onChatsSynced = _onChatsSynced;
    }
  }

  /// Shows chats that arrived from (or were deleted on) another device.
  void _onChatsSynced(ChatSyncResult result) {
    for (final id in result.deleted) {
      if (Get.isRegistered<T3AgentService>()) {
        unawaited(Get.find<T3AgentService>().forgetChat(id));
      }
      final run = _runs[id];
      if (run != null) _stopRun(run, keepPartial: false);
    }
    loadSessions();
    final open = currentSessionId.value;
    if (result.deleted.contains(open)) {
      currentSessionId.value = '';
      currentWorkspaceId.value = null;
      messages.clear();
      _syncOpenRun();
    } else if (result.changed.contains(open)) {
      _loadMessages(open);
      _scrollToBottom();
    }
  }

  void _loadMessages(String sessionId) {
    final raw = _hive.getMessagesForChat(sessionId);
    messages.value = raw.map((m) => ChatMessage.fromMap(m)).toList()
      ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
  }

  Future<void> _initSpeech() async {
    try {
      sttAvailable.value = await _speech.initialize();
    } catch (_) {
      sttAvailable.value = false;
    }
  }

  /// The recognizer is shared with the phone agent; the last one to listen
  /// gets its events.
  void _receiveSpeechEvents() {
    _speech.errorListener = (_) => isListening.value = false;
    _speech.statusListener = (status) {
      if (status == 'listening') {
        isListening.value = true;
      } else if (status == 'done' || status == 'notListening') {
        isListening.value = false;
      }
    };
  }

  Future<void> toggleListening() async {
    if (_speechPending || isClosed) return;
    _speechPending = true;
    try {
      if (isListening.value) {
        await _speech.stop();
        isListening.value = false;
        return;
      }
      final session = ++_speechSession;
      // Initializing the platform recognizer may prompt for microphone access.
      if (!sttAvailable.value) await _initSpeech();
      if (isClosed || session != _speechSession) return;
      if (!sttAvailable.value) {
        showToast('Dictation unavailable',
            'Check microphone access and speech recognition in device settings.',
            tone: ToastTone.warning);
        return;
      }
      _receiveSpeechEvents();
      await _speech.listen(
        onResult: (result) {
          if (isClosed || session != _speechSession) return;
          final words = result.recognizedWords;
          textController.value = TextEditingValue(
            text: words,
            selection: TextSelection.collapsed(offset: words.length),
          );
          inputText.value = words;
        },
        listenOptions: stt.SpeechListenOptions(
          listenFor: const Duration(seconds: 60),
          pauseFor: const Duration(seconds: 4),
        ),
      );
    } catch (_) {
      isListening.value = false;
      if (!isClosed) {
        showToast('Dictation unavailable', 'Try again or type your message.',
            tone: ToastTone.warning);
      }
    } finally {
      _speechPending = false;
    }
  }

  void cancelDictation() {
    _speechSession++;
    if (isListening.value || _speechPending) {
      isListening.value = false;
      if (sttAvailable.value) unawaited(_speech.cancel());
    }
  }

  @override
  void onClose() {
    cancelDictation();
    _scrollTimer?.cancel();
    if (_scrollListenerAttached) {
      scrollController.removeListener(_handleUserScroll);
    }
    textController.dispose();
    inputFocus.dispose();
    scrollController.dispose();
    super.onClose();
  }

  // ─── Session Management ─────────────────────────

  void acceptBatchMode() {
    batchModeAccepted.value = true;
    _hive.setSetting(AppConstants.keyBatchModeWarningAccepted, true);
  }

  void loadSessions() {
    final raw = _hive.getAllSessions();
    sessions.value = raw.map((m) => ChatSession.fromMap(m)).toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  }

  void createNewChat() {
    final id = _uuid.v4();
    final session = ChatSession(
      id: id,
      title: 'New Chat',
      workspaceId: currentWorkspaceId.value,
    );
    _hive.saveSession(id, session.toMap());
    sessions.insert(0, session);
    openChat(id);
  }

  /// Assigns (or clears) the workspace for the open chat. Kept in memory even
  /// before the first message so a fresh chat can be created inside it.
  void assignWorkspace(String? workspaceId) {
    currentWorkspaceId.value =
        (workspaceId == null || workspaceId.isEmpty) ? null : workspaceId;
    final sid = currentSessionId.value;
    if (sid.isEmpty) return;
    final idx = sessions.indexWhere((s) => s.id == sid);
    if (idx < 0) return;
    final updated =
        sessions[idx].copyWith(workspaceId: currentWorkspaceId.value);
    sessions[idx] = updated;
    _hive.saveSession(updated.id, updated.toMap());
  }

  /// Shows the open chat's answer in progress, or none.
  void _syncOpenRun() {
    final run = _runs[currentSessionId.value];
    isLoading.value = run != null;
    isStreaming.value = run?.streaming ?? false;
    isWaitingForModel.value = run?.waiting ?? false;
    streamingAttachmentType.value = run?.attachmentType;
    streamingResponse.value = run?.text.toString() ?? '';
    streamingTokensPerSecond.value = run?.tokensPerSecond ?? 0;
    imageGenStep.value = run?.imageStep ?? 0;
    imageGenTotal.value = run?.imageTotal ?? 0;
    imageGenEstimatedSecs.value = run?.imageEtaSecs ?? 0;
    imageGenStartTime.value = run?.imageStart;
    imageGenDecoding.value = run?.imageDecoding ?? false;
  }

  bool _isOpen(_ChatRun run) => currentSessionId.value == run.sessionId;

  _ChatRun _startRun(String sessionId) {
    final run = _ChatRun(sessionId);
    run.handle.onWaiting = (waiting) {
      run.waiting = waiting;
      if (_isOpen(run)) _syncOpenRun();
    };
    _runs[sessionId] = run;
    generatingSessions.add(sessionId);
    _syncOpenRun();
    return run;
  }

  void _endRun(_ChatRun run) {
    if (!identical(_runs[run.sessionId], run)) return;
    _runs.remove(run.sessionId);
    generatingSessions.remove(run.sessionId);
    if (_isOpen(run)) _syncOpenRun();
  }

  /// Runs [body] when [gate] is free. Stopping the answer frees the gate even
  /// if the backend can't be interrupted. Null when it was stopped.
  Future<T?> _exclusive<T>(
      GenerationGate gate, _ChatRun run, Future<T> Function() body) {
    return gate.run<T?>(run.handle, () {
      final stopped = Completer<T?>();
      final unregister = run.handle.onCancel(() => stopped.complete(null));
      return Future.any<T?>([body(), stopped.future]).whenComplete(unregister);
    });
  }

  /// Opens a chat. Answers in other chats keep generating.
  void openChat(String sessionId) {
    cancelDictation();
    // A batch sends to the open chat.
    if (_batch?.sessionId != sessionId) _batch?.cancelled = true;
    currentSessionId.value = sessionId;
    final session = sessions.firstWhereOrNull((s) => s.id == sessionId);
    currentWorkspaceId.value = session?.workspaceId;
    _loadMessages(sessionId);
    final inference = Get.find<InferenceService>();
    if (inference.isModelLoaded.value) {
      inference.refreshContextInfo();
    }
    _followStreaming = true;
    _syncOpenRun();
    _scrollToBottom(force: true);
  }

  void deleteChat(String sessionId) {
    final run = _runs[sessionId];
    if (run != null) _stopRun(run, keepPartial: false);
    if (_batch?.sessionId == sessionId) _batch?.cancelled = true;
    _hive.deleteSession(sessionId);
    if (Get.isRegistered<T3AgentService>()) {
      unawaited(Get.find<T3AgentService>().forgetChat(sessionId));
    }
    sessions.removeWhere((s) => s.id == sessionId);
    if (currentSessionId.value == sessionId) {
      cancelDictation();
      currentSessionId.value = '';
      currentWorkspaceId.value = null;
      messages.clear();
      _syncOpenRun();
    }
  }

  // ─── Image Handling ─────────────────────────────

  Future<void> pickImage({ImageSource source = ImageSource.gallery}) async {
    final picker = ImagePicker();
    final file = await picker.pickImage(
      source: source,
      maxWidth: _visionImageMaxSide.toDouble(),
      maxHeight: _visionImageMaxSide.toDouble(),
      imageQuality: _visionImageJpegQuality,
    );
    if (file != null) {
      final fileSize = await file.length();
      if (!_checkMediaSize('image', fileSize)) return;
      selectedImagePath.value = file.path;
      selectedImageBase64.value = null;
      selectedFileName.value = file.name;
      selectedFilePath.value = file.path;
      selectedFileType.value = 'image';
      selectedFileSize.value = fileSize;
      selectedFileContent.value = null;
      _checkVisionSupport();
    }
  }

  void clearImage({bool deleteFile = true}) {
    final path = selectedImagePath.value;
    selectedImagePath.value = null;
    selectedImageBase64.value = null;
    if (_tempImages.remove(path) && deleteFile) {
      try {
        File(path!).deleteSync();
      } catch (_) {}
    }
    if (selectedFileType.value == 'image') {
      clearFile();
    }
  }

  void _checkVisionSupport() {
    final s = Get.find<SettingsController>();
    if (s.inferenceMode.value != 'cloud') return;

    final provider = s.cloudProvider.value;
    String modelName = '';
    switch (provider) {
      case 'anthropic':
        modelName = s.anthropicModel.value;
        break;
      case 'google':
        modelName = s.googleModel.value;
        break;
      case 'kimi':
        modelName = s.kimiModel.value;
        break;
      case 'stability':
        modelName = s.stabilityModel.value;
        break;
      case 'nvidia':
        modelName = s.nvidiaModel.value;
        break;
      case 'openrouter':
        modelName = s.openRouterModel.value;
        break;
      case 'deepseek':
        modelName = s.deepSeekModel.value;
        break;
      case 'custom':
        modelName = s.customCloudModel.value;
        break;
      default:
        modelName = s.openaiModel.value;
        break;
    }

    final model = modelName.toLowerCase();

    // Known vision keywords in cloud model names
    final isVision = model.contains('vision') ||
        model.contains('-vl') ||
        model.contains('gpt-4o') ||
        model.contains('claude-3') ||
        model.contains('gemini') ||
        model.contains('pixtral') ||
        model.contains('llava') ||
        model.contains('omni');

    if (!isVision) {
      showToast(
        'Warning: Text-Only Model',
        'The selected model ($modelName) might not support images. If you get an error, switch to a vision model (like Gemini, GPT-4o, or Claude 3).',
        tone: ToastTone.warning,
        duration: const Duration(seconds: 6),
      );
    }
  }

  /// [documentsOnly] limits the picker to PDF/DOCX/text/code — used for
  /// text-only local models (e.g. GGUF) that can't take images or audio.
  Future<void> pickFile({bool documentsOnly = false}) async {
    try {
      const mediaExtensions = {
        'png', 'jpg', 'jpeg', 'webp', 'gif', 'heic', //
        'mp3', 'm4a', 'wav', 'aac', 'ogg', 'flac',
      };
      final result = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: [
          'png',
          'jpg',
          'jpeg',
          'webp',
          'gif',
          'heic',
          'pdf',
          'docx',
          'mp3',
          'm4a',
          'wav',
          'aac',
          'ogg',
          'flac',
          'txt',
          'md',
          'json',
          'csv',
          'log',
          'yaml',
          'yml',
          'xml',
          'dart',
          'kt',
          'java',
          'js',
          'ts',
          'py'
        ].where((e) => !documentsOnly || !mediaExtensions.contains(e)).toList(),
        withData: kIsWeb,
      );
      if (result == null) return;
      final file = result.files.single;
      final extension = file.extension?.toLowerCase() ?? '';
      final fileType = _attachmentTypeForExtension(extension);

      // Reject unsupported or extension-less files
      if (documentsOnly && (fileType == 'image' || fileType == 'audio')) {
        showToast(
          'Not supported by this model',
          'This model reads text only. Attach a PDF, DOCX, or text/code file.',
          tone: ToastTone.warning,
        );
        return;
      }

      if (extension.isEmpty || fileType == 'file') {
        showToast(
          'Unsupported file',
          'Only images, audio, PDF, DOCX, and text/code files are supported.',
          tone: ToastTone.warning,
        );
        return;
      }

      if (fileType == 'image') {
        final size = await _attachmentSize(file.size, file.path, file.bytes);
        if (!_checkMediaSize(fileType, size)) return;
        final bytes = file.bytes ??
            (file.path != null ? await File(file.path!).readAsBytes() : null);
        if (bytes == null) return;
        final optimizedPath = await _prepareVisionImagePath(
          bytes: bytes,
          originalName: file.name,
          fallbackPath: file.path,
        );

        selectedFileName.value = file.name;
        selectedFilePath.value = optimizedPath;
        selectedFileType.value = 'image';
        selectedFileSize.value = await File(optimizedPath).length();
        selectedFileContent.value = null;
        selectedImagePath.value = optimizedPath;
        selectedImageBase64.value = null;
        _checkVisionSupport();
        return;
      }

      if (fileType == 'audio') {
        final size = await _attachmentSize(file.size, file.path, file.bytes);
        if (!_checkMediaSize(fileType, size)) return;
        selectedFileSize.value = size;
      }

      selectedFileName.value = file.name;
      selectedFilePath.value = file.path;
      selectedFileType.value = fileType;
      if (fileType != 'audio') selectedFileSize.value = file.size;
      selectedFileContent.value = null;

      selectedImagePath.value = null;
      selectedImageBase64.value = null;

      if (Get.find<SettingsController>().inferenceMode.value == 'tarkh') {
        await TarkhContext.refresh();
      }

      if (fileType == 'pdf' || fileType == 'docx') {
        final path = file.path;
        if (path != null) {
          try {
            var content = await DocumentExtractorService.extractText(
              path,
              extension,
            );
            selectedFileContent.value = _fitToContext(content);
          } catch (e) {
            Get.find<AppLogService>().warning(
              'Document extraction failed',
              details: e,
            );
            selectedFileContent.value =
                '[Could not extract text from ${selectedFileName.value}: $e]';
          }
        }
      } else if (fileType == 'text') {
        final bytes = file.bytes ??
            (file.path != null ? await File(file.path!).readAsBytes() : null);
        if (bytes == null) return;
        selectedFileSize.value = file.size > 0 ? file.size : bytes.length;
        selectedFileContent.value =
            _fitToContext(utf8.decode(bytes, allowMalformed: true));
      }
    } catch (e) {
      Get.find<AppLogService>().warning('File attachment failed', details: e);
      showToast('File not attached', '$e', tone: ToastTone.error);
    }
  }

  Future<int> _attachmentSize(
      int reportedSize, String? path, Uint8List? bytes) async {
    if (reportedSize > 0) return reportedSize;
    if (bytes != null) return bytes.length;
    if (path == null || path.isEmpty) return 0;
    try {
      return await File(path).length();
    } on FileSystemException {
      return 0;
    }
  }

  bool _checkMediaSize(String type, int size) {
    final limit =
        type == 'image' ? _maxImageAttachmentBytes : _maxAudioAttachmentBytes;
    if (size <= limit) return true;
    final limitMb = limit ~/ (1024 * 1024);
    showToast(
      'Media file too large',
      'Choose a ${type == 'image' ? 'image' : 'audio'} file up to $limitMb MB.',
      tone: ToastTone.warning,
    );
    return false;
  }

  /// Trims extracted document text so it fits the model's context window.
  /// Cloud models get up to 12k chars; local models get roughly half their
  /// context (~4 chars per token), leaving room for history and the reply.
  String _fitToContext(String content) {
    final limit = _contextCharLimit;
    if (content.length <= limit) return content;
    return '${content.substring(0, limit)}\n\n[File truncated to fit the model\'s context window]';
  }

  int get _contextCharLimit {
    var limit = 12000;
    final s = Get.find<SettingsController>();
    if (s.inferenceMode.value == 'system') {
      // Gemini Nano and Apple's on-device model have small context windows.
      limit = 8000;
    } else if (s.inferenceMode.value == 'local') {
      final inf = Get.find<InferenceService>();
      final ctx = inf.contextTokensTotal.value > 0
          ? inf.contextTokensTotal.value
          : s.contextSize.value;
      if (ctx > 0) limit = (ctx * 2).clamp(2000, 12000).toInt();
    } else if (s.inferenceMode.value == 'tarkh') {
      limit = (TarkhContext.tokens * 2).clamp(2000, 12000).toInt();
    }
    return limit;
  }

  void clearFile() {
    selectedFileName.value = null;
    selectedFileContent.value = null;
    selectedFilePath.value = null;
    selectedFileType.value = null;
    selectedFileSize.value = 0;
  }

  Future<String> _prepareVisionImagePath({
    required Uint8List bytes,
    required String originalName,
    String? fallbackPath,
  }) async {
    final resized = await compute(_resizeVisionImageBytes, {'bytes': bytes});
    if (resized == null) {
      if (fallbackPath != null && fallbackPath.isNotEmpty) return fallbackPath;
      final tempDir = await getTemporaryDirectory();
      final failedDecodeFile = File(
        '${tempDir.path}/ai_chat_image_${DateTime.now().millisecondsSinceEpoch}_$originalName',
      );
      await failedDecodeFile.writeAsBytes(bytes, flush: false);
      _tempImages.add(failedDecodeFile.path);
      return failedDecodeFile.path;
    }

    if (resized.length == bytes.length &&
        fallbackPath != null &&
        fallbackPath.isNotEmpty) {
      return fallbackPath;
    }

    final tempDir = await getTemporaryDirectory();
    final file = File(
      '${tempDir.path}/ai_chat_vision_${DateTime.now().millisecondsSinceEpoch}.jpg',
    );
    await file.writeAsBytes(resized, flush: false);
    _tempImages.add(file.path);
    return file.path;
  }

  // ─── Send Message ───────────────────────────────

  Future<void> generateBatch() async {
    if (batchPrompts.isEmpty || isLoading.value || isStreaming.value) return;
    // Between two images the chat is not loading, but still taken.
    if (!(_batch?.cancelled ?? true)) return;

    // Copy the list to avoid concurrent modification issues
    final promptsToRun = List<String>.from(batchPrompts);
    batchPrompts.clear();
    lastBatchImagesBase64.clear();

    final generatedImagesBase64 = <String>[];
    if (currentSessionId.value.isEmpty) createNewChat();
    final batch = _batch = _BatchRun(currentSessionId.value);
    bool ended() =>
        batch.cancelled || currentSessionId.value != batch.sessionId;

    for (final prompt in promptsToRun) {
      if (ended()) break;
      // Returns once this prompt's generation has finished. The composer
      // stays with the user, who may be typing already.
      await _sendMessage(batchPrompt: prompt);
      if (ended()) break; // User tapped stop or opened another chat

      // Capture generated image
      final lastMsg = messages.lastOrNull;
      if (lastMsg != null &&
          lastMsg.role == 'assistant' &&
          lastMsg.imageBase64 != null) {
        generatedImagesBase64.add(lastMsg.imageBase64!);
      }

      // Add a small delay between generations to let UI breathe
      await Future.delayed(const Duration(milliseconds: 1000));
    }

    if (!identical(_batch, batch)) return; // a newer batch shows its images
    _batch = null;
    if (generatedImagesBase64.isNotEmpty) {
      lastBatchImagesBase64.value = generatedImagesBase64;
    }
  }

  Future<void> downloadLastBatch() async {
    if (lastBatchImagesBase64.isEmpty) return;
    try {
      final hasAccess = await Gal.hasAccess();
      if (!hasAccess) {
        final granted = await Gal.requestAccess();
        if (!granted) {
          showToast(
              'Permission Denied', 'Cannot save images without gallery access.',
              tone: ToastTone.error);
          return;
        }
      }
      for (final base64 in lastBatchImagesBase64) {
        await Gal.putImageBytes(base64Decode(base64));
      }
      showToast(
          'Success', 'Saved ${lastBatchImagesBase64.length} images to gallery.',
          tone: ToastTone.success);
      lastBatchImagesBase64.clear();
    } catch (e) {
      showToast('Error', 'Failed to save images: $e', tone: ToastTone.error);
    }
  }

  Future<bool> _prepareCloudChat() async {
    final cloud = Get.find<CloudService>();
    if (!cloud.isConfigured) {
      showToast('Cloud setup incomplete', 'Choose a provider and configure it in Models → Cloud.');
      return false;
    }
    final session = currentSessionId.value;
    return await cloud.requestAccess() &&
        currentSessionId.value == session &&
        Get.find<SettingsController>().inferenceMode.value == 'cloud' &&
        !isLoading.value && !isStreaming.value;
  }

  Future<void> sendMessage() => _sendMessage();

  /// [batchPrompt] is sent instead of the composer's text and attachment.
  Future<void> _sendMessage(
      {bool cloudReady = false, String? batchPrompt}) async {
    if (isLoading.value || isStreaming.value) return;

    final fromComposer = batchPrompt == null;
    final text = (batchPrompt ?? textController.text).trim();
    final hasAttachment = fromComposer &&
        (selectedImagePath.value != null || selectedFileName.value != null);
    if (text.isEmpty && !hasAttachment) return;
    if (!cloudReady &&
        Get.find<SettingsController>().inferenceMode.value == 'cloud' &&
        !await _prepareCloudChat()) return;
    final fileName = fromComposer ? selectedFileName.value : null;
    final fileContent = fromComposer ? selectedFileContent.value : null;
    final filePath = fromComposer ? selectedFilePath.value : null;
    final fileType = fromComposer ? selectedFileType.value : null;
    final fileSize = fromComposer ? selectedFileSize.value : 0;
    final imagePath = fromComposer ? selectedImagePath.value : null;
    final imageBase64 = fromComposer ? selectedImageBase64.value : null;
    final visibleText =
        text.isEmpty ? _defaultAttachmentPrompt(fileType) : text;
    final effectiveText = (fileContent != null && fileContent.trim().isNotEmpty)
        ? '$visibleText\n\nAttached file: $fileName\n```text\n$fileContent\n```'
        : visibleText;

    cancelDictation();
    // Create a session if none selected
    if (currentSessionId.value.isEmpty) {
      createNewChat();
    }

    // Mark busy before the first await (reading an attached image), so a
    // double tap can't pass the guard above twice and send duplicates.
    final sessionId = currentSessionId.value;
    final run = _startRun(sessionId);

    // Encode image to base64 if it's not already pre-encoded, so the message
    // saved in history contains the image bytes and is 100% stable.
    String? imgBase64 = imageBase64;
    if (imgBase64 == null && imagePath != null && !kIsWeb) {
      try {
        imgBase64 = base64Encode(await File(imagePath).readAsBytes());
      } catch (_) {}
    }

    if (Get.find<SettingsController>().inferenceMode.value == 'tarkh') {
      await TarkhContext.refresh(); // limits the workspace text
    }

    // Another chat was opened meanwhile: the draft stays in the composer.
    if (run.handle.isCancelled || !_isOpen(run)) {
      _endRun(run);
      return;
    }

    // Add user message
    final userMsg = ChatMessage(
      id: _uuid.v4(),
      chatId: currentSessionId.value,
      role: 'user',
      content: effectiveText,
      imageBase64: imgBase64, // Always save the encoded base64 string
      imagePath: imagePath,
      fileName: fileName,
      fileContent: fileContent,
      filePath: filePath,
      fileType: fileType,
      fileSize: fileSize > 0 ? fileSize : null,
    );
    messages.add(userMsg);
    _hive.saveMessage(userMsg.id, userMsg.toMap());

    // Clear input preview UI state — but KEEP the physical file on disk
    // because the native inference engine needs to read it during generation.
    if (fromComposer) {
      textController.clear();
      inputText.value = '';
      clearImage(deleteFile: false); // Reset visual fields, do NOT delete file!
      clearFile();
    }
    _scrollToBottom(force: true);

    // Update session title (use first message as title)
    if (messages.where((m) => m.role == 'user').length == 1) {
      final title = visibleText.length > 40
          ? '${visibleText.substring(0, 40)}...'
          : visibleText;
      final session = sessions.firstWhere(
        (s) => s.id == currentSessionId.value,
      );
      final updated = session.copyWith(title: title, lastMessage: visibleText);
      _updateSession(updated);
    }

    // Start generating
    run
      ..streaming = true
      ..attachmentType =
          (imagePath != null || fileType == 'audio') ? fileType : null;
    _syncOpenRun();
    _followStreaming = true;
    _scrollToBottom(force: true);

    try {
      DateTime? thoughtStartedAt;
      int? thoughtDurationSeconds;

      void trackThoughtTiming() {
        final parts = splitThoughtTags(run.text.toString());
        if (parts.hasThought && parts.isThinking && thoughtStartedAt == null) {
          thoughtStartedAt = DateTime.now();
        }
        if (parts.hasThought &&
            !parts.isThinking &&
            thoughtStartedAt != null &&
            thoughtDurationSeconds == null) {
          thoughtDurationSeconds =
              DateTime.now().difference(thoughtStartedAt!).inSeconds;
        }
      }

      // Tokens of a background chat are kept until it is opened again.
      void onToken(String token) {
        if (run.handle.isCancelled) return;
        run.text.write(token);
        trackThoughtTiming();
        if (!_isOpen(run)) return;
        streamingResponse.value = run.text.toString();
        streamingTokensPerSecond.value = run.tokensPerSecond ?? 0;
        _scrollToBottom();
      }

      final inferenceMode = Get.find<SettingsController>().inferenceMode.value;

      String rawResponse;

      // Built once, before any wait: later another chat may be open.
      late final systemPrompt = _effectiveSystemPrompt;

      // Build conversation history
      final history = messages
          .where((m) => m.role == 'user' || m.role == 'assistant')
          .map(
            (m) => {
              'role': m.role,
              'content': m.role == 'assistant'
                  ? splitThoughtTags(m.content).answer
                  : m.content,
            },
          )
          .toList();
      // System models on other devices add the prompt themselves.
      final remoteHistory = history.sublist(0, history.length - 1);

      if (inferenceMode == 'local') {
        final localImage = Get.find<LocalImageService>();

        if (localImage.isModelLoaded.value) {
          // Local image generation
          final settings = Get.find<SettingsController>();
          final steps = _hive.getSetting<int>(
                AppConstants.keyImageSteps,
                defaultValue: AppConstants.defaultImageSteps,
              ) ??
              AppConstants.defaultImageSteps;
          final sizeSetting = settings.imageGenSize.value;
          final sizeLabel =
              sizeSetting == 0 ? 'Auto size' : '${sizeSetting}x$sizeSetting';
          final backendLabel = localImage.currentBackend.value == Backend.cpu
              ? 'CPU'
              : localImage.currentBackend.value.displayName
                  .split(' ')
                  .first
                  .toUpperCase();
          print('[ChatController] Starting image generation for: $text');
          rawResponse = await _runImageGeneration(
            run: run,
            modelName: localImage.loadedModelName.value,
            backendLabel: backendLabel,
            steps: steps,
            sizeLabel: sizeLabel,
            failureText: () {
              final reason = localImage.lastFailureReason;
              return reason != null
                  ? '⏳ $reason'
                  : '❌ Local image generation failed.';
            },
            generate: (onProgress) =>
                localImage.generateImage(prompt: text, onProgress: onProgress),
            cancel: localImage.cancelGeneration,
          );
        } else {
          final inference = Get.find<InferenceService>();

          // Mesh: when another device hosts the model (this device doesn't
          // have one loaded), the prompt is streamed there — every node can
          // send prompts like the master can.
          final mesh = Get.isRegistered<MeshClusterService>()
              ? Get.find<MeshClusterService>()
              : null;
          if (mesh != null &&
              mesh.clusterEnabled.value &&
              imagePath == null &&
              fileType != 'audio' &&
              mesh.chatTargetEndpoint != null) {
            // No model here: the mesh picks the least busy host.
            rawResponse = await _withStopSequences(
              run,
              onToken,
              (onToken, handle) => mesh.generateRemote(
                prompt: effectiveText,
                systemPrompt: systemPrompt,
                conversationHistory: remoteHistory,
                maxTokens: Get.find<SettingsController>().maxTokens.value,
                onToken: onToken,
                handle: handle,
              ),
            );
          } else {
            // LiteRT models can consume image/audio attachments. GGUF currently
            // returns a clear unsupported message from the inference layer.

            // Another device with the same model may be free sooner. If it
            // drops out before answering, this one takes over.
            final textOnly = imagePath == null && fileType != 'audio';
            final host = textOnly
                ? mesh?.betterHostFor(inference.loadedModelName.value)
                : null;
            String? remote;
            if (host != null) {
              try {
                remote = await _withStopSequences(
                  run,
                  onToken,
                  (onToken, handle) => mesh!.generateRemoteTo(
                    nodeId: host,
                    systemMode: false,
                    modelName: inference.loadedModelName.value,
                    prompt: effectiveText,
                    systemPrompt: systemPrompt,
                    conversationHistory: remoteHistory,
                    maxTokens: Get.find<SettingsController>().maxTokens.value,
                    onToken: onToken,
                    handle: handle,
                  ),
                );
              } catch (_) {
                if (run.handle.isCancelled || run.text.isNotEmpty) rethrow;
              }
            }

            rawResponse = remote ?? await inference.generate(
              prompt: effectiveText,
              systemPrompt: systemPrompt,
              conversationHistory: history,
              source: 'chat',
              conversationId: sessionId,
              handle: run.handle,
              imagePath: imagePath,
              audioPath: fileType == 'audio' ? filePath : null,
              stopSequences:
                  Get.find<SettingsController>().stopSequences.toList(),
              onToken: onToken,
            );
          }
        }
      } else if (inferenceMode == 'tarkh') {
        if (imagePath != null || imgBase64 != null || fileType == 'audio') {
          throw StateError(
            'Tarkh does not support image or audio attachments in this app.',
          );
        }
        // Tarkh-Modell: läuft auf diesem Gerät oder auf einem Tarkh-Server
        // im LAN – in beiden Fällen über dieselbe OpenAI-kompatible API.
        final tarkh = TarkhEngine.shared;
        rawResponse = await tarkh.chat(
          prompt: effectiveText,
          systemPrompt: systemPrompt,
          history: history.take(history.length - 1).toList(),
          maxTokens: Get.find<SettingsController>().maxTokens.value,
          temperature: Get.find<SettingsController>().temperature.value,
          onToken: onToken,
          handle: run.handle,
        );
      } else if (inferenceMode == 'mesh') {
        // The user picked a model hosted by another mesh device.
        final mesh = Get.find<MeshClusterService>();
        final settings = Get.find<SettingsController>();
        if (imagePath != null || fileType == 'audio') {
          rawResponse =
              '⚠️ Attachments are not supported when chatting with a model '
              'on another device.';
        } else if (settings.meshModelIsImage.value) {
          // A Stable Diffusion model hosted elsewhere: generate the image
          // there and stream progress back, then show it like a local one.
          print('[ChatController] Starting mesh image generation for: $text');
          rawResponse = await _runImageGeneration(
            run: run,
            modelName: settings.meshModelName.value,
            backendLabel: 'Mesh',
            // The host decides steps/size; 0 keeps the meter indeterminate
            // until its first progress update arrives.
            steps: 0,
            sizeLabel: 'Host settings',
            generate: (onProgress) => mesh.generateImageRemoteTo(
              nodeId: settings.meshModelNodeId.value,
              modelName: settings.meshModelName.value,
              prompt: effectiveText,
              onProgress: onProgress,
            ),
          );
        } else if (!settings.meshModelIsSystem.value &&
            mesh.shouldAnswerLocally(settings.meshModelName.value)) {
          // Same model on this device, and the other hosts are busier.
          rawResponse = await Get.find<InferenceService>().generate(
            prompt: effectiveText,
            systemPrompt: systemPrompt,
            conversationHistory: history,
            conversationId: sessionId,
            stopSequences: settings.stopSequences.toList(),
            onToken: onToken,
            handle: run.handle,
          );
        } else {
          rawResponse = await _withStopSequences(
            run,
            onToken,
            (onToken, handle) => mesh.generateRemoteTo(
              nodeId: settings.meshModelNodeId.value,
              systemMode: settings.meshModelIsSystem.value,
              modelName: settings.meshModelName.value,
              prompt: effectiveText,
              systemPrompt: systemPrompt,
              conversationHistory: remoteHistory,
              maxTokens: settings.maxTokens.value,
              onToken: onToken,
              handle: handle,
            ),
          );
        }
      } else if (inferenceMode == 'system') {
        final systemAi = Get.find<SystemAiService>();
        final systemAiNotifications = Get.find<SystemAiNotificationService>();
        var generatedAt = DateTime.now();
        final showWaiting = run.handle.onWaiting;
        run.handle.onWaiting = (waiting) {
          showWaiting?.call(waiting);
          if (waiting) return;
          generatedAt = DateTime.now();
          run.systemNotification = true;
          systemAiNotifications.start(engineName: systemAi.platformEngineName);
        };
        rawResponse = await systemAi.generate(
          prompt: effectiveText,
          systemPrompt: systemPrompt,
          conversationHistory: history.take(history.length - 1).toList(),
          maxTokens: Get.find<SettingsController>().maxTokens.value,
          temperature: Get.find<SettingsController>().temperature.value,
          handle: run.handle,
          onToken: (token) {
            if (run.handle.isCancelled) return;
            // Keep the live notification in sync with the streamed answer.
            final elapsedSeconds =
                DateTime.now().difference(generatedAt).inSeconds;
            systemAiNotifications.update(
              body:
                  'Generating… ${(run.text.length / 4).round()} tokens · ${elapsedSeconds}s',
            );
            onToken(token);
          },
        );
        if (!run.handle.isCancelled) {
          if (rawResponse.startsWith('ERROR:')) {
            systemAiNotifications.failed(reason: rawResponse);
          } else {
            systemAiNotifications.complete();
          }
        }
      } else if (inferenceMode == 't3code') {
        _requireTextOnly(imagePath, fileType, 'T3 Code');
        rawResponse = await Get.find<T3AgentService>().sendMessage(
          text: effectiveText,
          chatId: sessionId,
          handle: run.handle,
          onToken: onToken,
        );
      } else if (inferenceMode == 'agentmesh') {
        _requireTextOnly(imagePath, fileType, 'Agent Mesh');
        final mesh = Get.find<AgentMeshService>();
        rawResponse = await mesh.ask(
          mesh.activeAgentName.value ?? '',
          effectiveText,
          handle: run.handle,
          onToken: onToken,
        );
      } else {
        final cloud = Get.find<CloudService>();
        final apiMessages = [
          {'role': 'system', 'content': systemPrompt},
          ...history,
        ];
        rawResponse = await cloud.sendMessage(
          messages: apiMessages,
          imageBase64: imgBase64, // already encoded before clearImage()
          temperature: Get.find<SettingsController>().temperature.value,
          maxTokens: Get.find<SettingsController>().maxTokens.value,
          onToken: onToken,
          handle: run.handle,
        );
      }

      if (thoughtStartedAt != null && thoughtDurationSeconds == null) {
        thoughtDurationSeconds =
            DateTime.now().difference(thoughtStartedAt!).inSeconds;
      }

      if (run.handle.isCancelled) return _endCancelledRun(run);

      // The error text would replace what was already streamed.
      if (rawResponse.startsWith('ERROR:') &&
          !run.text.toString().trimLeft().startsWith('ERROR:')) {
        rawResponse = _afterPartial(run, rawResponse);
      }

      String? outImageBase64;
      if (rawResponse.startsWith('[IMAGE_BASE64]')) {
        outImageBase64 = rawResponse.substring('[IMAGE_BASE64]'.length);
        rawResponse = 'Here is your generated image:';
      }

      // Display response directly (no command processing)
      _endRun(run);
      _saveAssistantMessage(
        sessionId: sessionId,
        content: rawResponse,
        imageBase64: outImageBase64,
        tokensPerSec: run.tokensPerSecond,
        thoughtDurationSeconds: thoughtDurationSeconds,
        // Total generation time for image gen
        imageGenDurationMs: run.imageStart == null
            ? null
            : DateTime.now().difference(run.imageStart!).inMilliseconds,
      );
    } catch (e) {
      if (run.handle.isCancelled) return _endCancelledRun(run);
      _endRun(run);
      if (run.imageNotification) {
        unawaited(Get.find<ImageGenerationNotificationService>().failed());
      }
      if (run.systemNotification) {
        unawaited(Get.find<SystemAiNotificationService>().cancel());
      }
      Get.find<AppLogService>().error('Chat response failed', details: e);
      final reason = e is StateError ? e.message : e;
      _saveAssistantMessage(
        sessionId: sessionId,
        content: _afterPartial(run, '❌ Error: $reason'),
      );
    }
    if (_isOpen(run)) _scrollToBottom();
  }

  /// Other devices do not know this app's stop sequences. Applies them here
  /// and ends the remote answer at the first one.
  Future<String> _withStopSequences(
    _ChatRun run,
    void Function(String token) onToken,
    Future<String> Function(
            void Function(String token) onToken, GenerationHandle handle)
        ask,
  ) async {
    final filter =
        StopSequenceFilter(Get.find<SettingsController>().stopSequences);
    if (!filter.isActive) return ask(onToken, run.handle);
    // Cancelling [run] itself would count as stopped by the user.
    final remote = GenerationHandle();
    final unregister = run.handle.onCancel(remote.cancel);
    void flush() {
      final tail = filter.flush();
      if (tail.isNotEmpty) onToken(tail);
    }

    try {
      final answer = await ask((token) {
        final text = filter.add(token);
        if (text.isNotEmpty) onToken(text);
        if (filter.stopped) remote.cancel();
      }, remote);
      flush();
      return filter.stopped ? filter.text : answer;
    } catch (_) {
      if (filter.stopped && !run.handle.isCancelled) return filter.text;
      flush();
      rethrow;
    } finally {
      unregister();
    }
  }

  void _requireTextOnly(String? imagePath, String? fileType, String target) {
    if (imagePath == null && fileType != 'image' && fileType != 'audio') return;
    throw StateError('$target cannot read image or audio attachments.');
  }

  /// [error] below the text that had already arrived.
  String _afterPartial(_ChatRun run, String error) {
    final partial = run.text.toString().trimRight();
    if (partial.trimLeft().isEmpty) return error;
    final close = splitThoughtTags(partial).isThinking ? '\n</think>' : '';
    return '$partial$close\n\n$error';
  }

  /// Unloading the model cancels answers without going through [_stopRun].
  void _endCancelledRun(_ChatRun run) {
    if (!identical(_runs[run.sessionId], run)) return;
    final empty = run.text.toString().trim().isEmpty;
    _stopRun(run);
    if (empty) {
      _saveAssistantMessage(
        sessionId: run.sessionId,
        content: '⚠️ The model was unloaded before it could answer.',
      );
    }
  }

  /// Drops the last answer (and any error turns after the last prompt) and
  /// generates it again from the same user message.
  Future<void> regenerateLast() async {
    if (isLoading.value || isStreaming.value) return;
    var lastUser = messages.lastIndexWhere((m) => m.role == 'user');
    if (lastUser < 0) return;
    // Nothing to regenerate when no answer followed the last prompt.
    if (!messages.skip(lastUser + 1).any((m) => m.role == 'assistant')) return;

    if (textController.text.isNotEmpty || selectedFileName.value != null ||
        selectedImagePath.value != null || selectedImageBase64.value != null) {
      showToast('Unsent draft', 'Send or clear your draft before regenerating.');
      return;
    }
    if (Get.find<SettingsController>().inferenceMode.value == 'cloud') {
      if (!await _prepareCloudChat()) return;
      // A sync may have changed the chat meanwhile.
      lastUser = messages.lastIndexWhere((m) => m.role == 'user');
      if (lastUser < 0) return;
    }

    final userMsg = messages[lastUser];
    // Remove the prompt and every reply after it; sending re-adds the prompt,
    // so the model sees exactly the same history as before. No waiting in
    // between: [messages] belongs to another chat once the user switches.
    final removed = messages.sublist(lastUser);
    messages.removeRange(lastUser, messages.length);
    for (final message in removed) {
      unawaited(_hive.deleteMessage(message.id));
    }

    // Restore the composer. The saved content includes an attached document's
    // text, which sending adds again.
    var text = userMsg.content;
    if (userMsg.fileContent?.trim().isNotEmpty ?? false) {
      final file = text.lastIndexOf(
          '\n\nAttached file: ${userMsg.fileName}\n```text\n${userMsg.fileContent}');
      if (file >= 0) text = text.substring(0, file);
    }
    textController.text = text;
    inputText.value = text;
    selectedImagePath.value = userMsg.imagePath;
    selectedImageBase64.value = userMsg.imageBase64;
    selectedFileName.value = userMsg.fileName;
    selectedFileContent.value = userMsg.fileContent;
    selectedFilePath.value = userMsg.filePath;
    selectedFileType.value = userMsg.fileType;
    selectedFileSize.value = userMsg.fileSize ?? 0;
    await _sendMessage(cloudReady: true);
  }

  /// Runs one image generation (local or on a mesh device) with the shared
  /// progress meter and system notification. Returns the assistant response:
  /// `[IMAGE_BASE64]…` on success, a readable failure text otherwise.
  ///
  /// Images render one at a time; further chats wait in line.
  Future<String> _runImageGeneration({
    required _ChatRun run,
    required String modelName,
    required String backendLabel,
    required int steps,
    required String sizeLabel,
    required Future<Uint8List?> Function(void Function(int, int)) generate,
    void Function()? cancel,
    String Function()? failureText,
  }) async {
    final response = await _exclusive(_imageGate, run, () async {
      final unregister =
          cancel == null ? null : run.handle.onCancel(cancel);
      try {
        return await _renderImage(
          run: run,
          modelName: modelName,
          backendLabel: backendLabel,
          steps: steps,
          sizeLabel: sizeLabel,
          generate: generate,
          failureText: failureText,
        );
      } finally {
        unregister?.call();
      }
    });
    return response ?? '';
  }

  Future<String> _renderImage({
    required _ChatRun run,
    required String modelName,
    required String backendLabel,
    required int steps,
    required String sizeLabel,
    required Future<Uint8List?> Function(void Function(int, int)) generate,
    required String Function()? failureText,
  }) async {
    final imageNotifications = Get.find<ImageGenerationNotificationService>();
    final startedAt = DateTime.now();
    void sync() {
      if (_isOpen(run)) _syncOpenRun();
    }

    run
      ..imageNotification = true
      ..imageTotal = steps
      ..imageStart = startedAt;
    sync();
    await imageNotifications.start(
      modelName: modelName,
      backend: backendLabel,
      steps: steps,
      sizeLabel: sizeLabel,
    );
    if (run.handle.isCancelled) return '';
    Uint8List? pngBytes;
    try {
      pngBytes = await generate((step, total) {
        if (run.handle.isCancelled) return;
        print('[ChatController] Progress callback: step=$step, total=$total');
        run
          ..imageStep = step
          ..imageTotal = total;
        if (step >= total && total > 0) {
          run.imageDecoding = true;
          print('[ChatController] Sampling complete, VAE decode in progress');
          imageNotifications.decoding();
        }
        final elapsed = DateTime.now().difference(startedAt);
        if (step > 0 && total > 0 && step < total) {
          run.imageEtaSecs =
              (elapsed.inMilliseconds / step * (total - step) / 1000).ceil();
        }
        sync();
        imageNotifications.update(
          step: step,
          total: total,
          etaSeconds: run.imageEtaSecs,
          elapsedSeconds: elapsed.inSeconds,
        );
        if (_isOpen(run)) _scrollToBottom();
      });
    } catch (e) {
      // A stopped job must not post a failed notification.
      if (run.handle.isCancelled) return '';
      rethrow;
    }
    final genDurationMs = DateTime.now().difference(startedAt).inMilliseconds;
    print(
        '[ChatController] image generation returned, bytes=${pngBytes?.length}, duration=${genDurationMs}ms');

    if (run.handle.isCancelled) return '';
    if (pngBytes != null) {
      await imageNotifications.complete(durationMs: genDurationMs);
      return '[IMAGE_BASE64]${base64Encode(pngBytes)}';
    }
    await imageNotifications.failed();
    return failureText?.call() ?? '❌ Image generation failed.';
  }

  /// Stops the answer in the open chat. Other chats keep generating.
  void stopGenerating() {
    if (_batch?.sessionId == currentSessionId.value) _batch?.cancelled = true;
    final run = _runs[currentSessionId.value];
    if (run != null) _stopRun(run);
  }

  void _stopRun(_ChatRun run, {bool keepPartial = true}) {
    final partialResponse = run.text.toString().trim();
    _endRun(run);
    if (keepPartial && partialResponse.isNotEmpty) {
      _saveAssistantMessage(
        sessionId: run.sessionId,
        content: partialResponse,
        tokensPerSec: run.tokensPerSecond,
      );
    }
    run.handle.cancel();
    if (run.imageNotification) {
      Get.find<ImageGenerationNotificationService>().cancel();
    }
    if (run.systemNotification) {
      unawaited(Get.find<SystemAiNotificationService>().cancel());
    }
  }

  /// Adds an answer to its own chat, which may not be the open one.
  void _saveAssistantMessage({
    required String sessionId,
    required String content,
    String? imageBase64,
    double? tokensPerSec,
    int? thoughtDurationSeconds,
    int? imageGenDurationMs,
  }) {
    final idx = sessions.indexWhere((s) => s.id == sessionId);
    if (idx < 0) return; // chat was deleted meanwhile
    final aiMsg = ChatMessage(
      id: _uuid.v4(),
      chatId: sessionId,
      role: 'assistant',
      content: content,
      imageBase64: imageBase64,
      tokensPerSec: tokensPerSec,
      thoughtDurationSeconds: thoughtDurationSeconds,
      imageGenDurationMs: imageGenDurationMs,
    );
    if (currentSessionId.value == sessionId) messages.add(aiMsg);
    _hive.saveMessage(aiMsg.id, aiMsg.toMap());

    final updated = sessions[idx].copyWith(lastMessage: aiMsg.content);
    _updateSession(updated);
  }

  /// Saves a chat and moves it to its place in the list, newest first.
  void _updateSession(ChatSession updated) {
    _hive.saveSession(updated.id, updated.toMap());
    sessions.value = [
      for (final s in sessions) s.id == updated.id ? updated : s,
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  }

  /// Any way of scrolling up (finger, wheel, keys, scrollbar) stops following
  /// the answer; coming back to the end resumes it.
  void _handleUserScroll() {
    if (!scrollController.hasClients) return;
    final position = scrollController.position;
    final distanceFromBottom = position.maxScrollExtent - position.pixels;
    final movedUp = identical(position, _lastScrollPosition) &&
        position.pixels < _lastScrollPixels;
    _lastScrollPosition = position;
    _lastScrollPixels = position.pixels;
    if (!isStreaming.value) {
      _followStreaming = distanceFromBottom <= 180;
    } else if (movedUp && distanceFromBottom > 1) {
      _followStreaming = false;
    } else if (!movedUp && distanceFromBottom <= 48) {
      _followStreaming = true;
    }
  }

  void _scrollToBottom({bool force = false}) {
    if (!force && isStreaming.value && !_followStreaming) return;
    if (_scrollTimer?.isActive == true) return;

    _scrollTimer = Timer(const Duration(milliseconds: 80), () {
      if (!scrollController.hasClients) return;
      if (!force && isStreaming.value && !_followStreaming) return;
      final target = scrollController.position.maxScrollExtent;
      if ((target - scrollController.position.pixels).abs() < 8) return;
      scrollController.animateTo(
        target,
        duration: const Duration(milliseconds: 110),
        curve: Curves.easeOutCubic,
      );
    });
  }

  String get _effectiveSystemPrompt {
    final settings = Get.find<SettingsController>();
    final inference = Get.find<InferenceService>();
    final mode = settings.inferenceMode.value;
    final modelName = mode == 'local'
        ? inference.loadedModelName.value
        : mode == 'tarkh'
            ? (TarkhEngine.loadedModelName.value.isNotEmpty
                ? TarkhEngine.loadedModelName.value
                : 'Tarkh')
            : mode == 'system'
                ? Get.find<SystemAiService>().platformEngineName
                : settings.selectedCloudModelName;
    final base = settings.effectiveSystemPromptForModel(modelName);

    String workspaceBlock = '';
    final workspace = activeWorkspace;
    if (workspace != null && Get.isRegistered<WorkspaceService>()) {
      workspaceBlock = _fitToContext(
        Get.find<WorkspaceService>().contextBlock(
          workspace,
          maxChars: _contextCharLimit,
          // The previous question helps with follow-ups like "tell me more".
          queries: [
            for (final m in messages.reversed.where((m) => m.role == 'user').take(2))
              m.content.split('\n\nAttached file: ').first,
          ],
        ),
      );
    }

    return [
      base,
      if (workspaceBlock.isNotEmpty) workspaceBlock,
      AppConstants.artifactToolPrompt,
    ].join('\n\n');
  }

  String _attachmentTypeForExtension(String extension) {
    const imageExtensions = {'png', 'jpg', 'jpeg', 'webp', 'gif', 'heic'};
    const audioExtensions = {'mp3', 'm4a', 'wav', 'aac', 'ogg', 'flac'};
    const textExtensions = {
      'txt',
      'md',
      'json',
      'csv',
      'log',
      'yaml',
      'yml',
      'xml',
      'dart',
      'kt',
      'java',
      'js',
      'ts',
      'py',
    };
    if (imageExtensions.contains(extension)) return 'image';
    if (audioExtensions.contains(extension)) return 'audio';
    if (extension == 'pdf') return 'pdf';
    if (extension == 'docx') return 'docx';
    if (textExtensions.contains(extension)) return 'text';
    return 'file';
  }

  String _defaultAttachmentPrompt(String? fileType) {
    switch (fileType) {
      case 'image':
        return 'Describe this image.';
      case 'pdf':
        return 'Summarize this PDF.';
      case 'docx':
        return 'Summarize this document.';
      case 'audio':
        return 'Transcribe or analyze this audio.';
      case 'text':
        return 'Review this file.';
      default:
        return 'Review this attachment.';
    }
  }
}
