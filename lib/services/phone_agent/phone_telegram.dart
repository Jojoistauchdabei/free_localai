import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// Remote control through the user's own Telegram bot.
///
/// Only the paired chat is answered. Pairing needs the code shown in the app:
/// anyone can find and write to a bot.
class PhoneTelegram extends ChangeNotifier {
  PhoneTelegram({
    required this.onMessage,
    required this.onPaired,
    http.Client Function()? client,
    this.now = DateTime.now,
  }) : _newClient = client ?? http.Client.new;

  /// Text from the paired chat.
  final Future<void> Function(String text) onMessage;
  final Future<void> Function(String chat) onPaired;
  final http.Client Function() _newClient;
  final DateTime Function() now;

  static String _newCode() => '${100000 + Random.secure().nextInt(900000)}';
  String _code = _newCode();
  String get pairingCode => _code;

  http.Client? _client;
  String _token = '', _chat = '', error = '';
  int _offset = 0, _wrongCodes = 0;

  bool get _locked => _chat.isEmpty && _wrongCodes >= 5;
  bool get running => _client != null;
  String get chat => _chat;

  void start(String token, String chat) {
    stop();
    // Every bot counts its messages on its own.
    if (token.trim() != _token) _offset = 0;
    _code = _newCode();
    _wrongCodes = 0;
    _token = token.trim();
    _chat = chat;
    if (_token.isEmpty) return;
    final client = _client = _newClient();
    unawaited(_poll(client));
    notifyListeners();
  }

  void stop() {
    _client?.close();
    _client = null;
    error = '';
    notifyListeners();
  }

  void unpair() {
    _chat = '';
    _code = _newCode();
    _wrongCodes = 0;
    notifyListeners();
  }

  Uri _url(String method) =>
      Uri.parse('https://api.telegram.org/bot$_token/$method');

  Future<void> _poll(http.Client client) async {
    var failures = 0;
    while (identical(client, _client)) {
      try {
        final response = await client
            .post(_url('getUpdates'),
                headers: {'Content-Type': 'application/json'},
                body: jsonEncode({
                  'timeout': 25,
                  'offset': _offset,
                  'allowed_updates': ['message'],
                }))
            .timeout(const Duration(seconds: 40));
        if (!identical(client, _client)) return;
        if (response.statusCode != 200) {
          _fail(response.statusCode == 401 || response.statusCode == 404
              ? 'Telegram does not accept this bot token.'
              : 'Telegram answered with ${response.statusCode}.');
          throw const FormatException();
        }
        failures = 0;
        _fail(_locked
            ? 'Too many wrong codes. Turn Telegram off and on for a new one.'
            : '');
        final updates = jsonDecode(utf8.decode(response.bodyBytes))['result'];
        for (final update in (updates as List).cast<Map<String, dynamic>>()) {
          _offset = (update['update_id'] as int) + 1;
          await _handle(update['message']);
        }
      } catch (e) {
        if (!identical(client, _client)) return;
        // The exception text can contain the URL with the token.
        if (e is! FormatException) _fail('Telegram cannot be reached.');
        failures = min(failures + 1, 6);
        await Future<void>.delayed(Duration(seconds: failures * 5));
      }
    }
  }

  void _fail(String message) {
    if (error == message) return;
    error = message;
    notifyListeners();
  }

  Future<void> _handle(Object? message) async {
    if (message
        case {
          'chat': {'id': final int id},
          'date': final int date,
          'text': final String raw,
        }) {
      // Tasks sent while the phone was off must not start hours later.
      final sent = DateTime.fromMillisecondsSinceEpoch(date * 1000);
      if (now().difference(sent) > const Duration(minutes: 2)) return;
      final text = raw.trim();
      if (_chat.isEmpty) {
        // Telegram itself sends /start when a chat with a bot is opened.
        if (_locked || text == '/start') return;
        if (text.split(RegExp(r'\s+')).last != pairingCode) {
          _wrongCodes++;
          return;
        }
        _chat = '$id';
        await onPaired(_chat);
        notifyListeners();
        unawaited(send('Paired. Send a task, for example "Open the clock and '
            'start a 5 minute timer".\n\n'
            '/status /screenshot /stop /allow /deny'));
      } else if ('$id' == _chat && text.isNotEmpty) {
        // Not awaited: /stop must arrive while an answer is still being sent.
        unawaited(onMessage(text).catchError((Object error) =>
            debugPrint('Phone agent Telegram: ${error.runtimeType}')));
      }
    }
  }

  Future<void> send(String text) async {
    final client = _client;
    if (client == null || _chat.isEmpty) return;
    try {
      await client
          .post(_url('sendMessage'),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({
                'chat_id': _chat,
                'text':
                    text.length > 4000 ? '${text.substring(0, 4000)}…' : text,
              }))
          .timeout(const Duration(seconds: 20));
    } catch (_) {
      _fail('Telegram cannot be reached.');
    }
  }

  Future<void> sendPhoto(Uint8List image, String caption) async {
    final client = _client;
    if (client == null || _chat.isEmpty) return;
    try {
      final request = http.MultipartRequest('POST', _url('sendPhoto'))
        ..fields['chat_id'] = _chat
        ..fields['caption'] =
            caption.length > 1000 ? '${caption.substring(0, 1000)}…' : caption
        ..files.add(
            http.MultipartFile.fromBytes('photo', image, filename: 'screen.png'));
      await client
          .send(request)
          .then((response) => response.stream.drain<void>())
          .timeout(const Duration(seconds: 60));
    } catch (_) {
      _fail('Telegram cannot be reached.');
    }
  }
}
