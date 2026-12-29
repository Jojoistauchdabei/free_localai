import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/models/workspace.dart';
import 'package:privatelm/services/workspace_retrieval.dart';

void main() {
  Workspace workspace(List<WorkspaceFile> files) => Workspace(
        id: 'ws',
        name: 'Research',
        files: files,
      );

  WorkspaceFile file(String id, String name, String content) => WorkspaceFile(
        id: id,
        name: name,
        extension: 'md',
        size: content.length,
        content: content,
      );

  group('WorkspaceRetrieval.search', () {
    test('ranks relevant passages and preserves source information', () {
      final ws = workspace([
        file('a', 'notes.md',
            'Gardening is relaxing.\n\nLocal RAG searches workspace documents and returns cited passages.'),
        file('b', 'other.md', 'Local models can run without a network.'),
      ]);

      final results = WorkspaceRetrieval.search(ws, 'local RAG workspace');

      expect(results, hasLength(2));
      expect(results.first.fileName, 'notes.md');
      expect(results.first.text, contains('cited passages'));
      expect(results.first.source, startsWith('notes.md ('));
      expect(results.first.fileId, 'a');
    });

    test('returns nothing for empty or unmatched queries', () {
      final ws = workspace([file('a', 'notes.txt', 'A useful document.')]);

      expect(WorkspaceRetrieval.search(ws, '   '), isEmpty);
      expect(WorkspaceRetrieval.search(ws, 'quantum satellite'), isEmpty);
    });

    test('respects result limit and splits long paragraphs', () {
      final ws = workspace([
        file('a', 'long.txt',
            'Apple orchard grows well. Pear trees need water. Citrus fruit likes sun.'),
        file('b', 'second.txt', 'Apple varieties include gala and fuji.'),
      ]);

      final results = WorkspaceRetrieval.search(
        ws,
        'apple',
        limit: 1,
        maxPassageChars: 28,
      );

      expect(results, hasLength(1));
      expect(results.single.text.length, lessThanOrEqualTo(28));
      expect(results.single.startOffset, 0);
      expect(results.single.endOffset, greaterThan(0));
    });

    test('returns empty when the limit is not positive', () {
      final ws = workspace([file('a', 'notes.txt', 'RAG workspace search')]);
      expect(WorkspaceRetrieval.search(ws, 'RAG', limit: 0), isEmpty);
    });

    test('rare words outweigh filler words', () {
      final ws = workspace([
        file('a', 'a.txt',
            'What is the time and what is the date?\n\nWhat is the plan?\n\n'
            'What is the budget?\n\nWhat is the scope?\n\n'
            'The warranty lasts two years.'),
      ]);
      final results = WorkspaceRetrieval.search(ws, 'What is the warranty');
      expect(results.first.text, contains('two years'));
    });

    test('passages are verbatim slices, even without sentence ends', () {
      final content = '..add(value)..add(3.14)' * 20;
      final ws = workspace([file('a', 'code.dart', content)]);
      final results = WorkspaceRetrieval.search(ws, 'value',
          limit: 100, maxPassageChars: 50);
      expect(results, isNotEmpty);
      for (final r in results) {
        expect(r.text.length, lessThanOrEqualTo(50));
        expect(content.substring(r.startOffset, r.endOffset), r.text);
      }
    });
  });
}
