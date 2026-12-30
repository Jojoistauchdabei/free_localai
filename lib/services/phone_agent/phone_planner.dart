import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'phone_memory.dart';

enum PlannerKind { task, reminder, note }

class PlannerItem {
  PlannerItem({
    required this.id,
    required this.kind,
    required this.title,
    this.body = '',
    this.at,
    this.important = false,
    this.done = false,
  });

  final int id;
  final PlannerKind kind;
  final String title, body;
  final DateTime? at;
  final bool important;
  bool done;

  Map<String, dynamic> toJson() => {
        'id': id,
        'kind': kind.name,
        'title': title,
        'body': body,
        'at': at?.toIso8601String(),
        'important': important,
        'done': done,
      };

  static PlannerItem fromJson(Map<String, dynamic> json) => PlannerItem(
      id: json['id'] as int,
      kind: PlannerKind.values.byName(json['kind'] as String),
      title: json['title'] as String,
      body: json['body'] as String,
      at: json['at'] == null ? null : DateTime.parse(json['at'] as String),
      important: json['important'] == true,
      done: json['done'] == true);
}

/// To-dos, reminders and notes, kept on this phone.
class PhonePlanner extends ChangeNotifier {
  PhonePlanner(this._store, {required this.schedule, required this.cancel}) {
    try {
      _items.addAll([
        for (final item in jsonDecode(_store.read(_key) ?? '[]') as List)
          PlannerItem.fromJson(Map<String, dynamic>.from(item as Map)),
      ]);
    } catch (error) {
      debugPrint('Planner: $error');
    }
  }

  static const _key = 'phone_agent_planner';
  final PhoneStore _store;

  /// Shows the reminder at its time. False when Android does not allow that
  /// or only allows it late.
  final Future<bool> Function(PlannerItem item) schedule;
  final Future<void> Function(int id) cancel;
  final _items = <PlannerItem>[];

  List<PlannerItem> of(PlannerKind kind, {String search = ''}) {
    final words = search.toLowerCase().trim();
    final found = [
      for (final item in _items)
        if (item.kind == kind &&
            '${item.title}\n${item.body}'.toLowerCase().contains(words))
          item,
    ];
    switch (kind) {
      case PlannerKind.task:
        int rank(PlannerItem i) => (i.done ? 2 : 0) + (i.important ? 0 : 1);
        found.sort((a, b) => rank(a) != rank(b)
            ? rank(a).compareTo(rank(b))
            : b.id.compareTo(a.id));
      case PlannerKind.reminder:
        found.sort((a, b) => a.at!.compareTo(b.at!));
      case PlannerKind.note:
        found.sort((a, b) => b.id.compareTo(a.id));
    }
    return found;
  }

  /// False when a reminder was saved but will come late or not at all.
  Future<bool> add(PlannerKind kind, String title,
      {String body = '', DateTime? at, bool important = false}) async {
    // Notification ids are 32-bit.
    final id =
        _items.fold(0, (top, item) => item.id > top ? item.id : top) + 1;
    final item = PlannerItem(
        id: id,
        kind: kind,
        title: title.trim(),
        body: body.trim(),
        at: at,
        important: important);
    _items.add(item);
    await _save();
    return kind != PlannerKind.reminder || await schedule(item);
  }

  Future<void> toggle(PlannerItem item) {
    item.done = !item.done;
    return _save();
  }

  Future<void> remove(PlannerItem item) async {
    _items.remove(item);
    if (item.kind == PlannerKind.reminder) await cancel(item.id);
    await _save();
  }

  Future<void> _save() async {
    notifyListeners();
    await _store.write(
        _key, jsonEncode([for (final item in _items) item.toJson()]));
  }
}
