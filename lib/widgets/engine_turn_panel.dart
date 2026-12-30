import 'dart:async';

import 'package:flutter/material.dart';

import '../core/ui.dart';
import '../services/engine_turn_status.dart';

/// Shows what the local engine is doing with the current request. Read-only;
/// takes no space while there is nothing to tell.
class EngineTurnPanel extends StatefulWidget {
  const EngineTurnPanel({super.key, required this.status});
  final EngineTurnStatus status;

  @override
  State<EngineTurnPanel> createState() => _EngineTurnPanelState();
}

class _EngineTurnPanelState extends State<EngineTurnPanel> {
  Timer? _clock;
  var _visible = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The tab bar keeps every tab alive: do no work while another one shows.
    final visible = Visibility.of(context);
    if (visible == _visible) return;
    _visible = visible;
    visible
        ? widget.status.addListener(_changed)
        : widget.status.removeListener(_changed);
    _syncClock();
  }

  @override
  void didUpdateWidget(EngineTurnPanel old) {
    super.didUpdateWidget(old);
    if (old.status == widget.status || !_visible) return;
    old.status.removeListener(_changed);
    widget.status.addListener(_changed);
    _syncClock();
  }

  @override
  void dispose() {
    _clock?.cancel();
    widget.status.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    _syncClock();
    setState(() {});
  }

  void _syncClock() {
    if (_visible && widget.status.isRunning) {
      _clock ??= Timer.periodic(
          const Duration(milliseconds: 500), (_) => setState(() {}));
    } else {
      _clock?.cancel();
      _clock = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    final s = widget.status;
    final (color, title) = switch (s.phase) {
      EngineTurnPhase.idle => (null, ''),
      EngineTurnPhase.starting => (t.orange, 'Waiting for the engine'),
      EngineTurnPhase.reading => (t.accent, 'Processing prompt'),
      EngineTurnPhase.answering => (t.green, 'Writing a reply'),
      EngineTurnPhase.stopping => (t.orange, 'Stopping'),
      EngineTurnPhase.stopped => (t.faint, 'Last request was stopped'),
    };
    if (color == null) return const SizedBox.shrink();

    final running = s.isRunning;
    final time = _duration(s.duration);
    final details = [
      if (s.answered)
        if (running) 'Prompt read' else 'Stopped while writing the reply'
      else ...[
        if (s.total != null)
          '${_number(s.read!)} of ${_number(s.total!)} prompt tokens read',
        if (!running) 'no reply started',
      ],
      running ? '$time so far' : 'after $time',
    ].join(' · ');

    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: AppCard(
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(
            padding:
                EdgeInsets.only(top: MediaQuery.textScalerOf(context).scale(6)),
            child: StatusDot(color, size: 8),
          ),
          const SizedBox(width: 10),
          Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              // Only the phase is announced; the time changes all the time.
              Semantics(
                  liveRegion: true, child: Text(title, style: t.bodyStrong)),
              const SizedBox(height: 2),
              Text(details,
                  style: t.caption.copyWith(
                      fontFeatures: const [FontFeature.tabularFigures()])),
            ]),
          ),
        ]),
      ),
    );
  }
}

String _duration(Duration d) => d.inMinutes < 1
    ? '${(d.inMilliseconds / 1000).toStringAsFixed(1)} s'
    : '${d.inMinutes} min ${d.inSeconds % 60} s';

String _number(int n) =>
    '$n'.replaceAllMapped(RegExp(r'(\d)(?=(\d{3})+$)'), (m) => '${m[1]},');
