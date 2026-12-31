import 'dart:async';
import 'dart:collection';

/// Identifies one running answer.
///
/// Several chats can generate at the same time, so stopping "the" generation
/// is not enough: each request carries its own handle, and cancelling it only
/// ends that request. Engines register how to abort through [onCancel].
class GenerationHandle {
  bool _cancelled = false;
  final _callbacks = <void Function()>[];

  /// Called with true when the request has to wait in line, and with false
  /// once the engine starts on it.
  void Function(bool waiting)? onWaiting;

  int tokenCount = 0;
  double tokensPerSecond = 0;
  DateTime? _firstTokenAt;

  /// Counts reported by the engine, null when it does not report them.
  int? promptTokens;
  int? completionTokens;

  /// The answer ended at the token limit, not by itself.
  bool truncated = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final callbacks = List.of(_callbacks);
    _callbacks.clear();
    for (final callback in callbacks) {
      callback();
    }
  }

  /// Runs [callback] on cancel (immediately when already cancelled). The
  /// returned function unregisters it; call it once the request has ended.
  void Function() onCancel(void Function() callback) {
    if (_cancelled) {
      callback();
      return () {};
    }
    _callbacks.add(callback);
    return () => _callbacks.remove(callback);
  }

  /// Per-request speed; the engine-wide numbers mix parallel answers.
  void countToken() {
    final now = DateTime.now();
    final first = _firstTokenAt ??= now;
    tokenCount++;
    final seconds = now.difference(first).inMilliseconds / 1000.0;
    if (seconds > 0) tokensPerSecond = tokenCount / seconds;
  }
}

/// First-in-first-out admission for engines that can only serve a limited
/// number of answers at once. Waiting requests keep their place in line and
/// can be cancelled without disturbing the running ones.
class GenerationGate {
  GenerationGate([this._limit = 1]);

  int _limit;
  int _active = 0;
  final _waiting = ListQueue<Completer<bool>>();

  int get limit => _limit;
  int get active => _active;
  int get waiting => _waiting.length;
  bool get isIdle => _active == 0 && _waiting.isEmpty;

  set limit(int value) {
    _limit = value < 1 ? 1 : value;
    _admit();
  }

  /// Completes with true once a slot is free, false when [handle] was
  /// cancelled first. Every true must be paired with one [leave].
  Future<bool> enter(GenerationHandle handle) async {
    if (handle.isCancelled) return false;
    if (_active < _limit && _waiting.isEmpty) {
      _active++;
      return true;
    }
    final turn = Completer<bool>();
    _waiting.add(turn);
    handle.onWaiting?.call(true);
    final unregister = handle.onCancel(() {
      if (_waiting.remove(turn)) turn.complete(false);
    });
    final admitted = await turn.future;
    unregister();
    if (admitted && handle.isCancelled) {
      leave();
      return false;
    }
    return admitted;
  }

  void leave() {
    _active--;
    _admit();
  }

  /// Runs [body] in a slot, or returns null when cancelled while waiting.
  Future<T?> run<T>(GenerationHandle handle, Future<T> Function() body) async {
    if (!await enter(handle)) return null;
    try {
      handle.onWaiting?.call(false);
      return await body();
    } finally {
      leave();
    }
  }

  void _admit() {
    while (_active < _limit && _waiting.isNotEmpty) {
      _active++;
      _waiting.removeFirst().complete(true);
    }
  }
}
