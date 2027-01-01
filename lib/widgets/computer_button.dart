import 'dart:async';

import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../controllers/model_controller.dart';
import '../controllers/settings_controller.dart';
import '../core/constants.dart';
import '../models/ai_model.dart';
import '../services/cloud_service.dart';
import '../services/computer/computer_agent.dart';
import '../services/computer/computer_brain.dart';
import '../services/computer/local_brain.dart';
import '../services/inference_service.dart';

/// Checks PrivateLM's own engine: ready, loadable from disk, or what to get.
Future<LocalVision> findLocalVision() async {
  if (!Get.isRegistered<InferenceService>()) return const LocalVision();
  final inference = Get.find<InferenceService>();
  const context = LocalBrain.minContext;
  Future<void> raiseContext() async {
    if (!Get.isRegistered<SettingsController>()) return;
    final settings = Get.find<SettingsController>();
    if (settings.contextSize.value < context) {
      await settings.setContextSize(context);
    }
  }

  if (LocalBrain.canUse(inference)) {
    if (inference.contextTokensTotal.value >= context) {
      return LocalVision(brain: LocalBrain(inference));
    }
    final name = inference.loadedModelName.value;
    return LocalVision(
      note: 'Computer use needs a context window of $context tokens. '
          'Reloading $name also changes this in Settings.',
      options: [
        LocalVisionOption('Reload $name', () async {
          await raiseContext();
          await inference.reloadModel();
        }),
      ],
    );
  }

  if (Get.isRegistered<ModelController>()) {
    final models = Get.find<ModelController>();
    if (models.downloadedFiles.isEmpty && !models.isImporting.value) {
      await models.refreshDownloaded();
    }
    // A model found on another drive brings its vision file along.
    bool hasOwnProjector(AiModel m) {
      final found = models.foundModel(m.filename);
      return found != null &&
          found.available &&
          found.complete &&
          found.mmprojPath != null;
    }

    final onDisk = models.availableModels
        .where((m) =>
            models.isDownloaded(m.filename) &&
            (m.hasVisionProjector || hasOwnProjector(m)))
        .toList();
    final ready = onDisk
        .where((m) => models.isVisionFileReady(m) || hasOwnProjector(m))
        .toList();
    if (ready.isNotEmpty) {
      final loaded = inference.loadedModelName.value;
      return LocalVision(
        note: 'Load a vision model to work without a cloud or other programs.'
            '${loaded.isEmpty ? '' : ' It replaces $loaded.'}'
            ' The context window is set to at least $context tokens. '
            'If you are asked for an engine, choose llama.cpp.',
        options: [
          for (final model in ready)
            LocalVisionOption(
                'Load ${model.name} '
                '(${_visionSize(models, model)})', () async {
              await raiseContext();
              await models.loadModel(model.filename);
            }),
        ],
      );
    }
    if (onDisk.isNotEmpty) {
      return LocalVision(
          note: 'Download the vision file of ${onDisk.first.name} in Models, '
              'then load the model.');
    }
  }
  // Trained to answer with 0-1000 coordinates, as computer use needs them.
  final pick = AppConstants.availableModels
      .firstWhere((m) => m['filename'] == recommendedVisionFile);
  return LocalVision(
      note: 'No local vision model found. Download ${pick['name']} '
          '(${pick['size']}) in Models, then load it.');
}

const recommendedVisionFile = 'qwen2-vl-2b-instruct-q4_k_m.gguf';

String _visionSize(ModelController models, AiModel model) {
  final extra = models.visionFileSizeLabel(model);
  final size = models.modelSizeLabel(model);
  return extra.isEmpty || size.contains('+') ? size : '$size + $extra vision';
}

/// Other choices; Ollama only appears while it is running.
Future<List<ComputerBrain>> discoverBrains() async => [
      ...await OllamaBrain.discover(),
      if (Get.isRegistered<CloudService>() &&
          Get.find<CloudService>().isConfigured)
        CloudBrain(Get.find<CloudService>()),
    ];

/// Opens the computer agent, which works on the real desktop.
class ComputerButton extends StatelessWidget {
  const ComputerButton(
      {super.key,
      required this.draft,
      this.agent,
      this.brains = discoverBrains,
      this.local = findLocalVision});

  final TextEditingController draft;
  final ComputerAgent? agent;
  final Future<List<ComputerBrain>> Function() brains;
  final Future<LocalVision> Function() local;

  @override
  Widget build(BuildContext context) {
    final agent = this.agent ?? ComputerAgent.shared;
    return ListenableBuilder(
      listenable: agent,
      builder: (context, _) => IconButton(
        tooltip: agent.running ? 'Computer is in use' : 'Use my computer',
        color: agent.running ? Theme.of(context).colorScheme.primary : null,
        icon: const Icon(Icons.mouse_outlined, size: 20),
        onPressed: () => showDialog<void>(
          context: context,
          builder: (_) => ComputerDialog(
              agent: agent, draft: draft.text, brains: brains, local: local),
        ),
      ),
    );
  }
}

class ComputerDialog extends StatefulWidget {
  const ComputerDialog(
      {super.key,
      required this.agent,
      required this.draft,
      required this.brains,
      required this.local});

  final ComputerAgent agent;
  final String draft;
  final Future<List<ComputerBrain>> Function() brains;
  final Future<LocalVision> Function() local;

  @override
  State<ComputerDialog> createState() => _ComputerDialogState();
}

class _ComputerDialogState extends State<ComputerDialog> {
  // Remembered while the app runs; every start begins with the safe choice.
  static ComputerPolicy _policy = ComputerPolicy.everyStep;
  static String? _brainLabel;

  late final _goal = TextEditingController(
      text: widget.draft.isNotEmpty ? widget.draft : widget.agent.goal);
  List<ComputerBrain>? _brains;
  ComputerBrain? _brain;
  LocalVision _local = const LocalVision();
  bool _loadingModel = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final local = await widget.local();
    if (!mounted) return;
    setState(() => _local = local);
    final brains = [
      if (local.brain case final brain?) brain,
      ...await widget.brains(),
    ];
    if (!mounted) return;
    setState(() {
      _brains = brains;
      _brain = brains.firstWhereOrNull((b) => b.label == _brainLabel) ??
          brains.firstOrNull;
    });
  }

  Future<void> _loadModel(LocalVisionOption option) async {
    setState(() => _loadingModel = true);
    try {
      await option.load();
      if (!mounted) return;
      await _load();
      if (mounted && _local.brain != null) {
        setState(() => _brainLabel = (_brain = _local.brain)!.label);
      }
    } finally {
      if (mounted) setState(() => _loadingModel = false);
    }
  }

  @override
  void dispose() {
    _goal.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.agent,
        builder: (context, _) {
          final agent = widget.agent;
          return AlertDialog(
            title: const Text('Use my computer'),
            content: SizedBox(
              width: 560,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: agent.running || agent.result.isNotEmpty
                      ? _progress(context, agent)
                      : _setup(context),
                ),
              ),
            ),
            actions: _actions(context, agent),
          );
        },
      );

  List<Widget> _setup(BuildContext context) {
    final brains = _brains;
    return [
      const Text('The model sees your screen and uses your mouse, keyboard, '
          'apps, files and terminal with your permissions.'),
      const SizedBox(height: 16),
      TextField(
        controller: _goal,
        autofocus: true,
        minLines: 2,
        maxLines: 6,
        onChanged: (_) => setState(() {}),
        decoration: const InputDecoration(
            labelText: 'Task', border: OutlineInputBorder()),
      ),
      const SizedBox(height: 16),
      if (_local.note.isNotEmpty) Text(_local.note),
      if (_loadingModel)
        const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: LinearProgressIndicator(semanticsLabel: 'Loading model'))
      else
        for (final option in _local.options)
          Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                  onPressed: () => unawaited(_loadModel(option)),
                  child: Text(option.label))),
      if (brains == null)
        const LinearProgressIndicator()
      else if (brains.isEmpty) ...[
        if (_local.note.isEmpty)
          const Text('No vision model found. Load one in Models.'),
        Align(
            alignment: Alignment.centerLeft,
            child:
                TextButton(onPressed: _load, child: const Text('Try again'))),
      ] else
        DropdownButtonFormField<ComputerBrain>(
          key: ObjectKey(_brain), // The list changes after loading a model.
          initialValue: _brain,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Model'),
          items: [
            for (final brain in brains)
              DropdownMenuItem(value: brain, child: Text(brain.label)),
          ],
          onChanged: (value) => setState(() {
            _brain = value;
            _brainLabel = value?.label;
          }),
        ),
      if (_brain is CloudBrain)
        const Padding(
          padding: EdgeInsets.only(top: 8),
          child: Text('Screenshots of your whole desktop are sent to this '
              'provider. Close anything private first.'),
        ),
      const SizedBox(height: 16),
      DropdownButtonFormField<ComputerPolicy>(
        initialValue: _policy,
        isExpanded: true,
        decoration: const InputDecoration(labelText: 'Permission'),
        items: [
          for (final policy in ComputerPolicy.values)
            DropdownMenuItem(value: policy, child: Text(policy.label)),
        ],
        onChanged: (value) => setState(() => _policy = value ?? _policy),
      ),
      if (_policy != ComputerPolicy.everyStep)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            _policy == ComputerPolicy.autonomous
                ? 'The model can change or delete files, and send messages '
                    'from open apps, without asking you.'
                : 'Clicks and typing happen without asking, including in an '
                    'open terminal window.',
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ),
    ];
  }

  List<Widget> _progress(BuildContext context, ComputerAgent agent) {
    final theme = Theme.of(context);
    return [
      Text(agent.goal, style: theme.textTheme.titleMedium),
      const SizedBox(height: 12),
      if (agent.running && agent.pending == null) ...[
        const LinearProgressIndicator(),
        const SizedBox(height: 8),
        Text(agent.status, maxLines: 2, overflow: TextOverflow.ellipsis),
      ],
      if (agent.pending case final action?) ...[
        Text('Allow this step?', style: theme.textTheme.titleSmall),
        if (action.thought.isNotEmpty) Text(action.thought),
        const SizedBox(height: 4),
        SelectableText(action.label,
            style: const TextStyle(fontFamily: 'monospace')),
      ],
      if (agent.result.isNotEmpty)
        SelectableText(agent.result,
            style: agent.failed
                ? TextStyle(color: theme.colorScheme.error)
                : null),
      if (agent.screen case final screen?) ...[
        const SizedBox(height: 12),
        ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: Image.memory(screen,
              gaplessPlayback: true, semanticLabel: 'Latest screenshot'),
        ),
      ],
      const SizedBox(height: 8),
      for (final (index, step) in agent.steps.indexed)
        ExpansionTile(
          key: ValueKey(index),
          dense: true,
          tilePadding: EdgeInsets.zero,
          expandedCrossAxisAlignment: CrossAxisAlignment.start,
          title: Text('${index + 1}. ${step.label}',
              maxLines: 2, overflow: TextOverflow.ellipsis),
          children: [
            if (step.thought.isNotEmpty) Text(step.thought),
            SelectableText(step.result,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
          ],
        ),
    ];
  }

  List<Widget> _actions(BuildContext context, ComputerAgent agent) {
    final close = TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(agent.running ? 'Hide' : 'Close'));
    if (agent.running) {
      return [
        close,
        TextButton(onPressed: agent.stop, child: const Text('Stop')),
        if (agent.pending != null) ...[
          TextButton(
              onPressed: () => agent.answer(false), child: const Text('Deny')),
          FilledButton(
              onPressed: () => agent.answer(true), child: const Text('Allow')),
        ],
      ];
    }
    if (agent.result.isNotEmpty) {
      return [
        close,
        FilledButton(onPressed: agent.reset, child: const Text('New task')),
      ];
    }
    final brain = _brain;
    return [
      close,
      FilledButton(
        onPressed: brain == null || _loadingModel || _goal.text.trim().isEmpty
            ? null
            : () => unawaited(_start(brain)),
        child: const Text('Start'),
      ),
    ];
  }

  Future<void> _start(ComputerBrain brain) async {
    // Ask for cloud consent now, not after the app window is minimised.
    if (brain is CloudBrain &&
        !await Get.find<CloudService>().requestAccess()) {
      return;
    }
    await widget.agent.run(_goal.text, brain, _policy);
  }
}
