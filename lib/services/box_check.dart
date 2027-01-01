import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;

/// A box whose damaged part was saved before Hive removes it.
class DamagedBox {
  const DamagedBox(this.box, this.savedTo, {required this.incompleteWrite});

  final String box;

  final String savedTo;

  /// Only the last write was cut off, e.g. by a crash.
  final bool incompleteWrite;
}

/// Hive cuts a box off at its first damaged record and drops everything
/// after it. This copies that part to `<box>.damaged-<time>` first.
///
/// Throws when that part cannot be saved, so the box must not be opened then.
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
        // Cut off at the end, or a damaged length with more records behind it.
        raf.setPositionSync(offset);
        incomplete = !_holdsRecord(raf.readSync(length - offset));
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
      rethrow;
    }
    return DamagedBox(box, target.path, incompleteWrite: incomplete);
  } finally {
    raf.closeSync();
  }
}

/// Whether an intact record starts anywhere behind the first byte of [data].
bool _holdsRecord(Uint8List data) {
  final view = ByteData.sublistView(data);
  for (var at = 1; at + 11 <= data.length; at++) {
    final size = view.getUint32(at, Endian.little);
    if (size < 11 || size > data.length - at) continue;
    // All keys are text: type 1, length, ASCII. Checked first because a
    // checksum for every possible size would take far too long.
    final keyEnd = at + 6 + data[at + 5];
    if (data[at + 4] != 1 || keyEnd > at + size - 4) continue;
    if (data.sublist(at + 6, keyEnd).any((c) => c < 0x20 || c > 0x7e)) continue;
    final end = at + size - 4;
    if (getCrc32(Uint8List.sublistView(data, at, end)) ==
        view.getUint32(end, Endian.little)) {
      return true;
    }
  }
  return false;
}
