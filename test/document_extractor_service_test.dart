import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/document_extractor_service.dart';

void main() {
  group('DocumentExtractorService size limit', () {
    test('rejects oversized in-memory documents before parsing', () async {
      final bytes = List<int>.filled(
        DocumentExtractorService.maxFileSizeBytes + 1,
        0,
      );

      await expectLater(
        DocumentExtractorService.extractTextFromBytes(bytes, 'txt'),
        throwsA(isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('20 MiB'),
        )),
      );
    });

    test('rejects oversized files before reading their contents', () async {
      final file = File(
        '${Directory.systemTemp.path}/document-extractor-oversized-${pid}.txt',
      );
      addTearDown(() async {
        if (await file.exists()) await file.delete();
      });

      final handle = await file.open(mode: FileMode.write);
      try {
        await handle.setPosition(DocumentExtractorService.maxFileSizeBytes);
        await handle.writeByte(0);
      } finally {
        await handle.close();
      }

      await expectLater(
        DocumentExtractorService.extractText(file.path, 'txt'),
        throwsA(isA<FormatException>()),
      );
    });
  });
}
