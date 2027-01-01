import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/services/box_check.dart';
import 'package:privatelm/services/hive_service.dart';

/// Notes whether the deleted entry was still there once its mark was written.
class _SlowSettings extends HiveService {
  _SlowSettings(String directory) : super(null, directory);
  bool Function()? present;
  final whenMarked = <bool>[];
  @override
  Future<void> setSetting(String key, dynamic value) async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await super.setSetting(key, value);
    whenMarked.add(present!());
  }
}

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('hive_service_test');
    Hive.init(dir.path);
  });

  tearDown(() async {
    await Hive.deleteFromDisk();
    await dir.delete(recursive: true);
  });

  test('startup cleanup keeps current server settings', () async {
    final box = await Hive.openBox(AppConstants.settingsBox);
    await box.put(AppConstants.keyServerAllowNetwork, true);
    await box.put(AppConstants.keyServerUseApiKey, true);
    await box.put(AppConstants.keyServerApiKey, 'aichat_abc');
    await box.put('server_obsolete_provider', 'x');
    await box.close();

    final hive = await HiveService().init();

    expect(hive.getSetting<bool>(AppConstants.keyServerAllowNetwork), isTrue);
    expect(hive.getSetting<bool>(AppConstants.keyServerUseApiKey), isTrue);
    expect(hive.getSetting<String>(AppConstants.keyServerApiKey), 'aichat_abc');
    expect(hive.settingsBox.containsKey('server_obsolete_provider'), isFalse);
  });

  Future<File> filledBox() async {
    final box = await Hive.openBox(AppConstants.chatMessagesBox);
    for (var i = 0; i < 100; i++) {
      await box.put('k$i', {'chatId': 'c', 'content': 'text $i'});
    }
    final file = File(box.path!);
    await box.close();
    return file;
  }

  test('an undamaged box is left alone', () async {
    await filledBox();
    final hive = await HiveService(null, dir.path).init();
    expect(hive.damagedBoxes, isEmpty);
    expect(hive.messagesBox.length, 100);
  });

  test('records behind a damaged one are saved before Hive drops them',
      () async {
    final file = await filledBox();
    final before = await file.readAsBytes();
    before[before.length ~/ 10] ^= 0xff;
    await file.writeAsBytes(before);

    final hive = await HiveService(null, dir.path).init();

    final kept = hive.messagesBox.length;
    expect(kept, inExclusiveRange(1, 20));
    final damaged = hive.damagedBoxes.single;
    expect(damaged.box, AppConstants.chatMessagesBox);
    expect(damaged.incompleteWrite, isFalse);
    // Box and saved part together are the complete original.
    expect([
      ...await file.readAsBytes(),
      ...await File(damaged.savedTo).readAsBytes(),
    ], before);
  });

  test('a damaged length does not pass as a cut-off last write', () async {
    final file = await filledBox();
    final bytes = await file.readAsBytes();
    bytes[3] = 0x7f; // The first record now claims to be 2 GB long.
    await file.writeAsBytes(bytes);

    final hive = await HiveService(null, dir.path).init();

    final damaged = hive.damagedBoxes.single;
    expect(damaged.incompleteWrite, isFalse);
    expect(await File(damaged.savedTo).readAsBytes(), bytes);
  });

  test('a part that cannot be saved is an error, never a silent loss',
      () async {
    final file = await filledBox();
    final bytes = await file.readAsBytes();
    await file.writeAsBytes([...bytes]..[3] = 0x7f);
    await Process.run('chmod', ['a-w', dir.path]);
    addTearDown(() => Process.run('chmod', ['u+w', dir.path]));
    await expectLater(
        saveDamagedBoxes(dir.path, [AppConstants.chatMessagesBox]),
        throwsA(isA<FileSystemException>()));
  }, skip: Platform.isWindows);

  test('a deletion is remembered before the chat is gone', () async {
    final hive = _SlowSettings(dir.path);
    await hive.init();
    await hive.saveSession('c', {'id': 'c'});
    await hive.saveMessage('m', {'id': 'm', 'chatId': 'c'});
    hive.present = () => hive.messagesBox.containsKey('m');
    await hive.deleteMessage('m');
    hive.present = () => hive.sessionsBox.containsKey('c');
    await hive.deleteSession('c');
    expect(hive.whenMarked, [true, true]);
    expect(hive.messagesBox.containsKey('m'), isFalse);
    expect(hive.sessionsBox.containsKey('c'), isFalse);
  });

  test('a cut-off last write only loses that record', () async {
    final file = await filledBox();
    final raf = await file.open(mode: FileMode.append);
    await raf.truncate(await raf.length() - 5);
    await raf.close();

    final hive = await HiveService(null, dir.path).init();

    expect(hive.messagesBox.length, 99);
    expect(hive.damagedBoxes.single.incompleteWrite, isTrue);
  });
}
