import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

final _fence = RegExp(r'^ {0,3}(`{3,}|~{3,})');
final _continuesList = RegExp(r'^(\s|[-*+]\s|\d{1,9}[.)]\s)');
final _linkDefinition = RegExp(r'^ {0,3}\[[^\]]+\]:', multiLine: true);

/// Splits markdown at blank lines into parts that render the same on their
/// own. Code blocks and lists stay whole.
List<String> splitMarkdownBlocks(String text) {
  // A link definition applies to the whole text.
  if (_linkDefinition.hasMatch(text)) return [text];
  final blocks = <String>[];
  final block = <String>[];
  String? fence;
  var blankBefore = false;
  for (final line in text.split('\n')) {
    final blank = line.trim().isEmpty;
    if (fence == null &&
        blankBefore &&
        !blank &&
        block.isNotEmpty &&
        !_continuesList.hasMatch(line)) {
      blocks.add(block.join('\n').trimRight());
      block.clear();
    }
    if (!blank || block.isNotEmpty) block.add(line);
    final mark = _fence.firstMatch(line)?.group(1);
    if (mark != null) {
      if (fence == null) {
        fence = mark;
      } else if (mark[0] == fence[0] &&
          mark.length >= fence.length &&
          line.trim() == mark) {
        fence = null;
      }
    }
    blankBefore = blank;
  }
  if (block.any((line) => line.trim().isNotEmpty)) blocks.add(block.join('\n'));
  return blocks;
}

/// Selectable markdown for answers that grow while they are generated: only
/// the block that changed is parsed and laid out again.
class MarkdownBlocks extends StatefulWidget {
  const MarkdownBlocks({
    super.key,
    required this.data,
    required this.styleSheet,
  });

  final String data;
  final MarkdownStyleSheet styleSheet;

  @override
  State<MarkdownBlocks> createState() => _MarkdownBlocksState();
}

class _MarkdownBlocksState extends State<MarkdownBlocks> {
  late List<String> _blocks;
  late List<Widget> _bodies;

  @override
  void initState() {
    super.initState();
    _blocks = splitMarkdownBlocks(widget.data);
    _bodies = [for (final block in _blocks) _body(block)];
  }

  @override
  void didUpdateWidget(MarkdownBlocks old) {
    super.didUpdateWidget(old);
    final restyled = widget.styleSheet != old.styleSheet;
    if (!restyled && widget.data == old.data) return;
    final blocks = splitMarkdownBlocks(widget.data);
    _bodies = [
      for (final (i, block) in blocks.indexed)
        !restyled && i < _blocks.length && _blocks[i] == block
            ? _bodies[i]
            : _body(block),
    ];
    _blocks = blocks;
  }

  Widget _body(String block) => MarkdownBody(
        data: block,
        selectable: true,
        softLineBreak: true,
        styleSheet: widget.styleSheet,
      );

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        spacing: widget.styleSheet.blockSpacing ?? 8,
        children: _bodies,
      );
}
