import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:uuid/uuid.dart';

import '../controllers/settings_controller.dart';
import '../models/chat_message.dart';
import '../services/cloud_service.dart';
import '../services/system_ai_service.dart';
import '../services/execution_service.dart';
import '../services/inference_service.dart';
import '../services/unkernel_shell.dart';

/// Drives the in-app agent: a conversation with the local / cloud model that
/// may spawn shell commands via the `CMD:` protocol and feed the results back
/// until the agent answers without one.
class AgentController extends GetxController {
  final _uuid = const Uuid();

  /// The agent persona handed to local and cloud models alike.
  final String agentSystemPrompt =
      '''You are the agent of PrivateLM, an autonomous assistant that operates a local Linux machine through a shell.

You help the user reach a goal by running shell commands in a small Linux sandbox (Alpine Linux). You cannot browse or run anything outside the shell.

Rules:
- Work towards the user's goal step by step. Prefer small, safe, reversible commands.
- To run a command, your reply must start with a line of the exact form "CMD: <command>".
- One command per reply. No prose before the CMD: line.
- After a command finishes you see its output and decide the next step or give the final answer.
- When the goal is reached, reply with a normal answer without any CMD: line.''';

  // ── Agent conversation ──────────────────────────────────────────────────

  final messages = <ChatMessage>[].obs;
  final streamingResponse = ''.obs;
  final isRunning = false.obs;

  final inputText = ''.obs;
  final textController = TextEditingController();
  final inputFocus = FocusNode();
  final scrollController = ScrollController();

  /// How many command round-trips the agent may perform per goal before it
  /// has to answer with a final reply.
  static const int maxAgentSteps = 12;

  /// The agent runs inside the unkernel shell (Alpine via PTY).
  final shellStatus = 'Booting'.obs;
  final shellExited = false.obs;
  final shellExitCode = 0.obs;

  UnkernelShell? _shell;
  void Function(String)? _shellOutputHandler;

  // Generation bookkeeping — same pattern as ChatController.
  int _generationSerial = 0;
  bool _stopRequested = false;
  bool _followStreaming = true;

  @override
  void onClose() {
    _stopRequested = true;
    _generationSerial++;
    unawaited(Get.find<InferenceService>().stopGeneration());
    if (Get.isRegistered<SystemAiService>()) {
      unawaited(Get.find<SystemAiService>().cancel());
    }
    super.onClose();
  }

  // ── Mode: Shell vs. Agent ───────────────────────────────────────────────

  final modeIndex = 0.obs; // 0 = Shell, 1 = Agent

  void setMode(int index) {
    if (index < 0 || index > 1) return;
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
    _shell = UnkernelShell(
      onOutput: (data) => _shellOutputHandler?.call(data),
      onStatus: (status) => shellStatus.value = status,
      onExit: (code) {
        shellExited.value = true;
        shellExitCode.value = code ?? -1;
        shellStatus.value = code == null ? 'Failed' : 'Stopped';
      },
    );
    unawaited(_shell!.start());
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

  /// Sends a user turn to the agent and runs the reply -> command -> observe
  /// loop until the agent answers without a CMD:.
  Future<void> send(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty || isRunning.value) return;
    await _runAgent(trimmed);
  }

  /// Stops the running agent generation (and the loop after the current one).
  void stop() {
    if (!isRunning.value) return;
    _stopRequested = true;
    _generationSerial++;
    unawaited(Get.find<InferenceService>().stopGeneration());
    if (Get.isRegistered<SystemAiService>()) {
      unawaited(Get.find<SystemAiService>().cancel());
    }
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

    final execution = Get.find<ExecutionService>();
    execution.setCommandRunner(_runShellCommand);
    final turns = <Map<String, String>>[
      {'role': 'system', 'content': agentSystemPrompt},
      {'role': 'user', 'content': input},
    ];

    messages.add(ChatMessage(
      id: _uuid.v4(),
      chatId: '',
      role: 'user',
      content: input,
    ));

    var executedSteps = 0;
    var committedAssistant = false;

    try {
      while (true) {
        if (_stopRequested || generationId != _generationSerial) break;
        if (executedSteps >= maxAgentSteps) break;

        final reply = await _askAgent(generationId, turns);
        turns.add({'role': 'assistant', 'content': reply});

        if (_stopRequested || generationId != _generationSerial) break;

        final command = execution.extractCommand(reply);
        if (command == null) {
          // Final answer — no executable step in it.
          messages.add(ChatMessage(
            id: _uuid.v4(),
            chatId: '',
            role: 'assistant',
            content: reply,
          ));
          committedAssistant = true;
          break;
        }

        final output = await _executeAgentCommand(command);
        turns.add({
          'role': 'user',
          'content':
              'The command "$command" finished with this output:\n$output',
        });

        messages.add(ChatMessage(
          id: _uuid.v4(),
          chatId: '',
          role: 'assistant',
          content: command,
          isCommand: true,
          cmdOutput: output,
        ));
        committedAssistant = true;
        executedSteps++;
      }
    } catch (e) {
      if (generationId == _generationSerial) {
        messages.add(ChatMessage(
          id: _uuid.v4(),
          chatId: '',
          role: 'assistant',
          content: '❌ Agent error: $e',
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
      }
    }
  }

  Future<String> _askAgent(
      int generationId, List<Map<String, String>> turns) async {
    final settings = Get.find<SettingsController>();
    final inference = Get.find<InferenceService>();
    final maxTokens = settings.maxTokens.value;
    final stopSequences = settings.stopSequences.toList();

    final conversation = turns
        .where((m) => m['role'] != 'system')
        .map(
            (m) => {'role': m['role'] ?? 'user', 'content': m['content'] ?? ''})
        .toList();
    final lastUser = turns.lastWhere((m) => m['role'] == 'user');

    String reply;
    if (settings.inferenceMode.value == 'local') {
      reply = await inference.generate(
        prompt: lastUser['content'] ?? '',
        systemPrompt: agentSystemPrompt,
        conversationHistory: conversation,
        source: 'agent',
        maxTokens: maxTokens,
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
        prompt: lastUser['content'] ?? '',
        systemPrompt: agentSystemPrompt,
        conversationHistory: conversation,
        maxTokens: maxTokens,
        onToken: (token) {
          if (generationId != _generationSerial || _stopRequested) return;
          streamingResponse.value += token;
          _scrollToBottom();
        },
      );
    } else {
      final cloud = Get.find<CloudService>();
      reply = await cloud.sendMessage(
        messages: [
          {'role': 'system', 'content': agentSystemPrompt},
          ...conversation,
        ],
        maxTokens: maxTokens,
        onToken: (token) {
          if (generationId != _generationSerial || _stopRequested) return;
          streamingResponse.value += token;
          _scrollToBottom();
        },
      );
    }
    return reply;
  }

  Future<String> _executeAgentCommand(String command) async {
    final execution = Get.find<ExecutionService>();
    return execution.executeCommand(command);
  }

  Future<String> _runShellCommand(String command) async {
    final shell = _shell;
    if (shell == null) return 'Shell is not running.';
    return shell.execute(command);
  }

  // ── Helpers ─────────────────────────────────────────────────────────────

  void _scrollToBottom({bool force = false}) {
    if (!scrollController.hasClients) return;
    if (!force && isRunning.value && !_followStreaming) return;
    final position = scrollController.position;
    final target = position.maxScrollExtent;
    if ((target - position.pixels).abs() < 8) return;
    scrollController.jumpTo(target);
  }
}
