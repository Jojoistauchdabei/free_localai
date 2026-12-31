import 'dart:convert';

import 'phone_step.dart';

/// Reads and writes one text value. Hive in the app, a map in tests.
abstract class PhoneStore {
  String? read(String key);
  Future<void> write(String key, String value);
}

List<T> _decode<T>(String? raw, T Function(Map<String, dynamic>) read) {
  if (raw == null) return [];
  try {
    return [
      for (final entry in jsonDecode(raw) as List)
        read(Map<String, dynamic>.from(entry as Map)),
    ];
  } catch (_) {
    return []; // Written by another version: start over.
  }
}

/// The steps that once finished a task. They run again without the model.
class PhoneSkill {
  const PhoneSkill(this.goal, this.steps, {this.uses = 0});

  final String goal;

  /// Taps carry the label they hit in `label`: numbers change per screen.
  final List<PhoneStep> steps;
  final int uses;

  static String key(String goal) =>
      goal.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

  Map<String, dynamic> toJson() => {
        'goal': goal,
        'uses': uses,
        'steps': [for (final step in steps) step.toJson()],
      };

  static PhoneSkill fromJson(Map<String, dynamic> json) => PhoneSkill(
      json['goal'] as String,
      [
        for (final step in json['steps'] as List)
          PhoneStep.fromJson(step as Map),
      ],
      uses: json['uses'] as int? ?? 0);
}

enum PhoneOutcome { done, failed, stopped }

class PhoneRun {
  const PhoneRun({
    required this.goal,
    required this.outcome,
    required this.result,
    required this.startedAt,
    required this.log,
  });

  final String goal, result;
  final PhoneOutcome outcome;
  final DateTime startedAt;
  final List<String> log;

  Map<String, dynamic> toJson() => {
        'goal': goal,
        'outcome': outcome.name,
        'result': result,
        'startedAt': startedAt.toIso8601String(),
        'log': log,
      };

  static PhoneRun fromJson(Map<String, dynamic> json) => PhoneRun(
      goal: json['goal'] as String,
      outcome: PhoneOutcome.values.byName(json['outcome'] as String),
      result: json['result'] as String,
      startedAt: DateTime.parse(json['startedAt'] as String),
      log: (json['log'] as List).cast<String>());
}

/// Past tasks and remembered step sequences, kept on this phone.
class PhoneMemory {
  PhoneMemory(this._store)
      : runs = _decode(_store.read(_runsKey), PhoneRun.fromJson),
        skills = _decode(_store.read(_skillsKey), PhoneSkill.fromJson);

  static const _runsKey = 'phone_agent_runs';
  static const _skillsKey = 'phone_agent_skills';
  final PhoneStore _store;
  final List<PhoneRun> runs;
  final List<PhoneSkill> skills;

  /// Only the same task counts. "Write to Anna" must never replay the steps
  /// of "Write to Ben", however similar the two sentences are.
  PhoneSkill? skillFor(String goal) {
    for (final skill in skills) {
      if (PhoneSkill.key(skill.goal) == PhoneSkill.key(goal)) return skill;
    }
    return null;
  }

  Future<void> remember(PhoneSkill skill) {
    skills
      ..removeWhere((s) => PhoneSkill.key(s.goal) == PhoneSkill.key(skill.goal))
      ..insert(0, skill);
    if (skills.length > 50) skills.removeRange(50, skills.length);
    return _saveSkills();
  }

  Future<void> forget(PhoneSkill skill) {
    skills
        .removeWhere((s) => PhoneSkill.key(s.goal) == PhoneSkill.key(skill.goal));
    return _saveSkills();
  }

  Future<void> addRun(PhoneRun run) {
    runs.insert(0, run);
    if (runs.length > 50) runs.removeRange(50, runs.length);
    return _saveRuns();
  }

  Future<void> deleteRun(PhoneRun run) {
    runs.remove(run);
    return _saveRuns();
  }

  Future<void> _saveRuns() =>
      _store.write(_runsKey, jsonEncode([for (final r in runs) r.toJson()]));
  Future<void> _saveSkills() => _store.write(
      _skillsKey, jsonEncode([for (final s in skills) s.toJson()]));
}
