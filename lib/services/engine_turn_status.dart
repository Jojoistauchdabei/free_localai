import 'package:flutter/foundation.dart';

enum EngineTurnPhase {
  idle,

  /// Handed to the engine, which has not reported anything yet.
  starting,

  /// Reading the prompt.
  reading,
  answering,

  /// Cancelled, but the engine has not confirmed it yet.
  stopping,

  /// The last turn was cancelled. Kept until the next one starts.
  stopped,
}

/// What the local engine reports about its current turn: phase, token
/// counters and time. Never holds text, and nothing here is an estimate.
class EngineTurnStatus extends ChangeNotifier {
  EngineTurnStatus({Duration Function()? elapsed})
      : _elapsed = elapsed ?? _monotonic();

  /// The app runs one local engine at a time.
  static EngineTurnStatus current = EngineTurnStatus();

  static Duration Function() _monotonic() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  final Duration Function() _elapsed;
  Duration _began = Duration.zero;
  Duration? _ended;

  EngineTurnPhase get phase => _phase;
  EngineTurnPhase _phase = EngineTurnPhase.idle;

  /// Prompt tokens in place as last reported, including those reused from the
  /// cache, out of [total]. Null until the engine reports them.
  int? get read => _read;
  int? _read;
  int? get total => _total;
  int? _total;

  /// Whether the engine began to answer in this turn.
  bool get answered => _answered;
  bool _answered = false;

  bool get isRunning =>
      _phase != EngineTurnPhase.idle && _phase != EngineTurnPhase.stopped;

  /// Time since the turn was handed to the engine.
  Duration get duration => (_ended ?? _elapsed()) - _began;

  void begin() {
    _began = _elapsed();
    _ended = _read = _total = null;
    _answered = false;
    _set(EngineTurnPhase.starting);
  }

  /// Takes the engine's counters as they are; ignores impossible ones.
  void progress(Object? read, Object? total) {
    if (!isRunning || _answered) return;
    if (read is! int || total is! int || read < 0 || read > total) return;
    _read = read;
    _total = total;
    _set(_phase == EngineTurnPhase.stopping
        ? EngineTurnPhase.stopping
        : EngineTurnPhase.reading);
  }

  void answering() {
    if (!isRunning || _answered || _phase == EngineTurnPhase.stopping) return;
    _answered = true;
    _set(EngineTurnPhase.answering);
  }

  void stopping() {
    if (isRunning) _set(EngineTurnPhase.stopping);
  }

  /// The engine is done with the turn, or gone.
  void end({bool stopped = false}) {
    if (!isRunning) return;
    _ended = _elapsed();
    _set(stopped ? EngineTurnPhase.stopped : EngineTurnPhase.idle);
  }

  void _set(EngineTurnPhase phase) {
    _phase = phase;
    notifyListeners();
  }
}
