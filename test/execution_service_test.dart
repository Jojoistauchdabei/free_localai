import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/execution_service.dart';

void main() {
  late ExecutionService service;

  setUp(() {
    service = ExecutionService();
  });

  group('extractCommand', () {
    test('accepts a strict first-line CMD: command', () {
      expect(service.extractCommand('CMD: ls -la'), 'ls -la');
      expect(service.extractCommand('CMD: settings put global zen_mode 1'),
          'settings put global zen_mode 1');
    });

    test('trims surrounding whitespace', () {
      expect(service.extractCommand('  CMD: reboot  \n'), 'reboot');
    });

    test('ignores answers without a CMD: line', () {
      expect(service.extractCommand('I would reboot the device now.'), isNull);
      expect(service.extractCommand('MSG: All done!'), isNull);
      expect(service.extractCommand(''), isNull);
    });

    test('only trusts the very first line', () {
      expect(service.extractCommand('Sure!\nCMD: reboot'), isNull);
      expect(service.extractCommand('```\nCMD: reboot\n```'), isNull);
    });

    test('rejects empty commands and characters the user cannot see', () {
      expect(service.extractCommand('CMD:'), isNull);
      expect(service.extractCommand('CMD: ls\x03rm -rf x'), isNull);
      expect(service.extractCommand('CMD: ls \u202Etxt.a'), isNull);
    });
  });

  group('isReadOnlyCommand', () {
    test('lets plain reading commands through', () {
      for (final command in [
        'ls', 'pwd', 'ls -la /tmp', 'cat a.txt', 'head -n 3 f', 'uname -a', //
        'df -h', 'du -s .', 'ps', 'find . -name notes.txt', 'grep -r "a b" .',
        'wc -l f', 'echo hello', 'date', 'date +%F', 'whoami',
      ]) {
        expect(ExecutionService.isReadOnlyCommand(command), isTrue,
            reason: command);
      }
    });

    test('everything else needs the user', () {
      for (final command in [
        'rm -rf /host', 'apk add curl', 'ls; rm x', 'ls && rm x', 'ls | sh', //
        'echo a > b', 'cat < f', r'echo $(rm x)', 'echo `rm x`', 'ls & rm x',
        'find . -delete', 'find . -exec rm {} +', 'find . -"delete"', //
        r'find . -de\lete', 'find *', 'find . -ok rm', 'find . -fprint x',
        'date -s 12:00', 'date 01010000', '/tmp/ls', './ls', 'A=1 ls', //
        'lsof', 'reboot', 'ls\nrm x', '',
      ]) {
        expect(ExecutionService.isReadOnlyCommand(command), isFalse,
            reason: command);
      }
    });
  });

  group('executeCommand', () {
    test('reports unavailability without a runner', () async {
      expect(
        await service.executeCommand('ls'),
        contains('Command execution is not available'),
      );
    });

    test('runs through the registered runner', () async {
      var ran = false;
      service.setCommandRunner((command) async {
        ran = true;
        return 'file1\nfile2';
      });
      expect(await service.executeCommand('ls'), 'file1\nfile2');
      expect(ran, isTrue);
    });

    test('runs other commands only once they are approved', () async {
      final ran = <String>[];
      service.setCommandRunner((command) async {
        ran.add(command);
        return 'done';
      });
      expect(await service.executeCommand('rm x'), contains('allow'));
      expect(ran, isEmpty);
      expect(await service.executeCommand('rm x', approved: true), 'done');
      expect(ran, ['rm x']);
    });

    test('falls back to an error string when the runner throws', () async {
      service.setCommandRunner((command) async => throw Exception('boom'));
      expect(await service.executeCommand('ls'), contains('Command failed'));
    });
  });
}
