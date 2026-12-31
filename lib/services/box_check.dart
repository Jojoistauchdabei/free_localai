import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;

/// A box whose damaged part was saved before Hive removes it.
class DamagedBox {
  const DamagedBox(this.box, this.savedTo, {required this.incompleteWrite});

  final String box;

  /// Null when an incomplete last write could not be saved.
  final String? savedTo;

  /// Only the last write was cut off, e.g. by a crash.
  final bool incompleteWrite;
}

/// Hive cuts a box off at its first damaged record and drops everything
/// after it. This copies that part to `<box>.damaged-<time>` first.
///
/// Throws when the disk has no room for a part that holds further records.
Future<List<DamagedBox>> saveDamagedBoxes(
        String directory, List<String> boxes) =>
    Isolate.run(() => boxes
        .map((box) => _check(directory, box.toLowerCase()))
        .whereType<DamagedBox>()
        .toList());

DamagedBox? _check(String directory, String box) {
  final file = File('$directory/$box.hive');
  if (!file.existsSync()) return null;
  final raf = file.openSync();
  try {
    final length = raf.lengthSync();
    var offset = 0;
    var incomplete = false;
    // Record: length (4 bytes, included), key, value, CRC-32 (4 bytes).
    while (offset < length) {
      raf.setPositionSync(offset);
      final head = raf.readSync(4);
      if (head.length < 4) {
        incomplete = true;
        break;
      }
      final size = ByteData.sublistView(head).getUint32(0, Endian.little);
      if (size < 8) break;
      if (size > length - offset) {
        incomplete = true;
        break;
      }
      final rest = raf.readSync(size - 4);
      final crc =
          ByteData.sublistView(rest).getUint32(rest.length - 4, Endian.little);
      final body = Uint8List.sublistView(rest, 0, rest.length - 4);
      if (getCrc32(body, getCrc32(head)) != crc) break;
      offset += size;
    }
    if (offset >= length) return null;

    final target = File('$directory/$box.damaged-'
        '${DateTime.now().millisecondsSinceEpoch}');
    try {
      final out = target.openSync(mode: FileMode.writeOnly);
      try {
        raf.setPositionSync(offset);
        while (true) {
          final chunk = raf.readSync(1 << 20);
          if (chunk.isEmpty) break;
          out.writeFromSync(chunk);
        }
        out.flushSync();
      } finally {
        out.closeSync();
      }
    } on FileSystemException {
      try {
        if (target.existsSync()) target.deleteSync();
      } on FileSystemException {
        // Nothing more to clean up.
      }
      if (!incomplete) rethrow;
      return DamagedBox(box, null, incompleteWrite: true);
    }
    return DamagedBox(box, target.path, incompleteWrite: incomplete);
  } finally {
    raf.closeSync();
  }
}
