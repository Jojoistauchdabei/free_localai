import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../core/redact.dart';

/// What a single API request is doing right now.
enum ServerRequestPhase {
  /// The request body is still being read and checked.
  receiving,

  /// Accepted, but the model is still finishing something else.
  waiting,

  /// The engine has the prompt; no output yet.
  processing,

  /// Output is being produced.
  generating,
  completed,
  cancelled,
  failed;

  bool get isFinished => index >= completed.index;
}

/// Which engine answers a request. Decides what can honestly be measured.
enum ServerEngine {
  /// llama.cpp: every callback is exactly one token.
  llama('llama.cpp', countsTokens: true, observable: true),

  /// LiteRT-LM hands over text chunks, not tokens.
  litert('LiteRT-LM', countsTokens: false, observable: true),

  /// Hands over text chunks and may revise them.
  localmaxxer('LocalMaxxer', countsTokens: false, observable: true),

  /// Gemini Nano / Apple Intelligence.
  system('System AI', countsTokens: false, observable: false),

  /// Runs on another device; its queue and prompt processing are not visible.
  mesh('Mesh device', countsTokens: false, observable: false);

  const ServerEngine(this.label,
      {required this.countsTokens, required this.observable});

  final String label;
  final bool countsTokens;

  /// Whether the moment the engine starts on a request can be observed.
  final bool observable;
}

/// One line in the activity list. Never contains prompt or output text.
class ServerMonitorEvent {
  const ServerMonitorEvent(this.at, this.message,
      {this.requestId, this.phase});

  final DateTime at;
  final String message;
  final String? requestId;
  final ServerRequestPhase? phase;
}

/// Live view of the API server: running requests, a short history and an
/// activity list.
///
/// Everything lives in memory only and is bounded. Request and response text
/// is not stored at all unless [captureContent] is switched on, and then only
/// for requests from this device, masked and truncated. Nothing here is
/// logged, persisted, exported or reachable over the network.
class ServerMonitor extends ChangeNotifier {
  ServerMonitor({
    this.maxFinished = 50,
    this.maxEvents = 100,
    this.maxPreviewChars = 4000,
    this.outputInterval = const Duration(milliseconds: 250),
    Duration Function()? elapsed,
  }) : _elapsed = elapsed ?? _monotonic();

  final int maxFinished;
  final int maxEvents;
  final int maxPreviewChars;

  /// Token updates are batched to at most one notification per interval.
  final Duration outputInterval;

  final Duration Function() _elapsed;
  final _active = <ServerRequest>[];
  final _finished = ListQueue<ServerRequest>();
  final _events = ListQueue<ServerMonitorEvent>();
  Timer? _outputTimer;
  bool _captureContent = false;
  bool _disposed = false;

  /// Extra literal values to mask, e.g. the API key currently in use.
  Iterable<String> Function() secrets = () => const [];

  static Duration Function() _monotonic() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  /// Oldest first, i.e. in the order they arrived.
  List<ServerRequest> get active => List.unmodifiable(_active);

  /// Newest first.
  List<ServerRequest> get finished => List.unmodifiable(_finished);

  /// Newest first.
  List<ServerMonitorEvent> get events => List.unmodifiable(_events);

  /// Off by default and deliberately not persisted.
  bool get captureContent => _captureContent;

  set captureContent(bool value) {
    if (value == _captureContent) return;
    _captureContent = value;
    if (!value) {
      for (final request in [..._active, ..._finished]) {
        request._forgetContent();
      }
    }
    _notify();
  }

  ServerRequest begin({
    required String id,
    required String endpoint,
    required bool fromThisDevice,
  }) {
    final request = ServerRequest._(this, id, endpoint, fromThisDevice);
    _active.add(request);
    _event('Request received', request);
    _notify();
    return request;
  }

  /// Something that concerns the server rather than one request.
  void note(String message) {
    _event(message);
    _notify();
  }

  void cancelActive(String reason) {
    for (final request in active) {
      request.cancel(reason);
    }
  }

  /// Drops the history and activity list; running requests stay.
  void clearHistory() {
    _finished.clear();
    _events.clear();
    _notify();
  }

  void _event(String message, [ServerRequest? request]) {
    _events.addFirst(ServerMonitorEvent(DateTime.now(), message,
        requestId: request?.id, phase: request?.phase));
    while (_events.length > maxEvents) {
      _events.removeLast();
    }
  }

  void _finish(ServerRequest request) {
    if (!_active.remove(request)) return;
    _finished.addFirst(request);
    while (_finished.length > maxFinished) {
      _finished.removeLast();
    }
  }

  void _notify() {
    if (_disposed) return;
    _outputTimer?.cancel();
    _outputTimer = null;
    notifyListeners();
  }

  void _notifyOutput() {
    if (_disposed) return;
    _outputTimer ??= Timer(outputInterval, _notify);
  }

  @override
  void dispose() {
    _disposed = true;
    _outputTimer?.cancel();
    super.dispose();
  }
}

/// A request as seen by the server. The server feeds it; the UI only reads.
class ServerRequest {
  ServerRequest._(this._monitor, this.id, this.endpoint, this.fromThisDevice)
      : receivedAt = DateTime.now(),
        _received = _monitor._elapsed() {
    _phaseStarted = _received;
  }

  final ServerMonitor _monitor;

  /// Same id the client gets back in the response.
  final String id;
  final String endpoint;

  /// Content of requests from other devices is never recorded.
  final bool fromThisDevice;
  final DateTime receivedAt;

  ServerRequestPhase _phase = ServerRequestPhase.receiving;
  ServerRequestPhase get phase => _phase;

  /// What the request was doing when it ended; null while it is running.
  ServerRequestPhase? get endedDuring => _endedDuring;
  ServerRequestPhase? _endedDuring;

  ServerEngine? engine;
  String? model;
  String? requestedModel;
  bool? streaming;

  /// Limit the client asked for, not necessarily the one the engine applies.
  int? requestedMaxTokens;
  int? messageCount;
  int? promptChars;
  int? systemChars;
  int? httpStatus;

  /// Why the request failed or was cancelled.
  String? reason;

  final Duration _received;
  late Duration _phaseStarted;
  Duration? _submitted;
  Duration? _engineStarted;
  Duration? _firstOutput;
  Duration? _lastOutput;
  Duration? _ended;
  int _pieces = 0;
  bool _mergedPieces = false;
  int outputChars = 0;

  _Preview? _prompt;
  _Preview? _output;

  /// Decided once, when the prompt arrives. Text that passed while previews
  /// were off, or that was wiped, can therefore never show up later.
  bool _recording = false;

  final _onEnd = <void Function()>[];

  bool get isFinished => _phase.isFinished;

  // ── Measurements. null = not known, never an estimate. ──

  Duration get duration => (_ended ?? _monitor._elapsed()) - _received;

  /// Time in the current phase, or in the last one before the request ended.
  Duration get phaseTime => (_ended ?? _monitor._elapsed()) - _phaseStarted;

  /// Time spent waiting for the model to become free.
  Duration? get waitTime {
    final from = _submitted;
    if (from == null || !(engine?.observable ?? false)) return null;
    final to = _engineStarted ?? _ended;
    if (to != null) return to - from;
    return _phase == ServerRequestPhase.waiting
        ? _monitor._elapsed() - from
        : null;
  }

  /// Engine start until first output, i.e. prompt processing.
  Duration? get processingTime {
    final from = _engineStarted;
    if (from == null) return null;
    return (_firstOutput ?? _ended ?? _monitor._elapsed()) - from;
  }

  /// Request received until first output.
  Duration? get timeToFirstOutput {
    final first = _firstOutput;
    return first == null ? null : first - _received;
  }

  /// Exact for llama.cpp; null for engines that don't deliver single tokens.
  int? get outputTokens =>
      (engine?.countsTokens ?? false) && !_mergedPieces ? _pieces : null;

  /// Generation speed after the first token, so prompt processing and
  /// waiting don't distort it.
  double? get tokensPerSecond {
    final tokens = outputTokens;
    final first = _firstOutput;
    final last = _lastOutput;
    if (tokens == null || tokens < 2 || first == null || last == null) {
      return null;
    }
    final micros = (last - first).inMicroseconds;
    return micros <= 0 ? null : (tokens - 1) * 1e6 / micros;
  }

  String? get promptPreview => _prompt?.read(finished: true);
  String? get outputPreview => _output?.read(finished: isFinished);
  bool get promptTruncated => _prompt?.truncated ?? false;
  bool get outputTruncated => _output?.truncated ?? false;

  // ── Fed by the server ──

  void bodyRead({String? requestedModel, bool? streaming}) {
    this.requestedModel = _shortLabel(requestedModel);
    this.streaming = streaming ?? false;
    _monitor._notify();
  }

  /// The prompt is valid and about to be handed to [engine].
  ///
  /// [mergesPieces] is set when stop sequences are used: held-back text can
  /// then arrive as one piece, so counting pieces would undercount tokens.
  void submitted({
    required ServerEngine engine,
    required String model,
    required String prompt,
    String? systemPrompt,
    int messageCount = 1,
    int? maxTokens,
    bool mergesPieces = false,
  }) {
    if (isFinished) return;
    this.engine = engine;
    this.model = _shortLabel(model);
    this.messageCount = messageCount;
    promptChars = prompt.length;
    systemChars = systemPrompt?.length;
    requestedMaxTokens = maxTokens;
    _mergedPieces = mergesPieces;
    _recording = _monitor._captureContent && fromThisDevice;
    if (_recording) {
      _prompt = _newPreview(keepStart: true)..add(prompt);
    }
    _submitted = _monitor._elapsed();
    _setPhase(
        engine.observable
            ? ServerRequestPhase.waiting
            : ServerRequestPhase.processing,
        engine.observable ? null : 'Sent to ${engine.label}');
  }

  void engineStarted() {
    if (isFinished || _engineStarted != null) return;
    _engineStarted = _monitor._elapsed();
    _setPhase(ServerRequestPhase.processing, 'Processing prompt');
  }

  /// [text] is what the client receives. [generated] is false for text that
  /// is not a fresh piece from the engine (e.g. a flushed remainder).
  void output(String text, {bool generated = true}) {
    if (isFinished) return;
    final now = _monitor._elapsed();
    if (generated) {
      _pieces++;
      _lastOutput = now;
    }
    outputChars += text.length;
    if (_firstOutput == null) {
      _firstOutput = now;
      _setPhase(ServerRequestPhase.generating, 'First output');
    }
    if (_recording) (_output ??= _newPreview()).add(text);
    _monitor._notifyOutput();
  }

  /// [text] replaces the collected output when the answer is sent in one go.
  void complete({String? text, int? status}) {
    if (isFinished) return;
    httpStatus = status;
    if (text != null) {
      outputChars = text.length;
      if (_recording) _output = _newPreview()..add(text);
    }
    _end(ServerRequestPhase.completed, 'Completed');
  }

  void cancel(String reason) {
    if (isFinished) return;
    this.reason = reason;
    _end(ServerRequestPhase.cancelled, 'Cancelled: $reason');
  }

  void fail(String reason, {int? status}) {
    if (isFinished) return;
    httpStatus = status;
    this.reason = _shortLabel(reason, 200);
    _end(ServerRequestPhase.failed, 'Failed: ${this.reason}');
  }

  /// Runs [callback] once the request ends, or now if it already has.
  void onEnd(void Function() callback) =>
      isFinished ? callback() : _onEnd.add(callback);

  void _end(ServerRequestPhase phase, String event) {
    _ended = _monitor._elapsed();
    _endedDuring = _phase;
    _phase = phase;
    _prompt?.seal();
    _output?.seal();
    _monitor._finish(this);
    for (final callback in _onEnd) {
      callback();
    }
    _onEnd.clear();
    _monitor._event(event, this);
    _monitor._notify();
  }

  void _setPhase(ServerRequestPhase phase, String? event) {
    _phase = phase;
    _phaseStarted = _monitor._elapsed();
    if (event != null) _monitor._event(event, this);
    _monitor._notify();
  }

  void _forgetContent() {
    _prompt = null;
    _output = null;
    _recording = false;
  }

  _Preview _newPreview({bool keepStart = false}) => _Preview(
      _monitor.maxPreviewChars, _mask,
      keepStart: keepStart);

  String _mask(String text) =>
      maskPreview(text, secrets: _monitor.secrets());

  String? _shortLabel(String? value, [int max = 80]) {
    if (value == null) return null;
    final masked = _mask(value.length > 1000 ? value.substring(0, 1000) : value)
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return masked.length > max ? '${masked.substring(0, max)}…' : masked;
  }
}

final _previewRules = <(RegExp, String)>[
  // Kept idempotent: the BEGIN line survives, so a key that is still being
  // streamed stays masked until its END line arrives.
  (
    RegExp(r'(-----BEGIN [A-Z ]*PRIVATE KEY-----)[\s\S]*?'
        r'(-----END [A-Z ]*PRIVATE KEY-----|$)'),
    '[REDACTED]',
  ),
  (
    RegExp(r'''((?:pass(?:word|wort|phrase)?|passwd|pwd|kennwort|secret|token|api[_-]?key|access[_-]?key)["']?\s*[:=]\s*["']?)[^\s"',;}]+''',
        caseSensitive: false),
    '[REDACTED]',
  ),
  (
    RegExp(r'((?:password|passwort|passphrase|kennwort)\s+(?:is|ist|lautet)\s+)\S+',
        caseSensitive: false),
    '[REDACTED]',
  ),
  (RegExp(r'\b(gh[pousr]_|github_pat_|glpat-|xox[abprs]-|hf_)[A-Za-z0-9_\-]{8,}'),
      '[REDACTED]'),
  (RegExp(r'\b(AKIA|ASIA)[A-Z0-9]{12,}'), '[REDACTED]'),
  (RegExp(r'\b(eyJ)[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]+(?:\.[A-Za-z0-9_\-]*)?'),
      '[REDACTED]'),
  (RegExp(r'(://)[^\s/@]+:[^\s/@]+(?=@)'), '[REDACTED]'),
  (RegExp(r'()[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}'), '[EMAIL]'),
  (RegExp(r'()\b[A-Z]{2}\d{2}(?: ?[A-Z0-9]{4}){3,7}(?: ?[A-Z0-9]{1,3})?\b'),
      '[IBAN]'),
  (RegExp(r'()\b\d(?:[ \-]?\d){12,18}\b'), '[NUMBER]'),
];

/// Best-effort masking of credentials and obvious personal identifiers. It
/// recognises common formats only, which is why previews stay opt-in.
@visibleForTesting
String maskPreview(String text, {Iterable<String> secrets = const []}) {
  var out = text;
  for (final secret in secrets) {
    if (secret.length >= 4) out = out.replaceAll(secret, '[REDACTED]');
  }
  out = redactSecrets(out);
  for (final (pattern, label) in _previewRules) {
    out = out.replaceAllMapped(pattern, (m) => '${m[1]}$label');
  }
  return out;
}

/// Bounded text that is only ever handed out masked.
class _Preview {
  _Preview(this.limit, this._mask, {this.keepStart = false});

  final int limit;
  final bool keepStart;
  final String Function(String) _mask;
  var _buffer = StringBuffer();
  String? _sealed;
  bool truncated = false;

  static final _lastWord = RegExp(r'[!-~]+$');

  void add(String text) {
    if (keepStart) {
      final room = limit * 4 - _buffer.length;
      if (text.length > room) truncated = true;
      if (room > 0) {
        _buffer.write(text.length > room ? text.substring(0, room) : text);
      }
      return;
    }
    _buffer.write(text);
    if (_buffer.length > limit * 4) _compact();
  }

  /// Masks before cutting, so a cut can never separate a secret from the
  /// prefix that identifies it. The unfinished last word stays raw.
  void _compact() {
    final raw = _buffer.toString();
    final open = _lastWord.firstMatch(raw)?.start ?? raw.length;
    // One endless word: nothing sensible to show, so drop it.
    final word = raw.length - open > limit ? '[…]' : raw.substring(open);
    var head = _mask(raw.substring(0, open));
    if (head.length > limit) {
      head = head.substring(_safeStart(head, head.length - limit));
      truncated = true;
    }
    _buffer = StringBuffer(head)..write(word);
  }

  /// Nothing more will come: keep the masked text only.
  void seal() {
    _sealed = read(finished: true);
    _buffer = StringBuffer();
  }

  String read({required bool finished}) {
    final sealed = _sealed;
    if (sealed != null) return sealed;
    var raw = _buffer.toString();
    // A half-streamed key can't be recognised yet, so wait for the word end.
    if (!finished || (keepStart && truncated)) {
      raw = raw.replaceFirst(_lastWord, '');
    }
    final masked = _mask(raw);
    if (masked.length <= limit) return masked;
    truncated = true;
    return keepStart
        ? masked.substring(0, _safeStart(masked, limit))
        : masked.substring(_safeStart(masked, masked.length - limit));
  }

  /// Never cut a surrogate pair in half.
  static int _safeStart(String text, int index) {
    final unit = text.codeUnitAt(index);
    return unit >= 0xDC00 && unit <= 0xDFFF ? index + 1 : index;
  }
}
