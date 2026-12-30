import 'dart:math';

import '../models/workspace.dart';

/// A relevant passage from a workspace file, with enough provenance to cite it.
class WorkspaceRetrievalResult {
  const WorkspaceRetrievalResult({
    required this.fileId,
    required this.fileName,
    required this.text,
    required this.startOffset,
    required this.endOffset,
    required this.score,
  });

  final String fileId;
  final String fileName;
  final String text;
  final int startOffset;
  final int endOffset;
  final double score;

  String get source => '$fileName ($startOffset-$endOffset)';
}

/// Lightweight lexical retrieval for workspace text. No index or persistence
/// is needed, so results always reflect the current workspace contents.
class WorkspaceRetrieval {
  WorkspaceRetrieval._();

  /// Returns the most relevant non-empty passages for [query].
  ///
  /// Text is split at blank lines first; long paragraphs are cut at the last
  /// line or sentence end that fits. Results with no query-term match are
  /// omitted.
  static List<WorkspaceRetrievalResult> search(
    Workspace workspace,
    String query, {
    int limit = 5,
    int maxPassageChars = 900,
  }) {
    if (limit <= 0 || maxPassageChars <= 0) return const [];
    final queryTerms = _terms(query).toSet();
    if (queryTerms.isEmpty) return const [];

    final passages = [
      for (final file in workspace.files)
        for (final passage in _passages(file.content, maxPassageChars))
          (file: file, passage: passage, counts: _countTerms(passage.text)),
    ];
    // Words found in most passages ("the", "is") say little about relevance;
    // rare ones decide (BM25 inverse document frequency).
    final weights = <String, double>{};
    for (final term in queryTerms) {
      final hits = passages.where((p) => p.counts.containsKey(term)).length;
      weights[term] = log(1 + (passages.length - hits + 0.5) / (hits + 0.5));
    }
    final totalWeight = weights.values.fold<double>(0, (a, b) => a + b);
    if (totalWeight == 0) return const [];
    final phrase = _normalize(query);

    final results = <WorkspaceRetrievalResult>[];
    for (final (:file, :passage, :counts) in passages) {
      if (!queryTerms.any(counts.containsKey)) continue;
      // Reward coverage first; a small term-frequency bonus distinguishes
      // passages that discuss a matched concept in more detail.
      var score = 0.0;
      weights.forEach((term, weight) {
        final count = (counts[term] ?? 0).clamp(0, 3);
        if (count > 0) score += weight / totalWeight * (1 + 0.1 * (count - 1));
      });
      if (_normalize(passage.text).contains(phrase)) score += 0.25;
      results.add(WorkspaceRetrievalResult(
        fileId: file.id,
        fileName: file.name,
        text: passage.text,
        startOffset: passage.start,
        endOffset: passage.end,
        score: score,
      ));
    }
    results.sort((a, b) {
      final byScore = b.score.compareTo(a.score);
      if (byScore != 0) return byScore;
      final byName = a.fileName.toLowerCase().compareTo(b.fileName.toLowerCase());
      return byName != 0 ? byName : a.startOffset.compareTo(b.startOffset);
    });
    return results.take(limit).toList(growable: false);
  }

  static List<String> _terms(String text) =>
      _normalize(text).split(' ').where((term) => term.length > 1).toList();

  static String _normalize(String text) => text
      .toLowerCase()
      .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
      .trim()
      .replaceAll(RegExp(r'\s+'), ' ');

  static Map<String, int> _countTerms(String text) {
    final counts = <String, int>{};
    for (final term in _terms(text)) {
      counts.update(term, (count) => count + 1, ifAbsent: () => 1);
    }
    return counts;
  }

  static final _paragraph = RegExp(r'\S[\s\S]*?(?=\n\s*\n|$)');
  static final _sentenceEnd = RegExp(r'\n|[.!?](?=\s)');

  /// Cuts [content] into verbatim slices of at most [maxChars] characters.
  static List<_Passage> _passages(String content, int maxChars) {
    final passages = <_Passage>[];
    for (final match in _paragraph.allMatches(content)) {
      var start = match.start;
      while (start < match.end) {
        var end = match.end;
        if (end - start > maxChars) {
          end = start + maxChars;
          final window = content.substring(start, end);
          final ends = _sentenceEnd.allMatches(window);
          final space = window.lastIndexOf(' ');
          if (ends.isNotEmpty) {
            end = start + ends.last.end;
          } else if (space > 0) {
            end = start + space + 1;
          } else if (end - start > 1 &&
              (content.codeUnitAt(end) & 0xFC00) == 0xDC00) {
            end--; // keep a surrogate pair together
          }
        }
        final text = content.substring(start, end).trimRight();
        if (text.trim().isNotEmpty) passages.add(_Passage(text, start, end));
        start = end;
      }
    }
    return passages;
  }
}

class _Passage {
  const _Passage(this.text, this.start, this.end);
  final String text;
  final int start;
  final int end;
}
