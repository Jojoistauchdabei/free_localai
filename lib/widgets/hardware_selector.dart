import 'dart:async';

import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../core/constants.dart';
import '../core/platform_caps.dart';
import '../core/ui.dart';
import '../services/cluster_service.dart';
import '../services/hive_service.dart';
import '../services/inference_service.dart';

/// Lets the user pick which GPUs local GGUF inference may use, so a card can
/// be kept free for other work. No GPU selected means CPU only.
class HardwareSelector extends StatefulWidget {
  const HardwareSelector({super.key});

  static bool get isSupported =>
      (PlatformCaps.current == 'linux' || PlatformCaps.current == 'windows') &&
      Get.isRegistered<ClusterService>();

  /// Short value for the settings row. Reads observables; use inside Obx.
  static String summary() {
    final cluster = Get.find<ClusterService>();
    if (cluster.localGpuDevices.isEmpty) return '';
    final selected = cluster.selectedLocalGpus;
    return switch (selected.length) {
      0 => 'CPU only',
      1 => selected.single.name,
      final n => '$n GPUs',
    };
  }

  @override
  State<HardwareSelector> createState() => _HardwareSelectorState();
}

class _HardwareSelectorState extends State<HardwareSelector> {
  final _cluster = Get.find<ClusterService>();
  final _inference = Get.find<InferenceService>();
  bool _probing = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _probe());
  }

  Future<void> _probe() async {
    // No benchmark: it would put load on the cards.
    try {
      await _cluster.refreshLocalGpuDevices(benchmark: false);
    } finally {
      if (mounted) setState(() => _probing = false);
    }
  }

  Future<void> _reload() async {
    final path = Get.find<HiveService>()
        .getSetting<String>(AppConstants.keyLocalModelPath);
    if (path == null || path.isEmpty) return;
    final result = await _inference.loadModel(
      path,
      modelName: _inference.loadedModelName.value,
      modelRuntime: _inference.loadedModelRuntime.value,
    );
    final ok = _inference.isModelLoaded.value;
    showToast(ok ? 'Model reloaded' : 'Model not loaded', result,
        tone: ok ? ToastTone.success : ToastTone.error);
  }

  static String _gb(int bytes) =>
      '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    return Obx(() {
      final gpus = _cluster.localGpuDevices.toList();
      final busy =
          _inference.isLoadingModel.value || _inference.isGenerating.value;
      final needsReload = _inference.isModelLoaded.value &&
          _cluster.gpuSelectionChangedSinceLoad;
      final workerOn = _cluster.worker.value.running;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (gpus.isEmpty)
            AppNotice(_probing
                ? 'Looking for graphics cards…'
                : 'No usable graphics card found. Models run on the CPU.')
          else ...[
            AppGroup(children: [
              for (final gpu in gpus)
                AppRow(
                  icon: gpu.isIntegrated
                      ? Icons.developer_board_rounded
                      : Icons.videogame_asset_rounded,
                  title: gpu.name,
                  subtitle: [
                    if (gpu.isIntegrated) 'Integrated, uses system RAM',
                    '${_gb(gpu.freeMemoryBytes)} free of '
                        '${_gb(gpu.totalMemoryBytes)}',
                  ].join(' · '),
                  trailing: Switch.adaptive(
                    value: gpu.selected,
                    onChanged: (value) =>
                        _cluster.setLocalGpuSelected(gpu.index, value),
                  ),
                  onTap: () =>
                      _cluster.setLocalGpuSelected(gpu.index, !gpu.selected),
                ),
            ]),
            const SizedBox(height: 8),
            Text(
              _cluster.selectedLocalGpus.isEmpty
                  ? 'No GPU selected: GGUF models run on the CPU only.'
                  : 'GGUF models use only the GPUs that are switched on. '
                      'With several on, the model is split across them. '
                      'Turn a card off to keep it free for yourself.',
              style: t.caption,
            ),
          ],
          if (needsReload) ...[
            const SizedBox(height: 16),
            AppNotice(
              'The loaded model still uses the previous hardware. '
              'Reload it to apply the change.',
              icon: Icons.refresh_rounded,
              color: t.orange,
            ),
            const SizedBox(height: 12),
            PrimaryButton(
              label: 'Reload model',
              icon: Icons.refresh_rounded,
              onPressed: busy ? null : () => unawaited(_reload()),
            ),
          ],
          if (workerOn) ...[
            const SizedBox(height: 16),
            AppNotice(
              'This PC is sharing its hardware as a mesh worker. The worker '
              'keeps its GPUs until you restart the app.',
              color: t.orange,
            ),
          ],
        ],
      );
    });
  }
}
