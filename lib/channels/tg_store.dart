import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../restricted_mode.dart';
import '../ui/channels/channel_image.dart';
import 'tdlib_bridge.dart';
import 'tg_client.dart';
import 'tg_filter.dart';
import 'tg_models.dart';

class TgStore extends ChangeNotifier {
  TgStore({TgClient? client, TdlibBridge? tdlib})
    : client = client ?? TgClient(),
      tdlib = tdlib ?? TdlibBridge();

  static TgStore? _shared;
  static TgStore shared() => _shared ??= TgStore();

  final TgClient client;
  final TdlibBridge tdlib;

  final channels = <TgChannel>[];
  final posts = <String, List<TgPost>>{};
  final before = <String, int?>{};
  final errors = <String, String>{};
  final needsTdLogin = <String>{};
  final tdRestricted = <String>{};
  final loading = <String>{};
  final fetchedAt = <String, int>{};
  final rules = <TgRule>[];
  TgFilterMode mode = TgFilterMode.fold;
  bool heuristics = true;
  String baseUrl = '';
  bool loaded = false;
  String selectedFeed = '';
  final feedProgress = <String, Map<String, Object?>>{};
  final _verdicts = <String, TgVerdict>{};
  var _verdictEpoch = 0;

  Future<File> _file(String name) async {
    final dir = await getApplicationSupportDirectory();
    final folder = Directory(path.join(dir.path, 'channels'));
    if (!folder.existsSync()) folder.createSync(recursive: true);
    return File(path.join(folder.path, name));
  }

  Future<void> ensureLoaded() async {
    if (loaded) return;
    loaded = true;
    try {
      final file = await _file('store.json');
      if (file.existsSync()) {
        final json = jsonDecode(await file.readAsString());
        if (json is Map) {
          channels
            ..clear()
            ..addAll([
              for (final raw in json['channels'] as List? ?? const [])
                if (raw is Map)
                  TgChannel.fromJson(Map<String, dynamic>.from(raw)),
            ]);
          rules
            ..clear()
            ..addAll([
              for (final raw in json['rules'] as List? ?? const [])
                if (raw is Map) TgRule.fromJson(Map<String, dynamic>.from(raw)),
            ]);
          mode = TgFilterMode.values.firstWhere(
            (m) => m.name == json['mode'],
            orElse: () => TgFilterMode.fold,
          );
          heuristics = json['heuristics'] != false;
          baseUrl = json['baseUrl'] as String? ?? '';
          selectedFeed = json['selectedFeed'] as String? ?? '';
          final progress = json['feedProgress'];
          if (progress is Map) {
            feedProgress
              ..clear()
              ..addAll({
                for (final entry in progress.entries)
                  if (entry.value is Map)
                    entry.key.toString(): Map<String, Object?>.from(
                      entry.value as Map,
                    ),
              });
          }
          client.base = baseUrl.trim().isEmpty
              ? 'https://t.me'
              : baseUrl.trim().replaceAll(RegExp(r'/$'), '');
        }
      }
      for (final c in channels) {
        final cache = await _file('${c.id}.json');
        if (!cache.existsSync()) continue;
        final raw = jsonDecode(await cache.readAsString());
        if (raw is List) {
          posts[c.id] = [
            for (final row in raw)
              if (row is Map) TgPost.fromJson(Map<String, dynamic>.from(row)),
          ];
        }
      }
    } catch (_) {}
    notifyListeners();
    unawaited(tdlib.refresh().catchError((_) {}));
  }

  Future<void> _save() async {
    final file = await _file('store.json');
    await file.writeAsString(
      jsonEncode({
        'channels': [for (final c in channels) c.toJson()],
        'rules': [for (final r in rules) r.toJson()],
        'mode': mode.name,
        'heuristics': heuristics,
        'baseUrl': baseUrl,
        'selectedFeed': selectedFeed,
        'feedProgress': feedProgress,
      }),
    );
  }

  Future<void> saveFeedProgress({
    required String feed,
    required String channel,
    required int msgId,
    required double intra,
    required double offset,
  }) async {
    selectedFeed = feed;
    feedProgress[feed] = {
      'channel': channel,
      'msgId': msgId,
      'intra': intra,
      'offset': offset,
    };
    await _save();
  }

  Future<void> _savePosts(String id) async {
    final list = posts[id];
    if (list == null) return;
    final file = await _file('$id.json');
    final clipped = list.length > 600 ? list.sublist(0, 600) : list;
    await file.writeAsString(jsonEncode([for (final p in clipped) p.toJson()]));
  }

  List<TgChannel> visible({bool? adult}) {
    final showAdult = adult ?? restrictedEnabled.value;
    return [
      for (final c in channels)
        if (showAdult || !c.isAdult) c,
    ];
  }

  TgChannel? channel(String name) {
    final id = name.toLowerCase();
    for (final c in channels) {
      if (c.id == id) return c;
    }
    return null;
  }

  TgChannel? add(String raw, {bool adult = false}) {
    final u = TgChannel.normalize(raw);
    if (u == null) return null;
    final existing = channel(u);
    if (existing != null) return existing;
    final created = TgChannel(
      username: u,
      isAdult: adult,
      addedAt: DateTime.now().millisecondsSinceEpoch,
    );
    channels.add(created);
    unawaited(_save());
    notifyListeners();
    return created;
  }

  void upsertMeta(TgChannel info) {
    final idx = channels.indexWhere((c) => c.id == info.id);
    if (idx < 0) return;
    final cur = channels[idx];
    cur.title = info.title.isEmpty ? cur.title : info.title;
    cur.avatar = info.avatar.isEmpty ? cur.avatar : info.avatar;
    cur.subscribers = info.subscribers.isEmpty
        ? cur.subscribers
        : info.subscribers;
    cur.about = info.about.isEmpty ? cur.about : info.about;
    unawaited(_save());
    notifyListeners();
  }

  void remove(String id) {
    channels.removeWhere((c) => c.id == id);
    posts.remove(id);
    before.remove(id);
    errors.remove(id);
    needsTdLogin.remove(id);
    tdRestricted.remove(id);
    unawaited(_save());
    notifyListeners();
  }

  void replacePost(TgPost p) {
    final id = p.channel.toLowerCase();
    final list = posts[id];
    if (list == null) return;
    final idx = list.indexWhere((x) => x.msgId == p.msgId);
    if (idx >= 0) {
      list[idx] = p;
      _invalidateVerdicts();
      notifyListeners();
    }
  }

  List<TgPost> feed(String? only) {
    final all = <TgPost>[
      for (final c in visible())
        if (only == null || c.id == only) ...?posts[c.id],
    ]..removeWhere((p) => p.isService);
    all.sort((a, b) => b.date.compareTo(a.date));
    return all;
  }

  bool hasMore(String? only) => visible().any(
    (c) => (only == null || c.id == only) && before[c.id] != null,
  );

  TgVerdict verdict(TgPost p) {
    final key = '$_verdictEpoch:${p.id}';
    return _verdicts.putIfAbsent(
      key,
      () => TgFilter.verdict(
        p,
        rules,
        heuristics: heuristics,
        channelAdBlock: channel(p.channel)?.adBlock ?? true,
      ),
    );
  }

  void _invalidateVerdicts() {
    _verdictEpoch++;
    _verdicts.clear();
  }

  Future<void> refresh(String? only) => load(only, more: false);

  Future<void> refreshIfStale(String? only) async {
    await ensureLoaded();
    final now = DateTime.now().millisecondsSinceEpoch;
    final stale = visible().any((c) {
      if (only != null && c.id != only) return false;
      final at = fetchedAt[c.id] ?? 0;
      return now - at > const Duration(minutes: 10).inMilliseconds;
    });
    if (stale) await refresh(only);
  }

  Future<void> loadMore(String? only) => load(only, more: true);

  Future<void> load(String? only, {required bool more}) async {
    await ensureLoaded();
    final targets = [
      for (final c in visible())
        if ((only == null || c.id == only) &&
            !loading.contains(c.id) &&
            (!more || before[c.id] != null))
          c,
    ];
    await Future.wait([for (final c in targets) _loadChannel(c, more: more)]);
  }

  Future<void> _loadChannel(TgChannel c, {required bool more}) async {
    loading.add(c.id);
    notifyListeners();
    try {
      final cursor = more ? before[c.id] : null;
      final webOk = c.previewUnavailable == null;
      var tdReady = tdlib.status.ready;
      if (!tdReady && tdlib.status.starting && !webOk) {
        tdReady = await tdlib.waitUntilSettled();
      }
      var loadedTd = false;
      if (tdReady) {
        loadedTd = await _loadViaTdlib(c, cursor, more);
      }
      if (!loadedTd && webOk) {
        await _loadViaWeb(c, cursor, more);
      } else if (!loadedTd && !webOk) {
        needsTdLogin.add(c.id);
        errors[c.id] = c.previewUnavailable ?? '需要登录 TDLib';
      }
    } finally {
      loading.remove(c.id);
      notifyListeners();
    }
  }

  Future<bool> _loadViaTdlib(TgChannel c, int? cursor, bool more) async {
    try {
      final page = await tdlib
          .channelPage(c.username, before: cursor)
          .timeout(const Duration(seconds: 8));
      _merge(c, page, more: more);
      errors.remove(c.id);
      needsTdLogin.remove(c.id);
      tdRestricted.remove(c.id);
      c.previewUnavailable = null;
      return true;
    } catch (e) {
      final msg = '$e';
      if (msg.contains('受限') || msg.contains('sensitive')) {
        tdRestricted.add(c.id);
      }
      return false;
    }
  }

  Future<void> _loadViaWeb(TgChannel c, int? cursor, bool more) async {
    try {
      final page = await client.page(c.username, before: cursor);
      _merge(c, page, more: more);
      errors.remove(c.id);
      needsTdLogin.remove(c.id);
    } on TgClientException catch (e) {
      if (e.previewUnavailable) {
        c.previewUnavailable = e.message;
        needsTdLogin.add(c.id);
        unawaited(_save());
      }
      errors[c.id] = e.message;
    } catch (e) {
      errors[c.id] = '$e';
    }
  }

  void _merge(TgChannel c, TgChannelPage page, {required bool more}) {
    if (page.info != null) upsertMeta(page.info!);
    final incoming = page.posts;
    if (!more) {
      final old = posts[c.id] ?? const <TgPost>[];
      final map = {for (final p in old) p.msgId: p};
      for (final p in incoming) {
        map[p.msgId] = p;
      }
      final merged = map.values.toList()
        ..sort((a, b) => b.msgId.compareTo(a.msgId));
      posts[c.id] = merged;
    } else {
      final map = {for (final p in posts[c.id] ?? const <TgPost>[]) p.msgId: p};
      for (final p in incoming) {
        map[p.msgId] = p;
      }
      posts[c.id] = map.values.toList()
        ..sort((a, b) => b.msgId.compareTo(a.msgId));
    }
    _invalidateVerdicts();
    before[c.id] = page.before;
    fetchedAt[c.id] = DateTime.now().millisecondsSinceEpoch;
    unawaited(_savePosts(c.id));
    ChannelImageBytes.instance.prefetch([
      for (final post in incoming)
        for (final media in post.media)
          if (media.thumb.isNotEmpty) media.thumb,
      if (c.avatar.isNotEmpty) c.avatar,
    ], tdlib: tdlib);
  }

  void addRule(TgRule rule) {
    _invalidateVerdicts();
    rules.add(rule);
    unawaited(_save());
    notifyListeners();
  }

  void toggleRule(String id) {
    _invalidateVerdicts();
    for (final r in rules) {
      if (r.id == id) r.enabled = !r.enabled;
    }
    unawaited(_save());
    notifyListeners();
  }

  void removeRule(String id) {
    _invalidateVerdicts();
    rules.removeWhere((r) => r.id == id);
    unawaited(_save());
    notifyListeners();
  }

  void chooseMode(TgFilterMode next) {
    _invalidateVerdicts();
    mode = next;
    unawaited(_save());
    notifyListeners();
  }

  void enableHeuristics(bool value) {
    _invalidateVerdicts();
    heuristics = value;
    unawaited(_save());
    notifyListeners();
  }

  void updateBaseUrl(String raw) {
    baseUrl = raw.trim().replaceAll(RegExp(r'/$'), '');
    client.base = baseUrl.isEmpty ? 'https://t.me' : baseUrl;
    unawaited(_save());
    notifyListeners();
  }

  String exportRules() => TgFilter.exportBundle(
    TgRuleBundle(mode: mode, heuristics: heuristics, rules: rules),
  );

  int importRules(String text) {
    final bundle = TgFilter.importRules(text);
    if (bundle == null) return 0;
    mode = bundle.mode;
    heuristics = bundle.heuristics;
    _invalidateVerdicts();
    rules.addAll(bundle.rules);
    unawaited(_save());
    notifyListeners();
    return bundle.rules.length;
  }
}
