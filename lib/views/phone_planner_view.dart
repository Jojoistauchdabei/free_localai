import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:intl/intl.dart';

import '../core/ui.dart';
import '../services/phone_agent/phone_agent_service.dart';
import '../services/phone_agent/phone_planner.dart';

/// To-dos, reminders and notes.
class PhonePlannerView extends StatefulWidget {
  const PhonePlannerView({super.key});

  @override
  State<PhonePlannerView> createState() => _PhonePlannerViewState();
}

class _PhonePlannerViewState extends State<PhonePlannerView> {
  final _service = Get.find<PhoneAgentService>();
  var _kind = PlannerKind.task;
  String _search = '';

  PhonePlanner get _planner => _service.planner;

  Future<void> _add() async {
    final title = TextEditingController(), body = TextEditingController();
    var important = false;
    var at = DateTime.now().add(const Duration(hours: 1));
    final kind = _kind;
    final saved = await showAppSheet<bool>(
      context,
      title: switch (kind) {
        PlannerKind.task => 'New task',
        PlannerKind.reminder => 'New reminder',
        PlannerKind.note => 'New note',
      },
      builder: (sheet) => StatefulBuilder(
        builder: (sheet, update) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                  controller: title,
                  autofocus: true,
                  onChanged: (_) => update(() {}),
                  decoration: appInputDecoration(sheet, label: 'Title')),
              if (kind == PlannerKind.note) ...[
                const SizedBox(height: 12),
                TextField(
                    controller: body,
                    minLines: 4,
                    maxLines: 10,
                    decoration: appInputDecoration(sheet, label: 'Text')),
              ],
              if (kind == PlannerKind.task)
                SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Important'),
                    value: important,
                    onChanged: (value) => update(() => important = value)),
              if (kind == PlannerKind.reminder)
                AppRow(
                  icon: Icons.schedule_rounded,
                  title: DateFormat.yMMMEd().add_Hm().format(at),
                  chevron: true,
                  onTap: () async {
                    final picked = await _pickTime(sheet, at);
                    if (picked != null) update(() => at = picked);
                  },
                ),
              const SizedBox(height: 16),
              PrimaryButton(
                  label: 'Save',
                  onPressed: title.text.trim().isEmpty ||
                          (kind == PlannerKind.reminder &&
                              !at.isAfter(DateTime.now()))
                      ? null
                      : () => Navigator.pop(sheet, true)),
            ]),
      ),
    );
    if (saved == true) {
      final shown = await _planner.add(kind, title.text,
          body: body.text,
          at: kind == PlannerKind.reminder ? at : null,
          important: important);
      if (!shown) {
        showToast('Saved, but it may be late or silent',
            'Allow notifications and alarms for PrivateLM in the app info.',
            tone: ToastTone.warning);
      }
    }
    // The closing sheet still shows the fields for a moment.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Future<void>.delayed(const Duration(milliseconds: 400), () {
        title.dispose();
        body.dispose();
      });
    });
  }

  static Future<DateTime?> _pickTime(BuildContext context, DateTime at) async {
    final now = DateTime.now();
    final day = await showDatePicker(
        context: context,
        initialDate: at.isBefore(now) ? now : at,
        firstDate: now,
        lastDate: DateTime(now.year + 5));
    if (day == null || !context.mounted) return null;
    final time = await showTimePicker(
        context: context, initialTime: TimeOfDay.fromDateTime(at));
    if (time == null) return null;
    return DateTime(day.year, day.month, day.day, time.hour, time.minute);
  }

  Future<void> _openCalendar(PlannerItem item) async {
    try {
      await _service.device.openCalendar(item.title, item.at!);
    } catch (_) {
      showToast('No calendar app found', '', tone: ToastTone.warning);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    return Scaffold(
      backgroundColor: t.bg,
      appBar: appScreenBar(context, title: 'Planner', showBack: true, actions: [
        AppBarIcon(icon: Icons.add_rounded, tooltip: 'Add', onPressed: _add),
      ]),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: _planner,
          builder: (context, _) {
            final items = _planner.of(_kind,
                search: _kind == PlannerKind.note ? _search : '');
            return ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              children: [
                AppSegmented<PlannerKind>(
                    items: const [
                      (PlannerKind.task, 'Tasks'),
                      (PlannerKind.reminder, 'Reminders'),
                      (PlannerKind.note, 'Notes'),
                    ],
                    selected: _kind,
                    onChanged: (kind) => setState(() => _kind = kind)),
                const SizedBox(height: 12),
                if (_kind == PlannerKind.note) ...[
                  TextField(
                      onChanged: (value) => setState(() => _search = value),
                      decoration: appInputDecoration(context,
                          hint: 'Search notes',
                          prefix: const Icon(Icons.search_rounded))),
                  const SizedBox(height: 12),
                ],
                if (items.isEmpty)
                  Padding(
                      padding: const EdgeInsets.symmetric(vertical: 32),
                      child: Text('Nothing here yet.',
                          textAlign: TextAlign.center, style: t.caption))
                else
                  AppGroup(children: [
                    for (final item in items) _row(t, item),
                  ]),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _row(AppTokens t, PlannerItem item) => AppRow(
        key: ValueKey(item.id),
        leading: switch (item.kind) {
          PlannerKind.task => Checkbox(
              value: item.done, onChanged: (_) => _planner.toggle(item)),
          PlannerKind.reminder => IconBadge(
              item.at!.isBefore(DateTime.now())
                  ? Icons.history_rounded
                  : Icons.schedule_rounded),
          PlannerKind.note => null,
        },
        title: item.title,
        subtitle: switch (item.kind) {
          PlannerKind.task => item.important ? 'Important' : null,
          PlannerKind.reminder =>
            '${DateFormat.yMMMEd().add_Hm().format(item.at!)}'
                '${item.at!.isBefore(DateTime.now()) ? ' (past)' : ''}',
          PlannerKind.note => item.body,
        },
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          if (item.kind == PlannerKind.reminder)
            IconButton(
                tooltip: 'Add to calendar',
                icon: const Icon(Icons.event_outlined, size: 20),
                onPressed: () => _openCalendar(item)),
          IconButton(
              tooltip: 'Delete "${item.title}"',
              icon: const Icon(Icons.delete_outline_rounded, size: 20),
              onPressed: () => _planner.remove(item)),
        ]),
      );
}
