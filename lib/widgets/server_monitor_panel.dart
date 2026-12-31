import 'dart:async';

import 'package:flutter/material.dart';

import '../core/ui.dart';
import '../services/server_monitor.dart';

/// What the server as a whole is up to, apart from the individual requests.
class ServerActivity {
  const ServerActivity({
    this.running = false,
    this.starting = false,
    this.canServe = false,
    this.loadingModel,
    this.loadProgress = 0,
    this.otherSource = '',
    this.contextUsed = 0,
    this.contextTotal = 0,
    this.error,
  });

  final bool running;
  final bool starting;

  /// A local or built-in model is ready.
  final bool canServe;

  /// Name of the model being loaded, null when none is.
  final String? loadingModel;
  final double loadProgress;

  /// Who else is using the local model ('chat', 'agent', …); empty if nobody.
  final String otherSource;

  final int contextUsed;
  final int contextTotal;
  final String? error;
}

enum _Filter {
  all('All'),
  active('Active'),
  completed('Completed'),
  cancelled('Cancelled'),
  failed('Failed');

  const _Filter(this.label);
  final String label;

  bool matches(ServerRequest r) => switch (this) {
        all => true,
        active => !r.isFinished,
        completed => r.phase == ServerRequestPhase.completed,
        cancelled => r.phase == ServerRequestPhase.cancelled,
        failed => r.phase == ServerRequestPhase.failed,
      };
}

/// Live overview of the API server. Read-only: opening, closing or scrolling
/// it never affects a request.
class ServerMonitorPanel extends StatefulWidget {
  const ServerMonitorPanel(
      {super.key, required this.monitor, required this.activity});

  final ServerMonitor monitor;
  final ServerActivity activity;

  @override
  State<ServerMonitorPanel> createState() => _ServerMonitorPanelState();
}

class _ServerMonitorPanelState extends State<ServerMonitorPanel>
    with AutomaticKeepAliveClientMixin {
  static const _pageSize = 10;

  final _expanded = <String>{};
  var _filter = _Filter.all;
  var _showAll = false;
  var _visible = false;
  Timer? _clock;

  @override
  bool get wantKeepAlive => true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The tab bar keeps every tab alive: do no work while another one shows.
    final visible = Visibility.of(context);
    if (visible == _visible) return;
    _visible = visible;
    if (visible) {
      widget.monitor.addListener(_changed);
    } else {
      widget.monitor.removeListener(_changed);
    }
    _syncClock();
  }

  @override
  void didUpdateWidget(ServerMonitorPanel old) {
    super.didUpdateWidget(old);
    if (old.monitor == widget.monitor || !_visible) return;
    old.monitor.removeListener(_changed);
    widget.monitor.addListener(_changed);
    _syncClock();
  }

  @override
  void dispose() {
    _clock?.cancel();
    widget.monitor.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    _syncClock();
    setState(() {});
  }

  /// Running durations need a tick, but only while something is running.
  void _syncClock() {
    if (_visible && widget.monitor.active.isNotEmpty) {
      _clock ??= Timer.periodic(
          const Duration(milliseconds: 500), (_) => setState(() {}));
    } else {
      _clock?.cancel();
      _clock = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final monitor = widget.monitor;
    final all = [...monitor.active.reversed, ...monitor.finished];
    final hasHistory = monitor.finished.isNotEmpty || monitor.events.isNotEmpty;
    _expanded.retainAll(all.map((r) => r.id).toSet());

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SectionHeader('Live activity',
          trailing: hasHistory
              ? _TextAction('Clear history', monitor.clearHistory)
              : null),
      _Overview(monitor: monitor, activity: widget.activity),
      const SizedBox(height: 12),
      _PreviewSwitch(monitor: monitor),
      const SizedBox(height: 16),
      LayoutBuilder(builder: (context, box) {
        final requests = _requests(context, all);
        final events = _Events(monitor.events);
        if (box.maxWidth < 900) {
          return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [requests, const SizedBox(height: 12), events]);
        }
        return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(flex: 2, child: requests),
          const SizedBox(width: 16),
          Expanded(child: events),
        ]);
      }),
    ]);
  }

  Widget _requests(BuildContext context, List<ServerRequest> all) {
    final matching = all.where(_filter.matches).toList();
    final shown = _showAll ? matching : matching.take(_pageSize).toList();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      AppChips<_Filter>(
        wrap: true,
        items: [
          for (final f in _Filter.values)
            (f, '${f.label} ${all.where(f.matches).length}'),
        ],
        selected: _filter,
        onSelected: (f) => setState(() {
          _filter = f;
          _showAll = false;
        }),
      ),
      const SizedBox(height: 12),
      if (shown.isEmpty)
        AppCard(child: _empty(context, all.isEmpty))
      else
        for (final request in shown) ...[
          _RequestCard(
            key: ValueKey(request.id),
            request: request,
            capturing: widget.monitor.captureContent,
            expanded: _expanded.contains(request.id),
            onToggle: () => setState(() {
              if (!_expanded.remove(request.id)) _expanded.add(request.id);
            }),
          ),
          const SizedBox(height: 8),
        ],
      if (matching.length > shown.length)
        Align(
          alignment: Alignment.centerLeft,
          child: _TextAction('Show all ${matching.length}',
              () => setState(() => _showAll = true)),
        ),
    ]);
  }

  Widget _empty(BuildContext context, bool noRequests) {
    final t = AppTokens.of(context);
    final (title, message) = !noRequests
        ? ('Nothing here', 'No request matches this filter.')
        : widget.activity.running
            ? (
                'No requests yet',
                'Requests from apps that use this server appear here live.'
              )
            : ('No requests yet', 'Start the server to see its requests here.');
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(title, style: t.bodyStrong),
      const SizedBox(height: 4),
      Text(message, style: t.caption),
    ]);
  }
}

// ── Overview ────────────────────────────────────────────────────────────

class _Overview extends StatelessWidget {
  const _Overview({required this.monitor, required this.activity});

  final ServerMonitor monitor;
  final ServerActivity activity;

  int _count(ServerRequestPhase phase) =>
      monitor.active.where((r) => r.phase == phase).length;

  (Color, String, String) _state(AppTokens t) {
    final a = activity;
    if (a.starting) return (t.orange, 'Starting', 'The server is starting.');
    final loading = a.loadingModel;
    final percent = (a.loadProgress * 100).round();
    final loadingState = (
      t.orange,
      'Loading model',
      percent > 0 ? '$loading · $percent %' : '$loading'
    );
    if (!a.running) {
      if (loading != null) return loadingState;
      return a.error != null
          ? (t.red, 'Not running', 'The server could not be started.')
          : (t.faint, 'Stopped', 'The server is not accepting requests.');
    }
    // Busiest activity first: that's what the server is working on.
    if (_count(ServerRequestPhase.generating) > 0) {
      return (t.green, 'Writing a reply', _summary());
    }
    if (_count(ServerRequestPhase.processing) > 0) {
      final local = monitor.active.any((r) =>
          r.phase == ServerRequestPhase.processing &&
          (r.engine?.observable ?? false));
      return local
          ? (t.accent, 'Processing prompt',
              'The model is reading the input. No reply text yet.')
          : (t.accent, 'Waiting for first output', _summary());
    }
    if (loading != null) return loadingState;
    if (_count(ServerRequestPhase.waiting) > 0) {
      return (t.orange, 'Waiting for the model',
          'The model is still finishing something else.');
    }
    if (monitor.active.isNotEmpty) {
      return (t.accent, 'Receiving a request', _summary());
    }
    if (a.otherSource.isNotEmpty) {
      final who = switch (a.otherSource) {
        'chat' => 'The chat in this app',
        'agent' => 'The agent in this app',
        'mesh' => 'Another mesh device',
        _ => 'This app',
      };
      return (t.orange, 'Model in use',
          '$who is using the model. API requests are turned away until it is done.');
    }
    if (!a.canServe) {
      return (t.orange, 'No model loaded',
          'The server is running, but has no local model to answer with.');
    }
    return (t.green, 'Ready', _lastResult());
  }

  /// The request the shown state is about, while there is no output to watch.
  ServerRequest? _silentRequest() {
    if (activity.starting || !activity.running) return null;
    if (_count(ServerRequestPhase.generating) > 0) return null;
    final processing = monitor.active
        .where((r) => r.phase == ServerRequestPhase.processing);
    if (processing.isNotEmpty) {
      return processing.firstWhere((r) => r.engine?.observable ?? false,
          orElse: () => processing.first);
    }
    if (activity.loadingModel != null) return null;
    return monitor.active
        .where((r) => r.phase == ServerRequestPhase.waiting)
        .firstOrNull;
  }

  String _summary() {
    final n = monitor.active.length;
    return n == 1 ? '1 request is running.' : '$n requests are running.';
  }

  String _lastResult() {
    if (monitor.finished.isEmpty) return 'Waiting for requests.';
    final last = monitor.finished.first;
    return switch (last.phase) {
      ServerRequestPhase.completed => 'The last request was completed.',
      ServerRequestPhase.cancelled =>
        ['The last request was cancelled: ${last.reason}', _endedText(last)]
            .nonNulls
            .join('. '),
      _ => 'The last request failed: ${last.reason}',
    };
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    final (color, title, message) = _state(t);
    final silent = _silentRequest();
    final speeds = [
      for (final r in monitor.active)
        if (r.tokensPerSecond != null) r.tokensPerSecond!,
    ];
    return AppCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Semantics(
          liveRegion: true,
          container: true,
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(
              padding: EdgeInsets.only(
                  top: MediaQuery.textScalerOf(context).scale(7)),
              child: StatusDot(color, size: 10),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: t.title),
                    const SizedBox(height: 2),
                    Text(message, style: t.caption),
                  ]),
            ),
          ]),
        ),
        // Outside the live region: screen readers must not read every tick.
        if (silent != null)
          Padding(
            padding: const EdgeInsets.only(left: 20, top: 2),
            child: Text(
              silent.phase == ServerRequestPhase.processing
                  ? '${_duration(silent.phaseTime)} so far · progress not reported'
                  : '${_duration(silent.phaseTime)} so far',
              style: t.caption.copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ),
        const SizedBox(height: 14),
        _FactGrid([
          ('Running now', '${monitor.active.length}'),
          ('Waiting', '${_count(ServerRequestPhase.waiting)}'),
          (
            'Speed now',
            speeds.isEmpty ? '–' : _speed(speeds.reduce((a, b) => a + b))
          ),
          (
            'Context after last reply',
            activity.contextUsed > 0 && activity.contextTotal > 0
                ? '${_number(activity.contextUsed)} of ${_number(activity.contextTotal)} tokens'
                : '–'
          ),
        ]),
      ]),
    );
  }
}

class _PreviewSwitch extends StatelessWidget {
  const _PreviewSwitch({required this.monitor});
  final ServerMonitor monitor;

  @override
  Widget build(BuildContext context) {
    final on = monitor.captureContent;
    void set(bool value) => monitor.captureContent = value;
    return AppGroup(children: [
      MergeSemantics(
        child: AppRow(
          icon: on ? Icons.visibility_outlined : Icons.visibility_off_outlined,
          title: 'Show prompts and replies',
          subtitle: on
              ? 'New requests from this device only. Known key and password formats '
                  'are masked. Kept in memory until you turn this off or close the app.'
              : 'Off: only technical details are recorded, no text.',
          onTap: () => set(!on),
          trailing: Switch(value: on, onChanged: set),
        ),
      ),
    ]);
  }
}

// ── One request ─────────────────────────────────────────────────────────

class _RequestCard extends StatelessWidget {
  const _RequestCard({
    super.key,
    required this.request,
    required this.capturing,
    required this.expanded,
    required this.onToggle,
  });

  final ServerRequest request;
  final bool capturing;
  final bool expanded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    final r = request;
    final (color, label) = _phaseStyle(r, t);
    final ttft = r.timeToFirstOutput;
    final tokens = r.outputTokens;
    final speed = r.tokensPerSecond;
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Semantics(
          button: true,
          expanded: expanded,
          child: InkWell(
            onTap: onToggle,
            splashFactory: NoSplash.splashFactory,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
              child: Row(children: [
                Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              AppTag(label, color: color),
                              Text(
                                  r.model ??
                                      r.requestedModel ??
                                      'Model not known yet',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: t.bodyStrong),
                            ]),
                        const SizedBox(height: 6),
                        Text(
                          [
                            _duration(r.duration),
                            if (ttft != null)
                              'first output after ${_duration(ttft)}',
                            if (tokens != null && ttft != null)
                              _tokens(tokens)
                            else if (r.outputChars > 0)
                              '${_number(r.outputChars)} characters',
                            if (speed != null) _speed(speed),
                          ].join(' · '),
                          style: t.caption,
                        ),
                        if (r.reason != null) ...[
                          const SizedBox(height: 2),
                          Text(r.reason!,
                              style: t.caption.copyWith(color: color)),
                        ],
                        if (_endedText(r) case final ended?) ...[
                          const SizedBox(height: 2),
                          Text(ended, style: t.caption),
                        ],
                        const SizedBox(height: 4),
                        Text('${_time(r.receivedAt)} · ${r.id}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: t.mono
                                .copyWith(fontSize: 11.5, color: t.muted)),
                      ]),
                ),
                const SizedBox(width: 8),
                Icon(
                    expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 22,
                    color: t.muted),
              ]),
            ),
          ),
        ),
        if (expanded) ...[
          Container(height: 0.5, color: t.hairline),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Text first when there is some: that's what it's on for.
                  if (r.promptPreview != null || r.outputPreview != null) ...[
                    ..._content(t, r),
                    const SizedBox(height: 16),
                    _FactGrid(_facts(r)),
                  ] else ...[
                    _FactGrid(_facts(r)),
                    const SizedBox(height: 16),
                    ..._content(t, r),
                  ],
                ]),
          ),
        ],
      ]),
    );
  }

  static List<(String, String)> _facts(ServerRequest r) {
    const notReported = 'Not reported';
    final known = r.engine != null;
    String span(Duration? value) =>
        value == null ? (known ? notReported : '–') : _duration(value);
    final tokens = r.outputTokens;
    final limit = r.requestedMaxTokens;
    return [
      ('Total time', _duration(r.duration)),
      ('Waited for model', span(r.waitTime)),
      ('Prompt processing', span(r.processingTime)),
      (
        'Time to first output',
        r.timeToFirstOutput == null
            ? '–'
            : _duration(r.timeToFirstOutput!)
      ),
      (
        'Output',
        tokens != null
            ? _tokens(tokens)
            : known
                ? 'Tokens not reported'
                : '–'
      ),
      (
        'Speed',
        r.tokensPerSecond != null
            ? _speed(r.tokensPerSecond!)
            : known && tokens == null
                ? notReported
                : '–'
      ),
      ('Output text', '${_number(r.outputChars)} characters'),
      ('Token limit asked for', limit == null ? 'None' : _number(limit)),
      (
        'Prompt',
        r.promptChars == null
            ? '–'
            : '${_number(r.promptChars!)} characters · '
                '${r.messageCount} ${r.messageCount == 1 ? 'message' : 'messages'}'
      ),
      ('Prompt tokens', known ? notReported : '–'),
      ('Engine', r.engine?.label ?? '–'),
      if (r.requestedModel != null && r.requestedModel != r.model)
        ('Model asked for', r.requestedModel!),
      (
        'Answer type',
        switch (r.streaming) {
          null => '–',
          true => 'Streamed live',
          false => 'Sent in one piece',
        }
      ),
      ('Endpoint', r.endpoint),
      ('Sent from', r.fromThisDevice ? 'This device' : 'Another device or a proxy'),
      if (r.httpStatus != null) ('HTTP status', '${r.httpStatus}'),
      ('Request ID', r.id),
    ];
  }

  List<Widget> _content(AppTokens t, ServerRequest r) {
    if (!r.fromThisDevice) {
      return [
        const AppNotice('Text of requests from other devices or proxies is never shown.',
            icon: Icons.lock_outline_rounded),
      ];
    }
    final prompt = r.promptPreview;
    final output = r.outputPreview;
    if (prompt == null && output == null) {
      return [
        AppNotice(
            capturing
                ? 'No text was recorded: previews were off when this request arrived.'
                : 'Text is hidden. Turn on “Show prompts and replies” to see '
                    'it for new requests.',
            icon: Icons.visibility_off_outlined),
      ];
    }
    return [
      _TextPreview(
          title: r.promptTruncated ? 'Prompt (beginning)' : 'Prompt',
          subtitle: (r.messageCount ?? 1) > 1 ? 'Last message only' : null,
          text: prompt ?? ''),
      const SizedBox(height: 12),
      _TextPreview(
        title: r.isFinished ? 'Reply' : 'Reply so far',
        subtitle: r.outputTruncated ? 'Most recent part' : null,
        text: output ?? '',
        placeholder: r.isFinished ? 'No reply text' : 'No reply text yet',
        followEnd: !r.isFinished,
      ),
    ];
  }
}

class _TextPreview extends StatelessWidget {
  const _TextPreview({
    required this.title,
    required this.text,
    this.subtitle,
    this.placeholder = '',
    this.followEnd = false,
  });

  final String title;
  final String? subtitle;
  final String text;
  final String placeholder;
  final bool followEnd;

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text(subtitle == null ? title : '$title · $subtitle', style: t.label),
      const SizedBox(height: 6),
      Container(
        constraints: const BoxConstraints(maxHeight: 220),
        decoration: BoxDecoration(
          color: t.bg,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: t.outline),
        ),
        child: SingleChildScrollView(
          primary: false,
          reverse: followEnd,
          padding: const EdgeInsets.all(12),
          child: SizedBox(
            width: double.infinity,
            child: Text(text.isEmpty ? placeholder : text,
                style: text.isEmpty
                    ? t.caption
                    : t.body.copyWith(fontSize: 14, height: 1.45)),
          ),
        ),
      ),
    ]);
  }
}

// ── Recent events ───────────────────────────────────────────────────────

class _Events extends StatefulWidget {
  const _Events(this.events);
  final List<ServerMonitorEvent> events;

  @override
  State<_Events> createState() => _EventsState();
}

class _EventsState extends State<_Events> {
  static const _short = 8;
  var _all = false;

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    final events = widget.events;
    return AppCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('Recent events', style: t.label),
        const SizedBox(height: 10),
        if (events.isEmpty) Text('Nothing has happened yet.', style: t.caption),
        for (final e in _all ? events : events.take(_short))
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child:
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(_time(e.at),
                  style: t.mono.copyWith(fontSize: 11.5, color: t.muted)),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(e.message,
                          style: t.caption.copyWith(
                              color: e.phase == ServerRequestPhase.failed
                                  ? t.red
                                  : t.text)),
                      if (e.requestId != null)
                        Text(e.requestId!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: t.mono
                                .copyWith(fontSize: 11, color: t.muted)),
                    ]),
              ),
            ]),
          ),
        if (events.length > _short)
          Align(
            alignment: Alignment.centerLeft,
            child: _TextAction(_all ? 'Show fewer' : 'Show all ${events.length}',
                () => setState(() => _all = !_all)),
          ),
      ]),
    );
  }
}

// ── Small pieces ────────────────────────────────────────────────────────

class _TextAction extends StatelessWidget {
  const _TextAction(this.label, this.onTap);
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    return TextButton(
      onPressed: onTap,
      style: TextButton.styleFrom(
        foregroundColor: t.accent,
        padding: const EdgeInsets.symmetric(horizontal: 8),
      ),
      child: Text(label,
          style: t.caption
              .copyWith(color: t.accent, fontWeight: FontWeight.w600)),
    );
  }
}

/// Label/value pairs in as many equal columns as fit.
class _FactGrid extends StatelessWidget {
  const _FactGrid(this.facts);
  final List<(String, String)> facts;

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    final minWidth = MediaQuery.textScalerOf(context).scale(112);
    return LayoutBuilder(builder: (context, box) {
      const gap = 12.0;
      final columns =
          ((box.maxWidth + gap) / (minWidth + gap)).floor().clamp(1, 4);
      final width = (box.maxWidth - gap * (columns - 1)) / columns;
      return Wrap(spacing: gap, runSpacing: gap, children: [
        for (final (label, value) in facts)
          SizedBox(
            width: width.floorToDouble(),
            child: MergeSemantics(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, style: t.small),
                    const SizedBox(height: 2),
                    Text(value,
                        style: t.body.copyWith(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            fontFeatures: const [
                              FontFeature.tabularFigures()
                            ])),
                  ]),
            ),
          ),
      ]);
    });
  }
}

(Color, String) _phaseStyle(ServerRequest r, AppTokens t) => switch (r.phase) {
      ServerRequestPhase.receiving => (t.accent, 'Receiving'),
      ServerRequestPhase.waiting => (t.orange, 'Waiting for the model'),
      ServerRequestPhase.processing => (
          t.accent,
          (r.engine?.observable ?? false)
              ? 'Processing prompt'
              : 'Waiting for first output'
        ),
      ServerRequestPhase.generating => (
          t.green,
          r.streaming == true ? 'Streaming' : 'Generating'
        ),
      ServerRequestPhase.completed => (t.muted, 'Completed'),
      ServerRequestPhase.cancelled => (t.orange, 'Cancelled'),
      ServerRequestPhase.failed => (t.red, 'Failed'),
    };

/// How far a cancelled or failed request got.
String? _endedText(ServerRequest r) => r.phase == ServerRequestPhase.completed
    ? null
    : switch (r.endedDuring) {
        ServerRequestPhase.waiting => 'Ended while waiting for the model',
        ServerRequestPhase.processing => (r.engine?.observable ?? false)
            ? 'Ended during prompt processing, before any reply text'
            : 'Ended before any reply text',
        ServerRequestPhase.generating => 'Ended while writing the reply',
        _ => null,
      };

String _duration(Duration d) {
  final ms = d.inMilliseconds;
  if (ms < 1000) return '$ms ms';
  if (d.inMinutes < 1) return '${(ms / 1000).toStringAsFixed(1)} s';
  return '${d.inMinutes} min ${d.inSeconds % 60} s';
}

String _speed(double tokensPerSecond) =>
    '${tokensPerSecond.toStringAsFixed(1)}\u00A0tokens/s';

String _tokens(int n) => '${_number(n)} ${n == 1 ? 'token' : 'tokens'}';

String _number(int n) => '$n'.replaceAllMapped(
    RegExp(r'(\d)(?=(\d{3})+$)'), (m) => '${m[1]},');

String _time(DateTime at) => [at.hour, at.minute, at.second]
    .map((v) => '$v'.padLeft(2, '0'))
    .join(':');
