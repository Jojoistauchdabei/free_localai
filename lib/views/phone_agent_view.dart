import 'dart:async';

import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:intl/intl.dart';
import 'package:speech_to_text/speech_to_text.dart';

import '../core/ui.dart';
import '../services/phone_agent/phone_agent.dart';
import '../services/phone_agent/phone_agent_service.dart';
import '../services/phone_agent/phone_memory.dart';
import 'phone_agent_settings_view.dart';
import 'phone_planner_view.dart';

/// Opens the phone agent from the chat, with the typed text as the task.
class PhoneAgentButton extends StatelessWidget {
  const PhoneAgentButton({super.key, required this.draft});
  final TextEditingController draft;

  @override
  Widget build(BuildContext context) {
    final agent = Get.find<PhoneAgentService>().agent;
    return ListenableBuilder(
      listenable: agent,
      builder: (context, _) => IconButton(
        tooltip: agent.running ? 'Phone is in use' : 'Use my phone',
        color: agent.running ? Theme.of(context).colorScheme.primary : null,
        icon: const Icon(Icons.touch_app_outlined, size: 20),
        onPressed: () => Get.to(() => PhoneAgentView(draft: draft.text)),
      ),
    );
  }
}

class PhoneAgentView extends StatefulWidget {
  const PhoneAgentView({super.key, this.draft = ''});
  final String draft;

  @override
  State<PhoneAgentView> createState() => _PhoneAgentViewState();
}

class _PhoneAgentViewState extends State<PhoneAgentView>
    with WidgetsBindingObserver {
  final _service = Get.find<PhoneAgentService>();
  final _speech = SpeechToText();
  late final _task = TextEditingController(text: widget.draft);
  bool _enabled = true, _listening = false;

  PhoneAgent get _agent => _service.agent;

  static const _examples = [
    'Open the clock and start a 5 minute timer',
    'Turn on dark mode',
    'Show how much storage is free',
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_check());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_listening) unawaited(_speech.cancel());
    _task.dispose();
    super.dispose();
  }

  /// Back from the accessibility settings.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_check());
  }

  Future<void> _check() async {
    final enabled = await _service.device.enabled;
    if (mounted) setState(() => _enabled = enabled);
  }

  Future<void> _start() async {
    final task = _task.text.trim();
    if (task.isEmpty) return;
    FocusScope.of(context).unfocus();
    final problem = await _service.start(task);
    if (!mounted) return;
    if (problem == null) {
      _task.clear();
    } else {
      showToast('Not started', problem, tone: ToastTone.warning);
    }
    unawaited(_check());
  }

  Future<void> _listen() async {
    if (_listening) {
      await _speech.stop();
      return;
    }
    if (!await _speech.initialize()) {
      showToast('Dictation unavailable',
          'Check microphone access and speech recognition in device settings.',
          tone: ToastTone.warning);
      return;
    }
    if (!mounted) return;
    void ended() {
      if (mounted) setState(() => _listening = false);
    }

    _speech.errorListener = (_) => ended();
    _speech.statusListener = (status) {
      if (status == 'done' || status == 'notListening') ended();
    };
    setState(() => _listening = true);
    await _speech.listen(
      onResult: (words) {
        if (!mounted) return;
        setState(() => _task.text = words.recognizedWords);
        // A spoken task starts like a typed one.
        if (words.finalResult) unawaited(_start());
      },
      listenOptions: SpeechListenOptions(
          listenFor: const Duration(seconds: 60),
          pauseFor: const Duration(seconds: 3)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    return Scaffold(
      backgroundColor: t.bg,
      appBar: appScreenBar(context, title: 'Phone agent', showBack: true, actions: [
        AppBarIcon(
            icon: Icons.checklist_rounded,
            tooltip: 'Planner',
            onPressed: () => Get.to(() => const PhonePlannerView())),
        AppBarIcon(
            icon: Icons.tune_rounded,
            tooltip: 'Phone agent settings',
            onPressed: () async {
              await Get.to(() => const PhoneAgentSettingsView());
              if (mounted) setState(() {});
            }),
      ]),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: _agent,
          builder: (context, _) => ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            children: _agent.running
                ? _progress(t)
                : [
                    if (!_enabled) ...[_setup(t), const SizedBox(height: 16)],
                    ..._input(t),
                    if (_agent.outcome != null) ..._result(t),
                    ..._history(t),
                  ],
          ),
        ),
      ),
    );
  }

  Widget _setup(AppTokens t) => AppCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Turn on screen control', style: t.title),
          const SizedBox(height: 6),
          Text(
              'In the accessibility settings, open "PrivateLM phone agent" and '
              'switch it on. It is only used while a task runs.',
              style: t.caption),
          const SizedBox(height: 12),
          PrimaryButton(
              label: 'Open settings',
              onPressed: _service.device.openAccessibilitySettings),
          const SizedBox(height: 12),
          Text(
              'Is the switch greyed out? Open the app info, tap the menu at '
              'the top right and choose "Allow restricted settings".',
              style: t.caption),
          const SizedBox(height: 8),
          PillButton(
              label: 'Open app info', onPressed: _service.device.openAppInfo),
        ]),
      );

  List<Widget> _input(AppTokens t) => [
        TextField(
          controller: _task,
          minLines: 2,
          maxLines: 5,
          onChanged: (_) => setState(() {}),
          decoration: appInputDecoration(context,
              hint: 'What should I do on your phone?',
              suffix: IconButton(
                tooltip: _listening ? 'Stop listening' : 'Speak a task',
                color: _listening ? t.red : null,
                icon: Icon(
                    _listening ? Icons.stop_rounded : Icons.mic_none_rounded),
                onPressed: _listen,
              )),
        ),
        const SizedBox(height: 10),
        Text(
            '${_service.useCloud ? 'The text on your screen is sent to your '
                'cloud provider.' : 'The local model is used. Your screen stays '
                'on this phone.'} ${_service.policy.label}.',
            style: t.caption),
        const SizedBox(height: 12),
        PrimaryButton(
            label: 'Start',
            onPressed: _enabled && _task.text.trim().isNotEmpty ? _start : null),
        if (_agent.outcome == null && _service.memory.runs.isEmpty) ...[
          const SectionHeader('Examples'),
          AppGroup(children: [
            for (final example in _examples)
              AppRow(
                  title: example,
                  onTap: () => setState(() => _task.text = example)),
          ]),
        ],
      ];

  List<Widget> _progress(AppTokens t) => [
        Text(_agent.goal, style: t.title),
        const SizedBox(height: 12),
        AppProgressBar(value: _agent.step / _agent.maxSteps),
        const SizedBox(height: 8),
        Text(
            _agent.paused
                ? 'Paused'
                : 'Step ${_agent.step} of ${_agent.maxSteps}: '
                    '${_agent.status}',
            style: t.caption),
        if (_agent.pending case final question?) ...[
          const SizedBox(height: 16),
          AppCard(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Allow this step?', style: t.bodyStrong),
              const SizedBox(height: 4),
              Text(question, style: t.body),
              const SizedBox(height: 12),
              Row(children: [
                PillButton(
                    label: 'Deny', onPressed: () => _agent.answer(false)),
                const SizedBox(width: 8),
                PillButton(
                    label: 'Allow',
                    primary: true,
                    onPressed: () => _agent.answer(true)),
              ]),
            ]),
          ),
        ],
        const SizedBox(height: 16),
        Row(children: [
          PillButton(
              label: _agent.paused ? 'Resume' : 'Pause',
              onPressed: _agent.paused ? _agent.resume : _agent.pause),
          const SizedBox(width: 8),
          PillButton(
              label: 'Stop', destructive: true, onPressed: _agent.stop),
        ]),
        const SizedBox(height: 16),
        for (final line in _agent.log)
          Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(line, style: t.caption)),
      ];

  List<Widget> _result(AppTokens t) => [
        const SizedBox(height: 16),
        AppNotice(_agent.result,
            icon: _agent.outcome == PhoneOutcome.done
                ? Icons.check_circle_outline_rounded
                : Icons.error_outline_rounded,
            color: _agent.outcome == PhoneOutcome.failed ? t.red : null),
        if (_agent.suggestion != null) ...[
          const SizedBox(height: 8),
          Row(children: [
            Expanded(
                child: Text('Did it work? Then it can run again without the '
                    'model.', style: t.caption)),
            const SizedBox(width: 8),
            PillButton(
                label: 'Remember steps',
                onPressed: _agent.rememberSuggestion),
          ]),
        ],
      ];

  List<Widget> _history(AppTokens t) {
    final runs = _service.memory.runs;
    if (runs.isEmpty) return const [];
    return [
      const SectionHeader('Recent tasks'),
      AppGroup(children: [
        for (final run in runs)
          AppRow(
            leading: Icon(
                switch (run.outcome) {
                  PhoneOutcome.done => Icons.check_rounded,
                  PhoneOutcome.failed => Icons.close_rounded,
                  PhoneOutcome.stopped => Icons.stop_rounded,
                },
                size: 20,
                semanticLabel: run.outcome.name,
                color: run.outcome == PhoneOutcome.failed ? t.red : t.muted),
            title: run.goal,
            subtitle: DateFormat.MMMd().add_Hm().format(run.startedAt),
            chevron: true,
            onTap: () => _open(run),
          ),
      ]),
    ];
  }

  Future<void> _open(PhoneRun run) => showAppSheet<void>(
        context,
        title: run.goal,
        subtitle: run.result,
        builder: (sheet) {
          final t = AppTokens.of(sheet);
          return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final line in run.log)
                  Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: SelectableText(line, style: t.caption)),
                const SizedBox(height: 12),
                Wrap(spacing: 8, runSpacing: 8, children: [
                  PillButton(
                      label: 'Use again',
                      primary: true,
                      onPressed: () {
                        Navigator.pop(sheet);
                        setState(() => _task.text = run.goal);
                      }),
                  PillButton(
                      label: 'Delete',
                      destructive: true,
                      onPressed: () async {
                        Navigator.pop(sheet);
                        await _service.memory.deleteRun(run);
                        if (mounted) setState(() {});
                      }),
                ]),
              ]);
        },
      );
}
