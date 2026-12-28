import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'tg_models.dart';

const channelTdlibPageTimeout = Duration(seconds: 45);

class TdlibStatus {
  const TdlibStatus({
    this.available = false,
    this.state = 'unavailable',
    this.label = '本构建未内置 TDLib 引擎',
    this.ready = false,
    this.starting = false,
    this.apiId = '',
    this.hasCredentials = false,
    this.hasLocalSession = false,
    this.sensitiveCanChange = false,
    this.sensitiveEnabled = false,
    this.codeHint = '',
    this.passwordHint = '',
    this.user = '',
    this.error = '',
    this.connection = '',
  });

  final bool available;
  final String state;
  final String label;
  final bool ready;
  final bool starting;
  final String apiId;
  final bool hasCredentials;
  final bool hasLocalSession;
  final bool sensitiveCanChange;
  final bool sensitiveEnabled;
  final String codeHint;
  final String passwordHint;
  final String user;
  final String error;
  final String connection;

  factory TdlibStatus.fromMap(Map<dynamic, dynamic>? map) {
    if (map == null) return const TdlibStatus();
    return TdlibStatus(
      available: map['available'] == true,
      state: map['state'] as String? ?? 'unavailable',
      label: map['label'] as String? ?? '',
      ready: map['ready'] == true,
      starting: map['starting'] == true,
      apiId: map['apiId'] as String? ?? '',
      hasCredentials: map['hasCredentials'] == true,
      hasLocalSession: map['hasLocalSession'] == true,
      sensitiveCanChange: map['sensitiveCanChange'] == true,
      sensitiveEnabled: map['sensitiveEnabled'] == true,
      codeHint: map['codeHint'] as String? ?? '',
      passwordHint: map['passwordHint'] as String? ?? '',
      user: map['user'] as String? ?? '',
      error: map['error'] as String? ?? '',
      connection: map['connection'] as String? ?? '',
    );
  }
}

class TdlibChat {
  const TdlibChat({
    required this.id,
    required this.title,
    required this.isChannel,
    this.unread = 0,
  });
  final int id;
  final String title;
  final bool isChannel;
  final int unread;
}

class TdlibBridge extends ChangeNotifier {
  TdlibBridge() {
    _listen();
  }

  var _listening = false;

  void _listen() {
    if (_listening || kIsWeb || !Platform.isAndroid) return;
    _listening = true;
    _events.receiveBroadcastStream().listen(
      (event) {
        if (event is Map) {
          status = TdlibStatus.fromMap(event);
          notifyListeners();
        }
      },
      onError: (Object error) {
        _listening = false;
        status = TdlibStatus(
          available: status.available,
          state: 'failed',
          label: 'TDLib 状态通道失败',
          apiId: status.apiId,
          hasCredentials: status.hasCredentials,
          hasLocalSession: status.hasLocalSession,
          error: '$error',
          connection: status.connection,
        );
        notifyListeners();
      },
    );
  }

  static const _methods = MethodChannel('guoapp/tdlib');
  static const _events = EventChannel('guoapp/tdlib_events');

  TdlibStatus status = TdlibStatus(
    available: !kIsWeb && Platform.isAndroid,
    state: !kIsWeb && Platform.isAndroid ? 'idle' : 'unavailable',
    label: !kIsWeb && Platform.isAndroid ? '未启动' : '当前平台尚未接入 TDLib 原生库',
  );
  List<TdlibChat> chats = const [];

  Future<void> refresh() async {
    status = TdlibStatus.fromMap(await _invoke('status'));
    notifyListeners();
  }

  Future<void> saveCredentials(String apiId, String apiHash) async {
    status = TdlibStatus.fromMap(
      await _invoke('saveCredentials', {'apiId': apiId, 'apiHash': apiHash}),
    );
    notifyListeners();
  }

  Future<void> clearCredentials() async {
    status = TdlibStatus.fromMap(await _invoke('clearCredentials'));
    notifyListeners();
  }

  Future<void> start() async {
    status = TdlibStatus.fromMap(await _invoke('start'));
    notifyListeners();
  }

  Future<void> submitPhone(String phone) async {
    status = TdlibStatus.fromMap(
      await _invoke('submitPhone', {'phone': phone}),
    );
    notifyListeners();
  }

  Future<void> submitCode(String code) async {
    status = TdlibStatus.fromMap(await _invoke('submitCode', {'code': code}));
    notifyListeners();
  }

  Future<void> submitPassword(String password) async {
    status = TdlibStatus.fromMap(
      await _invoke('submitPassword', {'password': password}),
    );
    notifyListeners();
  }

  Future<void> logOut() async {
    status = TdlibStatus.fromMap(await _invoke('logOut'));
    chats = const [];
    notifyListeners();
  }

  Future<void> resetLocalSession() async {
    status = TdlibStatus.fromMap(await _invoke('resetLocalSession'));
    chats = const [];
    notifyListeners();
  }

  Future<void> loadChats() async {
    final raw = await _invoke('chats');
    chats = [
      for (final row in raw as List? ?? const [])
        if (row is Map)
          TdlibChat(
            id: (row['id'] as num?)?.toInt() ?? 0,
            title: row['title'] as String? ?? '',
            isChannel: row['isChannel'] == true,
            unread: (row['unread'] as num?)?.toInt() ?? 0,
          ),
    ];
    notifyListeners();
  }

  Future<void> setSensitive(bool enabled) async {
    status = TdlibStatus.fromMap(
      await _invoke('setSensitive', {'enabled': enabled}),
    );
    notifyListeners();
  }

  Future<TgChannelPage> channelPage(
    String username, {
    int? before,
    String? query,
  }) async {
    final raw = await _invoke('channelPage', {
      'username': username,
      'before': before,
      'query': query,
    }).timeout(channelTdlibPageTimeout);
    final map = Map<String, dynamic>.from(raw as Map);
    final info = map['info'] is Map
        ? Map<String, dynamic>.from(map['info'] as Map)
        : const <String, dynamic>{};
    return TgChannelPage(
      info: TgChannel(
        username: username,
        title: info['title'] as String? ?? '',
        subscribers: '${info['memberCount'] ?? ''}',
      ),
      posts: _posts(map['posts']),
      before: (map['before'] as num?)?.toInt(),
    );
  }

  Future<TgChannelPage> history(
    int chatId,
    String channel, {
    int before = 0,
    String? query,
  }) async {
    final raw = await _invoke('history', {
      'chatId': chatId,
      'channel': channel,
      'before': before,
      'query': query,
    }).timeout(channelTdlibPageTimeout);
    final map = Map<String, dynamic>.from(raw as Map);
    return TgChannelPage(
      posts: _posts(map['posts']),
      before: (map['before'] as num?)?.toInt(),
    );
  }

  Future<TgPost?> resolvePost(String channel, int msgId, {int? chatId}) async {
    final raw = await _invoke('resolvePost', {
      'channel': channel,
      'msgId': msgId,
      'chatId': chatId,
    });
    if (raw is! Map) return null;
    return TgPost.fromJson(Map<String, dynamic>.from(raw));
  }

  Future<List<TgPost>> startBot(String bot, String payload) async {
    final raw = await _invoke('startBot', {'bot': bot, 'payload': payload});
    return _posts(raw);
  }

  Future<Map<String, dynamic>> checkInvite(String link) async {
    final raw = await _invoke('checkInvite', {'link': link});
    return Map<String, dynamic>.from(raw as Map);
  }

  Future<TdlibChat> joinInvite(String link) async {
    final raw = Map<String, dynamic>.from(
      await _invoke('joinInvite', {'link': link}) as Map,
    );
    return TdlibChat(
      id: (raw['id'] as num?)?.toInt() ?? 0,
      title: raw['title'] as String? ?? '',
      isChannel: raw['isChannel'] == true,
      unread: (raw['unread'] as num?)?.toInt() ?? 0,
    );
  }

  Future<String> downloadFile(
    String ref, {
    String? channel,
    int? msgId,
    int index = 0,
  }) async =>
      await _invoke('downloadFile', {
            'ref': ref,
            'channel': channel,
            'msgId': msgId,
            'index': index,
          })
          as String;

  Future<String> preparePlayback(
    String ref, {
    String? channel,
    int? msgId,
    int index = 0,
    bool loopback = true,
  }) async =>
      await _invoke('preparePlayback', {
            'ref': ref,
            'channel': channel,
            'msgId': msgId,
            'index': index,
            'loopback': loopback,
          })
          as String;

  Future<void> releasePlayback(String ref) async {
    final id = int.tryParse(
      ref.contains('/tdfile/')
          ? ref.split('/tdfile/').last.split('?').first
          : ref.replaceFirst('tdfile://', '').split('?').first.split('/').first,
    );
    if (id == null) return;
    try {
      await _invoke('releasePlayback', {'id': id});
    } catch (e) {
      debugPrint('tdlib releasePlayback: $e');
    }
  }

  Future<String?> localFile(String ref) async =>
      await _invoke('localFile', {'ref': ref}) as String?;

  Future<void> cancelDownload(String ref) async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _invoke('cancelDownload', {'ref': ref});
    } catch (_) {}
  }

  Future<void> setProxy(int port) async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _invoke('setProxy', {'port': port});
    } catch (e) {
      debugPrint('tdlib setProxy: $e');
    }
  }

  Future<void> pauseDownloads() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _invoke('pauseDownloads');
    } catch (_) {}
  }

  Future<bool> waitUntilSettled({
    Duration timeout = const Duration(seconds: 12),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (status.starting && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await refresh();
    }
    return status.ready;
  }

  List<TgPost> _posts(Object? raw) => [
    for (final row in raw as List? ?? const [])
      if (row is Map) TgPost.fromJson(Map<String, dynamic>.from(row)),
  ];

  Future<dynamic> _invoke(String method, [Map<String, Object?>? args]) async {
    if (kIsWeb || !Platform.isAndroid) {
      throw StateError('当前平台尚未接入 TDLib 原生库');
    }
    final result = await _methods.invokeMethod(method, args);
    if (!_listening) _listen();
    return result;
  }
}
