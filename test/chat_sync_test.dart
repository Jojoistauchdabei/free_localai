import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
// ignore: implementation_imports
import 'package:hive/src/hive_impl.dart';
import 'package:privatelm/models/chat_message.dart';
import 'package:privatelm/models/chat_session.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/mesh/chat_sync.dart';
import 'package:privatelm/services/mesh/mesh_security.dart';

/// One device with its own real Hive boxes.
class _Device {
  _Device._(this._impl, this.hive) : store = ChatSyncStore(hive);

  static Future<_Device> open(Directory dir, String name) async {
    final impl = HiveImpl()..init('${dir.path}/$name');
    return _Device._(impl, await HiveService(impl).init());
  }

  final HiveImpl _impl;
  final HiveService hive;
  final ChatSyncStore store;
  Future<void> close() => _impl.close();

  Future<void> chat(String id, {String title = 'Chat', int at = 0}) =>
      hive.saveSession(
          id,
          ChatSession(
            id: id,
            title: title,
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026, 1, 1, 0, at),
            workspaceId: 'ws-$id',
          ).toMap());

  Future<void> say(String chat, String id, String text) => hive.saveMessage(
      id,
      ChatMessage(
        id: id,
        chatId: chat,
        role: 'user',
        content: text,
        imagePath: '/private/$id.jpg',
      ).toMap());

  Set<String> texts(String chat) =>
      {for (final m in hive.getMessagesForChat(chat)) '${m['content']}'};

  Map? session(String id) =>
      hive.getAllSessions().where((s) => s['id'] == id).firstOrNull;

  /// Pulls from [other] through the encrypted envelope, like over HTTP.
  Future<ChatSyncResult> pull(_Device other, {List<String>? ops}) async {
    final key = MeshSecurity.deriveKey('geheim');
    final result = ChatSyncResult();
    final rev = await store.pullFrom((request) async {
      ops?.add('${request['op']}');
      final received = ChatSyncCodec(key).open(ChatSyncCodec(key).seal(request));
      return ChatSyncCodec(key)
          .open(ChatSyncCodec(key).seal(other.store.answer(received)));
    }, result);
    expect(rev, isNotNull);
    return result;
  }
}

void main() {
  late Directory dir;
  late _Device phone, pc;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('chat_sync');
    phone = await _Device.open(dir, 'phone');
    pc = await _Device.open(dir, 'pc');
  });
  tearDown(() async {
    await phone.close();
    await pc.close();
    dir.deleteSync(recursive: true);
  });

  Future<void> both() async {
    await pc.pull(phone);
    await phone.pull(pc);
  }

  test('both devices end up with every chat, then stay quiet', () async {
    await phone.chat('a', title: 'Vom Handy');
    await phone.say('a', 'a1', 'hallo');
    await pc.chat('b', title: 'Vom PC');
    await pc.say('b', 'b1', 'moin');
    await phone.chat('leer');

    expect((await pc.pull(phone)).changed, {'a'});
    expect((await phone.pull(pc)).changed, {'b'});
    expect(pc.texts('a'), {'hallo'});
    expect(phone.session('b')!['title'], 'Vom PC');
    expect(pc.session('leer'), isNull, reason: 'blank chats stay local');
    expect(phone.store.revision(), pc.store.revision());

    final ops = <String>[];
    expect((await phone.pull(pc, ops: ops)).isEmpty, isTrue);
    expect(ops, ['index'], reason: 'equal chats are not transferred again');
  });

  test('a chat continued on both devices keeps all messages', () async {
    await phone.chat('a', title: 'Alt', at: 1);
    await phone.say('a', 'm1', 'eins');
    await both();
    await phone.say('a', 'm2', 'zwei (Handy)');
    await phone.chat('a', title: 'Neuer Titel', at: 5);
    await pc.say('a', 'm3', 'drei (PC)');
    await pc.chat('a', title: 'Älterer Titel', at: 3);
    await both();
    for (final d in [phone, pc]) {
      expect(d.texts('a'), {'eins', 'zwei (Handy)', 'drei (PC)'});
      expect(d.session('a')!['title'], 'Neuer Titel');
    }
    expect(phone.store.revision(), pc.store.revision());
  });

  test('deleted chats and messages do not come back', () async {
    await phone.chat('a');
    await phone.say('a', 'm1', 'bleibt');
    await phone.say('a', 'm2', 'weg');
    await phone.chat('b');
    await phone.say('b', 'b1', 'ganz weg');
    await both();

    await pc.hive.deleteMessage('m2'); // e.g. regenerate
    await phone.hive.deleteSession('b');
    final onPc = await pc.pull(phone);
    final onPhone = await phone.pull(pc);
    expect(onPc.deleted, {'b'});
    expect(onPhone.changed, {'a'});
    await both();
    for (final d in [phone, pc]) {
      expect(d.texts('a'), {'bleibt'});
      expect(d.session('b'), isNull);
      expect(d.texts('b'), isEmpty);
    }
  });

  test('local file paths and workspaces stay on their device', () async {
    await phone.chat('a');
    await phone.say('a', 'm1', 'mit Bild');
    await pc.pull(phone);
    expect(pc.hive.getMessagesForChat('a').single['imagePath'], isNull);
    expect(pc.session('a')!['workspaceId'], isNull);
    expect(phone.session('a')!['workspaceId'], 'ws-a');
  });

  test('a peer cannot overwrite messages of another chat', () async {
    await pc.chat('a');
    await pc.say('a', 'm1', 'original');
    await phone.chat('b');
    await phone.say('b', 'm1', 'untergeschoben');
    await pc.pull(phone);
    expect(pc.texts('a'), {'original'});
  });

  test('big histories arrive in several rounds', () async {
    for (var i = 0; i < 3; i++) {
      await phone.chat('c$i');
      await phone.say('c$i', 'x$i', 'y' * (ChatSyncStore.maxBatchChars ~/ 2 + 1));
    }
    final ops = <String>[];
    await pc.pull(phone, ops: ops);
    expect(ops, ['index', 'pull', 'pull']);
    expect(pc.hive.getAllSessions(), hasLength(3));
  });

  test('the envelope rejects other passcodes and changed data', () {
    final codec = ChatSyncCodec(MeshSecurity.deriveKey('geheim'));
    final sealed = codec.seal({'text': 'privat'});
    expect(String.fromCharCodes(sealed), isNot(contains('privat')));
    expect(codec.open(sealed), {'text': 'privat'});
    expect(() => ChatSyncCodec(MeshSecurity.deriveKey('falsch')).open(sealed),
        throwsA(anything));
    sealed[sealed.length - 1] ^= 1;
    expect(() => codec.open(sealed), throwsA(anything));
  });

  test('a big chat arrives in parts, an older device still gets it whole',
      () async {
    await pc.chat('gross');
    final big = 'x' * (ChatSyncStore.maxBatchChars ~/ 2);
    for (var i = 0; i < 6; i++) {
      await pc.say('gross', 'm$i', '$i$big');
    }
    final ops = <String>[];
    await phone.pull(pc, ops: ops);
    expect(phone.texts('gross'), hasLength(6));
    expect(ops.where((op) => op == 'pull').length, greaterThan(1));
    expect(phone.store.index(), pc.store.index());

    final old = pc.store.answer({
      'op': 'pull',
      'ids': ['gross'],
    });
    final chat = (old['chats'] as List).single as Map;
    expect(chat['messages'], hasLength(6));
    expect(chat.containsKey('more'), isFalse);
  });

  test('encryption works outside the UI thread', () async {
    final codec = ChatSyncCodec(MeshSecurity.deriveKey('geheim'));
    final sealed = await codec.sealInBackground({'a': 1});
    expect(await codec.openInBackground(sealed), {'a': 1});
    expect(codec.open(sealed), {'a': 1});
  });
}
