import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../controllers/model_controller.dart';
import '../core/ui.dart';
import '../services/comfy/comfy_catalog.dart';
import '../services/comfy/comfy_studio_service.dart';
import '../services/inference_service.dart';

/// Studio tab: pictures and 3D objects from a prompt, made by a ComfyUI the
/// app installs and runs itself.
class StudioView extends StatefulWidget {
  const StudioView({super.key, this.service});

  final ComfyStudioService? service;

  @override
  State<StudioView> createState() => _StudioViewState();
}

class _StudioViewState extends State<StudioView> {
  late final ComfyStudioService _studio =
      widget.service ?? ComfyStudioService.ensure();
  final _prompt = TextEditingController();
  StudioModel _model = StudioModel.flux;
  StudioShape _shape = StudioShape.square;
  File? _photo;
  File? _shown;

  @override
  void dispose() {
    _prompt.dispose();
    super.dispose();
  }

  /// Runs [action]; problems become a readable sheet, cancelling is silent.
  Future<void> _guard(Future<void> Function() action) async {
    try {
      await action();
    } on StudioCancelled {
      // The user asked for it.
    } on Object catch (e) {
      if (!mounted) return;
      await showAppSheet<void>(
        context,
        title: 'That did not work',
        builder: (ctx) =>
            SelectableText('$e', style: AppTokens.of(ctx).caption),
      );
    }
  }

  Future<void> _generate() => _guard(() async {
        final photo = _model == StudioModel.dust ? _photo : null;
        final text = _prompt.text.trim();
        if (text.isEmpty && photo == null) {
          throw StudioException(_model == StudioModel.dust
              ? 'Describe the object or choose a photo.'
              : 'Describe the picture first.');
        }
        FocusManager.instance.primaryFocus?.unfocus();
        final file = await _studio.generate(_model,
            prompt: text, shape: _shape, photo: photo);
        if (mounted) setState(() => _shown = file);
      });

  Future<void> _pickPhoto() => _guard(() async {
        final result = await FilePicker.pickFiles(
          type: FileType.custom,
          allowedExtensions: const ['png', 'jpg', 'jpeg', 'webp'],
        );
        final path = result?.files.single.path;
        if (path != null && mounted) setState(() => _photo = File(path));
      });

  Future<void> _download(StudioModel model) => _guard(() async {
        final missing = await _studio.missingBytes(model);
        if (!mounted) return;
        final ok = await confirmSheet(
          context,
          title: 'Download ${model.title}?',
          message: '${ComfyStudioService.formatGb(missing)} from Hugging Face.'
              '\nLicense: ${model.license}.',
          confirmLabel: 'Download',
        );
        if (ok) await _studio.downloadModel(model);
      });

  Future<void> _uninstall() => _guard(() async {
        final ok = await confirmSheet(
          context,
          title: 'Remove ComfyUI?',
          message: 'Custom nodes and workflows you added in ComfyUI are '
              'removed too. Models and results stay in '
              '${_studio.root.path}.',
          confirmLabel: 'Remove',
          destructive: true,
        );
        if (ok) await _studio.uninstall();
      });

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    return Obx(() {
      final phase = _studio.phase.value;
      final usable = phase == StudioPhase.stopped ||
          phase == StudioPhase.starting ||
          phase == StudioPhase.ready;
      return Scaffold(
        backgroundColor: t.bg,
        appBar: appScreenBar(context, title: 'Studio', actions: [
          if (usable) ...[
            PillButton(
              icon: Icons.account_tree_outlined,
              label: 'Open ComfyUI',
              onPressed: phase == StudioPhase.starting
                  ? null
                  : () => _guard(_studio.openComfy),
            ),
            AppBarIcon(
              icon: Icons.folder_open_rounded,
              tooltip: 'Open results folder',
              onPressed: () => _guard(() async {
                await _studio.output.create(recursive: true);
                await ComfyStudioService.openExternally(_studio.output.path);
              }),
            ),
            PopupMenuButton<VoidCallback>(
              tooltip: 'More',
              icon: Icon(Icons.more_horiz_rounded, color: t.text),
              onSelected: (action) => action(),
              itemBuilder: (_) => [
                if (phase == StudioPhase.ready && !_studio.generating.value)
                  PopupMenuItem(
                    value: () => _guard(_studio.stop),
                    child: const Text('Stop ComfyUI and free its memory'),
                  ),
                if (!_studio.generating.value)
                  PopupMenuItem(
                    value: _uninstall,
                    child: const Text('Remove ComfyUI'),
                  ),
              ],
            ),
          ],
        ]),
        body: switch (phase) {
          StudioPhase.checking =>
            const Center(child: CircularProgressIndicator()),
          StudioPhase.unsupported => const EmptyState(
              icon: Icons.brush_outlined,
              title: 'No supported graphics card',
              message: 'The Studio needs Linux on x64 with an NVIDIA card '
                  '(GTX 900 or newer) or an AMD card (RX 5000 or newer).',
            ),
          StudioPhase.notInstalled ||
          StudioPhase.installing =>
            Center(child: _setup(t)),
          _ => _workspace(t),
        },
      );
    });
  }

  Widget _setup(AppTokens t) {
    final busy = _studio.phase.value == StudioPhase.installing;
    return EmptyState(
      icon: Icons.brush_outlined,
      title: busy ? 'Setting up the Studio' : 'Create pictures and 3D objects',
      message: busy
          ? _studio.status.value
          : 'Runs on your ${_studio.gpu.value!.name}. The app downloads '
              'ComfyUI and everything it needs once. Set aside about 14 GB, '
              'plus the models you choose.',
      action: SizedBox(
        width: 280,
        child: busy
            ? Column(mainAxisSize: MainAxisSize.min, children: [
                AppProgressBar(value: _studio.progress.value),
                const SizedBox(height: 14),
                PillButton(label: 'Cancel', onPressed: _studio.cancelInstall),
              ])
            : PrimaryButton(
                label: 'Set up',
                icon: Icons.download_rounded,
                onPressed: () => _guard(_studio.install),
              ),
      ),
    );
  }

  /// The inner [Obx] is needed: LayoutBuilder builds during layout, when the
  /// outer one no longer tracks what is read.
  Widget _workspace(AppTokens t) => LayoutBuilder(
      builder: (context, box) => Obx(() {
            final wide = box.maxWidth >= 820;
            final controls = _controls(t);
            final result = _result(t);
            if (!wide) {
              return ListView(padding: kPagePadding, children: [
                ...controls,
                const SizedBox(height: 20),
                result,
              ]);
            }
            return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(
                width: 380,
                child: ListView(padding: kPagePadding, children: controls),
              ),
              Expanded(
                child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(0, 4, 16, 32),
                    child: result),
              ),
            ]);
          }));

  List<Widget> _controls(AppTokens t) {
    final running = _studio.generating.value;
    final loading = _studio.downloading.value;
    final ready = _studio.installed.contains(_model);
    final is3d = _model == StudioModel.dust;
    return [
      AppSegmented<StudioModel>(
        items: [for (final m in StudioModel.values) (m, m.label)],
        selected: _model,
        onChanged: (m) {
          if (!running) setState(() => _model = m);
        },
      ),
      const SizedBox(height: 10),
      Text('${_model.title}. ${_model.summary}', style: t.caption),
      Text('License: ${_model.license}', style: t.small),
      const SizedBox(height: 14),
      if (_studio.ramGb.value < _model.ramGb - 1) ...[
        AppNotice(
          '${_model.title} works best with ${_model.ramGb} GB of memory. This '
          'computer has ${_studio.ramGb.value} GB, so it may be very slow.',
          icon: Icons.memory_rounded,
          color: t.orange,
        ),
        const SizedBox(height: 14),
      ],
      if (loading != null) ...[
        Text(_studio.status.value, style: t.caption),
        const SizedBox(height: 8),
        AppProgressBar(value: _studio.progress.value),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: PillButton(label: 'Pause', onPressed: _studio.cancelDownload),
        ),
      ] else if (!ready)
        PrimaryButton(
          label: 'Download model',
          icon: Icons.download_rounded,
          onPressed: running ? null : () => _download(_model),
        )
      else ...[
        TextField(
          controller: _prompt,
          minLines: 3,
          maxLines: 7,
          enabled: !running && !(is3d && _photo != null),
          decoration: appInputDecoration(context,
              hint: is3d
                  ? (_photo == null
                      ? 'A white teapot with a round body and a curved spout'
                      : 'The photo is used instead of a text')
                  : 'Describe the picture'),
        ),
        const SizedBox(height: 12),
        if (is3d)
          Row(children: [
            PillButton(
              label: _photo == null ? 'Use a photo' : 'Remove photo',
              icon: _photo == null
                  ? Icons.add_photo_alternate_outlined
                  : Icons.close_rounded,
              onPressed: running
                  ? null
                  : _photo == null
                      ? _pickPhoto
                      : () => setState(() => _photo = null),
            ),
            if (_photo != null) ...[
              const SizedBox(width: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.file(_photo!,
                    width: 44, height: 44, fit: BoxFit.cover),
              ),
            ],
          ])
        else
          AppSegmented<StudioShape>(
            items: [for (final s in StudioShape.values) (s, s.label)],
            selected: _shape,
            onChanged: (s) => setState(() => _shape = s),
          ),
        const SizedBox(height: 16),
        _chatModelNotice(t),
        if (running) ...[
          Text(_studio.status.value, style: t.caption),
          const SizedBox(height: 8),
          AppProgressBar(value: _studio.progress.value),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: PillButton(
                label: 'Cancel',
                onPressed: () => unawaited(_studio.cancelGenerate())),
          ),
        ] else
          PrimaryButton(
            label: 'Create',
            icon: Icons.auto_awesome_rounded,
            onPressed:
                _studio.phase.value == StudioPhase.starting ? null : _generate,
          ),
      ],
    ];
  }

  /// The chat model and the Studio share one graphics card.
  Widget _chatModelNotice(AppTokens t) {
    if (_studio.generating.value ||
        !Get.isRegistered<InferenceService>() ||
        !Get.isRegistered<ModelController>()) {
      return const SizedBox.shrink();
    }
    final inference = Get.find<InferenceService>();
    if (!inference.isModelLoaded.value) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const AppNotice('A chat model is loaded. Unloading it frees memory, so '
            'the Studio runs faster.'),
        const SizedBox(height: 8),
        PillButton(
          label: 'Unload chat model',
          onPressed: () => _guard(Get.find<ModelController>().unloadModel),
        ),
      ]),
    );
  }

  Widget _result(AppTokens t) {
    final results = _studio.results;
    if (results.isEmpty) {
      return const Padding(
        padding: EdgeInsets.only(top: 60),
        child: EmptyState(
          icon: Icons.image_outlined,
          title: 'Nothing here yet',
          message: 'Your pictures and 3D objects appear here.',
        ),
      );
    }
    final shown = results.firstWhereOrNull((f) => f.path == _shown?.path) ??
        results.first;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      ConstrainedBox(
        constraints:
            BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.62),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: _is3d(shown)
              ? AppCard(
                  child: SizedBox(
                    height: 220,
                    child: EmptyState(
                      icon: Icons.view_in_ar_rounded,
                      title: shown.uri.pathSegments.last,
                      message: '3D model (GLB). Opens in Blender or any '
                          '3D viewer.',
                    ),
                  ),
                )
              : Image.file(shown, fit: BoxFit.contain, gaplessPlayback: true),
        ),
      ),
      const SizedBox(height: 10),
      Center(
        child: PillButton(
          label: 'Open',
          icon: Icons.open_in_new_rounded,
          onPressed: () =>
              _guard(() => ComfyStudioService.openExternally(shown.path)),
        ),
      ),
      const SizedBox(height: 14),
      Wrap(spacing: 8, runSpacing: 8, children: [
        for (final file in results)
          Semantics(
            button: true,
            selected: file.path == shown.path,
            label: file.uri.pathSegments.last,
            child: InkWell(
              onTap: () => setState(() => _shown = file),
              borderRadius: BorderRadius.circular(10),
              child: Container(
                width: 76,
                height: 76,
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: t.surface,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                      color: file.path == shown.path ? t.accent : t.hairline,
                      width: 2),
                ),
                child: _is3d(file)
                    ? Icon(Icons.view_in_ar_rounded, color: t.muted)
                    : Image.file(file, fit: BoxFit.cover, cacheWidth: 160),
              ),
            ),
          ),
      ]),
    ]);
  }

  bool _is3d(File file) => file.path.endsWith('.glb');
}
