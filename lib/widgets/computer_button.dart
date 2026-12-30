import 'dart:async';

import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../services/cloud_service.dart';
import '../services/computer/computer_agent.dart';
import '../services/computer/computer_brain.dart';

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
      this.brains = discoverBrains});

  final TextEditingController draft;
  final ComputerAgent? agent;
  final Future<List<ComputerBrain>> Function() brains;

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
          builder: (_) =>
              ComputerDialog(agent: agent, draft: draft.text, brains: brains),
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
      required this.brains});

  final ComputerAgent agent;
  final String draft;
  final Future<List<ComputerBrain>> Function() brains;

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

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final brains = await widget.brains();
    if (!mounted) return;
    setState(() {
      _brains = brains;
      _brain = brains.firstWhereOrNull((b) => b.label == _brainLabel) ??
          brains.firstOrNull;
    });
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
      if (brains == null)
        const LinearProgressIndicator()
      else if (brains.isEmpty) ...[
        const Text('No vision model found. Start Ollama with a vision model '
            '(for example "ollama pull gemma4:26b"), or set up a cloud '
            'model in Models.'),
        Align(
            alignment: Alignment.centerLeft,
            child:
                TextButton(onPressed: _load, child: const Text('Try again'))),
      ] else
        DropdownButtonFormField<ComputerBrain>(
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
        onPressed: brain == null || _goal.text.trim().isEmpty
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
