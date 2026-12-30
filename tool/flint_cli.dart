import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';

const _options = {
  'model': 'GGUF file (required for serve and check)',
  'bridge': 'Native library (defaults to the Linux release bundle)',
  'model-id': 'Public model name (defaults to the GGUF filename)',
  'host': 'Bind or status address (127.0.0.1)',
  'port': 'HTTP port (8081)',
  'threads': 'CPU threads (9, 0 for automatic)',
  'ctx': 'Context size (8192)',
  'gpu-layers': 'GPU layers (0, bridge default)',
  'cluster': 'Comma-separated RPC workers, host[:port]',
  'cluster-weights': 'Comma-separated weights in worker order',
  'local-weight': 'Local cluster weight (1.0)',
  'api-key-file': 'Read Bearer token from file instead of FLINT_API_KEY',
};

String _envKey(String key) {
  final prefix = const {'threads', 'ctx', 'gpu-layers'}.contains(key)
      ? 'FLINT_N_'
      : 'FLINT_';
  return prefix + key.replaceAll('-', '_').toUpperCase();
}

final _parser = ArgParser()
  ..addFlag('help', abbr: 'h', negatable: false, help: 'Show usage and exit.')
  ..addFlag('require-cluster',
      help: 'Require at least one reachable worker (FLINT_REQUIRE_CLUSTER).')
  ..addFlag('allow-unauthenticated',
      negatable: false, help: 'Explicitly permit a keyless LAN listener.');

String get usage {
  _register();
  return '''Usage: flint_server [serve|check|status] [options]

serve   Start the OpenAI API (default).
check   Validate configuration, GGUF header and bridge symbols without loading weights.
status  Print /health as JSON. Exit 1 if unavailable or not ready.

Options override environment variables. Set FLINT_API_KEY to protect API routes.
${_parser.usage}''';
}

void _register() {
  if (_parser.options.containsKey('model')) return;
  _options.forEach(
      (key, help) => _parser.addOption(key, help: '$help (${_envKey(key)})'));
}

class FlintConfig {
  final String command;
  final String host;
  final int port;
  late final String modelPath, modelId, bridgePath, apiKey;
  late final int nThreads, nCtx, nGpuLayers;
  late final bool requireCluster;
  late final List<String> clusterEndpoints;
  late final List<double> clusterWeights;
  late final double localWeight;

  FlintConfig._(this.command, this.host, this.port);

  static FlintConfig parse(List<String> arguments, Map<String, String> env) {
    _register();
    final args = _parser.parse(arguments);
    if (args.flag('help')) return FlintConfig._('help', '', 0);
    final command = args.rest.isEmpty ? 'serve' : args.rest.first;
    if (args.rest.length > 1 ||
        !const {'serve', 'check', 'status'}.contains(command)) {
      throw const FormatException('Expected serve, check or status.');
    }
    String value(String key, [String fallback = '']) =>
        (args.option(key) ?? env[_envKey(key)] ?? fallback).trim();
    int number(String key, int fallback, int min, int max) {
      final n = int.tryParse(value(key, '$fallback'), radix: 10);
      if (n == null || n < min || n > max) {
        throw FormatException('--$key must be in $min..$max');
      }
      return n;
    }

    final host = value('host', '127.0.0.1');
    if (InternetAddress.tryParse(host) == null &&
        !RegExp(r'^[a-zA-Z0-9._-]+$').hasMatch(host)) {
      throw const FormatException('Invalid --host');
    }
    final config = FlintConfig._(command, host, number('port', 8081, 1, 65535));
    if (command == 'status') return config;
    config.modelPath = value('model');
    if (config.modelPath.isEmpty) {
      throw const FormatException('Provide --model or FLINT_MODEL.');
    }
    config.modelId = value(
        'model-id',
        File(config.modelPath)
            .uri
            .pathSegments
            .last
            .replaceFirst(RegExp(r'\.gguf$', caseSensitive: false), ''));
    if (config.modelId.isEmpty) throw const FormatException('Empty --model-id');
    final bundled = File(Platform.resolvedExecutable)
        .parent
        .uri
        .resolve('lib/libplm_bridge.so');
    config.bridgePath = value(
        'bridge',
        File.fromUri(bundled).existsSync()
            ? bundled.toFilePath()
            : 'build/linux/x64/release/bundle/lib/libplm_bridge.so');
    config.nThreads = number('threads', 9, 0, 1024);
    config.nCtx = number('ctx', 8192, 1, 2147483647);
    config.nGpuLayers = number('gpu-layers', 0, -1, 2147483647);
    final keyPath = value('api-key-file');
    final key = keyPath.isEmpty
        ? env['FLINT_API_KEY']?.trim()
        : File(keyPath).readAsStringSync().trim();
    if (key != null && !RegExp(r'^[!-~]+$').hasMatch(key)) {
      throw const FormatException('Invalid or empty Bearer token.');
    }
    config.apiKey = key ?? '';
    if (config.apiKey.isEmpty &&
        !args.flag('allow-unauthenticated') &&
        InternetAddress.tryParse(host)?.isLoopback != true &&
        host != 'localhost') {
      throw const FormatException(
          'Non-loopback listeners require FLINT_API_KEY or --api-key-file. See --help.');
    }
    config.requireCluster = args.wasParsed('require-cluster')
        ? args.flag('require-cluster')
        : switch (
            (env['FLINT_REQUIRE_CLUSTER'] ?? 'false').trim().toLowerCase()) {
            'true' || '1' || 'yes' => true,
            'false' || '0' || 'no' => false,
            _ => throw const FormatException('Invalid FLINT_REQUIRE_CLUSTER'),
          };
    List<String> csv(String k) => value(k).isEmpty
        ? []
        : value(k).split(',').map((s) => s.trim()).toList();
    config.clusterEndpoints = csv('cluster').map((worker) {
      final parts = worker.split(':');
      final port =
          parts.length == 1 ? 50052 : int.tryParse(parts.last, radix: 10);
      if (parts.length > 2 ||
          !RegExp(r'^[a-zA-Z0-9._-]+$').hasMatch(parts.first) ||
          port == null ||
          port < 1 ||
          port > 65535) {
        throw const FormatException(
            'Invalid --cluster worker. Expected host[:port].');
      }
      return '${parts.first}:$port';
    }).toList();
    if (config.requireCluster && config.clusterEndpoints.isEmpty) {
      throw const FormatException('--require-cluster needs --cluster');
    }
    double weight(String text) {
      final n = double.tryParse(text);
      if (n == null || !n.isFinite || n < 0 || n > 3.4e38) {
        throw const FormatException('Invalid cluster weight');
      }
      return n;
    }

    config.localWeight = weight(value('local-weight', '1'));
    config.clusterWeights = csv('cluster-weights').map(weight).toList();
    if (config.clusterWeights.length > config.clusterEndpoints.length) {
      throw const FormatException('More weights than workers');
    }
    return config;
  }

  void checkModel() {
    final file = File(modelPath).openSync();
    try {
      if (ascii.decode(file.readSync(4), allowInvalid: true) != 'GGUF') {
        throw const FormatException('Model has no GGUF header.');
      }
    } finally {
      file.closeSync();
    }
  }

  Future<bool> status() async {
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    Future<bool> probe() async {
      final address =
          switch (host) { '0.0.0.0' => '127.0.0.1', '::' => '::1', _ => host };
      final request = await client.getUrl(
          Uri(scheme: 'http', host: address, port: port, path: '/health'));
      request.followRedirects = false;
      final response = await request.close();
      final bytes = <int>[];
      await for (final chunk in response) {
        if (bytes.length + chunk.length > 65536) {
          throw const HttpException('Oversized health response');
        }
        bytes.addAll(chunk);
      }
      final data = jsonDecode(utf8.decode(bytes));
      if (data is! Map) throw const HttpException('Invalid health response');
      stdout.writeln(jsonEncode(data));
      return response.statusCode == 200 &&
          data['status'] == 'ok' &&
          data['loaded'] == true;
    }

    try {
      return await probe().timeout(const Duration(seconds: 5));
    } finally {
      client.close(force: true);
    }
  }
}
