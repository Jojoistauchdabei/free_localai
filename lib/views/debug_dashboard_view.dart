import 'package:flutter/material.dart';

import '../core/ui.dart';
import '../services/runtimes/runtime_engine.dart';
import '../services/runtimes/runtime_manager.dart';

class DebugDashboardView extends StatefulWidget {
  const DebugDashboardView({super.key});

  @override
  State<DebugDashboardView> createState() => _DebugDashboardViewState();
}

class _DebugDashboardViewState extends State<DebugDashboardView> {
  final RuntimeManager _manager = RuntimeManager.instance;
  bool _loading = false;
  bool _benchmarkingAll = false;

  /// One at a time: parallel runs would slow each other down.
  bool get _benchmarking => _benchmarkingAll || _benchmarkingEngineId != null;
  String? _benchmarkingEngineId;
  List<RuntimeInfo> _infos = const <RuntimeInfo>[];
  List<CrashHost> _crashedHosts = const <CrashHost>[];

  Future<void> _refresh({bool refreshAvailability = true}) async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      _infos = await _manager.runtimeInfos(refresh: refreshAvailability);
      _crashedHosts = await _manager.crashedHosts();
    } catch (e) {
      if (mounted) {
        showToast('Could not load', '$e', tone: ToastTone.error);
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _benchmark(RuntimeEngine engine) async {
    if (_benchmarking) return;
    setState(() => _benchmarkingEngineId = engine.id);
    try {
      final result = await _manager.benchmark(engine.id);
      if (!result.success && mounted) {
        showToast('${engine.name} benchmark failed', result.error ?? '',
            tone: ToastTone.error);
      }
    } catch (e) {
      if (mounted) {
        showToast('${engine.name} benchmark failed', '$e',
            tone: ToastTone.error);
      }
    } finally {
      if (mounted) {
        setState(() => _benchmarkingEngineId = null);
        await _refresh(refreshAvailability: false);
      }
    }
  }

  Future<void> _benchmarkAll() async {
    if (_benchmarking) return;
    setState(() => _benchmarkingAll = true);
    try {
      await _manager.benchmarkAll();
    } catch (e) {
      if (mounted) {
        showToast('Benchmark failed', '$e', tone: ToastTone.error);
      }
    } finally {
      if (mounted) {
        setState(() => _benchmarkingAll = false);
        await _refresh(refreshAvailability: false);
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Debug dashboard'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh_rounded),
            tooltip: 'Refresh',
            onPressed: _loading ? null : _refresh,
          ),
          IconButton(
            icon: const Icon(Icons.speed_rounded),
            tooltip: 'Benchmark all',
            onPressed: _benchmarking ? null : _benchmarkAll,
          ),
        ],
        bottom: _loading || _benchmarking
            ? const PreferredSize(
                preferredSize: Size.fromHeight(4),
                child: LinearProgressIndicator(),
              )
            : null,
      ),
      body: _loading && _infos.isEmpty
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: () => _refresh(),
              child: ListView(
                padding: centredPadding(MediaQuery.sizeOf(context).width,
                    base: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 12)),
                children: [
                  _runtimesSection(
                      _infos, _benchmarkingEngineId, _benchmarking, _benchmark),
                  _crashedHostsSection(context, _crashedHosts),
                ],
              ),
            ),
    );
  }
}

Widget _runtimesSection(
  List<RuntimeInfo> infos,
  String? benchmarkingEngineId,
  bool locked,
  Future<void> Function(RuntimeEngine engine) onBenchmark,
) {
  if (infos.isEmpty) {
    return const Padding(
      padding: EdgeInsets.symmetric(vertical: 16),
      child: Text('No engines registered.'),
    );
  }
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      for (final info in infos)
        _RuntimeCard(
          info: info,
          busy: benchmarkingEngineId == info.id,
          locked: locked,
          onBenchmark: () => onBenchmark(_engineOf(info)),
        ),
    ],
  );
}

RuntimeEngine _engineOf(RuntimeInfo info) {
  final engine = RuntimeManager.instance.find(info.id);
  if (engine == null) {
    throw StateError('Engine not found: ${info.id}');
  }
  return engine;
}

class _RuntimeCard extends StatelessWidget {
  final RuntimeInfo info;
  final bool busy;
  final bool locked;
  final VoidCallback onBenchmark;

  const _RuntimeCard({
    required this.info,
    required this.busy,
    required this.locked,
    required this.onBenchmark,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final traffic = info.traffic;
    final speedText =
        info.latestSpeed > 0 ? _fmtSpeed(info) : 'not measured';
    return Card.outlined(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(info.name,
                          style: theme.textTheme.titleSmall
                              ?.copyWith(fontWeight: FontWeight.bold)),
                      Text('${info.id} · ${info.platforms.join(', ')}',
                          style: theme.textTheme.labelSmall),
                    ],
                  ),
                ),
                Icon(
                  info.available ? Icons.check_circle_outline : Icons.warning,
                  color:
                      info.available ? theme.colorScheme.primary : theme.colorScheme.error,
                  size: 20,
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              info.available
                  ? 'Available'
                  : (info.unavailableReason ?? 'Not available'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: info.available ? null : theme.colorScheme.error,
              ),
            ),
            if (info.version != 'unknown')
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text('Version: ${info.version}',
                    style: theme.textTheme.labelSmall),
              ),
            const SizedBox(height: 8),
            Text('Speed: $speedText',
                style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600, color: theme.colorScheme.tertiary)),
            Text('Network: received ${_fmtBytes(traffic.bytesReceived)}, '
                'sent ${_fmtBytes(traffic.bytesSent)}, '
                'live RX ${_fmtBps(traffic.liveRecvBps)}, TX ${_fmtBps(traffic.liveSendBps)}, '
                'connections ${traffic.activeConnections}',
                style: theme.textTheme.labelSmall),
            if (info.crashedHosts.isNotEmpty)
              Text('Crashed hosts: ${info.crashedHosts.length}',
                  style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.error)),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: TextButton.icon(
                onPressed: locked ? null : onBenchmark,
                icon: const Icon(Icons.play_arrow_outlined, size: 18),
                label: Text(
                    busy ? 'Benchmark is running…' : 'Start benchmark'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

Widget _crashedHostsSection(BuildContext context, List<CrashHost> hosts) {
  final theme = Theme.of(context);
  return Padding(
    padding: const EdgeInsets.only(top: 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Crashed hosts',
            style: theme.textTheme.titleSmall
                ?.copyWith(fontWeight: FontWeight.bold)),
        const SizedBox(height: 8),
        if (hosts.isEmpty)
          Text('No crashed hosts reported.',
              style: theme.textTheme.bodySmall)
        else
          for (final host in hosts.take(20))
            ListTile(
              leading: Icon(Icons.error_outline,
                  color: theme.colorScheme.error, size: 18),
              title: Text(host.name),
              subtitle: Text('${host.host} · ${_fmtTime(host.lastCrashAt)}'),
              dense: true,
            ),
      ],
    ),
  );
}

String _unit(RuntimeInfo info) =>
    info.type == RuntimeType.image ? 'images/s' : 'tokens/s';

String _fmtSpeed(RuntimeInfo info) {
  final speed = info.latestSpeed;
  return '${speed.toStringAsFixed(1)} ${_unit(info)}';
}

String _fmtBps(double bps) => '${_fmtBytes(bps.toInt())}/s';

String _fmtBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  final kb = bytes / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(1)} KB';
  return '${(kb / 1024).toStringAsFixed(1)} MB';
}

String _fmtTime(DateTime time) {
  final diff = DateTime.now().difference(time).abs();
  if (diff.inMinutes < 1) return 'Just now';
  if (diff.inHours < 1) return '${diff.inMinutes} min ago';
  if (diff.inDays < 1) return '${diff.inHours} h ago';
  return '${diff.inDays} d ago';
}
