import 'dart:io';

/// The command that opens a web address or file with the system's default app
/// on [os] (`Platform.operatingSystem`).
(String, List<String>) externalOpenCommand(String os, String target) {
  if (os == 'macos') return ('open', [target]);
  if (os != 'windows') return ('xdg-open', [target]);
  // Explorer opens the Documents folder when a path contains a slash.
  final isWeb = target.startsWith(RegExp('https?:', caseSensitive: false));
  return ('explorer', [isWeb ? target : target.replaceAll('/', r'\')]);
}

/// Opens [target] in the system's default app. Returns null when that worked,
/// otherwise the reason.
Future<String?> openExternally(String target) async {
  final (command, args) =
      externalOpenCommand(Platform.operatingSystem, target);
  try {
    final result = await Process.run(command, args);
    // Explorer exits with 1 even when it opened the target.
    if (result.exitCode == 0 || Platform.isWindows) return null;
    return '$command failed (exit code ${result.exitCode}).';
  } on ProcessException catch (e) {
    return '$command could not be started: ${e.message}';
  }
}
