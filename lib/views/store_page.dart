import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// Public policy and developer-hosted private reporting form.
/// Never append prompts, generated content, identifiers or API keys.
Uri? storeUrl(String value) {
  final uri = Uri.tryParse(value);
  return uri != null &&
          uri.scheme == 'https' &&
          uri.host.isNotEmpty &&
          uri.userInfo.isEmpty
      ? uri
      : null;
}

final privacyUrl = storeUrl(const String.fromEnvironment('PRIVACY_URL'));
final reportUrl = storeUrl(const String.fromEnvironment('REPORT_URL'));

class StorePage extends StatefulWidget {
  const StorePage({super.key, required this.title, required this.url});
  final String title;
  final Uri url;

  @override
  State<StorePage> createState() => _StorePageState();
}

class _StorePageState extends State<StorePage> {
  late final WebViewController _web;
  bool _loading = true;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _web = WebViewController();
    _open();
  }

  Future<void> _open() async {
    setState(() {
      _failed = false;
      _loading = true;
    });
    try {
      await _web.setNavigationDelegate(NavigationDelegate(
        onNavigationRequest: (request) =>
            storeUrl(request.url)?.origin == widget.url.origin
                ? NavigationDecision.navigate
                : NavigationDecision.prevent,
        onPageFinished: (_) {
          if (mounted) setState(() => _loading = false);
        },
        onHttpError: (error) {
          if (error.request?.uri == widget.url) _fail();
        },
        onWebResourceError: (error) {
          if (error.isForMainFrame == true) _fail();
        },
      ));
      await _web.setJavaScriptMode(JavaScriptMode.unrestricted);
      await _web.loadRequest(widget.url);
    } catch (_) {
      _fail();
    }
  }

  void _fail() {
    if (mounted) setState(() => _failed = true);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: SafeArea(
        child: _failed
            ? Center(
                child: FilledButton.icon(
                onPressed: _open,
                icon: const Icon(Icons.refresh),
                label: const Text('Could not load page. Retry'),
              ))
            : Column(children: [
                if (_loading) const LinearProgressIndicator(),
                Expanded(child: WebViewWidget(controller: _web)),
              ]),
      ),
    );
  }
}
