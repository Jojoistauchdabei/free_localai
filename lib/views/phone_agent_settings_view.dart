import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../core/ui.dart';
import '../services/phone_agent/phone_agent.dart';
import '../services/phone_agent/phone_agent_service.dart';

class PhoneAgentSettingsView extends StatefulWidget {
  const PhoneAgentSettingsView({super.key});

  @override
  State<PhoneAgentSettingsView> createState() => _PhoneAgentSettingsViewState();
}

class _PhoneAgentSettingsViewState extends State<PhoneAgentSettingsView> {
  final _service = Get.find<PhoneAgentService>();
  late final _token = TextEditingController(text: _service.telegramToken);

  @override
  void dispose() {
    _token.dispose();
    super.dispose();
  }

  Widget _switch(String title, String subtitle, bool value,
          void Function(bool) change) =>
      AppRow(
        title: title,
        subtitle: subtitle,
        trailing: Switch(
            value: value, onChanged: (value) => setState(() => change(value))),
      );

  Widget _slider(String title, String value, double current, double min,
      double max, int divisions, void Function(double) change) {
    final t = AppTokens.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Column(children: [
        Row(children: [
          Expanded(child: Text(title, style: t.body)),
          Text(value, style: t.caption),
        ]),
        Slider(
            value: current.clamp(min, max),
            min: min,
            max: max,
            divisions: divisions,
            label: value,
            onChanged: (value) => setState(() => change(value))),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    final skills = _service.memory.skills;
    return Scaffold(
      backgroundColor: t.bg,
      appBar: appScreenBar(context,
          title: 'Phone agent settings', showBack: true),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
          children: [
            const SectionHeader('Model'),
            AppSegmented<bool>(
              items: const [(false, 'Local model'), (true, 'Cloud model')],
              selected: _service.useCloud,
              onChanged: (cloud) => setState(() => _service.useCloud = cloud),
            ),
            SectionFootnote(_service.useCloud
                ? 'The text on your screen is sent to the provider selected in '
                    'Models at every step.'
                : 'Uses the model loaded in Models. "Private Agent 1.5B" was '
                    'trained for this, but still often picks the wrong item. '
                    'Watch it while it works.'),
            const SectionHeader('Permission'),
            AppGroup(children: [
              for (final policy in PhonePolicy.values)
                AppRow(
                  title: policy.label,
                  selected: _service.policy == policy,
                  onTap: () => setState(() => _service.policy = policy),
                ),
            ]),
            if (_service.policy != PhonePolicy.everyStep)
              SectionFootnote(_service.policy == PhonePolicy.autonomous
                  ? 'The model can send, buy or delete things without asking '
                      'you.'
                  : 'Asks before buttons such as Send, Pay or Delete and '
                      'before buttons without a name. It cannot recognise '
                      'every risky button.'),
            const SectionHeader('Tasks'),
            AppGroup(children: [
              _slider(
                  'Maximum steps',
                  '${_service.maxSteps}',
                  _service.maxSteps.toDouble(),
                  3,
                  40,
                  37,
                  (value) => _service.maxSteps = value.round()),
              _slider(
                  'Wait after each step',
                  '${(_service.delayMs / 1000).toStringAsFixed(1)} s',
                  _service.delayMs.toDouble(),
                  200,
                  5000,
                  24,
                  (value) => _service.delayMs = value.round()),
              _switch(
                  'Remember steps',
                  'After a task, offer to repeat it without the model',
                  _service.useMemory,
                  (value) => _service.useMemory = value),
              _switch('Read results aloud', '', _service.speakResult,
                  (value) => _service.speakResult = value),
              _switch(
                  'Record training data',
                  'Saves everything the model sees and answers in '
                      'Android/data/…/files/traces',
                  _service.recordTraces,
                  (value) => _service.recordTraces = value),
            ]),
            if (skills.isNotEmpty) ...[
              const SectionHeader('Remembered tasks'),
              AppGroup(children: [
                for (final skill in List.of(skills))
                  AppRow(
                    title: skill.goal,
                    subtitle: '${skill.steps.length} steps, repeated '
                        '${skill.uses} times',
                    trailing: IconButton(
                      tooltip: 'Forget "${skill.goal}"',
                      icon: const Icon(Icons.delete_outline_rounded, size: 20),
                      onPressed: () async {
                        await _service.memory.forget(skill);
                        if (mounted) setState(() {});
                      },
                    ),
                  ),
              ]),
            ],
            const SectionHeader('Telegram'),
            ListenableBuilder(
                listenable: _service.telegram, builder: (_, __) => _telegram(t)),
          ],
        ),
      ),
    );
  }

  Widget _telegram(AppTokens t) {
    final telegram = _service.telegram;
    final on = _service.telegramOn;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      TextField(
        controller: _token,
        obscureText: true,
        autocorrect: false,
        enableSuggestions: false,
        enabled: !on,
        onChanged: (_) => setState(() {}),
        decoration: appInputDecoration(context,
            label: 'Bot token from @BotFather'),
      ),
      const SizedBox(height: 8),
      AppGroup(children: [
        AppRow(
          title: 'Control by Telegram',
          subtitle: 'Works while PrivateLM is running',
          trailing: Switch(
            value: on,
            onChanged: _token.text.trim().isEmpty
                ? null
                : (value) async {
                    await _service.setTelegram(on: value, token: _token.text);
                    if (mounted) setState(() {});
                  },
          ),
        ),
        if (on)
          telegram.chat.isEmpty
              ? AppRow(
                  title: 'Send this code to your bot',
                  subtitle: 'Only the chat that knows it can control the phone',
                  trailing: SelectableText(telegram.pairingCode, style: t.title))
              : AppRow(
                  title: 'Paired',
                  subtitle: 'Chat ${telegram.chat}',
                  trailing: PillButton(
                      label: 'Unpair',
                      destructive: true,
                      onPressed: _service.unpairTelegram)),
      ]),
      if (telegram.error.isNotEmpty) ...[
        const SizedBox(height: 8),
        AppNotice(telegram.error, color: t.red),
      ],
      const SectionFootnote('Tasks, results and screenshots pass through '
          'Telegram. Bot chats are not end-to-end encrypted.'),
    ]);
  }
}
