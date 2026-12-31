import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

import '../core/ui.dart';
import '../services/t3_agent_service.dart';

/// A T3 Code agent waits for the user's decision. Nothing is allowed without
/// a tap, and only this one request.
class T3ApprovalCard extends StatefulWidget {
  const T3ApprovalCard({super.key, required this.request});

  final T3ApprovalRequest request;

  @override
  State<T3ApprovalCard> createState() => _T3ApprovalCardState();
}

class _T3ApprovalCardState extends State<T3ApprovalCard> {
  bool _busy = false;

  Future<void> _answer(Future<void> Function() send) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await send();
    } catch (e) {
      showToast('Answer not sent', '$e', tone: ToastTone.error);
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    final request = widget.request;
    return Container(
      margin: const EdgeInsets.fromLTRB(4, 0, 4, 8),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: t.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: t.hairline, width: 0.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(request.title,
              style: GoogleFonts.inter(
                  fontSize: 15, fontWeight: FontWeight.w600, color: t.text)),
          if (request.details.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * 0.2),
              child: SingleChildScrollView(
                child: SelectableText(request.details,
                    style: GoogleFonts.firaCode(fontSize: 12.5, color: t.muted)),
              ),
            ),
          ],
          if (!request.canApprove) ...[
            const SizedBox(height: 6),
            Text('This request can only be answered in T3 Code.',
                style: t.caption),
          ],
          const SizedBox(height: 12),
          Opacity(
            opacity: _busy ? 0.5 : 1,
            child: Row(children: [
              Expanded(
                child: TonalButton.neutral(context,
                    label: 'Deny', onTap: () => _answer(request.deny)),
              ),
              if (request.canApprove) ...[
                const SizedBox(width: 10),
                Expanded(
                  child: PrimaryButton(
                      label: 'Allow once',
                      onPressed:
                          _busy ? null : () => _answer(request.approve)),
                ),
              ],
            ]),
          ),
        ],
      ),
    );
  }
}
