import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/document_extractor_service.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart';

void main() {
  test('DOCX returns the text of its paragraphs', () async {
    final xml = utf8.encode(
        '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
        '<w:body><w:p><w:r><w:t xml:space="preserve">Grüße </w:t></w:r>'
        '<w:r><w:t>&amp; 世界</w:t></w:r></w:p><w:p/>'
        '<w:p><w:r><w:t>Zwei</w:t></w:r></w:p></w:body></w:document>');
    final bytes = ZipEncoder().encode(Archive()
      ..addFile(ArchiveFile('word/document.xml', xml.length, xml)));
    expect(await DocumentExtractorService.extractTextFromBytes(bytes, 'DOCX'),
        'Grüße & 世界\n\nZwei');
  });

  test('PDF and text files return their text', () async {
    final pdf = PdfDocument();
    for (final text in ['Hallo Welt', 'Seite zwei']) {
      pdf.pages.add().graphics.drawString(
          text, PdfStandardFont(PdfFontFamily.helvetica, 12),
          bounds: const Rect.fromLTWH(0, 0, 300, 50));
    }
    final bytes = await pdf.save();
    pdf.dispose();
    expect(await DocumentExtractorService.extractTextFromBytes(bytes, 'pdf'),
        allOf(contains('Hallo Welt'), contains('Seite zwei')));
    expect(
        await DocumentExtractorService.extractTextFromBytes(
            utf8.encode('a,ü\n'), 'csv'),
        'a,ü\n');
  });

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
