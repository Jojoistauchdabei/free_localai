import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/services.dart' show rootBundle;
import 'package:get/get.dart';

import 'comfy_catalog.dart';

enum StudioPhase {
  checking,
  unsupported,
  notInstalled,
  installing,
  stopped,
  starting,
  ready
}

/// A problem with a message meant for the user.
class StudioException implements Exception {
  const StudioException(this.message);
  final String message;
  @override
  String toString() => message;
}

class StudioCancelled implements Exception {
  const StudioCancelled();
}

/// Installs, starts and drives a private ComfyUI (Linux x64).
///
/// Everything lives below one folder, so removing the folder removes the
/// Studio. ComfyUI listens on loopback only and ends together with the app.
class ComfyStudioService extends GetxService {
  ComfyStudioService({Directory? root, List<Directory>? sharedModels})
      : root = root ?? Directory(_defaultRoot),
        sharedModels = sharedModels ??
            [
              if (_home != null) Directory('$_home/ComfyUI-Shared/models'),
            ];

  /// Not `Abi.current()`: importing dart:ffi would break the web build.
  static bool get isSupported =>
      !kIsWeb && Platform.isLinux && Platform.version.contains('linux_x64');

  static ComfyStudioService ensure() => Get.isRegistered<ComfyStudioService>()
      ? Get.find<ComfyStudioService>()
      : Get.put(ComfyStudioService(), permanent: true);

  static String? get _home => Platform.environment['HOME'];
  static String get _defaultRoot =>
      Platform.environment['PRIVATELM_COMFY_DIR'] ??
      '${_home ?? '/tmp'}/.local/share/privatelm/comfyui';

  /// Free space the engine needs while it installs (ROCm is the larger one).
  static const _installBytes = 14 * 1000 * 1000 * 1000;

  final Directory root;

  /// Folders of other ComfyUI installs (Comfy Desktop) whose models are used
  /// instead of downloading them again. Never written to.
  final List<Directory> sharedModels;

  final phase = StudioPhase.checking.obs;
  final gpu = Rxn<ComfyGpu>();
  final installed = <StudioModel>{}.obs;
  final results = <File>[].obs;

  /// What the current install, download or run is doing.
  final status = ''.obs;

  /// 0..1, or null while the length is unknown.
  final progress = Rxn<double>();
  final downloading = Rxn<StudioModel>();
  final generating = false.obs;
  final port = Rxn<int>();
  final ramGb = 0.obs;

  Process? _installer;
  Process? _server;
  HttpClient? _download;
  Future<void>? _starting;
  String? _promptId;
  bool _cancelled = false;

  /// For one question about a running job, including the whole answer.
  @visibleForTesting
  Duration pollTimeout = const Duration(seconds: 15);

  /// How long a running job may leave every question unanswered.
  @visibleForTesting
  Duration silenceLimit = const Duration(minutes: 5);
  final _log = <String>[];

  String get _app => '${root.path}/app';
  String get _python => '${root.path}/venv/bin/python';
  String get _uv => '${root.path}/bin/uv';
  Directory get models => Directory('${root.path}/models');
  Directory get output => Directory('${root.path}/output');
  Directory get _input => Directory('${root.path}/input');
  File get _marker => File('${root.path}/installed.json');
  Uri _uri(String path) => Uri.parse('http://127.0.0.1:${port.value}$path');
  String get log => _log.join('\n');

  @override
  void onInit() {
    super.onInit();
    unawaited(refreshState());
  }

  @override
  void onClose() {
    unawaited(stop());
    super.onClose();
  }

  Future<void> refreshState() async {
    if (!isSupported) {
      phase.value = StudioPhase.unsupported;
      return;
    }
    gpu.value ??= await detectGpu();
    if (gpu.value == null) {
      phase.value = StudioPhase.unsupported;
      return;
    }
    final mem = RegExp(r'MemTotal:\s+(\d+)')
        .firstMatch(await File('/proc/meminfo').readAsString());
    ramGb.value = int.parse(mem?.group(1) ?? '0') ~/ 1000000;
    await refreshModels();
    await refreshResults();
    if (phase.value == StudioPhase.checking) {
      phase.value =
          await _isInstalled() ? StudioPhase.stopped : StudioPhase.notInstalled;
    }
  }

  /// The supported card with the most memory.
  static Future<ComfyGpu?> detectGpu() async {
    final gpus = <ComfyGpu>[];
    final nodes = Directory('/sys/class/kfd/kfd/topology/nodes');
    if (await nodes.exists()) {
      final ids = [
        await for (final e in nodes.list()) int.tryParse(e.path.split('/').last)
      ].whereType<int>().toList()
        ..sort();
      var hipIndex = 0;
      for (final id in ids) {
        final String properties;
        try {
          properties =
              await File('${nodes.path}/$id/properties').readAsString();
        } on FileSystemException {
          continue;
        }
        if (!RegExp(r'^simd_count [1-9]', multiLine: true)
            .hasMatch(properties)) {
          continue;
        }
        final found = amdGpu(properties, hipIndex++, (pci) {
          final file = File('/sys/bus/pci/devices/$pci/mem_info_vram_total');
          return file.existsSync()
              ? int.tryParse(file.readAsStringSync().trim()) ?? 0
              : 0;
        });
        if (found != null) gpus.add(found);
      }
    }
    try {
      final smi = await Process.run('nvidia-smi', [
        '--query-gpu=index,name,memory.total,pci.bus_id,compute_cap',
        '--format=csv,noheader,nounits',
      ]).timeout(const Duration(seconds: 10));
      if (smi.exitCode == 0) gpus.addAll(nvidiaGpus('${smi.stdout}'));
    } on ProcessException {
      // No NVIDIA driver.
    } on TimeoutException {
      // A hanging driver is no usable card.
    }
    // Integrated graphics reports a small carve-out; it cannot hold a model.
    gpus.removeWhere((g) => g.vramBytes < 3 << 30);
    gpus.sort((a, b) => b.vramBytes.compareTo(a.vramBytes));
    return gpus.firstOrNull;
  }

  Map<String, String> get _version => {
        'comfy': comfyCommit,
        'dust': dustCommit,
        'packages': gpu.value!.packages.join(' '),
        'index': gpu.value!.index,
      };

  Future<bool> _isInstalled() async {
    if (!await _marker.exists() || !await File(_python).exists()) return false;
    try {
      final saved = jsonDecode(await _marker.readAsString()) as Map;
      return _version.entries.every((e) => saved[e.key] == e.value);
    } on FormatException {
      return false;
    }
  }

  // ── Install ──────────────────────────────────────────────────────────

  Future<void> install() async {
    if (phase.value != StudioPhase.notInstalled) return;
    phase.value = StudioPhase.installing;
    _cancelled = false;
    _log.clear();
    try {
      await _install();
      phase.value = StudioPhase.stopped;
    } on Object {
      phase.value = StudioPhase.notInstalled;
      if (_cancelled) throw const StudioCancelled();
      rethrow;
    } finally {
      _installer = null;
      status.value = '';
      progress.value = null;
    }
  }

  Future<void> _install() async {
    final card = gpu.value!;
    var step = 0;
    void next(String what) {
      if (_cancelled) throw const StudioCancelled();
      progress.value = step / 6;
      status.value = 'Step ${++step} of 6: $what';
    }

    await root.create(recursive: true);
    await _requireSpace(_installBytes);
    // /tmp is often a small RAM disk; the wheels are several GB.
    final tmp = Directory('${root.path}/tmp');
    if (await tmp.exists()) await tmp.delete(recursive: true);
    await tmp.create();
    if (await _marker.exists()) await _marker.delete();

    next('getting the installer');
    if (!await File(_uv).exists()) {
      final archive = '${tmp.path}/uv.tar.gz';
      await _run('curl', [
        '-q', '-fsSL', '--proto', '=https', '--retry', '3', '-o', archive, //
        'https://github.com/astral-sh/uv/releases/download/$uvVersion/uv-x86_64-unknown-linux-gnu.tar.gz',
      ]);
      if (await _sha256(archive) != uvSha256) {
        throw const StudioException(
            'The installer download is damaged. Try again.');
      }
      await Directory('${root.path}/bin').create();
      await _run('tar', [
        '-xzf', archive, '-C', '${root.path}/bin', '--strip-components=1', //
      ]);
    }

    next('downloading ComfyUI $comfyVersion');
    final staged = '${tmp.path}/app';
    await _source('comfyanonymous/ComfyUI', comfyCommit, staged);
    await _source('Sandflow-ai/comfyui-dust', dustCommit,
        '$staged/custom_nodes/comfyui_dust');
    if (card.isAmd) {
      await _asset('privatelm_amd.py', '$staged/custom_nodes/privatelm_amd.py');
    }
    await _asset('launch.py', '$staged/launch.py');
    await replaceApp(staged);

    next('setting up Python $comfyPython');
    await _run(_uv, [
      'venv', '--seed', '--clear', '--managed-python', //
      '--python', comfyPython, '${root.path}/venv',
    ]);

    next('downloading PyTorch for ${card.name} (several GB)');
    await _pip(['--index-url', card.index, ...card.packages]);

    next('installing ComfyUI packages');
    final pins = File('${root.path}/torch-pins.txt');
    await pins.writeAsString('${card.packages.join('\n')}\n');
    await _pip(['-r', '$_app/requirements.txt', '-c', pins.path]);

    next('testing the graphics card');
    await _run(
        _python,
        [
          '-c',
          'import torch; a = torch.ones(256, 256, device="cuda"); '
              'assert (a @ a).eq(256).all().item()',
        ],
        failure: '${card.name} was found, but PyTorch cannot compute on it. '
            'Check that the graphics driver is up to date.');

    await _marker.writeAsString(jsonEncode(_version));
    for (final dir in ['tmp', 'pip-cache']) {
      final d = Directory('${root.path}/$dir');
      if (await d.exists()) await d.delete(recursive: true);
    }
  }

  /// Puts the new ComfyUI in [staged] in place of the old one and keeps the
  /// user's own nodes, settings and workflows. The old folder is only deleted
  /// once the new one, with everything copied, has taken its place.
  @visibleForTesting
  Future<void> replaceApp(String staged) async {
    final app = Directory(_app);
    final old = Directory('$_app.old');
    try {
      if (await old.exists()) {
        // An earlier update was interrupted between or after the renames.
        await app.exists()
            ? await old.delete(recursive: true)
            : await old.rename(_app);
      }
      final update = await app.exists();
      if (update) {
        for (final dir in const ['user', 'custom_nodes']) {
          await _copyMissing('$_app/$dir', '$staged/$dir');
        }
        await app.rename(old.path);
      }
      try {
        await Directory(staged).rename(_app);
      } on FileSystemException {
        if (update) await old.rename(_app);
        rethrow;
      }
      if (update) await old.delete(recursive: true);
    } on FileSystemException catch (e) {
      throw StudioException('ComfyUI was not replaced cleanly. Your workflows '
          'and settings were not deleted.\n$e');
    }
  }

  /// Copies what does not exist at [to] yet. Not `cp -n`: some versions of it
  /// report skipped files as a failure, which hides real ones.
  Future<void> _copyMissing(String from, String to) async {
    if (_cancelled) throw const StudioCancelled();
    final type = await FileSystemEntity.type(from, followLinks: false);
    final exists = await FileSystemEntity.type(to, followLinks: false) !=
        FileSystemEntityType.notFound;
    if (type == FileSystemEntityType.link && !exists) {
      await Link(to).create(await Link(from).target());
    } else if (await FileSystemEntity.isDirectory(from)) {
      if (exists && !await FileSystemEntity.isDirectory(to)) return;
      await Directory(to).create(recursive: true);
      await for (final entry in Directory(from).list(followLinks: false)) {
        final name = entry.path.split('/').last;
        await _copyMissing('$from/$name', '$to/$name');
      }
    } else if (type == FileSystemEntityType.file && !exists) {
      await File(from).copy(to);
    }
  }

  Future<void> _source(String repo, String commit, String target) async {
    final archive = '${root.path}/tmp/$commit.tar.gz';
    await _run('curl', [
      '-q', '-fsSL', '--proto', '=https', '--retry', '3', '-o', archive, //
      'https://codeload.github.com/$repo/tar.gz/$commit',
    ]);
    await Directory(target).create(recursive: true);
    await _run('tar', ['-xzf', archive, '-C', target, '--strip-components=1']);
  }

  Future<void> _asset(String name, String target) async => File(target)
      .writeAsString(await rootBundle.loadString('assets/comfy/$name'));

  Future<void> _pip(List<String> args) => _run(_python, [
        // Not uv: it rejects AMD's rocm-sdk-core wheel.
        '-m', 'pip', 'install', '--no-input', '--progress-bar', 'off',
        '--disable-pip-version-check', ...args, //
      ]);

  Map<String, String> get _environment => {
        ...Map.of(Platform.environment)
          ..removeWhere((k, _) =>
              k.startsWith('PYTHON') ||
              k.startsWith('PIP_') ||
              k.startsWith('UV_') ||
              k == 'VIRTUAL_ENV' ||
              k == 'LD_LIBRARY_PATH'),
        'PATH':
            '${root.path}/bin:${Platform.environment['PATH'] ?? '/usr/bin:/bin'}',
        'PYTHONUNBUFFERED': '1',
        ...?gpu.value?.environment,
      };

  Future<void> _run(String tool, List<String> args,
      {String? failure}) async {
    if (_cancelled) throw const StudioCancelled();
    final Process process;
    try {
      process = await Process.start(tool, args,
          includeParentEnvironment: false,
          environment: {
            ..._environment,
            'TMPDIR': '${root.path}/tmp',
            'PIP_CACHE_DIR': '${root.path}/pip-cache',
            'UV_CACHE_DIR': '${root.path}/tmp/uv-cache',
            'UV_PYTHON_INSTALL_DIR': '${root.path}/python',
          });
    } on ProcessException {
      throw StudioException('"$tool" is missing on this system.');
    }
    _installer = process;
    // Cancel may have arrived while the process was starting.
    if (_cancelled) process.kill();
    await Future.wait([_capture(process.stdout), _capture(process.stderr)]);
    final code = await process.exitCode;
    if (_cancelled) throw const StudioCancelled();
    if (code != 0) {
      throw StudioException(failure ?? 'Installation failed.\n${_tail(6)}');
    }
  }

  Future<void> _capture(Stream<List<int>> stream) => stream
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .forEach((line) {
        if (line.trim().isEmpty) return;
        // Shows that the long PyTorch step is alive.
        final package =
            RegExp(r'^Downloading (\S+) \((.+)\)').firstMatch(line.trim());
        if (package != null && phase.value == StudioPhase.installing) {
          final name = package[1]!.split('/').last.split('-').first;
          status.value =
              '${status.value.split('\n').first}\n$name (${package[2]})';
        }
        _log.add(line);
        if (_log.length > 400) _log.removeRange(0, 100);
      });

  String _tail(int lines) => _log.skip(max(0, _log.length - lines)).join('\n');

  void cancelInstall() {
    _cancelled = true;
    _installer?.kill();
  }

  /// Removes the engine. Models and results stay unless [everything] is set.
  Future<void> uninstall({bool everything = false}) async {
    await stop();
    final targets = everything
        ? [root.path]
        : [
            for (final d in [
              'app',
              'app.old',
              'venv',
              'python',
              'bin',
              'tmp',
              'pip-cache'
            ])
              '${root.path}/$d'
          ];
    if (await _marker.exists()) await _marker.delete();
    for (final path in targets) {
      final dir = Directory(path);
      if (await dir.exists()) await dir.delete(recursive: true);
    }
    phase.value = StudioPhase.notInstalled;
    await refreshModels();
    await refreshResults();
  }

  Future<void> _requireSpace(int bytes) async {
    final df = await Process.run('df', ['-B1', '--output=avail', root.path]);
    final free = int.tryParse('${df.stdout}'.trim().split('\n').last.trim());
    if (free != null && free < bytes) {
      throw StudioException('Not enough disk space: '
          '${formatGb(bytes)} needed, ${formatGb(free)} free.');
    }
  }

  static String formatGb(int bytes) => '${(bytes / 1e9).toStringAsFixed(1)} GB';

  // ── Models ───────────────────────────────────────────────────────────

  Future<bool> _hasFile(ComfyFile file) async {
    for (final dir in [models, ...sharedModels]) {
      final f = File('${dir.path}/${file.path}');
      if (await f.exists() && await f.length() == file.bytes) return true;
    }
    return false;
  }

  Future<void> refreshModels() async {
    final found = <StudioModel>{};
    for (final model in StudioModel.values) {
      final present = await Future.wait(model.files.map(_hasFile));
      if (present.every((p) => p)) found.add(model);
    }
    installed.assignAll(found);
  }

  /// Bytes still to download for [model].
  Future<int> missingBytes(StudioModel model) async {
    var sum = 0;
    for (final file in model.files) {
      if (await _hasFile(file)) continue;
      final part = File('${models.path}/${file.path}.part');
      sum += file.bytes - (await part.exists() ? await part.length() : 0);
    }
    return sum;
  }

  /// Downloads what is missing. An interrupted download continues.
  Future<void> downloadModel(StudioModel model) async {
    // Both report through [status] and share the cancel flag.
    if (downloading.value != null || generating.value) return;
    downloading.value = model;
    _cancelled = false;
    try {
      await models.create(recursive: true);
      await _requireSpace(await missingBytes(model) + (1 << 30));
      for (final file in model.files) {
        if (!await _hasFile(file)) await fetch(file);
      }
    } on Object {
      if (_cancelled) throw const StudioCancelled();
      rethrow;
    } finally {
      downloading.value = null;
      status.value = '';
      progress.value = null;
      await refreshModels();
    }
  }

  void cancelDownload() {
    _cancelled = true;
    _download?.close(force: true);
  }

  @visibleForTesting
  Future<void> fetch(ComfyFile file) async {
    final target = File('${models.path}/${file.path}');
    final part = File('${target.path}.part');
    await part.parent.create(recursive: true);
    for (var attempt = 0;; attempt++) {
      if (_cancelled) throw const StudioCancelled();
      final before = await part.exists() ? await part.length() : 0;
      if (before == file.bytes) break;
      if (before > file.bytes) {
        await part.delete();
        continue;
      }
      try {
        await _fetchPart(file, part, before);
      } on StudioException {
        rethrow;
      } on Exception catch (e) {
        if (_cancelled) throw const StudioCancelled();
        // Only give up when repeated attempts make no headway.
        if (await part.exists() && await part.length() > before) attempt = 0;
        if (attempt >= 4) {
          throw StudioException('Download of ${file.name} failed. '
              'Try again, it continues where it stopped.\n$e');
        }
        await Future<void>.delayed(Duration(seconds: 2 << attempt));
      }
    }
    status.value = 'Checking ${file.name}';
    progress.value = null;
    if (await _sha256(part.path) != file.sha256) {
      await part.delete();
      throw StudioException('${file.name} arrived damaged. Try again.');
    }
    await part.rename(target.path);
  }

  Future<void> _fetchPart(ComfyFile file, File part, int offset) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    _download = client;
    IOSink? sink;
    try {
      final request = await client.getUrl(Uri.parse(file.url));
      if (offset > 0) request.headers.set('Range', 'bytes=$offset-');
      final response = await request.close();
      final resumed = response.statusCode == HttpStatus.partialContent;
      if (!resumed && response.statusCode != HttpStatus.ok) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      var received = resumed ? offset : 0;
      sink = part.openWrite(
          mode: resumed ? FileMode.writeOnlyAppend : FileMode.writeOnly);
      await sink
          .addStream(response.timeout(const Duration(seconds: 60)).map((chunk) {
        received += chunk.length;
        final percent = received * 1000 ~/ file.bytes / 1000;
        if (percent != progress.value) {
          progress.value = percent;
          status.value = '${file.name}: ${formatGb(received)} of '
              '${formatGb(file.bytes)}';
        }
        return chunk;
      }));
    } finally {
      await sink?.close();
      client.close(force: true);
      _download = null;
    }
  }

  static Future<String> _sha256(String path) async {
    final result = await Process.run('sha256sum', ['-b', path]);
    if (result.exitCode != 0) throw StudioException('${result.stderr}'.trim());
    return '${result.stdout}'.split(' ').first;
  }

  // ── Server ───────────────────────────────────────────────────────────

  /// Starts ComfyUI if needed and waits until it answers.
  Future<void> start() =>
      _starting ??= _start().whenComplete(() => _starting = null);

  Future<void> _start() async {
    if (phase.value == StudioPhase.ready) return;
    if (phase.value != StudioPhase.stopped) {
      throw const StudioException('ComfyUI is not installed yet.');
    }
    phase.value = StudioPhase.starting;
    _log.clear();
    try {
      for (final dir in [models, output, _input]) {
        await dir.create(recursive: true);
      }
      final paths = File('${root.path}/model_paths.json');
      await paths.writeAsString(jsonEncode(modelPaths()));
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      port.value = socket.port;
      await socket.close();
      final server = await Process.start(
        _python,
        [
          'launch.py', '--listen', '127.0.0.1', '--port', '${port.value}',
          '--disable-auto-launch',
          '--extra-model-paths-config', paths.path,
          '--input-directory', _input.path,
          '--output-directory', output.path, //
        ],
        workingDirectory: _app,
        includeParentEnvironment: false,
        environment: {
          ..._environment,
          'PLM_PARENT_PID': '$pid',
          'PLM_GPU_PCI': gpu.value!.pci,
        },
      );
      _server = server;
      unawaited(_capture(server.stdout));
      unawaited(_capture(server.stderr));
      unawaited(server.exitCode.then((_) {
        if (_server != server) return;
        _server = null;
        port.value = null;
        if (phase.value != StudioPhase.installing) {
          phase.value = StudioPhase.stopped;
        }
      }));
      final deadline = DateTime.now().add(const Duration(minutes: 3));
      while (!await _answers()) {
        if (_server != server) {
          throw StudioException('ComfyUI did not start.\n${_tail(8)}');
        }
        if (DateTime.now().isAfter(deadline)) {
          throw const StudioException(
              'ComfyUI did not answer within 3 minutes.');
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      phase.value = StudioPhase.ready;
    } on Object {
      await stop();
      rethrow;
    }
  }

  /// ComfyUI's extra model paths. JSON is valid YAML, so no path needs quoting.
  Map<String, dynamic> modelPaths() => {
        for (final (i, dir) in [models, ...sharedModels].indexed)
          'privatelm_$i': {
            'base_path': dir.path,
            if (i == 0) 'is_default': true,
            for (final kind in const [
              'checkpoints', 'clip_vision', 'controlnet', 'diffusion_models',
              'embeddings', 'loras', 'model_patches', 'text_encoders',
              'upscale_models', 'vae', //
            ])
              kind: '$kind/',
          },
      };

  Future<bool> _answers() async {
    try {
      await _request('GET', '/system_stats', timeout: pollTimeout);
      return true;
    } on Exception {
      return false;
    }
  }

  Future<dynamic> _request(String method, String path,
      {Object? body, Duration timeout = const Duration(seconds: 60)}) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    Future<dynamic> exchange() async {
      final request = await client.openUrl(method, _uri(path));
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
      }
      final response = await request.close();
      final text = await response.transform(utf8.decoder).join();
      if (response.statusCode != HttpStatus.ok) {
        throw StudioException('ComfyUI rejected the request: $text');
      }
      return text.isEmpty ? null : jsonDecode(text);
    }

    try {
      // Covers the answer's body too: a server can stall after the headers.
      return await exchange().timeout(timeout);
    } finally {
      client.close(force: true);
    }
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    port.value = null;
    if (server != null) {
      server.kill();
      await server.exitCode.timeout(const Duration(seconds: 5), onTimeout: () {
        server.kill(ProcessSignal.sigkill);
        return -1;
      });
    }
    if (phase.value == StudioPhase.ready ||
        phase.value == StudioPhase.starting) {
      phase.value = StudioPhase.stopped;
    }
  }

  /// Opens the full ComfyUI interface in the browser.
  Future<void> openComfy() async {
    await start();
    await openExternally(_uri('/').toString());
  }

  static Future<void> openExternally(String target) async {
    final result = await Process.run('xdg-open', [target]);
    if (result.exitCode != 0) throw StudioException('Cannot open $target');
  }

  // ── Runs ─────────────────────────────────────────────────────────────

  /// Runs [model] and returns the new file (PNG or GLB).
  Future<File> generate(
    StudioModel model, {
    required String prompt,
    StudioShape shape = StudioShape.square,
    File? photo,
    int? seed,
  }) async {
    if (generating.value || downloading.value != null) {
      throw const StudioException('Wait for the current job to finish.');
    }
    generating.value = true;
    _cancelled = false;
    WebSocket? events;
    File? input;
    try {
      status.value = 'Starting ComfyUI';
      await start();
      String? image;
      if (photo != null) {
        final suffix = photo.path.split('.').last.toLowerCase();
        image = 'studio_${DateTime.now().microsecondsSinceEpoch}.$suffix';
        input = await photo.copy('${_input.path}/$image');
      }
      if (_cancelled) throw const StudioCancelled();
      final workflow = studioWorkflow(model,
          prompt: prompt,
          shape: shape,
          image: image,
          seed: seed ?? Random().nextInt(1 << 32));
      final client = 'privatelm-${DateTime.now().microsecondsSinceEpoch}';
      status.value = 'Loading ${model.title}';
      events = await WebSocket.connect(
              'ws://127.0.0.1:${port.value}/ws?clientId=$client')
          .timeout(const Duration(seconds: 60));
      events.listen(_onEvent, onError: (_) {});
      final queued = await _request(
          'POST', '/prompt',
          body: {'prompt': workflow, 'client_id': client});
      final id = _promptId = queued['prompt_id'] as String;
      if (_cancelled) await cancelGenerate();
      final file = await _result(id);
      await refreshResults();
      return file;
    } on StudioCancelled {
      rethrow;
    } on Object catch (e) {
      if (_cancelled) throw const StudioCancelled();
      if (e is! StudioException && _server == null) {
        throw StudioException('ComfyUI stopped unexpectedly.\n${_tail(8)}');
      }
      if (e is TimeoutException) {
        throw const StudioException('ComfyUI did not answer. Try again.');
      }
      rethrow;
    } finally {
      await events?.close();
      try {
        await input?.delete();
      } on FileSystemException {
        // Already gone.
      }
      _promptId = null;
      generating.value = false;
      status.value = '';
      progress.value = null;
    }
  }

  void _onEvent(dynamic message) {
    if (message is! String) return; // Binary previews.
    final event = jsonDecode(message) as Map<String, dynamic>;
    final data = event['data'];
    if (data is! Map || data['prompt_id'] != _promptId) return;
    if (event['type'] == 'executing') {
      final text = switch (data['node']) {
        'model' || 'clip' || 'vae' => 'Loading the model',
        'positive' => 'Reading the prompt',
        'sample' => 'Painting',
        'decode' || 'save' => 'Finishing',
        'program' => 'Designing the object',
        'mesh' => 'Building the 3D model',
        _ => null,
      };
      if (text != null) {
        status.value = text;
        progress.value = null;
      }
    } else if (event['type'] == 'progress') {
      final value = data['value'] as num, total = data['max'] as num;
      if (data['node'] == 'program') {
        // The maximum is only a limit; most objects end far earlier.
        status.value = 'Designing the object ($value tokens)';
      } else if (total > 0) {
        progress.value = value / total;
      }
    }
  }

  Future<File> _result(String id) async {
    final silence = Stopwatch()..start();
    while (true) {
      if (_server == null) {
        throw StudioException('ComfyUI stopped unexpectedly.\n${_tail(8)}');
      }
      Map? entry;
      try {
        entry = await _history(id);
        // A prompt deleted from the queue never gets a history entry. Asking
        // the history again covers a run that ended between both requests.
        if (entry == null &&
            !await _isQueued(id) &&
            (entry = await _history(id)) == null) {
          if (_cancelled) throw const StudioCancelled();
          throw const StudioException('The run was removed in ComfyUI.');
        }
        silence.reset();
      } on StudioCancelled {
        rethrow;
      } on StudioException {
        rethrow;
      } on Exception {
        // Busy while it moves models between RAM and VRAM.
        if (_cancelled) throw const StudioCancelled();
        if (silence.elapsed > silenceLimit) {
          await stop();
          throw StudioException('ComfyUI stopped answering and was closed. '
              'Try again.\n${_tail(8)}');
        }
      }
      if (entry != null) return resultFile(entry, output);
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }

  Future<Map?> _history(String id) async =>
      ((await _request('GET', '/history/$id', timeout: pollTimeout))
          as Map)[id] as Map?;

  Future<bool> _isQueued(String id) async {
    final queue = await _request('GET', '/queue', timeout: pollTimeout) as Map;
    return [...queue['queue_running'] as List, ...queue['queue_pending'] as List]
        .any((item) => (item as List)[1] == id);
  }

  /// The file a finished history [entry] produced; throws its error otherwise.
  static File resultFile(Map entry, Directory output) {
    final state = entry['status'] as Map;
    if (state['status_str'] != 'success') {
      for (final message in (state['messages'] as List).cast<List>()) {
        if (message.first == 'execution_interrupted') {
          throw const StudioCancelled();
        }
        if (message.first == 'execution_error') {
          final text = '${(message[1] as Map)['exception_message']}'.trim();
          throw StudioException(text.contains('out of memory')
              ? 'The graphics card ran out of memory. Unload the chat model or '
                  'close other programs that use the card, then try again.'
              : text);
        }
      }
      throw const StudioException('The run failed.');
    }
    for (final node in (entry['outputs'] as Map).values) {
      for (final kind in const ['images', '3d']) {
        for (final item in ((node as Map)[kind] as List? ?? const [])) {
          if (item is! Map || item['type'] != 'output') continue;
          final folder = '${item['subfolder']}';
          return File([
            output.path,
            if (folder.isNotEmpty) folder,
            '${item['filename']}',
          ].join('/'));
        }
      }
    }
    throw const StudioException('The run finished without a result.');
  }

  Future<void> cancelGenerate() async {
    _cancelled = true;
    final id = _promptId;
    if (id == null || port.value == null) return;
    try {
      await _request('POST', '/queue', body: {
        'delete': [id]
      });
      await _request('POST', '/interrupt', body: {'prompt_id': id});
    } on Exception {
      // The run may already be over.
    }
  }

  Future<void> refreshResults() async {
    if (!await output.exists()) {
      results.clear();
      return;
    }
    final files = <(File, DateTime)>[
      await for (final entity in output.list(recursive: true))
        if (entity is File && RegExp(r'\.(png|glb)$').hasMatch(entity.path))
          (entity, (await entity.stat()).modified),
    ]..sort((a, b) => b.$2.compareTo(a.$2));
    results.assignAll(files.take(60).map((f) => f.$1));
  }
}
