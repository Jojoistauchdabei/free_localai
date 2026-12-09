import 'package:get/get.dart';

/// Parses LLM output for CMD: tags and executes commands.
class ExecutionService extends GetxService {
  Future<String> Function(String command)? _commandRunner;

  /// Registers the executor used for CMD: steps — e.g. the unkernel shell
  /// that turns the agent's command into a real terminal session.
  void setCommandRunner(Future<String> Function(String command)? runner) {
    _commandRunner = runner;
  }

  /// Parse raw LLM output. Returns a result map:
  /// { 'type': 'cmd'|'msg', 'display': String, 'cmdResult': String? }
  Future<Map<String, String>> processOutput(String rawOutput) async {
    final command = extractCommand(rawOutput);

    if (command != null) {
      final result = await executeCommand(command);
      return {
        'type': 'cmd',
        'display': '⚡ Executed: `$command`',
        'cmdResult': result,
      };
    }

    // Otherwise treat as MSG:
    String display = rawOutput.trim();
    if (display.startsWith('MSG:')) {
      display = display.substring(4).trim();
    }

    return {
      'type': 'msg',
      'display': display,
    };
  }

  /// Returns the validated command when the reply starts with `CMD: `, else
  /// null (plain answers / MSG: style replies carry no executable step).
  String? extractCommand(String rawOutput) {
    final trimmed = rawOutput.trim();
    if (trimmed.isEmpty) return null;

    // Extract ONLY the first line for CMD: detection.
    // The model must output CMD: as the very first thing on the first line.
    final firstLine = trimmed.split('\n').first.trim();

    // Strict match: first line must be EXACTLY "CMD: <command>" with nothing else
    final cmdMatch = RegExp(r'^CMD:\s*(.+)$').firstMatch(firstLine);
    if (cmdMatch == null) return null;

    final command = cmdMatch.group(1)!.trim();
    if (command.isEmpty) return null;
    if (!_isValidCommand(command)) return null;

    return command;
  }

  /// Validate that a command looks like a real shell command,
  /// not hallucinated garbage from the model.
  bool _isValidCommand(String cmd) {
    if (cmd.isEmpty) return false;
    // Must not contain markdown, code blocks, or multiple lines
    if (cmd.contains('```') || cmd.contains('"""')) return false;
    // Must start with a known command prefix or look like a shell command
    final validPrefixes = [
      'am ',
      'pm ',
      'svc ',
      'cmd ',
      'input ',
      'settings ',
      'monkey ',
      'screencap ',
      'dumpsys ',
      'getprop ',
      'setprop ',
      'wm ',
      'content ',
      'bmgr ',
      'appops ',
      'service ',
      'kill ',
      'ps ',
      'ls ',
      'cat ',
      'echo ',
      'rm ',
      'cp ',
      'mv ',
      'chmod ',
      'chown ',
      'mkdir ',
      'touch ',
      'grep ',
      'find ',
      'reboot',
      'logcat',
      'top',
      'df ',
      'mount ',
    ];
    final lower = cmd.toLowerCase();
    return validPrefixes.any((p) => lower.startsWith(p));
  }

  /// Directly execute a command string (for task steps / the agent loop).
  /// Uses the registered runner; without one execution is unavailable.
  Future<String> executeCommand(String command) async {
    final runner = _commandRunner;
    if (runner == null) {
      return 'Command execution is not available. Command: $command';
    }
    try {
      return await runner(command);
    } catch (e) {
      return 'Command failed: $e';
    }
  }
}
