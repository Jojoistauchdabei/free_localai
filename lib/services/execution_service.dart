import 'package:get/get.dart';

import '../core/constants.dart';

/// Parses LLM output for CMD: tags and executes commands.
class ExecutionService extends GetxService {
  Future<String> Function(String command)? _commandRunner;

  static ExecutionService ensure() => Get.isRegistered<ExecutionService>()
      ? Get.find<ExecutionService>()
      : Get.put(ExecutionService());

  /// Registers the executor used for CMD: steps — e.g. the unkernel shell
  /// that turns the agent's command into a real terminal session.
  void setCommandRunner(Future<String> Function(String command)? runner) {
    _commandRunner = runner;
  }

  /// Returns the command when the reply starts with `CMD: `, else null (plain
  /// answers / MSG: style replies carry no executable step). Finding a command
  /// does not permit it: see [isReadOnlyCommand].
  String? extractCommand(String rawOutput) {
    final trimmed = rawOutput.trim();
    if (trimmed.isEmpty) return null;

    // Extract ONLY the first line for CMD: detection.
    // The model must output CMD: as the very first thing on the first line.
    final firstLine = trimmed.split('\n').first.trim();

    // Strict match: first line must be EXACTLY "CMD: <command>" with nothing else
    final cmdMatch = RegExp(r'^CMD:\s*(.+)$').firstMatch(firstLine);
    if (cmdMatch == null) return null;

    var command = cmdMatch.group(1)!.trim();
    final fenced = RegExp(r'^`([^`]+)`$').firstMatch(command);
    if (fenced != null) command = fenced.group(1)!.trim();
    if (command.isEmpty) return null;
    if (!_isValidCommand(command)) return null;

    return command;
  }

  /// Parses a `WEB:` step from the first line of a reply.
  ///
  /// Returns the action (`open`, `js`, `console`, `text`, …) and its
  /// argument. For `js` everything after the prefix is kept, so multi-line
  /// JavaScript survives; `open` keeps the whole argument (app names may
  /// contain spaces) and the other actions only need their first token.
  ({String action, String argument})? extractWebDirective(String rawOutput) {
    final trimmed = rawOutput.trim();
    if (trimmed.isEmpty) return null;

    final firstLine = trimmed.split('\n').first.trim();
    final match =
        RegExp(r'^WEB:\s*(\S+)(?:\s+([\s\S]*))?$').firstMatch(firstLine);
    if (match == null) return null;

    final action = match.group(1)!.toLowerCase();
    var argument = (match.group(2) ?? '').trim();
    if (action == 'js') {
      final prefix =
          RegExp(r'^WEB:\s*js\b', caseSensitive: false).firstMatch(trimmed);
      if (prefix != null) {
        argument = _extractJsCode(trimmed.substring(prefix.end).trim());
      }
    } else if (action == 'open') {
      // Keep the whole argument: app names may contain spaces
      // ("WEB: open app:My App"); URLs never do.
      argument = _stripWrappingQuotes(argument);
    } else {
      argument = argument.split(RegExp(r'\s+')).firstWhere(
            (part) => part.isNotEmpty,
            orElse: () => '',
          );
    }
    return (action: action, argument: argument);
  }

  /// App name from a first line `APP: save <name>`, else null.
  String? extractAppSave(String rawOutput) {
    final trimmed = rawOutput.trim();
    if (trimmed.isEmpty) return null;
    final firstLine = trimmed.split('\n').first.trim();
    final match = RegExp(r'^APP:\s*save\s+(.+)$', caseSensitive: false)
        .firstMatch(firstLine);
    final name = _stripWrappingQuotes(match?.group(1)?.trim() ?? '');
    return name.isEmpty ? null : name;
  }

  /// First fenced code block in a reply, preferring an `html`-tagged one.
  /// Used for `APP: save <name>` followed by the app's HTML document.
  String? extractHtmlBlock(String rawOutput) {
    final htmlFence =
        RegExp(r'```html[ \t]*\r?\n?([\s\S]*?)```', caseSensitive: false)
            .firstMatch(rawOutput);
    final match = htmlFence ??
        RegExp(r'```[ \t]*\r?\n([\s\S]*?)```').firstMatch(rawOutput);
    final code = match?.group(1)?.trim() ?? '';
    return code.isEmpty ? null : code;
  }

  static String _stripWrappingQuotes(String value) {
    if (value.length < 2) return value;
    const pairs = {'"': '"', "'": "'", '`': '`', '<': '>'};
    final first = value[0];
    final closer = pairs[first];
    if (closer != null && value.endsWith(closer)) {
      return value.substring(1, value.length - 1).trim();
    }
    return value;
  }

  /// Models often wrap JS in a markdown fence even after `WEB: js`. A fenced
  /// block contributes exactly its body; an unfenced answer stops at the
  /// first blank line or the next directive, so trailing prose is never
  /// executed as code.
  static String _extractJsCode(String code) {
    final trimmed = code.trim();
    final fenced = RegExp(r'^```[^\r\n]*\r?\n([\s\S]*?)(?:\r?\n[ \t]*```|$)')
        .firstMatch(trimmed);
    if (fenced != null) {
      var body = fenced.group(1)!.trim();
      if (body.endsWith('```')) {
        body = body.substring(0, body.length - 3).trim();
      }
      return body;
    }
    // One-line fence: ```code```
    final inline = RegExp(r'^```([\s\S]*?)```$').firstMatch(trimmed);
    if (inline != null) return inline.group(1)!.trim();
    final body = <String>[];
    for (final line in trimmed.split('\n')) {
      final text = line.trim();
      if (text.isEmpty) break;
      if (_directivePattern.hasMatch(text)) break;
      body.add(line);
    }
    return body.join('\n').trim();
  }

  static final RegExp _directivePattern =
      RegExp(r'^(CMD|WEB|APP|MSG):', caseSensitive: false);

  static final RegExp _urlPattern = RegExp(r'https?://[^\s<>"\)\]]+');

  /// Every unique http(s) URL mentioned in [text], in order of appearance.
  /// Trailing sentence punctuation is stripped.
  static List<String> extractUrls(String text) {
    final urls = <String>[];
    for (final match in _urlPattern.allMatches(text)) {
      var url = match.group(0)!.trim();
      url = url.replaceFirst(RegExp(r'[.,;:!?]+$'), '');
      if (url.isNotEmpty && !urls.contains(url)) urls.add(url);
    }
    return urls;
  }

  /// Caps a tool output so a huge page or command log cannot swallow the
  /// conversation context. The cut is marked explicitly for the model.
  static String truncateOutput(
    String output, {
    int max = AppConstants.agentMaxToolOutputChars,
  }) {
    if (output.length <= max) return output;
    var cut = max;
    // Never split a UTF-16 surrogate pair (emoji, rare CJK): back off one
    // code unit so the text stays valid.
    if (cut > 0 && _isHighSurrogate(output.codeUnitAt(cut - 1))) cut--;
    final omitted = output.length - cut;
    return '${output.substring(0, cut)}\n\n'
        '[... output truncated: $omitted more characters ...]';
  }

  static bool _isHighSurrogate(int codeUnit) =>
      codeUnit >= 0xD800 && codeUnit <= 0xDBFF;

  /// Characters the user cannot see, or that act on the terminal itself. A
  /// command with one of them could look different from what it does.
  static final RegExp _hidden = RegExp(
      '[\\u0000-\\u001F\\u007F-\\u00A0\\u00AD\\u061C\\u180E\\u2000-\\u200F'
      '\\u2028-\\u202F\\u205F-\\u206F\\u3000\\uFE00-\\uFE0F\\uFEFF]');

  bool _isValidCommand(String cmd) =>
      !cmd.contains('```') && !cmd.contains('"""') && !_hidden.hasMatch(cmd);

  static const _readOnly = {
    'ls', 'pwd', 'cat', 'head', 'tail', 'uname', 'df', 'du', 'ps', 'find', //
    'grep', 'wc', 'echo', 'date', 'whoami',
  };

  /// Whether [command] only reads and may run without asking the user: one
  /// known program, no chaining, redirection or substitution.
  static bool isReadOnlyCommand(String command) {
    if (_hidden.hasMatch(command) ||
        RegExp(r'[;&|<>`$(){}\\]').hasMatch(command)) {
      return false;
    }
    final words = command.trim().split(RegExp(r' +'));
    if (!_readOnly.contains(words.first)) return false;
    // Quotes could hide an option from the checks below.
    final args = [
      for (final word in words.skip(1)) word.replaceAll(RegExp('[\'"]'), '')
    ];
    switch (words.first) {
      case 'find':
        // An unquoted pattern may expand to a file named like an option.
        return !RegExp(r'[*?\[]').hasMatch(command) &&
            !args.any((a) => RegExp(r'^-(exec|ok|delete|fprint|fls)')
                .hasMatch(a));
      case 'date':
        // Every other argument can set the clock.
        return command == 'date' ||
            RegExp(r'^date( -u)?( \+[%A-Za-z0-9:_./-]+)?$').hasMatch(command);
    }
    return true;
  }

  /// Directly execute a command string (for the agent loop).
  /// Uses the registered runner; without one execution is unavailable.
  /// Anything but a read-only command needs [approved] from the user.
  Future<String> executeCommand(String command, {bool approved = false}) async {
    if (!approved && !isReadOnlyCommand(command)) {
      return 'The user has to allow this command first.';
    }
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
