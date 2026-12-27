import 'dart:convert';
import 'dart:math';

import 'app_language.dart';

/// 四分区里漫画 / 动漫 / ASMR 的收藏与历史。
///
/// 短剧收藏/历史走 LocalStore 的用户文件（users/用户id/favorites.json、
/// history.json），早已进本地备份和 WebDAV 同步。这三个分区的收藏/历史
/// 却只存在 SharedPreferences 的几个键里（见 section_page.dart 的
/// manga_shelf / manga_history / anime_shelf / anime_history 和
/// asmr_page.dart 的 _AsmrLibrary 的 asmrFavorites / asmrRecent），
/// 以前既不进备份也不进同步，换机/恢复就全丢。
///
/// 这里把它们收成一份可序列化的数据：每条记录原样保留全部字段和顺序
/// （不挑字段、不改名），备份和 WebDAV 快照共用同一份 JSON 形状：
///
/// ```json
/// "sections": {
///   "manga": {"favorites": [...], "history": [...], "progress": {...}},
///   "anime": {"favorites": [...], "history": [...]},
///   "asmr":  {"favorites": [...], "history": [...]},
///   "meta":  {"mangaFavorites": {"updatedAt": {"条目id": 毫秒},
///                                 "deletedAt": {"条目id": 毫秒}}, ...}
/// }
/// ```
///
/// meta 是 WebDAV 合并用的时间戳/删除墓碑（和短剧的 SyncMeta 同思路）：
/// 分区页面直接写 SharedPreferences、不经过 LocalStore，所以时间戳在
/// 导出/同步时按「与上次记录的差异」补记（见 [SectionLibrary.reconciled]），
/// 不用改分区页面的写入路径。本地备份恢复不看 meta，列表原样写回。
const sectionLibraryMetaKey = 'sectionSyncMeta';
const sectionMaxFavorites = 20000;
const sectionMaxHistory = 300;
const sectionMaxProgress = 20000;
const _maxTombstones = 2000;
const _tombstoneMaxAgeMs = 90 * 24 * 60 * 60 * 1000;

/// 一个分区列表（收藏或历史）对应的存储键与备份字段。
class SectionListSpec {
  const SectionListSpec({
    required this.section,
    required this.field,
    required this.prefsKey,
    required this.metaKey,
    required this.mergeCap,
    required this.maxItems,
  });

  /// 备份里的分区名：manga / anime / asmr。
  final String section;

  /// 备份里的字段名：favorites / history。
  final String field;

  /// SharedPreferences 里实际存这个列表的键（分区页面在读写的键）。
  final String prefsKey;

  /// meta 里这个列表的键，如 mangaFavorites / asmrHistory。
  final String metaKey;

  /// WebDAV 合并后保留的条数上限（与各分区页面自己的历史上限一致；
  /// 收藏不限条数时用 [sectionMaxFavorites]）。
  final int mergeCap;

  /// 校验备份/云端文件时允许的条数上限（防坏文件撑爆，留足余量）。
  final int maxItems;
}

const sectionListSpecs = <SectionListSpec>[
  SectionListSpec(
    section: 'manga',
    field: 'favorites',
    prefsKey: 'manga_shelf',
    metaKey: 'mangaFavorites',
    mergeCap: sectionMaxFavorites,
    maxItems: sectionMaxFavorites,
  ),
  SectionListSpec(
    section: 'manga',
    field: 'history',
    prefsKey: 'manga_history',
    metaKey: 'mangaHistory',
    mergeCap: 60,
    maxItems: sectionMaxHistory,
  ),
  SectionListSpec(
    section: 'anime',
    field: 'favorites',
    prefsKey: 'anime_shelf',
    metaKey: 'animeFavorites',
    mergeCap: sectionMaxFavorites,
    maxItems: sectionMaxFavorites,
  ),
  SectionListSpec(
    section: 'anime',
    field: 'history',
    prefsKey: 'anime_history',
    metaKey: 'animeHistory',
    mergeCap: 60,
    maxItems: sectionMaxHistory,
  ),
  SectionListSpec(
    section: 'asmr',
    field: 'favorites',
    prefsKey: 'asmrFavorites',
    metaKey: 'asmrFavorites',
    mergeCap: sectionMaxFavorites,
    maxItems: sectionMaxFavorites,
  ),
  SectionListSpec(
    section: 'asmr',
    field: 'history',
    prefsKey: 'asmrRecent',
    metaKey: 'asmrHistory',
    mergeCap: 100,
    maxItems: sectionMaxHistory,
  ),
  // JapaneseASMR 源收藏/历史独立键，备份/同步与 asmr.one 分开存。
  SectionListSpec(
    section: 'asmr',
    field: 'favoritesJa',
    prefsKey: 'asmrJaFavorites',
    metaKey: 'asmrJaFavorites',
    mergeCap: sectionMaxFavorites,
    maxItems: sectionMaxFavorites,
  ),
  SectionListSpec(
    section: 'asmr',
    field: 'historyJa',
    prefsKey: 'asmrJaRecent',
    metaKey: 'asmrJaHistory',
    mergeCap: 100,
    maxItems: sectionMaxHistory,
  ),
];

/// 漫画阅读进度（看到哪一话第几页）的 SharedPreferences 键。
const mangaProgressPrefsKey = 'manga_progress_v1';

String? sectionRowId(Map<String, dynamic> row) => switch (row['id']) {
  final String id when id.isNotEmpty && id.length <= 512 => id,
  final int id => '$id',
  _ => null,
};

class SectionListMeta {
  const SectionListMeta({this.updatedAt = const {}, this.deletedAt = const {}});

  final Map<String, int> updatedAt;
  final Map<String, int> deletedAt;

  bool get isEmpty => updatedAt.isEmpty && deletedAt.isEmpty;

  Map<String, dynamic> toJson() => {
    'updatedAt': _sortedIntMap(updatedAt),
    'deletedAt': _sortedIntMap(deletedAt),
  };

  static SectionListMeta fromJson(Object? raw, {required bool strict}) {
    if (raw == null) return const SectionListMeta();
    if (raw is! Map) {
      if (strict) throw FormatException(tr('备份分区收藏无效'));
      return const SectionListMeta();
    }
    return SectionListMeta(
      updatedAt: _parseIntMap(raw['updatedAt'], strict: strict),
      deletedAt: _parseIntMap(raw['deletedAt'], strict: strict),
    );
  }
}

Map<String, int> _sortedIntMap(Map<String, int> source) {
  final keys = source.keys.toList()..sort();
  return {for (final key in keys) key: source[key]!};
}

Map<String, int> _parseIntMap(Object? raw, {required bool strict}) {
  if (raw == null) return const {};
  if (raw is! Map || raw.length > sectionMaxFavorites + _maxTombstones) {
    if (strict) throw FormatException(tr('备份分区收藏无效'));
    return const {};
  }
  final result = <String, int>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    final value = entry.value;
    if (key is! String || key.isEmpty || value is! int || value < 0) {
      if (strict) throw FormatException(tr('备份分区收藏无效'));
      continue;
    }
    result[key] = value;
  }
  return result;
}

/// 漫画/动漫/ASMR 三分区的收藏、历史（及漫画阅读进度）合集。
class SectionLibrary {
  const SectionLibrary({
    this.lists = const {},
    this.mangaProgress = const {},
    this.meta = const {},
  });

  const SectionLibrary.empty() : this();

  /// metaKey -> 记录列表（顺序即页面显示顺序：最新在前）。
  final Map<String, List<Map<String, dynamic>>> lists;

  /// 漫画阅读进度：漫画 id -> 进度记录（原样保留字段）。
  final Map<String, Map<String, dynamic>> mangaProgress;

  /// metaKey -> 时间戳/墓碑。
  final Map<String, SectionListMeta> meta;

  List<Map<String, dynamic>> listOf(SectionListSpec spec) =>
      lists[spec.metaKey] ?? const [];

  bool get isEmpty =>
      lists.values.every((list) => list.isEmpty) &&
      mangaProgress.isEmpty &&
      meta.values.every((item) => item.isEmpty);

  Map<String, dynamic> toJson() => {
    for (final section in const ['manga', 'anime', 'asmr'])
      section: {
        for (final spec in sectionListSpecs.where(
          (spec) => spec.section == section,
        ))
          spec.field: listOf(spec),
        if (section == 'manga') 'progress': _sortedProgress(mangaProgress),
      },
    'meta': {
      for (final spec in sectionListSpecs)
        if (meta[spec.metaKey] case final item? when !item.isEmpty)
          spec.metaKey: item.toJson(),
    },
  };

  /// 规范化 JSON（键序固定），用于比较两份数据是否相同。
  String get canonicalJson => jsonEncode(toJson());

  /// 解析备份/云端快照里的 sections。字段缺失（旧版本文件）返回 null，
  /// 调用方据此保留本机现有分区数据、不清空。
  /// [strict] 为真时形状不对直接抛错（恢复备份前校验）；
  /// 为假时尽量容错（读本机旧数据）。
  static SectionLibrary? fromJson(Object? raw, {required bool strict}) {
    if (raw == null) return null;
    if (raw is! Map) {
      if (strict) throw FormatException(tr('备份分区收藏无效'));
      return const SectionLibrary.empty();
    }
    final lists = <String, List<Map<String, dynamic>>>{};
    for (final spec in sectionListSpecs) {
      final section = raw[spec.section];
      if (section == null) {
        lists[spec.metaKey] = const [];
        continue;
      }
      if (section is! Map) {
        if (strict) throw FormatException(tr('备份分区收藏无效'));
        lists[spec.metaKey] = const [];
        continue;
      }
      lists[spec.metaKey] = parseRows(
        section[spec.field],
        maxItems: spec.maxItems,
        strict: strict,
      );
    }
    final manga = raw['manga'];
    final progress = parseProgress(
      manga is Map ? manga['progress'] : null,
      strict: strict,
    );
    final rawMeta = raw['meta'];
    final meta = <String, SectionListMeta>{};
    if (rawMeta != null) {
      if (rawMeta is! Map && strict) {
        throw FormatException(tr('备份分区收藏无效'));
      }
      if (rawMeta is Map) {
        for (final spec in sectionListSpecs) {
          final item = SectionListMeta.fromJson(
            rawMeta[spec.metaKey],
            strict: strict,
          );
          if (!item.isEmpty) meta[spec.metaKey] = item;
        }
      }
    }
    return SectionLibrary(lists: lists, mangaProgress: progress, meta: meta);
  }

  static List<Map<String, dynamic>> parseRows(
    Object? raw, {
    required int maxItems,
    required bool strict,
  }) {
    if (raw == null) return const [];
    if (raw is! List || raw.length > maxItems) {
      if (strict) throw FormatException(tr('备份分区收藏无效'));
      if (raw is! List) return const [];
    }
    final rows = <Map<String, dynamic>>[];
    final seen = <String>{};
    for (final row in raw) {
      if (row is! Map) {
        if (strict) throw FormatException(tr('备份分区收藏无效'));
        continue;
      }
      final map = Map<String, dynamic>.from(row);
      final id = sectionRowId(map);
      if (id == null) {
        if (strict) throw FormatException(tr('备份分区收藏无效'));
        continue;
      }
      // 同一列表里 id 重复是坏状态：保留最前面（最新）的一条，
      // 导出本机数据时不因此报错、恢复时也不会写回重复项。
      if (!seen.add(id)) continue;
      rows.add(map);
      if (rows.length >= maxItems) break;
    }
    return rows;
  }

  static Map<String, Map<String, dynamic>> parseProgress(
    Object? raw, {
    required bool strict,
  }) {
    if (raw == null) return const {};
    if (raw is! Map || raw.length > sectionMaxProgress) {
      if (strict) throw FormatException(tr('备份分区收藏无效'));
      if (raw is! Map) return const {};
    }
    final progress = <String, Map<String, dynamic>>{};
    for (final entry in raw.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key is! String || key.isEmpty || value is! Map) {
        if (strict) throw FormatException(tr('备份分区收藏无效'));
        continue;
      }
      progress[key] = Map<String, dynamic>.from(value);
      if (progress.length >= sectionMaxProgress) break;
    }
    return progress;
  }

  static Map<String, Map<String, dynamic>> _sortedProgress(
    Map<String, Map<String, dynamic>> source,
  ) {
    final keys = source.keys.toList()..sort();
    return {for (final key in keys) key: source[key]!};
  }

  /// 按当前列表与已记录 meta 的差异补记时间戳/墓碑：
  /// - 新出现的 id（新收藏/新历史、或删掉后重新加回）记为现在，
  ///   同批多个按列表顺序从新到旧递减，保证合并后顺序不变；
  /// - 位置被顶到前面但时间戳还旧的（重看历史、取消收藏又重加），
  ///   把时间戳抬到最新，同样保住当前顺序；
  /// - meta 里有、列表里没了的 id 记删除墓碑，同步时不会被云端复活。
  /// 列表本身原样返回，只更新 meta。
  SectionLibrary reconciled({DateTime? now}) {
    final nowMs = (now ?? DateTime.now()).millisecondsSinceEpoch;
    final nextMeta = <String, SectionListMeta>{};
    for (final spec in sectionListSpecs) {
      final rows = listOf(spec);
      final ids = [for (final row in rows) sectionRowId(row)!];
      final present = ids.toSet();
      final previous = meta[spec.metaKey] ?? const SectionListMeta();
      final updated = Map<String, int>.of(previous.updatedAt);
      final deleted = Map<String, int>.of(previous.deletedAt);

      for (final id in updated.keys.toList()) {
        if (present.contains(id)) continue;
        final at = max(nowMs, updated.remove(id)! + 1);
        if (at > (deleted[id] ?? 0)) deleted[id] = at;
      }

      // 从后往前扫，给每条定一个严格递减的时间戳（最新在前）：
      // 原时间戳还符合顺序的保留；新出现/重新加回/被顶到前面的
      // 先记为待抬升，值取后面一条 +1，保证顺序不乱。
      final assigned = List<int>.filled(ids.length, 0);
      final bumped = List<bool>.filled(ids.length, false);
      var nextAt = 0;
      for (var i = ids.length - 1; i >= 0; i--) {
        final at = deleted.containsKey(ids[i]) ? null : updated[ids[i]];
        if (at != null && at > nextAt) {
          assigned[i] = at;
        } else {
          assigned[i] = nextAt + 1;
          bumped[i] = true;
        }
        nextAt = assigned[i];
      }
      // 待抬升的通常是列表开头一段（新收藏/重看顶到最前）：
      // 这一段抬到现在，越靠前越大；其余待抬升的保留上面的最小值。
      var prefix = 0;
      while (prefix < ids.length && bumped[prefix]) {
        prefix++;
      }
      if (prefix > 0) {
        var floor = prefix < ids.length ? assigned[prefix] : 0;
        for (var i = 0; i < prefix; i++) {
          floor = max(floor, deleted[ids[i]] ?? 0);
        }
        final base = max(nowMs, floor + prefix);
        for (var i = 0; i < prefix; i++) {
          assigned[i] = base - i;
        }
      }
      // 极少数情况：中间重新加回的条目最小值压不过它的删除墓碑，
      // 整表按当前顺序重记时间戳，保证合并时不被墓碑误删。
      var restamp = false;
      for (var i = prefix; i < ids.length; i++) {
        if (bumped[i] && assigned[i] <= (deleted[ids[i]] ?? 0)) {
          restamp = true;
        }
      }
      if (restamp) {
        var floor = 0;
        for (final id in ids) {
          floor = max(floor, max(updated[id] ?? 0, deleted[id] ?? 0));
        }
        final base = max(nowMs, floor + ids.length);
        for (var i = 0; i < ids.length; i++) {
          assigned[i] = base - i;
        }
      }
      for (var i = 0; i < ids.length; i++) {
        updated[ids[i]] = assigned[i];
      }
      for (final id in ids) {
        deleted.remove(id);
      }
      final item = SectionListMeta(
        updatedAt: updated,
        deletedAt: _pruneTombstones(deleted, nowMs),
      );
      if (!item.isEmpty) nextMeta[spec.metaKey] = item;
    }
    return SectionLibrary(
      lists: lists,
      mangaProgress: mangaProgress,
      meta: nextMeta,
    );
  }

  static Map<String, int> _pruneTombstones(Map<String, int> source, int nowMs) {
    final cutoff = nowMs - _tombstoneMaxAgeMs;
    final entries = [
      for (final entry in source.entries)
        if (entry.value > cutoff) entry,
    ];
    if (entries.length > _maxTombstones) {
      entries.sort((a, b) => b.value.compareTo(a.value));
      entries.removeRange(_maxTombstones, entries.length);
    }
    return {for (final entry in entries) entry.key: entry.value};
  }
}

/// WebDAV 双向合并：按 id 并集，时间戳新的胜出，墓碑挡住已删除的，
/// 结果按时间戳从新到旧排（与各分区页面「最新在前」一致）。
/// 同一份数据与自己合并结果不变；两台设备先后同步会收敛到同一份。
SectionLibrary mergeSectionLibraries(
  SectionLibrary local,
  SectionLibrary remote, {
  DateTime? now,
}) {
  final nowMs = (now ?? DateTime.now()).millisecondsSinceEpoch;
  final lists = <String, List<Map<String, dynamic>>>{};
  final meta = <String, SectionListMeta>{};
  for (final spec in sectionListSpecs) {
    final merged = _mergeList(
      spec,
      local.listOf(spec),
      local.meta[spec.metaKey] ?? const SectionListMeta(),
      remote.listOf(spec),
      remote.meta[spec.metaKey] ?? const SectionListMeta(),
      nowMs,
    );
    lists[spec.metaKey] = merged.rows;
    if (!merged.meta.isEmpty) meta[spec.metaKey] = merged.meta;
  }
  return SectionLibrary(
    lists: lists,
    mangaProgress: _mergeProgress(local.mangaProgress, remote.mangaProgress),
    meta: meta,
  );
}

({List<Map<String, dynamic>> rows, SectionListMeta meta}) _mergeList(
  SectionListSpec spec,
  List<Map<String, dynamic>> localRows,
  SectionListMeta localMeta,
  List<Map<String, dynamic>> remoteRows,
  SectionListMeta remoteMeta,
  int nowMs,
) {
  // 没有时间戳的旧数据按位置估：越靠前越新。
  Map<String, ({Map<String, dynamic> row, int at})> index(
    List<Map<String, dynamic>> rows,
    SectionListMeta meta,
  ) => {
    for (var i = 0; i < rows.length; i++)
      sectionRowId(rows[i])!: (
        row: rows[i],
        at: meta.updatedAt[sectionRowId(rows[i])] ?? (rows.length - i),
      ),
  };
  final local = index(localRows, localMeta);
  final remote = index(remoteRows, remoteMeta);
  final deleted = <String, int>{...localMeta.deletedAt};
  for (final entry in remoteMeta.deletedAt.entries) {
    if (entry.value > (deleted[entry.key] ?? 0)) {
      deleted[entry.key] = entry.value;
    }
  }

  final kept = <({String id, Map<String, dynamic> row, int at})>[];
  final updated = <String, int>{};
  for (final id in {...local.keys, ...remote.keys}) {
    final a = local[id];
    final b = remote[id];
    final at = max(a?.at ?? 0, b?.at ?? 0);
    if (at <= (deleted[id] ?? 0)) continue;
    final Map<String, dynamic> row;
    if (a != null && b != null) {
      if (a.at != b.at) {
        row = a.at > b.at ? a.row : b.row;
      } else {
        // 时间戳相同但字段不同（封面更新等）：取字典序小的一份，
        // 两台设备算出同一结果，不会来回翻。
        row = jsonEncode(a.row).compareTo(jsonEncode(b.row)) <= 0
            ? a.row
            : b.row;
      }
    } else {
      row = (a ?? b)!.row;
    }
    kept.add((id: id, row: row, at: at));
    updated[id] = at;
    deleted.remove(id);
  }
  kept.sort((a, b) {
    final cmp = b.at.compareTo(a.at);
    return cmp != 0 ? cmp : a.id.compareTo(b.id);
  });
  if (kept.length > spec.mergeCap) {
    for (final dropped in kept.sublist(spec.mergeCap)) {
      updated.remove(dropped.id);
    }
    kept.removeRange(spec.mergeCap, kept.length);
  }
  return (
    rows: [for (final item in kept) item.row],
    meta: SectionListMeta(
      updatedAt: updated,
      deletedAt: SectionLibrary._pruneTombstones(deleted, nowMs),
    ),
  );
}

Map<String, Map<String, dynamic>> _mergeProgress(
  Map<String, Map<String, dynamic>> local,
  Map<String, Map<String, dynamic>> remote,
) {
  int updatedAt(Map<String, dynamic> row) =>
      row['updatedAt'] is num ? (row['updatedAt'] as num).toInt() : 0;
  final merged = <String, Map<String, dynamic>>{};
  for (final id in {...local.keys, ...remote.keys}) {
    final a = local[id];
    final b = remote[id];
    if (a == null || b == null) {
      merged[id] = (a ?? b)!;
    } else if (updatedAt(a) != updatedAt(b)) {
      merged[id] = updatedAt(a) > updatedAt(b) ? a : b;
    } else {
      merged[id] = jsonEncode(a).compareTo(jsonEncode(b)) <= 0 ? a : b;
    }
  }
  if (merged.length > sectionMaxProgress) {
    final ids = merged.keys.toList()
      ..sort((a, b) {
        final cmp = updatedAt(merged[b]!).compareTo(updatedAt(merged[a]!));
        return cmp != 0 ? cmp : a.compareTo(b);
      });
    for (final id in ids.sublist(sectionMaxProgress)) {
      merged.remove(id);
    }
  }
  return merged;
}
