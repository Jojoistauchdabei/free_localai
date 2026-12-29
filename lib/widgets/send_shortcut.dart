import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Sends the text field below it on Ctrl+Enter or Cmd+Enter. Plain Enter is
/// left alone and keeps adding a line.
class SendShortcut extends StatelessWidget {
  const SendShortcut({super.key, required this.onSend, required this.child});

  final VoidCallback onSend;
  final Widget child;

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
        bindings: {
          for (final key in [
            LogicalKeyboardKey.enter,
            LogicalKeyboardKey.numpadEnter,
          ]) ...{
            SingleActivator(key, control: true, includeRepeats: false): onSend,
            SingleActivator(key, meta: true, includeRepeats: false): onSend,
          },
        },
        child: child,
      );
}
