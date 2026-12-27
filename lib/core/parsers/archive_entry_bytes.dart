import 'dart:typed_data';

import 'package:archive/archive_io.dart';

/// Avoid ArchiveFile.content, which retains a second copy outside our LRU.
Uint8List readEntryBytes(ArchiveFile entry) {
  final output = OutputMemoryStream(
    size: entry.size.clamp(1024, 4 * 1024 * 1024),
  );
  entry.writeContent(output, freeMemory: false);
  return output.getBytes();
}
