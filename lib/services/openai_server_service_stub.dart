import 'dart:async';

import 'server_monitor.dart';

class OpenAiServerService {
  OpenAiServerService({ServerMonitor? monitor})
      : monitor = monitor ?? ServerMonitor();

  final ServerMonitor monitor;

  bool get isRunning => false;
  String? get localUrl => null;

  Future<void> start({
    int port = 8080,
    String? apiKey,
    bool allowNetwork = false,
    void Function(String)? onLog,
  }) async {
    throw UnsupportedError('Local API server is not available on this platform.');
  }

  void updateApiKey(String? apiKey) {}

  int get activeRequests => 0;

  Future<void> stop() async {}
}
