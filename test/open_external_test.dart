import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/widgets/js_sandbox/open_external.dart';

void main() {
  test('Windows gets backslashes for files, addresses stay as they are', () {
    final (command, args) =
        externalOpenCommand('windows', r'C:\Users\me\Temp/artifact_1.html');
    expect(command, 'explorer');
    expect(args, [r'C:\Users\me\Temp\artifact_1.html']);
    expect(externalOpenCommand('windows', 'https://example.com/a/b').$2,
        ['https://example.com/a/b']);
    expect(externalOpenCommand('linux', '/tmp/a.html').$2, ['/tmp/a.html']);
  });
}
