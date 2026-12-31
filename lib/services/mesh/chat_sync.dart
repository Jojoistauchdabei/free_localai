// Chat history sync between mesh devices that share a passcode.
//
// Pull based: every device advertises a revision of its history, and a peer
// that sees a new one fetches the index and then only the chats that differ.
// Both sides pull, so they converge without a server:
// - messages never change, so a chat is the union of both sides,
// - title and preview follow the side that was updated last,
// - deletions are remembered, so a deleted chat or message stays deleted.
//
// Histories are private: requests and answers are encrypted and
// authenticated with a key derived from the mesh passcode.
library;

import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Hmac, sha1, sha256;
import 'package:pointycastle/export.dart'
    show AEADParameters, AESEngine, GCMBlockCipher, KeyParameter;

import '../../models/chat_message.dart';
import '../../models/chat_session.dart';
import '../hive_service.dart';

/// AES-256-GCM envelope: nonce (12) + ciphertext + tag (16) over gzip(JSON).
class ChatSyncCodec {
  ChatSyncCodec(List<int> meshKey)
      : _key = Uint8List.fromList(Hmac(sha256, meshKey)
            .convert(utf8.encode('privatelm-mesh-chat-sync-v1'))
            .bytes);

  final Uint8List _key;
  static final _random = Random.secure();
  static const _nonceLength = 12;

  Uint8List seal(Map<String, dynamic> data) {
    final nonce = Uint8List.fromList(
        List.generate(_nonceLength, (_) => _random.nextInt(256)));
    final sealed = _cipher(true, nonce)
        .process(Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(data)))));
    return Uint8List.fromList([...nonce, ...sealed]);
  }

  /// Throws when the data was changed or sealed with another passcode.
  Map<String, dynamic> open(List<int> envelope) {
    if (envelope.length <= _nonceLength) {
      throw const FormatException('Sync message too short');
    }
    final bytes = Uint8List.fromList(envelope);
    final plain = _cipher(false, Uint8List.sublistView(bytes, 0, _nonceLength))
        .process(Uint8List.sublistView(bytes, _nonceLength));
    return Map<String, dynamic>.from(
        jsonDecode(utf8.decode(gzip.decode(plain))) as Map);
  }

  /// Encryption takes about half a second per MB on a PC and longer on a
  /// phone, so history data is handled outside the UI thread.
  Future<Uint8List> sealInBackground(Map<String, dynamic> data) =>
      Isolate.run(() => seal(data));

  Future<Map<String, dynamic>> openInBackground(List<int> envelope) =>
      Isolate.run(() => open(envelope));

  GCMBlockCipher _cipher(bool encrypt, Uint8List nonce) =>
      GCMBlockCipher(AESEngine())
        ..init(encrypt,
            AEADParameters(KeyParameter(_key), 128, nonce, Uint8List(0)));
}

/// What a sync changed on this device.
class ChatSyncResult {
  final changed = <String>{};
  final deleted = <String>{};
  bool get isEmpty => changed.isEmpty && deleted.isEmpty;
}

/// Reads and merges the local history.
class ChatSyncStore {
  ChatSyncStore(this._hive);

  final HiveService _hive;

  /// Rough size of one answer; bigger histories arrive in several rounds.
  static const maxBatchChars = 4 * 1024 * 1024;

  int? _indexRevision;
  Map<String, String> _index = const {};

  /// Digest per chat. Equal digests mean equal messages and metadata.
  /// Blank chats are left out.
  Map<String, String> index() {
    if (_indexRevision == _hive.chatRevision.value) return _index;
    _indexRevision = _hive.chatRevision.value;
    final ids = <String, List<String>>{};
    for (final m in _hive.allMessages()) {
      (ids['${m['chatId']}'] ??= []).add('${m['id']}');
    }
    _index = {
      for (final s in _hive.getAllSessions())
        if (ids['${s['id']}'] case final messages?)
          '${s['id']}': _digest('${s['updatedAt']}', messages),
    };
    return _index;
  }

  static String _digest(String updatedAt, List<String> messageIds) => sha1
      .convert(utf8.encode('$updatedAt\n${(messageIds..sort()).join('\n')}'))
      .toString()
      .substring(0, 20);

  /// Changes whenever anything a peer may want to fetch changes.
  String revision() {
    final chats = index().entries.map((e) => '${e.key}=${e.value}').toList()
      ..sort();
    final gone = _hive.deletedChats.keys.toList()..sort();
    return sha1
        .convert(utf8.encode('${chats.join('\n')}\n--\n${gone.join('\n')}'))
        .toString()
        .substring(0, 20);
  }

  /// Answers one decrypted request of a peer.
  Map<String, dynamic> answer(Map<String, dynamic> request) => {
        'rid': request['rid'],
        if (request['op'] == 'index') ...{
          'chats': index(),
          'deleted': _hive.deletedChats,
          'rev': revision(),
        } else if (request['op'] == 'pull')
          'chats': _export([
            for (final id in (request['ids'] as List? ?? const [])) '$id',
          ], request['after'] is Map ? request['after'] as Map : null),
      };

  /// [after] holds the last message id a peer already received per chat. Such
  /// a peer gets a big chat in parts, marked with `more`. Older peers don't
  /// send it and would take a part for the whole chat.
  List<Map<String, dynamic>> _export(List<String> ids, Map? after) {
    final sessions = {
      for (final s in _hive.getAllSessions()) '${s['id']}': s,
    };
    final out = <Map<String, dynamic>>[];
    var size = 0;
    for (final id in ids) {
      final session = sessions[id];
      if (session == null) continue;
      final stored = _hive.getMessagesForChat(id);
      final from = after?[id];
      if (after != null) {
        stored.sort((a, b) => '${a['id']}'.compareTo('${b['id']}'));
        if (from is String) {
          stored.removeWhere((m) => '${m['id']}'.compareTo(from) <= 0);
        }
      }
      var count = 0;
      while (count < stored.length && (after == null || size <= maxBatchChars)) {
        final m = stored[count++];
        size += '${m['content']}'.length + '${m['imageBase64'] ?? ''}'.length;
      }
      final messages = [
        for (final m in stored.take(count))
          // Paths only mean something on this device.
          {
            for (final e in m.entries)
              if (e.value != null &&
                  e.key != 'imagePath' &&
                  e.key != 'filePath')
                '${e.key}': e.value,
          },
      ];
      out.add({
        'session': {
          for (final key in const [
            'id', 'title', 'createdAt', 'updatedAt', 'lastMessage', //
          ])
            key: session[key],
        },
        'messages': messages,
        'deletedMessages': _hive.deletedMessagesOf(id),
        if (count < stored.length) 'more': true,
      });
      if (size > maxBatchChars) break;
    }
    return out;
  }

  /// Fetches everything that differs from a peer through [ask], which sends
  /// one request and returns the decrypted answer. Returns the peer's
  /// revision that is now merged, or null when the peer could not deliver
  /// everything (retried with the next heartbeat).
  Future<String?> pullFrom(
    Future<Map<String, dynamic>> Function(Map<String, dynamic>) ask,
    ChatSyncResult result,
  ) async {
    final theirs = await ask({'op': 'index'});
    await _applyDeletedChats(theirs['deleted'], result);
    final mine = index();
    final gone = _hive.deletedChats;
    final wanted = [
      for (final e in (theirs['chats'] as Map? ?? const {}).entries)
        if (mine[e.key] != e.value && !gone.containsKey(e.key)) '${e.key}',
    ];
    final after = <String, String>{};
    while (wanted.isNotEmpty) {
      final answer = await ask({'op': 'pull', 'ids': wanted, 'after': after});
      final chats = (answer['chats'] as List? ?? const []).whereType<Map>();
      if (chats.isEmpty) return null; // deleted there meanwhile
      for (final chat in chats) {
        final id = await _merge(chat, result);
        if (id == null || !wanted.contains(id)) return null;
        final last = chat['more'] == true
            ? (chat['messages'] as List?)?.whereType<Map>().lastOrNull
            : null;
        if (last == null) {
          wanted.remove(id);
        } else {
          final next = '${last['id']}';
          if (next.compareTo(after[id] ?? '') <= 0) return null;
          after[id] = next;
        }
      }
    }
    return theirs['rev'] as String?;
  }

  Future<void> _applyDeletedChats(Object? deleted, ChatSyncResult result) async {
    if (deleted is! Map) return;
    final known = _hive.deletedChats;
    for (final e in deleted.entries) {
      final id = '${e.key}';
      if (known.containsKey(id) || e.value is! num) continue;
      final existed = _hive.getAllSessions().any((s) => s['id'] == id);
      await _hive.deleteSession(id, atMs: (e.value as num).toInt());
      if (existed) result.deleted.add(id);
    }
  }

  /// Merges one chat and returns its id, or null for unusable data.
  Future<String?> _merge(Map chat, ChatSyncResult result) async {
    final raw = chat['session'];
    final id = raw is Map ? raw['id'] : null;
    if (id is! String || id.isEmpty) return null;
    if (_hive.deletedChats.containsKey(id)) return id;

    var changed = false;
    final present = {for (final m in _hive.getMessagesForChat(id)) m['id']};
    final removed = Map<String, int>.of(_hive.deletedMessagesOf(id));
    final theirRemoved = chat['deletedMessages'];
    if (theirRemoved is Map) {
      for (final e in theirRemoved.entries) {
        final messageId = '${e.key}';
        if (removed.containsKey(messageId) || e.value is! num) continue;
        final at = (e.value as num).toInt();
        await _hive.deleteMessage(messageId, chatId: id, atMs: at);
        removed[messageId] = at;
        changed = present.remove(messageId) || changed;
      }
    }
    for (final m in (chat['messages'] as List? ?? const []).whereType<Map>()) {
      final messageId = m['id'];
      if (messageId is! String ||
          messageId.isEmpty ||
          present.contains(messageId) ||
          removed.containsKey(messageId) ||
          // Never let one chat overwrite a message of another.
          _hive.hasMessage(messageId)) {
        continue;
      }
      final message = ChatMessage.fromMap({
        ...m,
        'chatId': id,
        'imagePath': null,
        'filePath': null,
      });
      await _hive.saveMessage(messageId, message.toMap());
      changed = true;
    }

    final theirs = ChatSession.fromMap(raw as Map);
    final mineRaw =
        _hive.getAllSessions().where((s) => s['id'] == id).firstOrNull;
    final mine = mineRaw == null ? null : ChatSession.fromMap(mineRaw);
    if (mine == null || theirs.updatedAt.isAfter(mine.updatedAt)) {
      // Workspaces are local, so the chat keeps the one it has here.
      await _hive.saveSession(
          id, {...theirs.toMap(), 'workspaceId': mine?.workspaceId});
      changed = true;
    }
    if (changed) result.changed.add(id);
    return id;
  }
}
