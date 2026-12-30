import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';

import '../core/constants.dart';
import '../services/local_network_access.dart';
import '../core/ui.dart';
import '../services/app_log_service.dart';
import '../services/hive_service.dart';
import '../services/inference_service.dart';
import '../services/local_image_service.dart';
import '../services/cluster_service.dart';
import '../services/openai_server_service.dart';
import '../services/server_monitor.dart';
import '../services/system_ai_service.dart';

class ServerController extends GetxController {
  final HiveService _hive = Get.find<HiveService>();
  final InferenceService inference = Get.find<InferenceService>();
  final OpenAiServerService _server = OpenAiServerService();

  /// Live request view. In memory only; survives server restarts, not the app.
  ServerMonitor get monitor => _server.monitor;

  final isRunning = false.obs;
  final isStarting = false.obs;
  final localUrl = RxnString();
  final serverStatus = 'Server stopped'.obs;
  final lastError = RxnString();

  final useApiKey = false.obs;
  final apiKey = ''.obs;

  /// Off by default: the server only listens on this device. When on, other
  /// devices on the network can reach it and an API key is always required.
  final allowNetwork = false.obs;

  late final TextEditingController apiKeyCtrl;

  /// 8080 unless the app profile sets its own, so that other local servers
  /// on this popular port cannot take the place of the API.
  static final int port = portFrom(Platform.environment['PLM_API_PORT']);

  static int portFrom(String? value) {
    final port = int.tryParse(value ?? '');
    return port != null && port >= 1024 && port <= 65535 ? port : 8080;
  }

  @override
  void onInit() {
    super.onInit();
    useApiKey.value =
        _hive.getSetting<bool>(AppConstants.keyServerUseApiKey) ?? false;
    apiKey.value = _hive.getSetting<String>(AppConstants.keyServerApiKey) ?? '';
    allowNetwork.value =
        _hive.getSetting<bool>(AppConstants.keyServerAllowNetwork) ?? false;

    apiKeyCtrl = TextEditingController(text: apiKey.value);
  }

  bool get requiresApiKey => allowNetwork.value || useApiKey.value;

  String? get _effectiveApiKey {
    final key = apiKey.value.trim();
    return requiresApiKey && key.isNotEmpty ? key : null;
  }

  bool get hasLocalModel => inference.isModelLoaded.value;

  /// The platform's built-in model (Gemini Nano / Apple Intelligence) can
  /// also serve the API, so the server may start without a loaded GGUF.
  bool get hasSystemModel {
    if (!Get.isRegistered<SystemAiService>()) return false;
    final service = Get.find<SystemAiService>();
    return service.isSupportedPlatform &&
        (service.availability.value?.available ?? false);
  }

  bool get hasImageModel => Get.isRegistered<LocalImageService>() &&
      Get.find<LocalImageService>().isModelLoaded.value;
  bool get canChat => hasLocalModel || hasSystemModel;
  bool get canServe => canChat || hasImageModel;

  String get modelName {
    if (hasLocalModel) return inference.loadedModelName.value;
    if (hasSystemModel) return Get.find<SystemAiService>().platformEngineName;
    if (hasImageModel) return Get.find<LocalImageService>().loadedModelName.value;
    return 'No model loaded';
  }

  String get apiModelId => hasLocalModel ? inference.loadedModelName.value
      : hasSystemModel ? 'system-ai' : 'MODEL_ID';

  bool _confirmingStop = false;

  /// Stopping cuts off every open request. While requests are running,
  /// [confirmStop] is asked first with their number.
  Future<void> toggleServer(
    bool enabled, {
    Future<bool> Function(int activeRequests)? confirmStop,
  }) async {
    if (enabled) return startServer();
    if (_confirmingStop) return;
    _confirmingStop = true;
    try {
      final active = _server.activeRequests;
      if (active > 0 && confirmStop != null && !await confirmStop(active)) {
        return;
      }
      await stopServer();
    } finally {
      _confirmingStop = false;
    }
  }

  Future<void> startServer() async {
    if (isRunning.value || isStarting.value) return;
    lastError.value = null;
    if (!canServe) {
      lastError.value = 'Load a local model or prepare System AI first.';
      showToast('Server not started', lastError.value!,
          tone: ToastTone.warning);
      return;
    }

    isStarting.value = true;
    serverStatus.value = 'Starting server...';
    try {
      if (allowNetwork.value && !await LocalNetworkAccess.ensure()) {
        lastError.value = LocalNetworkAccess.denied;
        serverStatus.value = 'Server stopped';
        return;
      }
      await saveSettings();
      await _server.start(
        port: port,
        apiKey: _effectiveApiKey,
        allowNetwork: allowNetwork.value,
        onLog: (message) => serverStatus.value = message,
      );
      localUrl.value = _server.localUrl;
      isRunning.value = true;
      serverStatus.value = 'Server running';
      if (allowNetwork.value && Get.isRegistered<ClusterService>()) {
        Get.find<ClusterService>().serving.value = true;
      }
    } catch (e) {
      lastError.value = '$e';
      serverStatus.value = 'Server failed';
      Get.find<AppLogService>().error('API server failed', details: e);
      showToast('Server failed', '$e', tone: ToastTone.error);
    } finally {
      isStarting.value = false;
    }
  }

  Future<void> stopServer() async {
    isStarting.value = false;
    await _server.stop();
    isRunning.value = false;
    localUrl.value = null;
    serverStatus.value = 'Server stopped';
    if (Get.isRegistered<ClusterService>()) {
      Get.find<ClusterService>().serving.value = false;
    }
  }

  /// Persists settings and applies the key to a running server. A required
  /// but empty key is replaced with a generated one so auth is never
  /// silently disabled.
  Future<void> saveSettings() async {
    if (requiresApiKey && apiKey.value.trim().isEmpty) {
      _setApiKey(_newApiKey());
    }
    await _hive.setSetting(AppConstants.keyServerUseApiKey, useApiKey.value);
    await _hive.setSetting(AppConstants.keyServerApiKey, apiKey.value.trim());
    await _hive.setSetting(
        AppConstants.keyServerAllowNetwork, allowNetwork.value);
    _server.updateApiKey(_effectiveApiKey);
  }

  Future<void> setUseApiKey(bool enabled) async {
    if (!enabled && allowNetwork.value) return;
    useApiKey.value = enabled;
    await saveSettings();
  }

  bool _switchingNetwork = false;

  /// Switching rebinds a running server, which cuts off every open request.
  /// While requests are running nothing changes unless [confirmRestart],
  /// called with their number, returns true.
  Future<void> setAllowNetwork(
    bool enabled, {
    Future<bool> Function(int activeRequests)? confirmRestart,
  }) async {
    if (enabled == allowNetwork.value ||
        isStarting.value ||
        _switchingNetwork) return;
    _switchingNetwork = true;
    try {
      if (enabled && !await LocalNetworkAccess.ensure()) {
        lastError.value = LocalNetworkAccess.denied;
        return;
      }
      if (isStarting.value) return;
      final active = isRunning.value ? _server.activeRequests : 0;
      if (active > 0) {
        if (confirmRestart == null) {
          lastError.value = 'Network access was not changed because the server '
              'is still answering a request. Try again when it is done.';
          return;
        }
        if (!await confirmRestart(active)) return;
        if (isStarting.value) return;
      }
      lastError.value = null;
      // Stop the network listener before changing its authentication policy.
      final restart = isRunning.value;
      if (restart) await stopServer();
      allowNetwork.value = enabled;
      await saveSettings();
      if (restart) await startServer();
    } finally {
      _switchingNetwork = false;
    }
  }

  void onApiKeyEdited(String value) {
    apiKey.value = value;
    // Don't push an empty key while one is required; saveSettings will
    // generate a replacement when the field is submitted.
    if (!requiresApiKey || value.trim().isNotEmpty) {
      _server.updateApiKey(_effectiveApiKey);
    }
  }

  Future<void> generateApiKey() async {
    _setApiKey(_newApiKey());
    useApiKey.value = true;
    await saveSettings();
  }

  void _setApiKey(String key) {
    apiKey.value = key;
    apiKeyCtrl.text = key;
  }

  String _newApiKey() {
    final random = Random.secure();
    final bytes = List<int>.generate(24, (_) => random.nextInt(256));
    return 'aichat_${bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
  }

  Future<void> copyText(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    showToast('Copied', '$label copied.', tone: ToastTone.success);
  }

  String get baseUrl => localUrl.value ?? 'http://localhost:$port';

  String get openAiBaseUrl => '$baseUrl/v1';

  @override
  void onClose() {
    apiKeyCtrl.dispose();
    unawaited(stopServer().whenComplete(monitor.dispose));
    super.onClose();
  }
}
