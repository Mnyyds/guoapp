import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../restricted_mode.dart';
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
  final _epoch = <String, int>{};
  final rules = <TgRule>[];
  TgFilterMode mode = TgFilterMode.fold;
  bool heuristics = true;
  String baseUrl = '';
  bool loaded = false;
  String selectedFeed = '';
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
          final cursors = json['before'];
          if (cursors is Map) {
            before
              ..clear()
              ..addAll({
                for (final entry in cursors.entries)
                  entry.key.toString(): (entry.value as num?)?.toInt(),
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
          final loaded = collapseAlbumDuplicates([
            for (final row in raw)
              if (row is Map) TgPost.fromJson(Map<String, dynamic>.from(row)),
          ]);
          posts[c.id] = loaded;
          if (!before.containsKey(c.id) && loaded.isNotEmpty) {
            before[c.id] = loaded
                .map((p) => p.msgId)
                .reduce((a, b) => a < b ? a : b);
          }
          if (loaded.length != raw.length) unawaited(_savePosts(c.id));
        }
      }
    } catch (_) {}
    notifyListeners();
    unawaited(tdlib.refresh().catchError((_) {}));
  }

  Future<void> _save() async {
    final file = await _file('store.json');
    final payload = {
      'channels': [for (final c in channels) c.toJson()],
      'rules': [for (final r in rules) r.toJson()],
      'mode': mode.name,
      'heuristics': heuristics,
      'baseUrl': baseUrl,
      'selectedFeed': selectedFeed,
      'before': before,
    };
    await file.writeAsString(await compute(jsonEncode, payload));
  }

  void rememberSelectedFeed(String feed) {
    if (selectedFeed == feed) return;
    selectedFeed = feed;
    unawaited(_save());
  }

  Future<void> reloadAfterTdlibReady() async {
    if (!tdlib.status.ready) return;
    final targets = [
      for (final c in visible())
        if (c.previewUnavailable != null ||
            (errors[c.id]?.contains('网页预览不可用') ?? false))
          c,
    ];
    if (targets.isEmpty) return;
    for (final c in targets) {
      errors.remove(c.id);
      needsTdLogin.remove(c.id);
    }
    notifyListeners();
    await Future.wait([for (final c in targets) _loadChannel(c, more: false)]);
    notifyListeners();
  }

  Future<void> _savePosts(String id) async {
    final list = posts[id];
    if (list == null) return;
    final file = await _file('$id.json');
    final clipped = list.length > 600 ? list.sublist(0, 600) : list;
    final payload = [for (final p in clipped) p.toJson()];
    await file.writeAsString(await compute(jsonEncode, payload));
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

  Future<TgPost?> webPost(String channel, int msgId) async {
    try {
      final page = await client.page(channel, before: msgId + 1);
      for (final post in page.posts) {
        if (post.msgId == msgId) return post;
      }
    } catch (_) {}
    return null;
  }

  void replacePost(TgPost p) {
    final id = p.channel.toLowerCase();
    final list = posts[id];
    if (list == null) return;
    final idx = list.indexWhere(
      (x) => x.msgId == p.msgId || sameAlbumPost(x, p),
    );
    if (idx >= 0) {
      list[idx] = preferAlbumPost(list[idx], p);
      posts[id] = collapseAlbumDuplicates(list);
      _invalidateVerdicts();
      unawaited(_savePosts(id));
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

  Future<void> refreshWindow(String? only, List<TgPost> around) async {
    await ensureLoaded();
    if (around.isEmpty) {
      await refresh(only);
      return;
    }
    final newest = feed(only);
    final topIds = {for (final post in newest.take(8)) post.id};
    if (around.any((post) => topIds.contains(post.id))) {
      await refresh(only);
      return;
    }
    final byChannel = <String, List<TgPost>>{};
    for (final post in around) {
      byChannel.putIfAbsent(post.channel.toLowerCase(), () => []).add(post);
    }
    await Future.wait([
      for (final entry in byChannel.entries)
        if (only == null || only == entry.key)
          _refreshChannelWindow(entry.key, entry.value),
    ]);
    notifyListeners();
  }

  Future<void> _refreshChannelWindow(String id, List<TgPost> around) async {
    final channel = this.channel(id);
    if (channel == null || around.isEmpty) return;
    final anchor = around
        .map((post) => post.msgId)
        .reduce((a, b) => a > b ? a : b);
    final kept = before[id];
    final epoch = (_epoch[id] ?? 0) + 1;
    _epoch[id] = epoch;
    loading.add(id);
    try {
      var loadedTd = false;
      if (tdlib.status.ready) {
        try {
          final page = await tdlib
              .channelPage(channel.username, before: anchor + 1)
              .timeout(channelTdlibPageTimeout);
          if ((_epoch[id] ?? 0) != epoch) return;
          _merge(channel, page, more: true, keepCursor: true);
          loadedTd = true;
          errors.remove(id);
        } catch (e) {
          errors[id] = '$e';
        }
      }
      if (!loadedTd && channel.previewUnavailable == null) {
        try {
          final page = await client.page(channel.username, before: anchor + 1);
          if ((_epoch[id] ?? 0) != epoch) return;
          _merge(channel, page, more: true, keepCursor: true);
          errors.remove(id);
        } catch (e) {
          errors[id] = '$e';
        }
      }
      if (kept != null) {
        final current = before[id];
        if (current == null || kept < current) before[id] = kept;
      }
    } finally {
      if ((_epoch[id] ?? 0) == epoch) loading.remove(id);
    }
  }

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
            (more ? !loading.contains(c.id) && before[c.id] != null : true))
          c,
    ];
    await Future.wait([for (final c in targets) _loadChannel(c, more: more)]);
    if (!more) notifyListeners();
  }

  Future<void> _loadChannel(TgChannel c, {required bool more}) async {
    final epoch = more ? (_epoch[c.id] ?? 0) : (_epoch[c.id] ?? 0) + 1;
    if (!more) _epoch[c.id] = epoch;
    loading.add(c.id);
    if (more) notifyListeners();
    try {
      var hops = 0;
      while (true) {
        final cursor = more ? before[c.id] : null;
        final visibleBefore = _visibleCount(c.id);
        final webOk = c.previewUnavailable == null;
        var tdReady = tdlib.status.ready;
        if (!tdReady && tdlib.status.starting && !webOk) {
          tdReady = await tdlib.waitUntilSettled();
        }
        var loadedTd = false;
        if (tdReady) {
          loadedTd = await _loadViaTdlib(c, cursor, more, epoch);
        }
        if ((_epoch[c.id] ?? 0) != epoch) return;
        if (!loadedTd && !tdReady && webOk) {
          await _loadViaWeb(c, cursor, more, epoch);
        } else if (!loadedTd && !tdReady) {
          needsTdLogin.add(c.id);
          errors[c.id] = c.previewUnavailable ?? '需要登录 TDLib';
        } else if (!loadedTd && tdReady) {
          final failure = errors[c.id] ?? '';
          if (channelTdlibCannotOpen(failure)) {
            errors[c.id] = '无法打开该频道';
            needsTdLogin.remove(c.id);
          } else {
            errors.remove(c.id);
          }
        }
        if (!more && (_epoch[c.id] ?? 0) == epoch) {
          await _refreshCachedFiles(c, epoch);
        }
        if (!more || before[c.id] == null || before[c.id] == cursor) break;
        if (_visibleCount(c.id) > visibleBefore) break;
        hops++;
        if (hops >= 8) break;
      }
    } finally {
      if ((_epoch[c.id] ?? 0) == epoch) loading.remove(c.id);
      if (more) notifyListeners();
    }
  }

  Future<bool> _loadViaTdlib(
    TgChannel c,
    int? cursor,
    bool more,
    int epoch,
  ) async {
    Object? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final page = await tdlib
            .channelPage(c.username, before: cursor)
            .timeout(channelTdlibPageTimeout);
        if ((_epoch[c.id] ?? 0) != epoch) return true;
        _merge(c, page, more: more);
        errors.remove(c.id);
        needsTdLogin.remove(c.id);
        tdRestricted.remove(c.id);
        c.previewUnavailable = null;
        unawaited(_save());
        return true;
      } catch (e) {
        lastError = e;
        final msg = '$e';
        if (msg.contains('受限') || msg.contains('sensitive')) {
          tdRestricted.add(c.id);
        }
        if (channelTdlibCannotOpen(msg) || attempt == 1) break;
      }
    }
    if (lastError != null) errors[c.id] = '$lastError';
    return false;
  }

  Future<void> _loadViaWeb(
    TgChannel c,
    int? cursor,
    bool more,
    int epoch,
  ) async {
    try {
      final page = await client.page(c.username, before: cursor);
      if ((_epoch[c.id] ?? 0) != epoch) return;
      _merge(c, page, more: more);
      errors.remove(c.id);
      needsTdLogin.remove(c.id);
    } on TgClientException catch (e) {
      if (e.previewUnavailable) {
        c.previewUnavailable = e.message;
        unawaited(_save());
        if (tdlib.status.ready) {
          errors[c.id] = '无法打开该频道';
          return;
        }
        needsTdLogin.add(c.id);
      }
      errors[c.id] = e.message;
    } catch (e) {
      errors[c.id] = '$e';
    }
  }

  Future<void> _refreshCachedFiles(TgChannel c, int epoch) async {
    if (!tdlib.status.ready) return;
    final list = posts[c.id];
    if (list == null || list.isEmpty) return;
    var changed = false;
    final window = [...list]..sort((a, b) => b.msgId.compareTo(a.msgId));
    for (final post in window.take(12)) {
      final stale = post.media.any(
        (m) =>
            (m.thumb.startsWith('tdfile://') && !m.thumb.contains('r=')) ||
            ((m.video?.startsWith('tdfile://') ?? false) &&
                !(m.video?.contains('r=') ?? false)),
      );
      if (!stale) continue;
      final fresh = await tdlib.resolvePost(c.username, post.msgId);
      if ((_epoch[c.id] ?? 0) != epoch) return;
      if (fresh == null) continue;
      final idx = list.indexWhere(
        (p) => p.msgId == post.msgId || sameAlbumPost(p, fresh),
      );
      if (idx < 0) continue;
      if (_sameVisible(list[idx], fresh)) {
        _adoptFiles(list[idx], fresh);
      } else {
        list[idx] = fresh;
      }
      changed = true;
    }
    if (changed) {
      _invalidateVerdicts();
      await _savePosts(c.id);
    }
  }

  int _visibleCount(String id) =>
      (posts[id] ?? const <TgPost>[]).where((p) => !p.isService).length;

  bool _keepsTdlibMedia(TgPost prev, TgPost incoming) {
    final had = prev.media.any(
      (m) =>
          m.thumb.startsWith('tdfile://') ||
          (m.video?.startsWith('tdfile://') ?? false),
    );
    final incomingTd = incoming.media.any(
      (m) =>
          m.thumb.startsWith('tdfile://') ||
          (m.video?.startsWith('tdfile://') ?? false),
    );
    return had && !incomingTd;
  }

  bool _sameVisible(TgPost a, TgPost b) =>
      a.msgId == b.msgId &&
      a.text == b.text &&
      a.views == b.views &&
      a.media.length == b.media.length &&
      a.date == b.date;

  void _adoptFiles(TgPost keep, TgPost fresh) {
    adoptChannelPostFiles(keep, fresh);
  }

  void _merge(
    TgChannel c,
    TgChannelPage page, {
    required bool more,
    bool keepCursor = false,
  }) {
    if (page.info != null) upsertMeta(page.info!);
    final incoming = page.posts;
    if (!more) {
      final old = posts[c.id] ?? const <TgPost>[];
      final map = {for (final p in old) p.msgId: p};
      for (final p in incoming) {
        final prev = map[p.msgId];
        if (prev != null && _keepsTdlibMedia(prev, p)) {
          prev.text = p.text.isEmpty ? prev.text : p.text;
          prev.views = p.views.isEmpty ? prev.views : p.views;
        } else if (prev != null && _sameVisible(prev, p)) {
          _adoptFiles(prev, p);
        } else {
          map[p.msgId] = p;
        }
      }
      posts[c.id] = collapseAlbumDuplicates(map.values.toList());
    } else {
      final map = {for (final p in posts[c.id] ?? const <TgPost>[]) p.msgId: p};
      for (final p in incoming) {
        final prev = map[p.msgId];
        if (prev != null && _keepsTdlibMedia(prev, p)) {
          prev.text = p.text.isEmpty ? prev.text : p.text;
          prev.views = p.views.isEmpty ? prev.views : p.views;
        } else if (prev != null && _sameVisible(prev, p)) {
          _adoptFiles(prev, p);
        } else {
          map[p.msgId] = p;
        }
      }
      posts[c.id] = collapseAlbumDuplicates(map.values.toList());
    }
    _invalidateVerdicts();
    if (!keepCursor) {
      if (page.posts.isEmpty) {
        before[c.id] = null;
      } else if (page.before != null) {
        before[c.id] = page.before;
      } else {
        before[c.id] = null;
      }
    }
    fetchedAt[c.id] = DateTime.now().millisecondsSinceEpoch;
    unawaited(_savePosts(c.id));
    unawaited(_save());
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

void adoptChannelPostFiles(TgPost keep, TgPost fresh) {
  keep.media = fresh.media;
  keep.views = fresh.views;
  keep.links = fresh.links;
  keep.textLinks = fresh.textLinks;
  keep.buttons = fresh.buttons;
  keep.preview = fresh.preview;
}

bool channelTdlibCannotOpen(String error) {
  final msg = error.toLowerCase();
  return msg.contains('channel_private') ||
      msg.contains('私有频道') ||
      msg.contains('没有访问权限') ||
      msg.contains('找不到 @') ||
      msg.contains('username_not_occupied') ||
      msg.contains('username_invalid');
}

bool channelVideoNeedsTdlib(String? video, {required bool tdlibReady}) {
  if (!tdlibReady) return false;
  if (video == null || video.isEmpty) return true;
  return !video.startsWith('tdfile://');
}

bool channelFeedErrorVisible({
  required String error,
  required bool tdlibReady,
  String? previewUnavailable,
}) {
  if (!tdlibReady) return true;
  if (error.contains('网页预览不可用')) return false;
  if (previewUnavailable != null && error == previewUnavailable) return false;
  return true;
}
