import 'package:flutter/foundation.dart';

import 'runtimes/engines/tarkh_engine.dart';

/// Context window of the selected Tarkh model, in tokens.
class TarkhContext {
  static (String, String?, int)? _source;
  static int _reported = 0;

  static (String, String?, int) get _selected {
    final connection = TarkhEngine.shared.connectionSnapshot;
    return (
      connection.baseUrl,
      connection.modelId,
      TarkhEngine.settingsRevision.value
    );
  }

  /// What the engine reported, else what it is started with: `--ctx 4096`
  /// inside the app, 2048 on Android and on a server that does not say.
  static int get tokens {
    if (_reported > 0 && _source == _selected) return _reported;
    return TarkhEngine.localServerUrl.value.isEmpty ||
            defaultTargetPlatform == TargetPlatform.android
        ? 2048
        : 4096;
  }

  /// Asks the engine once per loaded model. Engines without `max_ctx` in
  /// their `/health` keep the value they are started with.
  static Future<void> refresh() async {
    final source = _selected;
    if (source.$1.isEmpty || source == _source) return;
    final int reported;
    try {
      final value = (await TarkhEngine.shared.health())['max_ctx'];
      reported = value is int && value > 0 ? value : 0;
    } catch (e) {
      debugPrint('[Tarkh] Context size unknown: $e');
      return;
    }
    if (source != _selected) return;
    _source = source;
    _reported = reported;
  }
}
