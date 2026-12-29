import 'dart:io';
import '../services/noca_installer.dart';
import 'package:flutter/material.dart';

Future<String> runNoca(List<String> args) async {
  final process = await Process.start(NocaInstaller.executable, args);
  await process.stdin.close();
  final results = await Future.wait([
    process.stdout.transform(systemEncoding.decoder).join(),
    process.stderr.transform(systemEncoding.decoder).join(),
    process.exitCode.timeout(const Duration(seconds: 60), onTimeout: () {
      process.kill(ProcessSignal.sigkill);
      return -1;
    }),
  ]);
  final output = results.take(2).join('\n').trim();
  if (results.last != 0) throw Exception('NOCA (${results.last})\n$output');
  return output.isEmpty ? 'OK' : output;
}

class NocaButton extends StatefulWidget {
  const NocaButton(
      {super.key,
      required this.draft,
      this.run = runNoca,
      this.install = NocaInstaller.install});
  final Future<String> Function() install;
  final TextEditingController draft;
  final Future<String> Function(List<String>) run;
  @override
  State<NocaButton> createState() => _NocaButtonState();
}

class _NocaButtonState extends State<NocaButton> {
  String sandbox = '', task = '', output = '';
  @override
  Widget build(BuildContext context) => IconButton(
        tooltip: 'NVIDIA NOCA',
        icon: const Icon(Icons.desktop_windows_outlined, size: 20),
        onPressed: () async {
          final target = TextEditingController(text: sandbox);
          final query = TextEditingController(text: widget.draft.text);
          final request = TextEditingController();
          bool busy = false;
          final route = DialogRoute<void>(
              context: context,
              builder: (_) => StatefulBuilder(builder: (context, update) {
                    Future<void> execute(String action) async {
                      if (action == 'install' || action == 'version') {
                        update(() {
                          busy = true;
                          output = action == 'install'
                              ? 'Downloading and verifying NVIDIA NOCA…'
                              : 'Checking NOCA…';
                        });
                        try {
                          output = action == 'install'
                              ? await widget.install()
                              : await widget.run(['version']);
                        } catch (e) {
                          output = 'NOCA: $e';
                        }
                        if (context.mounted) update(() => busy = false);
                        return;
                      }
                      final name = target.text.trim();
                      final start = action == 'new';
                      if (action != 'list' &&
                          !RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_.-]*$')
                              .hasMatch(name)) {
                        update(() => output = 'Enter a valid sandbox name.');
                        return;
                      }
                      if (start && query.text.trim().isEmpty) {
                        update(() => output = 'Enter a task.');
                        return;
                      }
                      final id = start
                          ? 'chat-${DateTime.now().microsecondsSinceEpoch}'
                          : task;
                      final decision = action == 'approve' || action == 'deny';
                      if (decision && request.text.trim().isEmpty) {
                        update(() =>
                            output = 'Copy the request ID from Status first.');
                        return;
                      }
                      update(() => busy = true);
                      try {
                        output = await widget.run(action == 'list'
                            ? ['sandbox', 'list']
                            : [
                                'task',
                                start || action == 'resume'
                                    ? 'start'
                                    : decision
                                        ? 'respond'
                                        : action,
                                name,
                                '--task-id',
                                id,
                                if (start) ...['--query', query.text.trim()],
                                if (decision) ...[
                                  '--request-id',
                                  request.text.trim(),
                                  '--decision',
                                  action
                                ],
                                if (action == 'events') ...['--limit', '30'],
                              ]);
                        if (start) {
                          sandbox = name;
                          task = id;
                        }
                        if (decision && context.mounted) request.clear();
                      } on ProcessException catch (e) {
                        output =
                            'Cannot launch noca. Use Install CLI and link a sandbox to an isolated VM.\nhttps://github.com/NVIDIA/NOCA\n${e.message}';
                      } catch (e) {
                        output = e.toString();
                      }
                      if (context.mounted) update(() => busy = false);
                    }

                    Widget command(String label, String action) => TextButton(
                        onPressed: busy ? null : () => execute(action),
                        child: Text(label));
                    return PopScope(
                        canPop: !busy,
                        child: AlertDialog(
                          title: const Text('NVIDIA NOCA'),
                          scrollable: true,
                          content: SizedBox(
                              width: 540,
                              child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    if (task.isEmpty) ...[
                                      const Text(
                                          'Use an isolated VM. NOCA can control its desktop, browser and terminal. Its configured model may receive screenshots and task data. Codex sandboxes can act without approval.'),
                                      const Text(
                                          'Install the CLI from NVIDIA GitHub for this user only. Docker and VM setup are separate.'),
                                      Wrap(children: [
                                        command(
                                            'Install CLI ${NocaInstaller.version}',
                                            'install'),
                                        command('Check version', 'version'),
                                        command('List sandboxes', 'list')
                                      ]),
                                      TextField(
                                          controller: target,
                                          enabled: !busy,
                                          decoration: const InputDecoration(
                                              labelText: 'Linked sandbox')),
                                      TextField(
                                          controller: query,
                                          enabled: !busy,
                                          minLines: 2,
                                          maxLines: 5,
                                          decoration: const InputDecoration(
                                              labelText: 'Task (text only)')),
                                      command('Start on VM', 'new'),
                                    ] else ...[
                                      SelectableText('$sandbox / $task'),
                                      const Text(
                                          'Closing leaves the task running. Check Status before approving a request, then resume.'),
                                      Wrap(children: [
                                        command('Status', 'status'),
                                        command('Events', 'events'),
                                        command('Result', 'result'),
                                        command('Stop', 'stop')
                                      ]),
                                      TextField(
                                          controller: request,
                                          enabled: !busy,
                                          decoration: const InputDecoration(
                                              labelText: 'Request ID')),
                                      Wrap(children: [
                                        command('Approve', 'approve'),
                                        command('Deny', 'deny'),
                                        command('Resume', 'resume')
                                      ]),
                                      TextButton(
                                          onPressed: busy
                                              ? null
                                              : () => update(() {
                                                    task = '';
                                                    output = '';
                                                    request.clear();
                                                  }),
                                          child: const Text(
                                              'Detach and prepare new task')),
                                    ],
                                    if (busy) const LinearProgressIndicator(),
                                    if (output.isNotEmpty)
                                      SelectionArea(child: Text(output)),
                                  ])),
                          actions: [
                            TextButton(
                                onPressed:
                                    busy ? null : () => Navigator.pop(context),
                                child: const Text('Close'))
                          ],
                        ));
                  }));
          await Navigator.of(context, rootNavigator: true).push(route);
          await route.completed;
          target.dispose();
          query.dispose();
          request.dispose();
        },
      );
}
