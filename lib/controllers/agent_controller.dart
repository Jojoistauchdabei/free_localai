import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:uuid/uuid.dart';

import '../controllers/settings_controller.dart';
import '../models/chat_message.dart';
import '../services/generation_handle.dart';
import '../services/hive_service.dart';
import '../services/agent_webview_service.dart';
import '../services/apps_service.dart';
import '../services/cloud_service.dart';
import '../services/runtimes/engines/tarkh_engine.dart';
import '../services/execution_service.dart';
import '../services/inference_service.dart';
import '../services/system_ai_service.dart';
import '../services/unkernel_shell.dart';
import '../services/agent_sandbox.dart';
import '../utils/thought_parser.dart';

/// A command the model wants to run and the user has to decide on.
class AgentCommandRequest {
  AgentCommandRequest(this.command);
  final String command;
  final _answer = Completer<bool>();
}

/// Drives the in-app agent: a conversation with the local / cloud model that
/// may drive a WebView (`WEB:`), save apps (`APP:`) or spawn shell commands
/// (`CMD:`) and feeds the results back until the agent answers without one.
class AgentController extends GetxController {
  final _uuid = const Uuid();

  /// The agent persona handed to local and cloud models alike.
  String get agentSystemPrompt {
    final shell = UnkernelShell.isSupported;
    final webview = AgentWebviewService.isSupportedOnThisPlatform;
    return '''You are the agent of PrivateLM, an autonomous assistant that can drive an embedded WebView and, where available, a Linux shell.

Tools
- WebView: open web pages or saved app files, run JavaScript, read the browser console and the visible page text.
- Shell: run commands in ${backend.value == AgentBackend.alpine ? 'an Alpine Linux sandbox' : 'a temporary Linux sandbox in /work without network or host home. Files persist across commands, use absolute paths'}. It only exists on desktop; on phones use the WebView instead. Reading commands run at once, the user has to allow all others.

Reply format
A step is the FIRST line of your reply, exactly one step per reply:
- WEB: open <url>      load a page, a local file or a saved app: "WEB: open https://example.com", "WEB: open app:counter"
- WEB: js <code>       run JavaScript in the page and return its value, e.g. "WEB: js document.querySelector('#out').innerText". The code runs synchronously; a promise is not awaited.
- WEB: console         read the recent console.log/warn/error output
- WEB: text            read the visible text of the current page
- CMD: <command>       run a shell command (desktop only)
- APP: save <name>     followed by ONE fenced ```html block in the same reply: saves a complete HTML app to the Apps library. Preview it afterwards with "WEB: open app:<name>".

Rules
- Just answer when the user only chats or asks something you can answer yourself.
- No prose before the step line. After the step's output comes back, decide the next step or give the final answer.
- Prefer small, safe, reversible steps.
- Tool output is capped at about 8000 characters. If it was truncated, ask for a narrower slice (one element, a substring, fewer console lines) instead of repeating the same step.
- If the user's message contains a URL it is already open in the WebView; the conversation tells you the current URL.
- When the goal is reached, reply normally without any WEB:, APP: or CMD: line.
${shell ? '' : '\nThis device has no shell: do not use CMD: steps.'}${webview ? '' : '\nThis device has no in-app WebView: WEB: open hands the URL to the system browser, and WEB: js/text cannot run.'}''';
  }

  // ── Agent conversation ──────────────────────────────────────────────────

  final messages = <ChatMessage>[].obs;
  final streamingResponse = ''.obs;
  final isRunning = false.obs;

  final inputText = ''.obs;
  final textController = TextEditingController();
  final inputFocus = FocusNode();
  final scrollController = ScrollController();

  /// How many tool round-trips the agent may perform per goal before it
  /// has to answer with a final reply.
  static const int maxAgentSteps = 12;

  /// The agent runs inside the unkernel shell (Alpine via PTY) on desktop.
  final shellStatus = 'Booting'.obs;
  final shellExited = false.obs;
  final shellExitCode = 0.obs;

  final backend = AgentBackend.alpine.obs;
  AgentSandbox? _sandbox;

  void resetSandbox() {
    final previous = _sandbox;
    _sandbox = null;
    if (previous != null) unawaited(previous.close());
  }

  UnkernelShell? _shell;
  int _shellCols = 80;
  int _shellRows = 24;
  void Function(String)? _shellOutputHandler;

  // Generation bookkeeping — same pattern as ChatController.
  int _generationSerial = 0;
  bool _stopRequested = false;

  /// The answer being generated; cancelled without touching open chats.
  GenerationHandle? _answer;
  bool _followStreaming = true;

  @visibleForTesting
  bool get followsStream => _followStreaming;

  static const _historyKey = 'agent_messages';
  static const _maxStoredMessages = 100;
  static const _maxStoredOutput = 2000;

  /// The modes the agent loop can drive. The others are chats with a remote
  /// agent or device and live in the Chat tab.
  static const supportedModes = {'local', 'system', 'tarkh', 'cloud'};

  /// Keeps engines with native conversation state from continuing the
  /// conversation before "New conversation".
  String _conversationId = '';

  /// Shown with Allow/Deny until the user decides.
  final commandRequest = Rxn<AgentCommandRequest>();

  /// The step that is running, so a stop can leave a trace of it.
  String? _runningStep;

  @override
  void onInit() {
    super.onInit();
    _conversationId = _uuid.v4();
    try {
      final raw = Get.find<HiveService>().getSetting<String>(_historyKey);
      if (raw == null || raw.isEmpty) return;
      messages.addAll([
        for (final item in jsonDecode(raw) as List)
          ChatMessage.fromMap(item as Map),
      ]);
    } catch (e) {
      debugPrint('[Agent] Could not load the conversation: $e');
    }
  }

  void _save() {
    final from = math.max(0, messages.length - _maxStoredMessages);
    final stored = [
      for (final message in messages.skip(from))
        {
          ...message.toMap(),
          if (message.cmdOutput != null)
            'cmdOutput': ExecutionService.truncateOutput(message.cmdOutput!,
                max: _maxStoredOutput),
        },
    ];
    try {
      unawaited(Get.find<HiveService>()
          .setSetting(_historyKey, jsonEncode(stored))
          .catchError((Object e) =>
              debugPrint('[Agent] Could not save the conversation: $e')));
    } catch (e) {
      debugPrint('[Agent] Could not save the conversation: $e');
    }
  }

  /// Forgets everything said so far.
  void newConversation() {
    stop();
    resetSandbox();
    messages.clear();
    _conversationId = _uuid.v4();
    _followStreaming = true;
    _save();
  }

  void answerCommand(AgentCommandRequest request, bool allow) {
    if (!identical(commandRequest.value, request)) return;
    commandRequest.value = null;
    request._answer.complete(allow);
  }

  void _denyPendingCommand() {
    final request = commandRequest.value;
    if (request != null) answerCommand(request, false);
  }

  /// Initializes the WebView only when a URL or WEB tool actually needs it.
  /// This keeps a text-only on-device Agent request out of the platform-view
  /// startup path on Android.
  AgentWebviewService _webview() {
    final service = AgentWebviewService.ensure();
    // The WebView service does not depend on the io-only AppsService itself;
    // the agent supplies the `app:<name>` resolver when it is first needed.
    service.appPathResolver ??= (name) async {
      final apps = AppsService.ensure();
      if (apps.apps.isEmpty) await apps.load();
      return apps.entryPath(name);
    };
    return service;
  }

  @override
  void onClose() {
    _stopRequested = true;
    _answer?.cancel();
    _generationSerial++;
    _denyPendingCommand();
    resetSandbox();
    unawaited(stopShell());
    super.onClose();
  }

  // ── Mode: Shell vs. Agent vs. Web ───────────────────────────────────────

  final modeIndex = 0.obs; // 0 = Shell, 1 = Agent, 2 = Web

  /// The Web segment mounts a live platform WebView; it is only built once
  /// the user actually opens it (and stays mounted afterwards).
  final webShown = false.obs;

  void setMode(int index) {
    if (index < 0 || index > 2) return;
    if (index == 2) webShown.value = true;
    if (index == modeIndex.value) return;
    modeIndex.value = index;
  }

  // ── Shell lifecycle (shared with the shell pane) ─────────────────────────

  void setShellOutputHandler(void Function(String data)? handler) {
    _shellOutputHandler = handler;
  }

  void startShell() {
    final previous = _shell;
    if (previous != null) unawaited(previous.stop());
    shellExited.value = false;
    _shell = UnkernelShell(
      onOutput: (data) => _shellOutputHandler?.call(data),
      onStatus: (status) => shellStatus.value = status,
      onExit: (code) {
        shellExited.value = true;
        shellExitCode.value = code ?? -1;
        shellStatus.value = code == null ? 'Failed' : 'Stopped';
      },
    );
    _shell!.resize(_shellCols, _shellRows);
    unawaited(_shell!.start());
  }

  void writeShell(String data) => _shell?.write(data);

  void resizeShell(int cols, int rows) {
    _shellCols = cols;
    _shellRows = rows;
    _shell?.resize(cols, rows);
  }

  Future<void> stopShell() async {
    final shell = _shell;
    _shell = null;
    if (shell != null) await shell.stop();
  }

  Future<void> restartShell() async {
    await stopShell();
    startShell();
  }

  // ── Agent loop ──────────────────────────────────────────────────────────

  /// Sends a user turn to the agent and runs the reply -> step -> observe
  /// loop until the agent answers without a WEB:, APP: or CMD: line.
  Future<void> send(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty || isRunning.value) return;
    await _runAgent(trimmed);
  }

  /// Stops the running agent generation (and the loop after the current one).
  void stop() {
    if (!isRunning.value) return;
    _stopRequested = true;
    _answer?.cancel();
    _generationSerial++;
    _denyPendingCommand();
    final step = _runningStep;
    _runningStep = null;
    if (step != null) {
      resetSandbox();
      _shell?.cancelCommand();
      messages.add(ChatMessage(
        id: _uuid.v4(),
        chatId: '',
        role: 'assistant',
        content: step,
        isCommand: true,
        cmdOutput: 'Stopped by the user.',
      ));
    }
    final partial = streamingResponse.value.trim();
    // While a step runs, the streamed text is just that step.
    if (partial.isNotEmpty && step == null) {
      messages.add(ChatMessage(
        id: _uuid.v4(),
        chatId: '',
        role: 'assistant',
        content: partial,
      ));
    }
    streamingResponse.value = '';
    isRunning.value = false;
    _save();
  }

  /// Dragging the message list up while streaming pauses auto-follow.
  void pauseStreamingFollow() {
    if (isRunning.value) _followStreaming = false;
  }

  void resumeStreamingFollowIfNearBottom() {
    if (!scrollController.hasClients) return;
    final distance = scrollController.position.maxScrollExtent -
        scrollController.position.pixels;
    if (distance <= 48) _followStreaming = true;
  }

  Future<void> _runAgent(String input) async {
    final generationId = ++_generationSerial;
    _stopRequested = false;
    isRunning.value = true;
    _followStreaming = true;
    streamingResponse.value = '';
    _scrollToBottom(force: true);

    var executedSteps = 0;
    var committedAssistant = false;

    try {
      final execution = ExecutionService.ensure();
      execution.setCommandRunner(_runShellCommand);
      final history = _history();
      // Commit the user's turn before any asynchronous WebView work. On
      // Android, opening a URL can take a while while the native WebView
      // starts; the Agent tab should still show what it is working on.
      messages.add(ChatMessage(
        id: _uuid.v4(),
        chatId: '',
        role: 'user',
        content: input,
      ));
      _save();
      _scrollAfterBuild();

      // Text-only turns must not initialize a platform WebView. On Android
      // that platform view can take time to start and is unrelated to chat.
      // A URL in the prompt is still opened before the first model turn.
      final urlContext = ExecutionService.extractUrls(input).isEmpty
          ? ''
          : await _openPromptUrls(input, _webview());
      final userTurn = urlContext.isEmpty ? input : '$input\n\n$urlContext';

      if (generationId != _generationSerial) return;

      final goal = {'role': 'user', 'content': userTurn};
      final steps = <Map<String, String>>[];

      while (true) {
        if (_stopRequested || generationId != _generationSerial) break;
        if (executedSteps >= maxAgentSteps) {
          messages.add(ChatMessage(
            id: _uuid.v4(),
            chatId: '',
            role: 'assistant',
            content: '⚠️ Stopped after $maxAgentSteps steps. Send "continue" '
                'to go on.',
          ));
          break;
        }

        final reply = await _askAgent(
            generationId, fitTurns(history, goal, steps, _historyBudget));
        // Neither the next step nor the model needs the reasoning again.
        final answer = splitThoughtTags(reply).answer.trim();

        if (_stopRequested || generationId != _generationSerial) break;

        final step = await _executeReplyStep(execution, answer);
        if (generationId != _generationSerial) break;
        _runningStep = null;
        if (step == null) {
          // Final answer — no executable step in it.
          messages.add(ChatMessage(
            id: _uuid.v4(),
            chatId: '',
            role: 'assistant',
            content: reply.trim().isEmpty
                ? '❌ The model returned an empty answer.'
                : reply,
          ));
          committedAssistant = true;
          break;
        }

        final output = ExecutionService.truncateOutput(step.output);
        steps.add({'role': 'assistant', 'content': answer});
        steps.add({
          'role': 'user',
          'content':
              'The step "${step.label}" finished with this output:\n$output',
        });

        messages.add(ChatMessage(
          id: _uuid.v4(),
          chatId: '',
          role: 'assistant',
          content: step.label,
          isCommand: true,
          cmdOutput: output,
        ));
        _save();
        _scrollAfterBuild();
        committedAssistant = true;
        executedSteps++;
        // The step reply is committed as a message; the next generation
        // starts its own stream.
        streamingResponse.value = '';
      }
    } catch (e) {
      if (generationId == _generationSerial) {
        messages.add(ChatMessage(
          id: _uuid.v4(),
          chatId: '',
          role: 'assistant',
          content: _formatAgentError(e),
        ));
      }
    } finally {
      if (generationId == _generationSerial) {
        isRunning.value = false;
        final partial = streamingResponse.value.trim();
        if (partial.isNotEmpty && !committedAssistant) {
          messages.add(ChatMessage(
            id: _uuid.v4(),
            chatId: '',
            role: 'assistant',
            content: partial,
          ));
        }
        streamingResponse.value = '';
        _runningStep = null;
        _save();
        _scrollAfterBuild();
      }
    }
  }

  /// The conversation so far as model turns. Errors are only for the user.
  List<Map<String, String>> _history() {
    final turns = <Map<String, String>>[];
    for (final message in messages) {
      final isUser = message.role == 'user';
      if (!isUser &&
          !message.isCommand &&
          RegExp(r'^\s*(ERROR:|❌|⚠️)').hasMatch(message.content)) {
        continue;
      }
      final text = (isUser
              ? message.content
              : splitThoughtTags(message.content).answer)
          .trim();
      if (text.isEmpty) continue;
      final isShell =
          message.isCommand && !RegExp(r'^(WEB|APP):').hasMatch(text);
      turns.add({
        'role': isUser ? 'user' : 'assistant',
        'content': isShell ? 'CMD: $text' : text,
      });
      if (message.isCommand) {
        final output =
            ExecutionService.truncateOutput(message.cmdOutput ?? '', max: 500);
        turns.add({
          'role': 'user',
          'content': 'The step "$text" finished with this output:\n$output',
        });
      }
    }
    return turns;
  }

  /// The engines keep at most 16 turns; cutting here keeps the goal in.
  static const _maxTurns = 15;

  /// Fits history, goal and steps into [budget] characters. The oldest turns
  /// go first; the goal and the latest step always stay.
  @visibleForTesting
  static List<Map<String, String>> fitTurns(
    List<Map<String, String>> history,
    Map<String, String> goal,
    List<Map<String, String>> steps,
    int budget,
  ) {
    int size(Iterable<Map<String, String>> turns) =>
        turns.fold(0, (sum, turn) => sum + turn['content']!.length);
    final work = [
      for (final turn in steps)
        {
          ...turn,
          'content': ExecutionService.truncateOutput(turn['content']!,
              max: math.max(400, budget ~/ 2)),
        }
    ];
    var used = size([goal, ...work]);
    while (work.length > 2 && (used > budget || work.length + 1 > _maxTurns)) {
      used -= size(work.take(2));
      work.removeRange(0, 2);
    }
    final kept = <Map<String, String>>[];
    for (final turn in history.reversed) {
      used += turn['content']!.length;
      if (used > budget || kept.length + work.length + 2 > _maxTurns) break;
      kept.insert(0, turn);
    }
    // Chat templates want user and assistant to alternate, user first.
    final result = <Map<String, String>>[];
    for (final turn in [...kept, goal, ...work]) {
      if (result.isEmpty && turn['role'] != 'user') continue;
      if (result.isNotEmpty && result.last['role'] == turn['role']) {
        result.last = {
          'role': turn['role']!,
          'content': '${result.last['content']}\n\n${turn['content']}',
        };
      } else {
        result.add(turn);
      }
    }
    return result;
  }

  int get _contextTokens {
    final settings = Get.find<SettingsController>();
    switch (settings.inferenceMode.value) {
      case 'local':
        final loaded = Get.find<InferenceService>().contextTokensTotal.value;
        return loaded > 0 ? loaded : settings.contextSize.value;
      case 'tarkh':
        // The engine inside the app runs with 4096, a server by default 2048.
        return TarkhEngine.localServerUrl.value.isEmpty ? 2048 : 4096;
      case 'system':
        return 4096;
      default:
        return 32768;
    }
  }

  /// Characters left for the conversation, at about 3 per token.
  int get _historyBudget {
    final context = _contextTokens;
    final reply = math.min(
        Get.find<SettingsController>().maxTokens.value, context ~/ 4);
    return math.max(
        1200, (context - reply) * 3 - agentSystemPrompt.length);
  }

  /// Opens the first URL of [input] in the WebView (a no-op without a URL)
  /// and returns the context block appended to the model's user turn.
  Future<String> _openPromptUrls(
      String input, AgentWebviewService webview) async {
    final urls = ExecutionService.extractUrls(input);
    if (urls.isEmpty) return '';
    String result;
    try {
      result = await webview.open(urls.first);
    } catch (e) {
      result = 'Could not open ${urls.first}: $e';
    }
    final buffer = StringBuffer()
      ..writeln('[WebView context] The message contains '
          '${urls.length == 1 ? 'a URL' : '${urls.length} URLs'}: '
          '${urls.join(', ')}.')
      ..writeln(result);
    if (webview.isSupported.value) {
      final current = webview.currentUrl.value;
      buffer.writeln('Current URL in the WebView: '
          '${current.isEmpty ? urls.first : current}');
    }
    if (input.toLowerCase().contains('unkernel')) {
      buffer.writeln('The user mentioned "unkernel" together with a URL: the '
          'URL is opened in the WebView, not downloaded into the shell.');
    }
    return buffer.toString().trim();
  }

  /// Runs one parsed step from [reply]. Returns null when the reply is a
  /// final answer (no WEB:, APP: or CMD: step).
  Future<_AgentStepResult?> _executeReplyStep(
      ExecutionService execution, String reply) async {
    final web = execution.extractWebDirective(reply);
    if (web != null) {
      final label = web.argument.isEmpty
          ? 'WEB: ${web.action}'
          : 'WEB: ${web.action} ${_shorten(web.argument)}';
      _runningStep = label;
      return _AgentStepResult(
        label: label,
        output: await _executeWebStep(web.action, web.argument),
      );
    }

    final appName = execution.extractAppSave(reply);
    if (appName != null) {
      final html = execution.extractHtmlBlock(reply);
      if (html == null) {
        return _AgentStepResult(
          label: 'APP: save $appName',
          output: 'No fenced html block was found. Reply with '
              '"APP: save $appName" and ONE ```html block containing the '
              'complete app.',
        );
      }
      final error = await AppsService.ensure().save(appName, html);
      return _AgentStepResult(
        label: 'APP: save $appName',
        output: error ??
            'Saved app "$appName" (${html.length} chars). Use '
                '"WEB: open app:$appName" to preview it.',
      );
    }

    final command = execution.extractCommand(reply);
    if (command != null) {
      _runningStep = command;
      return _AgentStepResult(
        label: command,
        output: await _executeAgentCommand(command),
      );
    }

    return null;
  }

  Future<String> _executeWebStep(String action, String argument) async {
    final webview = _webview();
    switch (action) {
      case 'open':
        if (argument.isEmpty) {
          return 'WEB: open needs a URL, a file path or app:<name>.';
        }
        return webview.open(argument);
      case 'js':
        if (argument.isEmpty) return 'WEB: js needs JavaScript code.';
        return webview.eval(argument);
      case 'console':
        return webview.readConsole();
      case 'text':
        return webview.readPageText();
      default:
        return 'Unknown WEB action "$action". Use "WEB: open <url>", '
            '"WEB: js <code>", "WEB: console" or "WEB: text".';
    }
  }

  String _shorten(String value, {int max = 120}) {
    final firstLine = value.split('\n').first.trim();
    if (firstLine.length <= max) return firstLine;
    return '${firstLine.substring(0, max)}…';
  }

  /// The final user turn includes the previous tool result on later steps.
  Future<String> askTarkh(
    List<Map<String, String>> conversation, {
    required int maxTokens,
    required void Function(String) onToken,
    GenerationHandle? handle,
  }) {
    if (conversation.isEmpty || conversation.last['role'] != 'user') {
      throw StateError('Missing agent input.');
    }
    return TarkhEngine.shared.chat(
      prompt: conversation.last['content']!,
      systemPrompt: agentSystemPrompt,
      history: conversation.sublist(0, conversation.length - 1),
      maxTokens: maxTokens,
      temperature: 0,
      onToken: onToken,
      handle: handle,
    );
  }

  Future<String> _askAgent(
      int generationId, List<Map<String, String>> conversation) async {
    final settings = Get.find<SettingsController>();
    final inference = Get.find<InferenceService>();
    // Leave the reply only what the prompt has not used up.
    final promptChars = conversation.fold(agentSystemPrompt.length,
        (sum, turn) => sum + turn['content']!.length);
    final maxTokens = math.min(settings.maxTokens.value,
        math.max(256, _contextTokens - promptChars ~/ 3));
    final stopSequences = settings.stopSequences.toList();

    final handle = _answer = GenerationHandle();
    String reply;
    if (settings.inferenceMode.value == 'tarkh') {
      return askTarkh(
        conversation,
        maxTokens: maxTokens,
        handle: handle,
        onToken: (token) {
          if (generationId != _generationSerial || _stopRequested) return;
          streamingResponse.value += token;
          _scrollToBottom();
        },
      );
    } else if (settings.inferenceMode.value == 'local') {
      // Native tool calling when the loaded bridge supports it; falls back
      // to plain text generation (no faking) when it doesn't.
      reply = await inference.generateWithTools(
        prompt: conversation.last['content']!,
        systemPrompt: agentSystemPrompt,
        conversationHistory: conversation,
        source: 'agent',
        conversationId: _conversationId,
        maxTokens: maxTokens,
        handle: handle,
        stopSequences: stopSequences,
        onToken: (token) {
          if (generationId != _generationSerial || _stopRequested) return;
          streamingResponse.value += token;
          _scrollToBottom();
        },
      );
    } else if (settings.inferenceMode.value == 'system') {
      final systemAi = Get.find<SystemAiService>();
      reply = await systemAi.generate(
        prompt: conversation.last['content']!,
        systemPrompt: agentSystemPrompt,
        conversationHistory: conversation.sublist(0, conversation.length - 1),
        maxTokens: maxTokens,
        handle: handle,
        onToken: (token) {
          if (generationId != _generationSerial || _stopRequested) return;
          streamingResponse.value += token;
          _scrollToBottom();
        },
      );
    } else if (settings.inferenceMode.value == 'cloud') {
      final cloud = Get.find<CloudService>();
      reply = await cloud.sendMessage(
        messages: [
          {'role': 'system', 'content': agentSystemPrompt},
          ...conversation,
        ],
        maxTokens: maxTokens,
        handle: handle,
        onToken: (token) {
          if (generationId != _generationSerial || _stopRequested) return;
          streamingResponse.value += token;
          _scrollToBottom();
        },
      );
    } else {
      throw StateError('Use the Chat tab for the selected model.');
    }
    return reply;
  }

  /// Programs that print file contents. With a cloud model that text leaves
  /// the device, and /host is the user's home.
  static final RegExp _readsFiles = RegExp(r'^(cat|head|tail|grep)\b');

  Future<String> _executeAgentCommand(String command) async {
    if (!UnkernelShell.isSupported) return 'This device has no shell.';
    if (backend.value == AgentBackend.alpine && _shell == null) return 'Shell is not running.';
    final cloud =
        Get.find<SettingsController>().inferenceMode.value == 'cloud';
    var approved = false;
    if (!ExecutionService.isReadOnlyCommand(command) ||
        (cloud && _readsFiles.hasMatch(command))) {
      final request = AgentCommandRequest(command);
      // The streamed text would repeat the command above the question.
      streamingResponse.value = '';
      commandRequest.value = request;
      _scrollAfterBuild();
      approved = await request._answer.future;
      if (!approved) return 'The user did not allow this command.';
    }
    return ExecutionService.ensure()
        .executeCommand(command, approved: approved);
  }

  Future<String> _runShellCommand(String command) async {
    if (backend.value != AgentBackend.alpine) {
      return (_sandbox ??= AgentSandbox(backend.value)).run(command);
    }
    final shell = _shell;
    if (shell == null) return 'Shell is not running.';
    return shell.execute(command);
  }

  String _formatAgentError(Object error) {
    final raw = error.toString().trim();
    if (raw.isEmpty) return '❌ Agent error\n\nAn unexpected error occurred.';

    // Dart exceptions commonly stringify as "Exception: message". Separate
    // that prefix so the user sees the useful detail first and can still
    // identify more specific failures such as SocketException or FormatException.
    final match =
        RegExp(r'^([A-Za-z_$][\w$]*):\s*(.*)$', dotAll: true).firstMatch(raw);
    final type = match?.group(1);
    final detail = (match?.group(2) ?? raw).trim();
    final heading = type == null || type == 'Exception'
        ? '❌ Agent error'
        : '❌ Agent error · $type';

    return detail.isEmpty ? heading : '$heading\n\n$detail';
  }

  // ── Helpers ─────────────────────────────────────────────────────────────

  /// New messages only have a height after the next frame.
  void _scrollAfterBuild() => WidgetsBinding.instance
      .addPostFrameCallback((_) => _scrollToBottom());

  void _scrollToBottom({bool force = false}) {
    if (!scrollController.hasClients) return;
    if (!force && !_followStreaming) return;
    final position = scrollController.position;
    final target = position.maxScrollExtent;
    if ((target - position.pixels).abs() < 8) return;
    scrollController.jumpTo(target);
  }
}

class _AgentStepResult {
  final String label;
  final String output;

  const _AgentStepResult({required this.label, required this.output});
}
