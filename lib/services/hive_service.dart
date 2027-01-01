import 'package:get/get.dart';
import 'package:hive_flutter/hive_flutter.dart';
import '../core/constants.dart';
import 'box_check.dart';

class HiveService extends GetxService {
  /// [store] lets tests keep several devices' data apart.
  /// [directory] is where [store] keeps its files; damaged parts of a box are
  /// saved there before Hive removes them.
  HiveService([HiveInterface? store, this._directory])
      : _store = store ?? Hive;

  static const boxNames = [
    AppConstants.chatSessionsBox,
    AppConstants.chatMessagesBox,
    AppConstants.tasksBox,
    AppConstants.settingsBox,
    AppConstants.agentMeshHostsBox,
    AppConstants.workspacesBox,
  ];

  final HiveInterface _store;
  final String? _directory;

  /// Boxes that were damaged at this start.
  List<DamagedBox> damagedBoxes = const [];

  late Box _sessionsBox;
  late Box _messagesBox;
  late Box _tasksBox;
  late Box _settingsBox;
  late Box _agentMeshHostsBox;
  late Box _workspacesBox;

  Box get sessionsBox => _sessionsBox;
  Box get messagesBox => _messagesBox;
  Box get tasksBox => _tasksBox;
  Box get settingsBox => _settingsBox;
  Box get agentMeshHostsBox => _agentMeshHostsBox;
  Box get workspacesBox => _workspacesBox;

  Future<HiveService> init() async {
    final directory = _directory;
    if (directory != null) {
      damagedBoxes = await saveDamagedBoxes(directory, boxNames);
    }
    _sessionsBox = await _store.openBox(AppConstants.chatSessionsBox);
    _messagesBox = await _store.openBox(AppConstants.chatMessagesBox);
    _tasksBox = await _store.openBox(AppConstants.tasksBox);
    _settingsBox = await _store.openBox(AppConstants.settingsBox);
    _agentMeshHostsBox = await _store.openBox(AppConstants.agentMeshHostsBox);
    _workspacesBox = await _store.openBox(AppConstants.workspacesBox);
    // Preserve current local-server settings and purge obsolete provider data.
    // Any new server_* setting must be added here or it is wiped on launch.
    const currentServerKeys = {
      AppConstants.keyServerApiKey,
      AppConstants.keyServerUseApiKey,
      AppConstants.keyServerAllowNetwork,
    };
    final obsoleteServerKeys = _settingsBox.keys.where((key) =>
        key is String &&
        key.startsWith('server_') &&
        !currentServerKeys.contains(key));
    await _settingsBox.deleteAll(obsoleteServerKeys);
    return this;
  }

  /// Waits until everything written so far is on disk.
  Future<void> flush() => Future.wait([
        for (final box in [
          _sessionsBox,
          _messagesBox,
          _tasksBox,
          _settingsBox,
          _agentMeshHostsBox,
          _workspacesBox,
        ])
          box.flush(),
      ]);

  // ─── Settings helpers ───────────────────────────

  T? getSetting<T>(String key, {T? defaultValue}) {
    return _settingsBox.get(key, defaultValue: defaultValue) as T?;
  }

  Future<void> setSetting(String key, dynamic value) async {
    await _settingsBox.put(key, value);
  }

  // ─── Chat Sessions ─────────────────────────────

  List<Map<dynamic, dynamic>> getAllSessions() {
    return _sessionsBox.values
        .map((v) => Map<dynamic, dynamic>.from(v))
        .toList();
  }

  /// Increases with every change to the chat history (see ChatSyncStore).
  final chatRevision = 0.obs;

  Future<void> saveSession(String id, Map<String, dynamic> data) async {
    chatRevision.value++;
    await _sessionsBox.put(id, data);
  }

  /// Remembered so a synced device can't bring a deleted chat back.
  static const _deletedChatsKey = 'chat_sync_deleted_chats';
  static const _deletedMessagesKey = 'chat_sync_deleted_messages';
  static const _maxDeletions = 5000;

  /// Deleted chats with the time of their deletion (ms).
  Map<String, int> get deletedChats => {
        for (final e in (getSetting<Map>(_deletedChatsKey) ?? const {}).entries)
          '${e.key}': (e.value as num).toInt(),
      };

  /// Deleted messages of one chat with the time of their deletion (ms).
  Map<String, int> deletedMessagesOf(String chatId) => {
        for (final e
            in (getSetting<Map>(_deletedMessagesKey) ?? const {}).entries)
          if (e.value case [final chat, final num at] when chat == chatId)
            '${e.key}': at.toInt(),
      };

  /// Keeps the newest entries; maps keep insertion order in Hive.
  Future<void> _rememberDeleted(String key, String id, Object value) {
    final entries = {...?getSetting<Map>(key), id: value}.entries.toList();
    final skip = entries.length - _maxDeletions;
    return setSetting(
        key, Map.fromEntries(entries.skip(skip > 0 ? skip : 0)));
  }

  Future<void> deleteSession(String id, {int? atMs}) async {
    // Written before the chat goes: without the mark, a synced device would
    // bring the chat back.
    await _rememberDeleted(
        _deletedChatsKey, id, atMs ?? DateTime.now().millisecondsSinceEpoch);
    await _sessionsBox.delete(id);
    // Delete all messages for this session
    final keysToDelete = <dynamic>[];
    for (var key in _messagesBox.keys) {
      final msg = _messagesBox.get(key);
      if (msg is Map && msg['chatId'] == id) {
        keysToDelete.add(key);
      }
    }
    await _messagesBox.deleteAll(keysToDelete);
    chatRevision.value++;
  }

  // ─── Chat Messages ─────────────────────────────

  List<Map<dynamic, dynamic>> getMessagesForChat(String chatId) {
    return _messagesBox.values
        .where((v) => v is Map && v['chatId'] == chatId)
        .map((v) => Map<dynamic, dynamic>.from(v))
        .toList();
  }

  Iterable<Map<dynamic, dynamic>> allMessages() =>
      _messagesBox.values.whereType<Map>();

  bool hasMessage(String id) => _messagesBox.containsKey(id);

  Future<void> saveMessage(String id, Map<String, dynamic> data) async {
    chatRevision.value++;
    await _messagesBox.put(id, data);
  }

  Future<void> deleteMessage(String id, {String? chatId, int? atMs}) async {
    final stored = _messagesBox.get(id);
    final chat = chatId ?? (stored is Map ? stored['chatId'] : null);
    if (chat != null) {
      await _rememberDeleted(_deletedMessagesKey, id,
          [chat, atMs ?? DateTime.now().millisecondsSinceEpoch]);
    }
    await _messagesBox.delete(id);
    chatRevision.value++;
  }

  // ─── Tasks ─────────────────────────────────────

  List<Map<dynamic, dynamic>> getAllTasks() {
    return _tasksBox.values.map((v) => Map<dynamic, dynamic>.from(v)).toList();
  }

  Future<void> saveTask(String id, Map<String, dynamic> data) async {
    await _tasksBox.put(id, data);
  }

  Future<void> deleteTask(String id) async {
    await _tasksBox.delete(id);
  }

  // ─── Workspaces ────────────────────────────────

  List<Map<dynamic, dynamic>> getAllWorkspaces() {
    return _workspacesBox.values
        .map((v) => Map<dynamic, dynamic>.from(v))
        .toList();
  }

  Future<void> saveWorkspace(String id, Map<String, dynamic> data) async {
    await _workspacesBox.put(id, data);
  }

  Future<void> deleteWorkspace(String id) async {
    await _workspacesBox.delete(id);
  }
}
