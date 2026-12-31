import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:path_provider/path_provider.dart';

/// A GGUF model that lies somewhere on a disk or network drive.
class FoundModel {
  /// Unique display name, always ends with .gguf.
  final String name;

  /// File to load; for split models the first part.
  final String path;

  /// Bytes, all parts together.
  final int size;
  final DateTime modified;

  /// Short text such as "NAS · Models".
  final String location;

  /// False while the drive is not mounted or does not answer.
  final bool available;

  /// False when parts of a split model are missing.
  final bool complete;
  final List<String> partPaths;

  /// Side files in the same folder that belong to this model.
  final List<String> companions;

  const FoundModel({
    required this.name,
    required this.path,
    required this.size,
    required this.modified,
    required this.location,
    this.available = true,
    this.complete = true,
    this.partPaths = const [],
    this.companions = const [],
  });

  String? get mmprojPath => _side(_Side.vision);
  String? get engramPath => _side(_Side.engram);
  String? get drafterPath => _side(_Side.drafter);

  String? _side(_Side kind) =>
      companions.where((c) => _sideOf(_basename(c)) == kind).firstOrNull;
}

/// One folder tree to search: a mounted file system, share or drive letter.
class SearchDrive {
  final String root;
  final String label;
  final bool network;

  /// A WebDAV server, often a slow one that belongs to somebody else.
  final bool internet;

  /// Drives with the same key share a disk or server and are searched in turn.
  final String device;

  /// Folders below [root] that are searched elsewhere or not at all.
  final List<String> skip;

  const SearchDrive(this.root, this.label,
      {this.network = false,
      this.internet = false,
      this.device = '',
      this.skip = const []});
}

/// How the last search of one drive went.
class DriveResult {
  final SearchDrive drive;
  final Duration duration;

  /// False when the time limit was hit or the drive did not answer.
  final bool finished;
  const DriveResult(this.drive, this.duration, this.finished);
}

/// Finds every GGUF model over 1 GB on all disks and network drives. It only
/// lists folders and reads sizes: no file is opened, changed or deleted.
class ModelFinder extends GetxService {
  ModelFinder({
    this.ownModelsDir,
    this.cachePath,
    this.localLimit = const Duration(minutes: 3),
    this.networkLimit = const Duration(minutes: 5),
    this.internetLimit = const Duration(seconds: 30),
    this.listDrives = findDrives,
    @visibleForTesting this.useFind,
  });

  static const minBytes = 1000 * 1000 * 1000;

  static bool get supported =>
      !kIsWeb && (Platform.isLinux || Platform.isMacOS || Platform.isWindows);

  /// The app's own model folder; its files are listed by the app already.
  final String? ownModelsDir;
  final String? cachePath;
  final Duration localLimit;
  final Duration networkLimit;
  final Duration internetLimit;
  final Future<List<SearchDrive>> Function() listDrives;
  final bool? useFind;

  final models = <FoundModel>[].obs;
  final searching = false.obs;
  final results = <DriveResult>[].obs;

  final _files = <String, _File>{};
  final _names = <String, String>{};
  final _stops = <void Function()>{};

  /// Roots whose killed search still hangs in the kernel (dead server).
  final _stuck = <String>{};
  Future<void>? _running;
  Timer? _publishTimer;
  String? _ownDir;
  bool _loaded = false;
  bool _closed = false;

  /// Shows the remembered models, then searches all drives in the background.
  /// Never throws; a call during a search joins it. An [automatic] search, one
  /// the user did not ask for, leaves WebDAV servers alone.
  Future<void> scan({bool automatic = false}) {
    if (!supported || _closed) return Future.value();
    return _running ??= _scan(automatic).whenComplete(() => _running = null);
  }

  @override
  void onClose() {
    _closed = true;
    _publishTimer?.cancel();
    for (final stop in _stops.toList()) {
      stop();
    }
    super.onClose();
  }

  Future<void> _scan(bool automatic) async {
    searching.value = true;
    try {
      await _load();
      _publish();
      final drives = await listDrives();
      _markMissingDrives(drives, automatic);
      _publish();
      results.clear();
      final byDevice = <String, List<SearchDrive>>{};
      for (final drive in drives) {
        if (automatic && drive.internet) continue;
        byDevice.putIfAbsent(drive.device, () => []).add(drive);
      }
      await Future.wait(byDevice.values.map((queue) async {
        for (final drive in queue) {
          if (!_closed) await _searchDrive(drive);
        }
      }));
      if (_closed) return;
      // A drive pulled out during the search must not lose its models.
      _markMissingDrives(await listDrives(), automatic);
      _publish();
      await _save();
    } catch (e) {
      debugPrint('Model search: $e');
    } finally {
      _publishTimer?.cancel();
      _publishTimer = null;
      if (!_closed) searching.value = false;
    }
  }

  void _markMissingDrives(List<SearchDrive> drives, bool automatic) {
    final byRoot = {for (final d in drives) d.root: d};
    for (final file in _files.values) {
      final drive = byRoot[file.drive];
      if (drive == null) {
        file.available = false;
      } else if (automatic && drive.internet) {
        // Not searched, so being mounted again is all there is to know.
        file.available = true;
      }
    }
  }

  Future<void> _searchDrive(SearchDrive drive) async {
    final watch = Stopwatch()..start();
    final seen = <String>{};
    void found(_File file) {
      if (_closed) return;
      file
        ..drive = drive.root
        ..label = drive.label;
      _files[file.path] = file;
      seen.add(file.path);
      _publishTimer ??= Timer(const Duration(milliseconds: 300), () {
        _publishTimer = null;
        _publish();
      });
    }

    var end = _End.timeout;
    if (!_stuck.contains(drive.root)) {
      final limit = drive.internet
          ? internetLimit
          : drive.network
              ? networkLimit
              : localLimit;
      // A dead server shows itself here instead of at the long limit.
      end = drive.network && await _stillThere(drive.root, [drive.root]) == null
          ? _End.timeout
          : useFind ?? !Platform.isWindows
              ? await _run(findCommand(drive), limit, (line) {
                  final file = _File.parse(line);
                  if (file != null) found(file);
                }, stuckKey: drive.root)
              : await _walk(drive, limit, found);
    }
    if (_closed) return;

    final unseen = [
      for (final f in _files.values)
        if (f.drive == drive.root && !seen.contains(f.path)) f
    ];
    // "find" also reports an error for one unreadable folder, which is normal
    // on local disks. On a network drive it can mean that the server is gone.
    final sure = end == _End.ok || (end == _End.errors && !drive.network);
    if (unseen.isNotEmpty) {
      final there =
          await _stillThere(drive.root, [for (final f in unseen) f.path]);
      final mounted = (await listDrives()).any((d) => d.root == drive.root);
      for (final file in unseen) {
        file.available = there != null && there.contains(file.path);
        // Forgotten only when the drive answered and the file is really gone.
        if (there != null && !file.available && sure && mounted) {
          _files.remove(file.path);
        }
      }
    }
    results.add(DriveResult(
        drive, watch.elapsed, end == _End.ok || end == _End.errors));
    _publish();
  }

  /// Which of [paths] exist; null when the drive does not answer.
  Future<Set<String>?> _stillThere(String root, List<String> paths) async {
    const limit = Duration(seconds: 5);
    if (_stuck.contains(root)) return null;
    if (useFind ?? !Platform.isWindows) {
      final there = <String>{};
      final end = await _run([
        'stat', '-L', Platform.isMacOS ? '-f' : '-c', //
        Platform.isMacOS ? '%N' : '%n', '--', ...paths
      ], limit, there.add, stuckKey: root);
      return end == _End.ok || end == _End.errors ? there : null;
    }
    return Isolate.run<Set<String>?>(() => _existing(paths))
        .timeout(limit, onTimeout: () => null);
  }

  /// Runs [command] with the lowest priority and kills it at the time limit.
  /// A process instead of an isolate: a dead server blocks the caller inside
  /// the kernel, and only another process can be left behind safely.
  Future<_End> _run(
      List<String> command, Duration limit, void Function(String) onLine,
      {String? stuckKey}) async {
    final Process process;
    try {
      process = await _startIdle(command);
    } on ProcessException catch (e) {
      debugPrint('Model search: $e');
      return _End.failed;
    }
    final done = Completer<_End>();
    void stop() {
      if (done.isCompleted) return;
      if (stuckKey != null) _stuck.add(stuckKey);
      process.kill(ProcessSignal.sigkill);
      done.complete(_End.timeout);
    }

    _stops.add(stop);
    final timer = Timer(limit, stop);
    final errors = process.stderr.listen((_) {}, onError: (_) {});
    final output = process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(onLine, onError: (_) {});
    final outputDone = output.asFuture<void>();
    unawaited(process.exitCode.then((code) async {
      if (stuckKey != null) _stuck.remove(stuckKey);
      if (done.isCompleted) return;
      // Short grace: a leftover child may still hold the pipe open.
      await outputDone.timeout(const Duration(seconds: 2), onTimeout: () {});
      if (!done.isCompleted) done.complete(code == 0 ? _End.ok : _End.errors);
    }));
    final end = await done.future;
    timer.cancel();
    _stops.remove(stop);
    if (end == _End.timeout) {
      // Normally gone at once; if not, it stays in [_stuck].
      await process.exitCode
          .timeout(const Duration(seconds: 1), onTimeout: () => -1);
    }
    unawaited(output.cancel());
    unawaited(errors.cancel());
    return end;
  }

  static Future<Process> _startIdle(List<String> command) async {
    // LC_ALL=C: file names are bytes, so odd encodings still match "*.gguf".
    const env = {'LC_ALL': 'C'};
    final idle = [
      if (Platform.isLinux) ...['ionice', '-c', '3'],
      'nice', '-n', '19', ...command //
    ];
    try {
      return await Process.start(idle.first, idle.sublist(1), environment: env);
    } on ProcessException {
      return Process.start(command.first, command.sublist(1), environment: env);
    }
  }

  /// Windows: the same search in an isolate, there is no "find" there.
  Future<_End> _walk(
      SearchDrive drive, Duration limit, void Function(_File) onFile) async {
    final port = ReceivePort();
    final done = Completer<_End>();
    void finish(_End end) {
      if (!done.isCompleted) done.complete(end);
    }

    port.listen((message) {
      if (message is List && message.length == 5) {
        onFile(_File(message[0], message[1], message[2], message[3],
            isLink: message[4]));
      } else {
        // null = finished; the error list of a crashed isolate has 2 entries.
        finish(message == null ? _End.ok : _End.failed);
      }
    });
    final isolate = await Isolate.spawn(
        _walkTree, (port.sendPort, drive.root, drive.skip),
        onError: port.sendPort);
    void stop() {
      isolate.kill(priority: Isolate.immediate);
      finish(_End.timeout);
    }

    _stops.add(stop);
    final timer = Timer(limit, stop);
    final end = await done.future;
    timer.cancel();
    _stops.remove(stop);
    port.close();
    return end;
  }

  // ---- Result list -------------------------------------------------------

  void _publish() {
    if (_closed) return;
    // Names of the app's own files are taken, or one would hide the other.
    final ownNames = {
      for (final f in _files.values)
        if (_dirname(f.path) == _ownDir) _basename(f.path).toLowerCase()
    };
    // Not assignAll: that also reports an empty list in between.
    models.value = _buildModels(_files.values, _ownDir, _names, ownNames);
  }

  Future<File?> _cacheFile() async {
    try {
      final path = cachePath ??
          '${(await getApplicationSupportDirectory()).path}/found_models.json';
      return File(path);
    } catch (_) {
      return null;
    }
  }

  Future<void> _load() async {
    if (_loaded) return;
    _loaded = true;
    final own = ownModelsDir;
    if (own != null) {
      try {
        _ownDir = await Directory(own).resolveSymbolicLinks();
      } on FileSystemException {
        _ownDir = own;
      }
    }
    try {
      final file = await _cacheFile();
      if (file == null || !await file.exists()) return;
      final data = jsonDecode(await file.readAsString()) as Map;
      for (final entry in data['files'] as List) {
        final cached = _File.fromJson(entry as Map);
        _files[cached.path] = cached;
      }
      _names.addAll((data['names'] as Map).cast<String, String>());
    } catch (e) {
      debugPrint('Model search: cache ignored, $e');
    }
  }

  Future<void> _save() async {
    try {
      final file = await _cacheFile();
      if (file == null) return;
      _names.removeWhere((path, _) => !_files.containsKey(path));
      await file.parent.create(recursive: true);
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(jsonEncode({
        'files': [for (final f in _files.values) f.toJson()],
        'names': _names,
      }));
      await temp.rename(file.path);
    } catch (e) {
      debugPrint('Model search: cache not saved, $e');
    }
  }
}

enum _End { ok, errors, timeout, failed }

enum _Side { vision, engram, drafter }

final _visionName = RegExp('mmproj|projector', caseSensitive: false);
final _engramName = RegExp(r'(^|[-_. ])engram', caseSensitive: false);
final _drafterName = RegExp(r'dspark|drafter|(^|[-_. ])draft([-_. ]|$)|^mtp-',
    caseSensitive: false);
final _splitName =
    RegExp(r'^(.*)-(\d{5})-of-(\d{5})\.gguf$', caseSensitive: false);

_Side? _sideOf(String name) => _visionName.hasMatch(name)
    ? _Side.vision
    : _engramName.hasMatch(name)
        ? _Side.engram
        : _drafterName.hasMatch(name)
            ? _Side.drafter
            : null;

final _separator = RegExp(!kIsWeb && Platform.isWindows ? r'[\\/]' : '/');

String _basename(String path) => path.split(_separator).last;

String _dirname(String path) {
  final cut = path.lastIndexOf(_separator);
  return cut <= 0 ? '/' : path.substring(0, cut);
}

class _File {
  final String path;
  final int size;
  final int modified; // seconds since 1970

  /// Same for all names of one file (hard links, symlinks, second mounts).
  final String id;
  final bool isLink;
  String drive = '';
  String label = '';
  bool available = true;

  _File(this.path, this.size, this.modified, this.id, {this.isLink = false});

  /// "f|device:inode|size|mtime|path" from the stat call in [findCommand].
  static _File? parse(String line) {
    final p = line.split('|');
    if (p.length < 5) return null;
    final path = p.sublist(4).join('|');
    final size = int.tryParse(p[2]);
    // U+FFFD: the name is not valid UTF-8, Dart could not open the file.
    if (size == null || path.contains('\uFFFD')) return null;
    return _File(path, size, int.tryParse(p[3]) ?? 0, p[1],
        isLink: p[0] == 'l');
  }

  factory _File.fromJson(Map m) =>
      _File(m['path'], m['size'], m['modified'], m['id'], isLink: m['link'])
        ..drive = m['drive']
        ..label = m['label']
        ..available = m['available'];

  Map<String, Object> toJson() => {
        'path': path,
        'size': size,
        'modified': modified,
        'id': id,
        'link': isLink,
        'drive': drive,
        'label': label,
        'available': available,
      };
}

/// Turns raw files into models: one entry per real file or split set, side
/// files attached. [names] keeps the display names given earlier.
List<FoundModel> _buildModels(Iterable<_File> rawFiles, String? ownDir,
    Map<String, String> names, Set<String> ownNames) {
  final byId = <String, List<_File>>{};
  for (final f in rawFiles) {
    byId.putIfAbsent('${f.id}|${f.size}', () => []).add(f);
  }
  final folders = <String, List<_File>>{};
  for (final same in byId.values) {
    if (same.any((f) => _dirname(f.path) == ownDir)) continue;
    // Prefer what can be loaded now, then the real file, then the short path.
    same.sort((a, b) {
      if (a.available != b.available) return a.available ? -1 : 1;
      if (a.isLink != b.isLink) return a.isLink ? 1 : -1;
      final length = a.path.length.compareTo(b.path.length);
      return length != 0 ? length : a.path.compareTo(b.path);
    });
    folders.putIfAbsent(_dirname(same.first.path), () => []).add(same.first);
  }

  final found = <FoundModel>[];
  for (final MapEntry(key: folder, value: files) in folders.entries) {
    final sides = <String>[];
    final sets = <String, List<_File>>{};
    files.sort((a, b) => a.path.compareTo(b.path));
    for (final file in files) {
      final name = _basename(file.path);
      if (_sideOf(name) != null) {
        sides.add(file.path);
        continue;
      }
      final split = _splitName.firstMatch(name);
      final key = split == null
          ? name
          : '${split[1]!.toLowerCase()}|${split[3]}'; // "|" = split set
      sets.putIfAbsent(key, () => []).add(file);
    }
    final bases = {
      for (final set in sets.values)
        _baseWords(_basename(set.first.path)).join(' ')
    };
    for (final parts in sets.values) {
      final size = parts.fold(0, (sum, f) => sum + f.size);
      if (size <= ModelFinder.minBytes) continue;
      final first = parts.first;
      final split = _splitName.firstMatch(_basename(first.path));
      final parent = folder == first.drive || first.drive.startsWith(folder)
          ? ''
          : _basename(folder);
      found.add(FoundModel(
        name: _basename(first.path),
        path: first.path,
        size: size,
        modified: DateTime.fromMillisecondsSinceEpoch(first.modified * 1000),
        location: [first.label, if (parent.isNotEmpty) parent].join(' · '),
        available: parts.every((f) => f.available),
        complete: split == null || parts.length == int.parse(split[3]!),
        partPaths: [for (final f in parts) f.path],
        companions: [
          for (final side in sides)
            if (_belongs(_basename(side), _basename(first.path), bases)) side
        ],
      ));
    }
  }

  found.sort((a, b) => a.path.compareTo(b.path));
  final taken = {
    ...ownNames,
    for (final m in found)
      if (names[m.path] != null) names[m.path]!.toLowerCase()
  };
  return [
    for (final m in found)
      FoundModel(
        name: names[m.path] ??= _uniqueName(m, taken),
        path: m.path,
        size: m.size,
        modified: m.modified,
        location: m.location,
        available: m.available,
        complete: m.complete,
        partPaths: m.partPaths,
        companions: m.companions,
      )
  ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
}

String _uniqueName(FoundModel m, Set<String> taken) {
  final stem = m.name.substring(0, m.name.length - 5);
  var name = '$stem.gguf';
  for (var i = 1; !taken.add(name.toLowerCase()); i++) {
    name = '$stem (${m.location}${i == 1 ? '' : ' $i'}).gguf';
  }
  return name;
}

/// The words that name the model, without quantisation, part and side words.
Set<String> _baseWords(String name) => name
    .toLowerCase()
    .replaceFirst(RegExp(r'(-\d{5}-of-\d{5})?\.gguf$'), '')
    .replaceAll(
        RegExp(r'mmproj|projector|engram|dspark|drafter|draft|\bmtp\b|'
            r'\b(ud|i1)\b|\b(bf|f|fp)(16|32)\b|\b(iq|q)\d+(_[a-z0-9]+)*\b'),
        ' ')
    .split(RegExp(r'[^a-z0-9.]+'))
    .where((w) => w.isNotEmpty && !RegExp(r'^(\d{4,}|\.+)$').hasMatch(w))
    .toSet();

/// A wrong side file breaks loading, so with several models in one folder the
/// names have to match.
bool _belongs(String side, String model, Set<String> basesInFolder) {
  if (basesInFolder.length == 1) return true;
  final words = _baseWords(side);
  return words.isNotEmpty && _baseWords(model).containsAll(words);
}

// ---- Folder walk ---------------------------------------------------------

/// Never models: trash, snapshots, containers, version control, system data.
const _skipNames = [
  '.git', 'node_modules', '.Trash', '.Trash-*', '.Trashes', r'$RECYCLE.BIN', //
  'System Volume Information', '.snapshots', '@snapshots', 'timeshift',
  'timeshift-btrfs', '.zfs', '.btrfs', '@eaDir', '#recycle', '#snapshot',
  'lost+found', '*.photoslibrary', '.Spotlight-V100', '.fseventsd',
];
const _skipPaths = [
  '*/.local/share/Trash', '*/share/containers', '*/var/lib/docker', //
  '*/var/lib/containers', '*/var/lib/containerd', '*/var/lib/waydroid',
  '*/var/lib/machines', '*/var/lib/flatpak', '*/var/lib/snapd', '*/var/cache',
];
const _skipFromRoot = ['/proc', '/sys', '/dev', '/run', '/boot', '/snap'];

/// Cache folders are skipped, except where LLM tools keep downloaded models.
const _cacheNames = ['.cache', 'Caches'];
const _modelCaches = ['huggingface', 'llama.cpp', 'lm-studio'];

/// Prints one line per *.gguf file, see [_File.parse].
@visibleForTesting
List<String> findCommand(SearchDrive drive) {
  String literal(String path) =>
      path.replaceAllMapped(RegExp(r'[\\*?\[\]]'), (m) => '\\${m[0]}');
  final tests = [
    // Paths first: other mounts are left out before anything asks for their
    // details, which would block on a dead server.
    for (final p in drive.skip) ['-path', literal(p)],
    if (drive.root == '/')
      for (final p in _skipFromRoot) ['-path', p],
    for (final p in _skipPaths) ['-path', p],
    for (final n in _skipNames) ['-name', n],
    for (final c in _cacheNames)
      [
        '-path', '*/$c/*', //
        for (final m in _modelCaches) ...['!', '-path', '*/$c/$m*'],
      ],
  ];
  List<String> stat(String kind, List<String> flags) => Platform.isMacOS
      ? ['stat', ...flags, '-f', '$kind|%d:%i|%z|%m|%N', '{}', ';']
      : ['stat', ...flags, '-c', '$kind|%d:%i|%s|%Y|%n', '{}', ';'];
  return [
    'find', drive.root, '(', //
    for (final (i, test) in tests.indexed) ...[if (i > 0) '-o', ...test],
    ')', '-prune', '-o', '-iname', '*.gguf', '(',
    '-type', 'f', '-exec', ...stat('f', const []),
    '-o', '-type', 'l', '-exec', ...stat('l', const ['-L']), ')',
  ];
}

Set<String> _existing(List<String> paths) => paths
    .where((p) => FileSystemEntity.typeSync(p) != FileSystemEntityType.notFound)
    .toSet();

void _walkTree((SendPort, String, List<String>) args) {
  final (port, root, skip) = args;
  RegExp glob(String s) =>
      RegExp('^${s.split('*').map(RegExp.escape).join('.*')}\$',
          caseSensitive: false);
  final skipNames = [for (final n in _skipNames) glob(n)];
  final skipDirs = {for (final p in skip) p.toLowerCase()};
  final open = [root];
  while (open.isNotEmpty) {
    final dir = open.removeLast();
    final parent = _basename(dir).toLowerCase();
    final inCache = parent == '.cache' ||
        parent == 'caches' ||
        (parent == 'temp' && dir.toLowerCase().contains('appdata'));
    try {
      for (final entry in Directory(dir).listSync(followLinks: false)) {
        final path = entry.path;
        final name = _basename(path);
        if (entry is Directory) {
          if (skipNames.any((s) => s.hasMatch(name)) ||
              skipDirs.contains(path.toLowerCase()) ||
              (inCache && !_modelCaches.contains(name.toLowerCase()))) {
            continue;
          }
          open.add(path);
        } else if (name.toLowerCase().endsWith('.gguf')) {
          final isLink = entry is Link;
          final stat = FileStat.statSync(path);
          if (stat.type != FileSystemEntityType.file) continue;
          port.send([
            path,
            stat.size,
            stat.modified.millisecondsSinceEpoch ~/ 1000,
            (isLink ? File(path).resolveSymbolicLinksSync() : path)
                .toLowerCase(),
            isLink,
          ]);
        }
      }
    } on FileSystemException {
      // Folders without read permission are normal.
    }
  }
  port.send(null);
}

// ---- Drives --------------------------------------------------------------

/// All disks and network drives that are connected right now.
Future<List<SearchDrive>> findDrives() async {
  if (Platform.isLinux) return _linuxDrives();
  if (Platform.isMacOS) return _macDrives();
  if (Platform.isWindows) return _windowsDrives();
  return const [];
}

const _localTypes = {
  'ext2', 'ext3', 'ext4', 'btrfs', 'xfs', 'f2fs', 'bcachefs', 'zfs', 'jfs', //
  'reiserfs', 'vfat', 'exfat', 'ntfs', 'ntfs3', 'fuseblk', 'hfsplus', 'apfs',
  'fuse.mergerfs', 'fuse.ntfs-3g', 'fuse.exfat', 'fuse.gocryptfs',
  'fuse.cryfs', 'fuse.encfs',
};
const _networkTypes = {
  'nfs', 'nfs4', 'cifs', 'smb3', 'smbfs', 'davfs', 'ceph', 'glusterfs', '9p', //
  'afs', 'fuse.sshfs', 'fuse.rclone', 'fuse.davfs', 'fuse.davfs2',
  'fuse.glusterfs', 'fuse.s3fs', 'fuse.smbnetfs', 'fuse.curlftpfs',
};

class _Mount {
  final String root; // part of the file system that is mounted
  final String point;
  final String type;
  final String source;
  _Mount(this.root, this.point, this.type, this.source);

  bool get network =>
      _networkTypes.contains(type) ||
      (type == 'fuse' && source.contains('://'));

  bool get searchable =>
      (network || _localTypes.contains(type)) &&
      !source.startsWith('/dev/loop') &&
      !_systemPoint.hasMatch(point);

  static final _systemPoint = RegExp(
      r'^/(proc|sys|dev|boot|snap|efi|run(?!/media/)|var/cache)(/|$)|'
      r'/var/lib/(docker|containers|containerd|waydroid|machines|flatpak|snapd)'
      r'(/|$)|/share/containers/');
}

String _under(String base, String path) =>
    base == '/' ? path : '$base${path == '/' ? '' : path}';

bool _isBelow(String path, String base) =>
    path != base && path.startsWith(base == '/' ? '/' : '$base/');

/// Reads /proc/self/mountinfo: like /proc/mounts, but it also names the
/// mounted part of a file system, which tells bind mounts apart.
@visibleForTesting
List<SearchDrive> drivesFromMountInfo(String mountInfo, String home,
    {Map<String, String> labels = const {}}) {
  String plain(String s) => s.replaceAllMapped(RegExp(r'\\([0-7]{3})'),
      (m) => String.fromCharCode(int.parse(m[1]!, radix: 8)));

  final byPoint = <String, _Mount>{};
  for (final line in const LineSplitter().convert(mountInfo)) {
    final f = line.split(' ');
    final dash = f.indexOf('-', 6);
    if (dash < 0 || f.length < dash + 3) continue;
    // The last mount on a folder hides the earlier ones (autofs).
    byPoint[plain(f[4])] =
        _Mount(plain(f[3]), plain(f[4]), f[dash + 1], plain(f[dash + 2]));
  }

  // Home is searched on its own and first, most models are there.
  if (!byPoint.containsKey(home)) {
    final owner = byPoint.values
        .where((m) => _isBelow(home, m.point))
        .fold<_Mount?>(null,
            (a, b) => a == null || b.point.length > a.point.length ? b : a);
    if (owner != null && owner.searchable) {
      final rest = home.substring(owner.point == '/' ? 0 : owner.point.length);
      byPoint[home] =
          _Mount(_under(owner.root, rest), home, owner.type, owner.source);
    }
  }

  final mounts = byPoint.values.where((m) => m.searchable).toList()
    ..sort((a, b) {
      if ((a.point == home) != (b.point == home))
        return a.point == home ? -1 : 1;
      final length = a.point.length.compareTo(b.point.length);
      return length != 0 ? length : a.point.compareTo(b.point);
    });
  final once = <String>{};
  final kept = mounts.where((m) => once.add('${m.source}|${m.root}')).toList();

  return [
    for (final m in kept)
      SearchDrive(
        m.point,
        _label(m, home, labels),
        network: m.network,
        internet: m.source.contains('://') || m.type.contains('dav'),
        device: _device(m),
        skip: {
          for (final other in byPoint.keys)
            if (_isBelow(other, m.point)) other,
          // Mounted elsewhere too (bind mount, subvolume): searched there.
          for (final other in kept)
            if (other.source == m.source && _isBelow(other.root, m.root))
              _under(m.point,
                  other.root.substring(m.root == '/' ? 0 : m.root.length)),
        }.toList(),
      )
  ];
}

/// The physical disk or the server behind a mount.
String _device(_Mount m) {
  if (!m.network) {
    final disk = RegExp(r'^/dev/(nvme\d+n\d+|mmcblk\d+|[shv]d[a-z]+)')
        .firstMatch(m.source);
    return disk?[1] ?? m.source;
  }
  final host = RegExp(r'^(?:\w+:)?//([^/]+)|^(?:[^@/]*@)?([^:/]+):')
      .firstMatch(m.source);
  return 'net:${host?[1] ?? host?[2] ?? m.source}';
}

String _label(_Mount m, String home, Map<String, String> labels) {
  if (m.point == home) return 'Home';
  if (m.point == '/') return 'System disk';
  final label = m.network ? null : labels[m.source];
  if (label != null) return label;
  final name = _basename(m.point);
  return RegExp(r'^[0-9a-fA-F]{4,}-[0-9a-fA-F-]+$').hasMatch(name)
      ? 'Disk ${name.split('-').first}'
      : name;
}

/// "smb-share:server=nas,share=models" -> "models on nas". Phones and cameras
/// (mtp, gphoto2) are left out.
@visibleForTesting
SearchDrive? gvfsDrive(String path) {
  final name = _basename(path);
  final kind = name.split(':').first;
  if (!const {
    'smb-share',
    'sftp',
    'dav',
    'davs',
    'nfs',
    'afp-volume',
    'ftp',
    'ftps'
  }.contains(kind)) {
    return null;
  }
  final values = {
    for (final part in name.substring(kind.length + 1).split(','))
      if (part.contains('=')) part.split('=').first: part.split('=').last
  };
  final host = values['server'] ?? values['host'] ?? name;
  final share = values['share'] ?? values['volume'];
  return SearchDrive(path, share == null ? host : '$share on $host',
      network: true, internet: kind.startsWith('dav'), device: 'net:$host');
}

List<String> _shares = const [];

Future<List<SearchDrive>> _linuxDrives() async {
  final env = Platform.environment;
  var home = env['HOME'] ?? '/home';
  try {
    home = await Directory(home).resolveSymbolicLinks();
  } on FileSystemException {
    // Keep it as it is.
  }
  final labels = <String, String>{};
  try {
    await for (final link in Directory('/dev/disk/by-label').list()) {
      labels[await link.resolveSymbolicLinks()] = _basename(link.path)
          .replaceAllMapped(RegExp(r'\\x([0-9a-f]{2})'),
              (m) => String.fromCharCode(int.parse(m[1]!, radix: 16)));
    }
  } on FileSystemException {
    // No labels.
  }
  final info = await File('/proc/self/mountinfo').readAsString();
  final drives = drivesFromMountInfo(info, home, labels: labels);
  // Shares opened in the file manager.
  final gvfs = RegExp(r' (/\S+/gvfs) .* - fuse\.gvfsd-fuse ').firstMatch(info);
  if (gvfs != null) {
    // A busy share can delay this list; its drives are not gone then.
    _shares = await listFolders(gvfs[1]!) ?? _shares;
    for (final path in _shares) {
      final drive = gvfsDrive(path);
      if (drive != null) drives.add(drive);
    }
  }
  return drives;
}

/// Sub-folders of a folder that might not answer; null when it does not.
@visibleForTesting
Future<List<String>?> listFolders(String path) async {
  try {
    final p =
        await Process.start('find', [path, '-mindepth', '1', '-maxdepth', '1']);
    unawaited(p.stderr.drain<void>().catchError((_) {}));
    final out = p.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .toList()
        // Without this the timeout may not return null at run time.
        .then<List<String>?>((folders) => folders);
    return await out.timeout(const Duration(seconds: 5), onTimeout: () {
      p.kill(ProcessSignal.sigkill);
      return null;
    });
  } on ProcessException {
    return null;
  }
}

Future<List<SearchDrive>> _macDrives() async {
  final home = Platform.environment['HOME'] ?? '/Users';
  final result = await Process.run('mount', const []);
  return [
    SearchDrive(home, 'Home', device: 'disk'),
    ...macVolumes('${result.stdout}'),
  ];
}

/// "//me@nas/models on /Volumes/models (smbfs, nodev)"
@visibleForTesting
List<SearchDrive> macVolumes(String mountOutput) => [
      for (final m in RegExp(r'^(.*?) on (/Volumes/.*) \((\w+)[^()]*\)$',
              multiLine: true)
          .allMatches(mountOutput))
        SearchDrive(m[2]!, _basename(m[2]!),
            network: const {'smbfs', 'nfs', 'afpfs', 'webdav', 'ftp', 'macfuse'}
                .contains(m[3]),
            internet: m[3] == 'webdav',
            device: _device(_Mount('/', m[2]!, m[3]!, m[1]!)))
    ];

Future<List<SearchDrive>> _windowsDrives() async {
  final windows = Platform.environment['SystemRoot'] ?? r'C:\Windows';
  // Only the names and types: this does not wait for disconnected drives.
  final result = await Process.run('powershell', const [
    '-NoProfile', '-NonInteractive', '-Command', //
    r'[IO.DriveInfo]::GetDrives() | % { "$($_.Name)|$($_.DriveType)" }',
  ]);
  return windowsDrives('${result.stdout}', windows);
}

@visibleForTesting
List<SearchDrive> windowsDrives(String output, String windowsDir) => [
      for (final m in RegExp(r'^([A-Z]:\\)\|(Fixed|Removable|Network)\s*$',
              multiLine: true)
          .allMatches(output))
        SearchDrive(m[1]!, 'Drive ${m[1]!.substring(0, 2)}',
            network: m[2] == 'Network',
            device: m[2] == 'Fixed' ? 'disk' : m[1]!,
            skip: [windowsDir])
    ];
