import 'dart:async';
import 'dart:io' show File, FileSystemEntity, FileSystemEntityType, Platform;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show kDebugMode, kIsWeb;
import 'package:get/get.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:path_provider/path_provider.dart';
// import 'firebase_options.dart';
import 'controllers/settings_controller.dart';
import 'controllers/cloud_model_controller.dart';
import 'controllers/server_controller.dart';
import 'controllers/model_controller.dart';
import 'core/app_text_scaler.dart';
import 'core/theme.dart';
import 'core/ui.dart';
import 'views/privacy_view.dart';
import 'views/startup_problem_view.dart';
//////
import 'core/routes.dart';
import 'services/hive_service.dart';
import 'services/instance_lock.dart';
import 'services/inference_service.dart';
import 'services/cluster_service.dart';
import 'services/comfy/comfy_studio_service.dart';
import 'services/mesh_service.dart';
import 'services/agent_mesh_service.dart';
import 'services/cloud_service.dart';
import 'services/system_ai_service.dart';
import 'services/system_ai_notification_service.dart';
import 'services/t3_agent_service.dart';
import 'services/download_service.dart';
import 'services/update_service.dart';
import 'services/device_info_service.dart';
import 'services/local_image_service.dart';
import 'services/app_log_service.dart';
import 'services/crash_reporting_service.dart';
import 'services/lan_model_share_service.dart';
import 'services/model_finder.dart';
import 'services/image_generation_notification_service.dart';
import 'services/node_background_service.dart';
import 'services/phone_agent/phone_agent_service.dart';
import 'services/shizuku_service.dart';
import 'services/workspace_service.dart';
import 'services/runtimes/runtime_manager.dart';
import 'services/runtimes/engines/tarkh_engine.dart';
import 'services/tarkh_local_engine_service.dart';
import 'services/tps_optimizer_service.dart';
import 'core/constants.dart';

void main() {
  final appLogBuffer = <String>[];

  runZonedGuarded(() async {
    WidgetsFlutterBinding.ensureInitialized();

    // Register logger first so everything routes to it
    final appLog = AppLogService();
    Get.put(appLog);

    // Flush buffered prints
    for (final line in appLogBuffer) {
      appLog.info(line);
    }
    appLogBuffer.clear();

    appLog.info('App started');

    // Initialize Firebase before any Firebase-dependent services
    try {
      // await Firebase.initializeApp(
      //   options: DefaultFirebaseOptions.currentPlatform,
      // );
    } catch (e) {
      appLog.error('[Firebase] Initialization failed', details: e);
    }

    // Support phones and tablets in portrait or landscape.
    if (!kIsWeb) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    }

    if (!await _openStorage(appLog)) return;
    final turboProfile = !kIsWeb && Platform.isLinux &&
        Platform.environment['PLM_LMX_ISOLATED'] == '1';
    if (turboProfile) {
      final hive = Get.find<HiveService>();
      if (hive.getSetting<int>(AppConstants.keyContextSize) == null) {
        await hive.setSetting(AppConstants.keyContextSize, 262144);
      }
    }
    Get.put(WorkspaceService(), permanent: true);
    Get.put(T3AgentService());
    Get.put(AgentMeshService());
    await Get.putAsync(() => DeviceInfoService().init().timeout(
          const Duration(seconds: 10),
          onTimeout: () {
            appLog.error('DeviceInfoService.init timed out');
            return DeviceInfoService();
          },
        ));

    // Writes the first-launch defaults that SettingsController then reads.
    _autoConfigureForDevice();

    // Settings controller must be initialized before runApp for theme support
    final settingsController = Get.put(SettingsController());
    Get.put(CloudModelController());

    if (ClusterService.isSupported) Get.put(ClusterService(), permanent: true);
    Get.put(InferenceService());
    // Live TPS optimizer: re-tunes threads/context when RAM or cluster
    // membership changes. Runs after the services it observes.
    await Get.putAsync(() => TpsOptimizerService(manageContext: !turboProfile).init().timeout(
          const Duration(seconds: 5),
          onTimeout: () {
            appLog.error('TpsOptimizerService.init timed out');
            return TpsOptimizerService(manageContext: !turboProfile);
          },
        ));
    if (MeshClusterService.isSupported) {
      Get.put(MeshClusterService(), permanent: true);
    }
    Get.put(CloudService(
      confirmSharing: !kIsWeb && (Platform.isAndroid || Platform.isIOS)
          ? confirmCloudSharing
          : null,
    ));
    Get.put(SystemAiService());
    Get.put(DownloadService());
    Get.put(LanModelShareService(), permanent: true);
    if (UpdateService.isSupported) Get.put(UpdateService(), permanent: true);
    Get.put(LocalImageService());
    final crashReporting =
        await Get.putAsync(() => CrashReportingService().init().timeout(
              const Duration(seconds: 10),
              onTimeout: () {
                appLog.error('CrashReportingService.init timed out');
                return CrashReportingService();
              },
            ));
    FlutterError.onError = (details) {
      FlutterError.presentError(details);
      appLog.error(
        details.exceptionAsString(),
        details: details.stack?.toString() ?? 'No stack',
      );
      crashReporting.recordFlutterFatal(details);
    };
    ui.PlatformDispatcher.instance.onError = (error, stack) {
      appLog.error(
        error.toString(),
        details: stack.toString(),
      );
      crashReporting.recordFatal(error, stack, reason: 'platform_dispatcher');
      return true;
    };
    final imageNotifications = Get.put(ImageGenerationNotificationService());
    try {
      await imageNotifications.init().timeout(const Duration(seconds: 5));
      await imageNotifications
          .configureBackgroundService()
          .timeout(const Duration(seconds: 5));
    } catch (e) {
      appLog.error('[Notifications] Init failed', details: e);
    }
    appLog.info('Notifications initialized');
    Get.put(SystemAiNotificationService());
    // Android background node + Shizuku helpers (no-ops on other platforms).
    final shizuku = Get.put(ShizukuService());
    final nodeBackground = Get.put(NodeBackgroundService());
    unawaited(shizuku.init());
    unawaited(nodeBackground.init());
    if (PhoneAgentService.isSupported) {
      Get.put(PhoneAgentService(), permanent: true);
    }
    Get.put(ServerController(), permanent: true);
    if (ModelFinder.supported) {
      String? ownModels;
      try {
        ownModels = await Get.find<DownloadService>()
            .modelsDir
            .timeout(const Duration(seconds: 5));
      } catch (e) {
        appLog.warning('The model folder is not reachable', details: e);
      }
      // ModelController only listens to a finder that already exists.
      Get.put(ModelFinder(ownModelsDir: ownModels), permanent: true);
    }
    Get.put(ModelController());
    Get.put(RuntimeManager.instance);
    final tarkh = Get.put(TarkhLocalEngineService());
    if (!kIsWeb && Platform.isAndroid) {
      // An engine left over from an earlier run still holds its model.
      await tarkh.stop().timeout(const Duration(seconds: 3), onTimeout: () {});
    }
    if (_isDesktop) {
      Future<void>? closing;
      AppLifecycleListener(onExitRequested: () async {
        await (closing ??= _shutDown(appLog));
        return ui.AppExitResponse.exit;
      });
    }
    appLog.info('All services initialized, launching app');

    // Headless worker ("slave") start for desktop, e.g. a PC started with
    // PRIVATELM_WORKER=1 to lend its CPU/RAM/GPU to a phone master.
    if (Platform.environment['PRIVATELM_WORKER'] == '1' &&
        ClusterService.isSupported) {
      unawaited(Get.find<ClusterService>()
          .startWorker()
          .then((_) => Get.find<AppLogService>()
              .info('[Cluster] auto-started worker from PRIVATELM_WORKER=1'))
          .catchError((e) => Get.find<AppLogService>()
              .error('[Cluster] auto worker start failed', details: e)));
    }

    // Headless mesh node for multi-instance tests: PRIVATELM_CLUSTER=1 turns
    // the mesh on, PRIVATELM_AUTOLOAD=<path> loads a GGUF right away.
    if (_isPairingModeRequested() && Get.isRegistered<MeshClusterService>()) {
      unawaited(() async {
        final mesh = Get.find<MeshClusterService>();
        await mesh.enableCluster();
        final autoLoad = Platform.environment['PRIVATELM_AUTOLOAD'];
        if (autoLoad != null && autoLoad.isNotEmpty) {
          final hive = Get.find<HiveService>();
          final result = await Get.find<InferenceService>().loadModel(autoLoad,
              modelRuntime: autoLoad ==
                      hive.getSetting<String>(AppConstants.keyLocalModelPath)
                  ? hive.getSetting<String>(AppConstants.keyLocalModelRuntime)
                  : null);
          Get.find<AppLogService>().info('[Mesh] autoload $autoLoad → $result');
        }
      }());
    }

    // Keep last model as a quick-load option, but do not auto-load on startup.
    unawaited(validateLastModel());

    // Debug hook: SYSTEM_AI_AUTO_PREPARE=true starts the Gemini Nano download
    // on launch (used for automated device runs).
    if (const bool.fromEnvironment('SYSTEM_AI_AUTO_PREPARE')) {
      unawaited(() async {
        try {
          final service = Get.find<SystemAiService>();
          final availability = await service.prepare();
          appLog.info('[SystemAi] auto prepare → ${availability.label}');
          if (availability.available) {
            final reply = await service.generate(
                prompt: 'Sag Hallo in einem kurzen Satz.');
            appLog.info('[SystemAi] smoke test → $reply');
          }
        } catch (e) {
          appLog.error('[SystemAi] auto prepare failed', details: e);
        }
      }());
    }

    runApp(const PrivateLMApp());
    if (turboProfile && Platform.environment['PLM_LMX_RESUME_API'] == '1') {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        const name = 'DeepSeek-V4.1-Flash-1214-Cloudroom-128G-IQ1_S.gguf';
        final downloads = Get.find<DownloadService>();
        final inference = Get.find<InferenceService>();
        final result = await inference.loadModel(
            await downloads.modelPath(name),
            modelName: name,
            extraShardPath: await downloads.modelPath(
                'engram-DeepSeek-V4.1-Flash-1214-IQ4_NL.gguf'));
        if (!inference.isModelLoaded.value) {
          Get.find<ModelController>().showLoadFailedSheet(name, result);
          return;
        }
        final server = Get.find<ServerController>();
        if (!server.allowNetwork.value) {
          await server.startServer();
        }
      });
    }
    if (Get.isRegistered<ModelFinder>()) {
      unawaited(Get.find<ModelFinder>().scan(automatic: true));
    }
    unawaited(_debugAutoScreenshot());
    if (Get.find<HiveService>().damagedBoxes.any((b) => !b.incompleteWrite)) {
      WidgetsBinding.instance.addPostFrameCallback((_) => showToast(
          'Some saved data was damaged',
          'The damaged part was kept in the data folder. See the log for '
              'the file names.',
          tone: ToastTone.warning,
          duration: const Duration(seconds: 10)));
    }

    final startupTarkhModel =
        Platform.environment['PRIVATELM_TARKH_AUTOLOAD']?.trim();
    if (Platform.isLinux &&
        startupTarkhModel != null &&
        startupTarkhModel.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(_autoloadTarkhModel(startupTarkhModel, appLog));
      });
    }

    // Apply system UI after frame is rendered so Get.mediaQuery is available
    WidgetsBinding.instance.addPostFrameCallback((_) {
      settingsController.setThemeMode(settingsController.themeMode.value);
    });
  }, (error, stack) async {
    if (Get.isRegistered<AppLogService>()) {
      Get.find<AppLogService>().error(
        'Uncaught zone error: $error',
        details: stack.toString(),
      );
    }
    if (Get.isRegistered<CrashReportingService>()) {
      await Get.find<CrashReportingService>()
          .recordFatal(error, stack, reason: 'run_zoned_guarded');
    }
  }, zoneSpecification: ZoneSpecification(
    print: (self, parent, zone, line) {
      if (Get.isRegistered<AppLogService>()) {
        Get.find<AppLogService>().info(line);
      } else {
        appLogBuffer.add(line);
      }
      parent.print(zone, line);
    },
  ));
}

bool get _isDesktop =>
    !kIsWeb && (Platform.isLinux || Platform.isWindows || Platform.isMacOS);

/// Opens the saved data and registers [HiveService]. A headless node can
/// point PRIVATELM_DATA_DIR at an absolute directory; otherwise the platform
/// documents directory is used.
///
/// Returns false when another PrivateLM already uses that folder.
Future<bool> _openStorage(AppLogService appLog) async {
  while (true) {
    try {
      String? directory;
      if (!kIsWeb) {
        final custom = Platform.environment['PRIVATELM_DATA_DIR'];
        directory = custom != null && custom.isNotEmpty
            ? custom
            : (await getApplicationDocumentsDirectory()).path;
        Hive.init(directory);
        if (_isDesktop &&
            !await InstanceLock.acquire(directory,
                boxes: HiveService.boxNames)) {
          appLog.warning('Another PrivateLM already uses $directory');
          runApp(StartupProblemApp(
            title: 'PrivateLM is already running',
            message: 'Another PrivateLM window uses the same data folder. '
                'Please use that window.',
            onClose: () => unawaited(ServicesBinding.instance
                .exitApplication(ui.AppExitType.required)),
          ));
          return false;
        }
      }
      final slow = Timer(const Duration(seconds: 10),
          () => appLog.warning('Opening the saved data takes unusually long'));
      final HiveService hive;
      try {
        hive = await HiveService(null, directory).init();
      } finally {
        slow.cancel();
      }
      for (final damaged in hive.damagedBoxes) {
        appLog.warning(
          damaged.incompleteWrite
              ? 'The last write to "${damaged.box}" was incomplete'
              : 'Saved data "${damaged.box}" was damaged',
          details: 'Removed part: ${damaged.savedTo}',
        );
      }
      Get.put(hive);
      return true;
    } catch (e, stack) {
      appLog.error('Opening the saved data failed', details: '$e\n$stack');
      final retry = Completer<void>();
      runApp(StartupProblemApp(
        title: 'PrivateLM cannot open its data',
        message: 'Nothing was deleted. Check that the disk has free space and '
            'that the data folder can be written, then try again.',
        details: '$e',
        onRetry: () {
          if (!retry.isCompleted) retry.complete();
        },
      ));
      await retry.future;
    }
  }
}

/// Stops engines and frees the model before the app closes. Never keeps the
/// window open for more than a few seconds.
Future<void> _shutDown(AppLogService appLog) async {
  Future<void> step(String name, Future<void> Function() run) async {
    try {
      await run();
    } catch (e) {
      appLog.warning('Closing: $name failed', details: e);
    }
  }

  await Future.wait([
    if (Get.isRegistered<ModelFinder>())
      step('model search', () async => Get.find<ModelFinder>().onClose()),
    step('Tarkh', Get.find<TarkhLocalEngineService>().stop),
    if (Get.isRegistered<ComfyStudioService>())
      step('ComfyUI', () => Get.find<ComfyStudioService>().stop()),
    step('chat model', () => Get.find<InferenceService>().unloadModel()),
  ]).timeout(const Duration(seconds: 8), onTimeout: () => const []);
  await step(
      'saving',
      () => Get.find<HiveService>()
          .flush()
          .timeout(const Duration(seconds: 2)));
}

Future<void> _autoloadTarkhModel(
  String filename,
  AppLogService appLog,
) async {
  if (filename.contains(Platform.pathSeparator)) {
    appLog.error(
      '[Tarkh] startup autoload expects a model filename, not a path',
      details: filename,
    );
    return;
  }
  try {
    final models = Get.find<ModelController>();
    await models.refreshDownloaded();
    if (!models.isDownloaded(filename)) {
      appLog.error('[Tarkh] startup model is not in the app model directory',
          details: filename);
      return;
    }
    await models.loadModel(filename);
    if (TarkhEngine.localServerUrl.value.isEmpty) {
      final local = Get.find<TarkhLocalEngineService>();
      appLog.error(
        '[Tarkh] startup autoload did not activate the local engine',
        details: local.lastError.value,
      );
      return;
    }
    appLog.info('[Tarkh] startup autoload ready: $filename');
  } catch (error, stack) {
    appLog.error('[Tarkh] startup autoload failed', details: '$error\n$stack');
  }
}

bool _isPairingModeRequested() {
  final value = Platform.environment['PRIVATELM_CLUSTER']?.trim().toLowerCase();
  return value == '1' || value == 'true' || value == 'yes' || value == 'on';
}

/// Debug helper: when PRIVATELM_AUTO_SHOT is set to a file path, captures the
/// rendered UI as a PNG shortly after the first frame. Used by automated runs
/// on Wayland setups where no external screenshot tool can reach the app.
Future<void> _debugAutoScreenshot() async {
  if (!kDebugMode) return;
  final path = Platform.environment['PRIVATELM_AUTO_SHOT'];
  if (path == null || path.isEmpty) return;
  try {
    final binding = WidgetsBinding.instance;
    await binding.endOfFrame;
    await Future<void>.delayed(const Duration(seconds: 2));
    await binding.endOfFrame;
    final renderView = binding.renderViews.first;
    final layer = renderView.debugLayer! as OffsetLayer;
    final dpr = binding.platformDispatcher.views.first.devicePixelRatio;
    final image = await layer.toImage(renderView.paintBounds, pixelRatio: dpr);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    if (bytes != null) {
      await File(path).writeAsBytes(bytes.buffer.asUint8List(), flush: true);
      debugPrint('[AutoShot] wrote $path');
    }
  } catch (e) {
    debugPrint('[AutoShot] failed: $e');
  }
}

/// Forgets remembered models that no longer exist on disk.
/// Does NOT auto-load — the HomeView will ask the user on first launch.
@visibleForTesting
Future<void> validateLastModel() async {
  final hive = Get.find<HiveService>();
  for (final (nameKey, pathKey) in const [
    (AppConstants.keyLocalModelName, AppConstants.keyLocalModelPath),
    (AppConstants.keyImageModelName, AppConstants.keyImageModelPath),
  ]) {
    final name = hive.getSetting<String>(nameKey) ?? '';
    final path = hive.getSetting<String>(pathKey) ?? '';
    if (name.isEmpty || path.isEmpty || !await _isModelGone(name, path)) {
      continue;
    }
    // Another model may have been loaded while the disk was checked.
    if (hive.getSetting<String>(pathKey) != path) continue;
    await hive.setSetting(pathKey, '');
    await hive.setSetting(nameKey, '');
  }
}

Future<bool> _isModelGone(String name, String path) async {
  final downloads = Get.find<DownloadService>();
  Future<bool> exists(String path) async =>
      await FileSystemEntity.type(path) != FileSystemEntityType.notFound;
  if (await exists(await downloads.ownPath(name))) return false;
  final folder = File(path).parent.path;
  if (!ModelFinder.supported) return true;
  // A model elsewhere. Without its folder the drive is just not connected,
  // and a network drive that is gone can block for minutes.
  try {
    return await exists(folder).timeout(const Duration(seconds: 5)) &&
        !await exists(path).timeout(const Duration(seconds: 5));
  } on TimeoutException {
    return false;
  }
}

/// Auto-set optimized inference params based on device RAM (only on first launch).
void _autoConfigureForDevice() {
  final hive = Get.find<HiveService>();
  final device = Get.find<DeviceInfoService>();

  // Only auto-configure if user hasn't already set values (first launch)
  final hasConfigured =
      hive.getSetting<bool>('device_auto_configured') ?? false;
  if (hasConfigured) return;

  // Keep the profile default or a context already chosen by the user.
  final context = hive.getSetting<int>(AppConstants.keyContextSize);
  if (context == null) {
    hive.setSetting(AppConstants.keyContextSize, device.recommendedContextSize);
  }
  hive.setSetting(AppConstants.keyMaxTokens, device.recommendedMaxTokens);
  hive.setSetting(AppConstants.keyTemperature, 0.3);
  hive.setSetting('device_auto_configured', true);

  Get.find<AppLogService>().info(
      '[AutoConfig] Set context=${context ?? device.recommendedContextSize}, '
      'maxTokens=${device.recommendedMaxTokens} for ${device.totalRamGB.value.toStringAsFixed(1)}GB RAM');
}

class PrivateLMApp extends StatelessWidget {
  const PrivateLMApp({super.key});

  @override
  Widget build(BuildContext context) {
    final settings = Get.find<SettingsController>();
    return Obx(() {
      final themeMode = settings.themeMode.value;
      final scale = settings.fontScale.value; // read here → Obx tracks it
      return GetMaterialApp(
        title: 'PrivateLM',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.lightTheme,
        darkTheme: AppTheme.darkTheme,
        themeMode: themeMode,
        initialRoute: AppRoutes.home,
        getPages: AppPages.pages,
        builder: (ctx, child) {
          return MediaQuery(
            data: MediaQuery.of(ctx).copyWith(
              textScaler: AppTextScaler(MediaQuery.textScalerOf(ctx), scale),
            ),
            child: child!,
          );
        },
      );
    });
  }
}
