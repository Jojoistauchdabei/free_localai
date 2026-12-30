/// Chunk plan for multi-source downloads. Pure data, no I/O.
library;

/// Default chunk size for multi-source transfer (4 MiB, aligned).
const int kDefaultChunkSize = 4 * 1024 * 1024;

/// One chunk of a file.
class ChunkInfo {
  final int offset;
  final int length;

  const ChunkInfo({required this.offset, required this.length});
}

/// Split [size] into [chunkSize]-aligned chunks.
List<ChunkInfo> planChunks(int size, {int chunkSize = kDefaultChunkSize}) {
  if (size <= 0) return const [];
  final chunks = <ChunkInfo>[];
  var off = 0;
  while (off < size) {
    final len = (size - off < chunkSize) ? size - off : chunkSize;
    chunks.add(ChunkInfo(offset: off, length: len));
    off += len;
  }
  return chunks;
}
