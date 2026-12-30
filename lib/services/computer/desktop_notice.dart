import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'linux_desktop.dart';

/// Reaches the user while the agent works in other windows.
abstract class ComputerNotice {
  /// Shows a notification with buttons and returns the chosen key, or null
  /// when it was dismissed. A newer notification replaces the older one.
  Future<String?> show(String title, String body, Map<String, String> actions);
  Future<void> close();

  /// Gets the PrivateLM window out of the way.
  Future<void> hideApp();
}

class LinuxNotice implements ComputerNotice {
  Process? _process;
  String? _id;

  @override
  Future<String?> show(
      String title, String body, Map<String, String> actions) async {
    _process?.kill();
    final Process process;
    try {
      process = await Process.start(
          'notify-send',
          [
            '--app-name=PrivateLM',
            '--icon=input-mouse',
            '--print-id',
            if (_id != null) '--replace-id=$_id',
            if (actions.isNotEmpty) ...['--expire-time=0', '--wait'],
            for (final entry in actions.entries)
              '--action=${entry.key}=${entry.value}',
            '--',
            title,
            _escape(body),
          ],
          environment: LinuxDesktop.hostEnvironment(Platform.environment),
          includeParentEnvironment: false);
    } on ProcessException {
      return null; // The app window still offers the same buttons.
    }
    _process = process;
    unawaited(process.stderr.drain<void>());
    String? choice;
    await for (final line in process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())) {
      if (actions.containsKey(line)) {
        choice = line;
      } else if (int.tryParse(line) != null) {
        _id = line;
      }
    }
    return choice;
  }

  static String _escape(String text) {
    final short = text.length > 600 ? '${text.substring(0, 600)}…' : text;
    return const HtmlEscape(HtmlEscapeMode.element).convert(short);
  }

  @override
  Future<void> close() async {
    _process?.kill();
    _process = null;
  }

  @override
  Future<void> hideApp() async {
    try {
      final gtk = DynamicLibrary.process();
      if (!gtk.providesSymbol('gtk_window_iconify')) return;
      final app = gtk.lookupFunction<Pointer<Void> Function(),
          Pointer<Void> Function()>('g_application_get_default')();
      if (app == nullptr) return;
      final window = gtk.lookupFunction<
          Pointer<Void> Function(Pointer<Void>),
          Pointer<Void> Function(
              Pointer<Void>)>('gtk_application_get_active_window')(app);
      if (window == nullptr) return;
      gtk.lookupFunction<Void Function(Pointer<Void>),
          void Function(Pointer<Void>)>('gtk_window_iconify')(window);
      // Let the compositor finish its animation before the next screenshot.
      await Future<void>.delayed(const Duration(milliseconds: 600));
    } on ArgumentError {
      // No GTK window, e.g. in tests.
    }
  }
}
