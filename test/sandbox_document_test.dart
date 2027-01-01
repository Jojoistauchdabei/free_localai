import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/widgets/js_sandbox/sandbox_document.dart';

void main() {
  test('injects the bridge and CSP into a full document', () {
    const code = '<!doctype html><html><head><title>x</title></head>'
        '<body><h1>Hi</h1></body></html>';
    final doc = buildSandboxDocument(
      code: code,
      language: 'html',
      sandboxId: 'abc',
    );
    expect(doc, contains('<h1>Hi</h1>'));
    expect(doc, contains('Content-Security-Policy'));
    expect(doc, contains('__plmSandbox'));
    expect(doc, contains('"abc"'));
    expect(doc, contains('name="viewport"'));
    // Head content comes before the body.
    expect(doc.indexOf('Content-Security-Policy'),
        lessThan(doc.indexOf('<body>')));
  });

  test('wraps an html fragment in a document', () {
    final doc = buildSandboxDocument(
      code: '<div id="app"></div>',
      language: 'html',
      sandboxId: 'one',
    );
    expect(doc, contains('<!doctype html>'));
    expect(doc, contains('<body>'));
    expect(doc, contains('<div id="app"></div>'));
  });

  test('js gets a canvas shell', () {
    final doc = buildSandboxDocument(
      code: 'ctx.fillRect(0, 0, 10, 10);',
      language: 'js',
      sandboxId: 'two',
    );
    expect(doc, contains('<canvas'));
    expect(doc, contains('ctx.fillRect(0, 0, 10, 10);'));
  });

  test('svg gets a centered shell', () {
    final doc = buildSandboxDocument(
      code: '<svg width="10" height="10"><circle r="5"/></svg>',
      language: 'svg',
      sandboxId: 'three',
    );
    expect(doc, contains('<circle r="5"/>'));
    expect(doc, contains('place-items:center'));
  });

  test('the policy comes before everything the model wrote', () {
    const own = '<meta http-equiv="Content-Security-Policy" '
        'content="default-src *">';
    for (final code in const [
      '<script>leak()</script><html><head></head><body></body></html>',
      '<!-- <head> --><script>leak()</script><html><head></head></html>',
      '<!doctype html><html><script>leak()</script><head></head></html>',
      '<html data-x="<head>"><script>leak()</script></html>',
      '<html><head>$own</head><body><script>leak()</script></body></html>',
      '<html><!-- content-security-policy --><script>leak()</script></html>',
    ]) {
      final doc = buildSandboxDocument(
          code: code, language: 'html', sandboxId: 'four');
      final policy = doc.indexOf('<meta http-equiv="Content-Security-Policy" '
          'content="default-src \'none\'');
      expect(policy, greaterThanOrEqualTo(0), reason: code);
      expect(doc.substring(0, policy), '<!doctype html><html><head>');
      expect(doc.indexOf(code), greaterThan(policy), reason: code);
    }
  });
}
