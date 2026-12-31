import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/services/hive_service.dart';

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
      ...await File(damaged.savedTo!).readAsBytes(),
    ], before);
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
