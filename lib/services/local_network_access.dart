import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Android gates LAN traffic on API 37+. Restoring a saved feature must
/// never prompt before the user has seen the app.
class LocalNetworkAccess {
  static const _channel = MethodChannel('com.aichat.ai_chat/model_import');
  static const denied =
      'Allow local network access in Android settings, then try again.';

  static Future<bool> ensure({bool prompt = true}) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return true;
    try {
      return await _channel.invokeMethod<bool>('localNetworkAccess', {
            'prompt': prompt,
          }) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }
}
