import 'package:flutter/material.dart';

/// Shown instead of the app when it cannot open its data. Uses no services,
/// because none are running yet.
class StartupProblemApp extends StatelessWidget {
  const StartupProblemApp({
    super.key,
    required this.title,
    required this.message,
    this.details,
    this.onRetry,
    this.onClose,
  });

  final String title;
  final String message;
  final String? details;
  final VoidCallback? onRetry;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'PrivateLM',
        debugShowCheckedModeBanner: false,
        theme: ThemeData.light(),
        darkTheme: ThemeData.dark(),
        home: Scaffold(
          body: SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(title,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                              fontSize: 20, fontWeight: FontWeight.w600)),
                      const SizedBox(height: 12),
                      Text(message, textAlign: TextAlign.center),
                      if (details != null) ...[
                        const SizedBox(height: 12),
                        SelectableText(details!,
                            textAlign: TextAlign.center,
                            style: const TextStyle(fontSize: 12)),
                      ],
                      const SizedBox(height: 24),
                      Wrap(
                        spacing: 12,
                        runSpacing: 12,
                        alignment: WrapAlignment.center,
                        children: [
                          if (onClose != null)
                            OutlinedButton(
                                onPressed: onClose,
                                child: const Text('Close')),
                          if (onRetry != null)
                            FilledButton(
                                onPressed: onRetry,
                                child: const Text('Try again')),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
}
