import 'dart:async';
import 'dart:convert';
import 'dart:io';

enum AgentBackend {
  alpine('Alpine · /host'),
  bubblewrap('Bubblewrap · Linux'),
  bloodhut('Bloodhut · localhost:7474');

  const AgentBackend(this.label);
  final String label;
}

class AgentSandbox {
  AgentSandbox(this.backend, {this.port = 7474});
  final AgentBackend backend;
  final int port;
  Directory? _work;
  Process? _process;
  String? _id;
  bool _closed = false;
  Future<String>? _active;

  Future<String> run(String command) async {
    if (_closed || _active != null) return 'Sandbox unavailable.';
    try {
      final result = await (_active = backend == AgentBackend.bloodhut
          ? _remote(command)
          : _linux(command));
      return result.length > 20000 ? '${result.substring(0, 20000)}…' : result;
    } catch (e) {
      return '${backend.label} failed: $e';
    } finally {
      _active = null;
    }
  }

  Future<Map<String, dynamic>> _request(String method, String path,
      [Map<String, Object>? body]) async {
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    final timer =
        Timer(const Duration(seconds: 35), () => client.close(force: true));
    try {
      final req =
          await client.openUrl(method, Uri.http('127.0.0.1:$port', path));
      req.followRedirects = false;
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
      }
      final response = await req.close();
      final data = await utf8.decoder.bind(response).join();
      if (response.statusCode ~/ 100 != 2) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      final json = data.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(data) as Map<String, dynamic>;
      if (json['error'] != null) throw StateError(json['error'].toString());
      return json;
    } finally {
      timer.cancel();
      client.close(force: true);
    }
  }

  Future<String> _remote(String command) async {
    if (_id == null) {
      final hut = await _request('POST', '/huts', {'internet': false});
      final id = hut['id'] as String;
      if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(id)) {
        throw const FormatException('Invalid hut ID');
      }
      _id = id;
    }
    if (_closed) return 'Stopped';
    final r = await _request(
        'POST', '/huts/$_id/run', {'cmd': command, 'timeout_ms': 30000});
    return "${r['out']}${r['err']}\nexit ${r['code']}";
  }

  Future<String> _linux(String command) async {
    if (!Platform.isLinux || backend != AgentBackend.bubblewrap) {
      throw UnsupportedError('Linux required');
    }
    final work = _work ??= await Directory.systemTemp.createTemp('plm-agent-');
    if (_closed) return 'Stopped';
    final process = _process = await Process.start(
        '/usr/bin/bwrap',
        [
          '--unshare-all',
          '--die-with-parent',
          '--new-session',
          '--clearenv',
          '--setenv',
          'PATH',
          '/usr/bin:/bin',
          '--setenv',
          'HOME',
          '/work',
          '--ro-bind',
          '/usr',
          '/usr',
          for (final name in ['bin', 'lib', 'lib64'])
            if (Directory('/$name').existsSync()) ...[
              '--ro-bind',
              '/$name',
              '/$name'
            ],
          '--dev',
          '/dev',
          '--proc',
          '/proc',
          '--tmpfs',
          '/tmp',
          '--bind',
          work.path,
          '/work',
          '--chdir',
          '/work',
          '/bin/sh',
          '-c',
          command
        ],
        includeParentEnvironment: false);
    unawaited(process.stdin.close());
    final timer = Timer(
        const Duration(seconds: 30), () => process.kill(ProcessSignal.sigkill));
    if (_closed) process.kill(ProcessSignal.sigkill);
    Future<String> read(Stream<List<int>> stream) async {
      final buffer = StringBuffer();
      await for (final chunk
          in stream.transform(const Utf8Decoder(allowMalformed: true))) {
        if (buffer.length < 20000) buffer.write(chunk);
      }
      return buffer.toString();
    }

    try {
      final output =
          await Future.wait([read(process.stdout), read(process.stderr)]);
      return '${output.join()}\nexit ${await process.exitCode}';
    } finally {
      timer.cancel();
      _process = null;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _process?.kill(ProcessSignal.sigkill);
    try {
      await _active;
    } catch (_) {
      // run reports command failures.
    }
    try {
      if (_id != null) await _request('DELETE', '/huts/$_id');
      await _work?.delete(recursive: true);
    } catch (e) {
      stderr.writeln('Sandbox cleanup failed: $e');
    }
  }
}
