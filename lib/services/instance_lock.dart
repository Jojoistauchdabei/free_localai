import 'dart:io';

/// Keeps a second app from opening the same data folder.
///
/// Hive's own lock is not enough: a failed open deletes the lock file of the
/// running app, so a later start gets in and both overwrite each other.
class InstanceLock {
  static RandomAccessFile? _held;

  /// True when this process may use [directory]. The lock lasts until the
  /// process ends or [release] is called; the file is never deleted.
  ///
  /// [boxes] are also checked for app versions without this lock.
  static Future<bool> acquire(String directory,
      {Iterable<String> boxes = const []}) async {
    if (_held != null) return true;
    await Directory(directory).create(recursive: true);
    final file = await File('$directory/privatelm.lock')
        .open(mode: FileMode.writeOnlyAppend);
    if (!await _tryLock(file)) {
      await file.close();
      return false;
    }
    for (final box in boxes) {
      final boxLock = File('$directory/${box.toLowerCase()}.lock');
      if (!await boxLock.exists()) continue;
      final raf = await boxLock.open(mode: FileMode.writeOnlyAppend);
      final free = await _tryLock(raf);
      await raf.close();
      if (!free) {
        await file.close();
        return false;
      }
    }
    _held = file;
    return true;
  }

  static Future<void> release() async {
    final file = _held;
    _held = null;
    await file?.close();
  }

  static Future<bool> _tryLock(RandomAccessFile file) async {
    try {
      await file.lock();
      return true;
    } on FileSystemException {
      return false;
    }
  }
}
