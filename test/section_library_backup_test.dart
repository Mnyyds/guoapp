import 'dart:convert';

import 'package:duanju_app/section_library.dart';
import 'package:duanju_app/webdav_sync_data.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// 四分区收藏/历史的备份与同步 round-trip：
/// 短剧走用户文件，漫画/动漫/ASMR 走 SharedPreferences 键，
/// 两条路（本地导出备份、WebDAV 同步）都必须带上且恢复原样。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final mangaFavorites = [
    {'id': 'm2', 'title': '漫画二', 'cover': 'https://img.example/m2.jpg'},
    {'id': 'm1', 'title': '漫画一', 'cover': 'https://img.example/m1.jpg'},
  ];
  final mangaHistory = [
    {'id': 'm1', 'title': '漫画一', 'cover': 'https://img.example/m1.jpg'},
  ];
  final mangaProgress = {
    'm1': {
      'photoId': 'p9',
      'chapter': 2,
      'page': 5,
      'pageCount': 20,
      'updatedAt': 123456,
    },
  };
  final animeFavorites = [
    {
      'id': 'a2',
      'title': '动漫二',
      'cover': 'https://img.example/a2l.jpg',
      'meta': '2026',
      'duration': '24:00',
      'views': '1万',
      'artist': '作者',
      'uploadTime': '1天前',
      'coverPortrait': 'https://img.example/a2.jpg',
    },
    {
      'id': 'a1',
      'title': '动漫一',
      'cover': 'https://img.example/a1l.jpg',
      'meta': '',
      'duration': '',
      'views': '',
      'artist': '',
      'uploadTime': '',
      'coverPortrait': '',
    },
  ];
  final animeHistory = [animeFavorites.first];
  final asmrFavorites = [
    {
      'id': 202,
      'title': 'ASMR 二',
      'mainCoverUrl': 'https://img.example/202.jpg',
      'thumbnailCoverUrl': 'https://img.example/202s.jpg',
      'circle': {'name': '社团二'},
      'vas': [
        {'name': '声优二'},
      ],
      'tags': [
        {
          'name': 'tag',
          'i18n': {
            'zh-cn': {'name': '标签'},
          },
        },
      ],
      'source_id': 'RJ202',
      'duration': 3600,
      'rate_average_2dp': 4.5,
      // 未知字段也必须原样保留，不能被挑字段丢掉。
      'futureField': {
        'nested': [1, 2, 3],
      },
    },
    {
      'id': 101,
      'title': 'ASMR 一',
      'mainCoverUrl': 'https://img.example/101.jpg',
      'circle': {'name': '社团一'},
      'source_id': 'RJ101',
    },
  ];
  final asmrRecent = [asmrFavorites.last];

  Map<String, Object> sectionPrefs() => {
    'manga_shelf': jsonEncode(mangaFavorites),
    'manga_history': jsonEncode(mangaHistory),
    'manga_progress_v1': jsonEncode(mangaProgress),
    'anime_shelf': jsonEncode(animeFavorites),
    'anime_history': jsonEncode(animeHistory),
    'asmrFavorites': jsonEncode(asmrFavorites),
    'asmrRecent': jsonEncode(asmrRecent),
  };

  void expectSectionPrefs(dynamic store) {
    Object? read(String key) =>
        jsonDecode(store.preferences.getString(key) as String);
    expect(read('manga_shelf'), mangaFavorites);
    expect(read('manga_history'), mangaHistory);
    expect(read('manga_progress_v1'), mangaProgress);
    expect(read('anime_shelf'), animeFavorites);
    expect(read('anime_history'), animeHistory);
    expect(read('asmrFavorites'), asmrFavorites);
    expect(read('asmrRecent'), asmrRecent);
  }

  group('本地备份', () {
    test('四分区收藏/历史导出后恢复原样（顺序与字段）', () async {
      final store = await openStore(sectionPrefs());
      final item = drama('1', title: '短剧一');
      await store.toggleFavorite(item);
      await store.saveWatch(watching(item, episode: 3, position: 42));

      final backup = await store.exportBackup();
      final data = jsonDecode(backup) as Map<String, dynamic>;
      final sections = data['sections'] as Map<String, dynamic>;
      expect((sections['manga'] as Map)['favorites'], mangaFavorites);
      expect((sections['manga'] as Map)['history'], mangaHistory);
      expect((sections['manga'] as Map)['progress'], mangaProgress);
      expect((sections['anime'] as Map)['favorites'], animeFavorites);
      expect((sections['anime'] as Map)['history'], animeHistory);
      expect((sections['asmr'] as Map)['favorites'], asmrFavorites);
      expect((sections['asmr'] as Map)['history'], asmrRecent);
      final library = (data['libraries'] as Map)['default'] as Map;
      expect((library['favorites'] as List).single['id'], item.id);
      expect((library['history'] as List).single['episode'], 3);

      // 本机数据全改掉/清掉后恢复，必须全部回来。
      await store.toggleFavorite(item);
      await store.clearHistory();
      for (final key in sectionPrefs().keys) {
        await store.preferences.setString(key, '[]');
      }
      await store.preferences.remove('sectionSyncMeta');
      await store.importBackup(backup);

      expect(store.favorites.single.id, item.id);
      expect(store.watched(item.id)?.episode, 3);
      expect(store.watched(item.id)?.position, 42);
      expectSectionPrefs(store);

      // 恢复后再导出，分区部分与原备份一致（round-trip 稳定）。
      final again = jsonDecode(await store.exportBackup()) as Map;
      expect(again['sections'], sections);
    });

    test('旧备份没有 sections 时恢复不清空本机分区收藏', () async {
      final store = await openStore(sectionPrefs());
      final data = jsonDecode(await store.exportBackup()) as Map;
      data.remove('sections');
      await store.importBackup(jsonEncode(data));
      expectSectionPrefs(store);
    });

    test('sections 形状不对的备份被拒绝且本机数据不变', () async {
      final store = await openStore(sectionPrefs());
      final data = jsonDecode(await store.exportBackup()) as Map;
      (data['sections'] as Map)['asmr'] = {
        'favorites': [
          {'title': '没有 id'},
        ],
        'history': [],
      };
      await expectLater(
        store.importBackup(jsonEncode(data)),
        throwsFormatException,
      );
      expectSectionPrefs(store);
    });
  });

  group('WebDAV 同步', () {
    test('快照 encode/decode 后四分区原样，旧快照不带 sections', () async {
      final store = await openStore(sectionPrefs());
      final item = drama('1', title: '短剧一');
      await store.toggleFavorite(item);
      final snapshot = await store.exportSyncSnapshot();
      final decoded = SyncSnapshot.decode(snapshot.encode());
      expect(decoded.favorites.single.id, item.id);
      expect(
        decoded.sections!.listOf(
          sectionListSpecs.firstWhere((s) => s.metaKey == 'asmrFavorites'),
        ),
        asmrFavorites,
      );
      expect(decoded.sections!.mangaProgress, mangaProgress);

      // 旧版本云端文件：没有 sections 字段，解出来是 null（保留本机）。
      final legacy = jsonDecode(snapshot.encode()) as Map..remove('sections');
      expect(SyncSnapshot.decode(jsonEncode(legacy)).sections, isNull);
    });

    test('另一台设备拉取后分区收藏/历史全部回来', () async {
      final storeA = await openStore(sectionPrefs());
      final content = (await storeA.exportSyncSnapshot()).encode();

      final storeB = await openStore();
      final applied = await storeB.applySyncSnapshot(
        SyncSnapshot.decode(content),
        epoch: storeB.profileEpoch,
      );
      expect(applied, isTrue);
      expectSectionPrefs(storeB);

      // 再拉一份旧版本快照（无 sections），不能把刚拉回来的清掉。
      final legacy = jsonDecode(content) as Map..remove('sections');
      await storeB.applySyncSnapshot(
        SyncSnapshot.decode(jsonEncode(legacy)),
        epoch: storeB.profileEpoch,
      );
      expectSectionPrefs(storeB);
    });

    test('双向合并保顺序、删除不复活、重加胜出且收敛', () {
      SectionLibrary library(
        List<Map<String, dynamic>> favorites,
        Map<String, int> updatedAt, [
        Map<String, int> deletedAt = const {},
      ]) => SectionLibrary(
        lists: {'asmrFavorites': favorites},
        meta: {
          'asmrFavorites': SectionListMeta(
            updatedAt: updatedAt,
            deletedAt: deletedAt,
          ),
        },
      );
      Map<String, dynamic> work(int id) => {'id': id, 'title': '作品$id'};

      // 本机：新收藏 3 在最前；云端还停在 [2, 1]。
      final local = library(
        [work(3), work(2), work(1)],
        {'3': 3000, '2': 2000, '1': 1000},
      );
      final remote = library([work(2), work(1)], {'2': 2000, '1': 1000});
      final merged = mergeSectionLibraries(
        local,
        remote,
        now: DateTime.fromMillisecondsSinceEpoch(4000),
      );
      expect(merged.lists['asmrFavorites']!.map((row) => row['id']).toList(), [
        3,
        2,
        1,
      ]);
      // 与自己合并不变；对方拿合并结果再合并也收敛到同一份。
      expect(
        mergeSectionLibraries(merged, merged).canonicalJson,
        merged.canonicalJson,
      );
      expect(
        mergeSectionLibraries(remote, merged).canonicalJson,
        merged.canonicalJson,
      );

      // 本机删掉 2（墓碑 5000），云端还有 2：合并后不能复活。
      final deleted = library([work(3), work(1)], {'3': 3000, '1': 1000}, {
        '2': 5000,
      });
      final afterDelete = mergeSectionLibraries(
        deleted,
        merged,
        now: DateTime.fromMillisecondsSinceEpoch(6000),
      );
      expect(
        afterDelete.lists['asmrFavorites']!.map((row) => row['id']).toList(),
        [3, 1],
      );

      // 之后重新收藏 2（时间戳 7000 压过墓碑）：回来且在最前。
      final readded = library(
        [work(2), work(3), work(1)],
        {'2': 7000, '3': 3000, '1': 1000},
      );
      final afterReadd = mergeSectionLibraries(
        readded,
        afterDelete,
        now: DateTime.fromMillisecondsSinceEpoch(8000),
      );
      expect(
        afterReadd.lists['asmrFavorites']!.map((row) => row['id']).toList(),
        [2, 3, 1],
      );
    });

    test('导出时补记：删除成墓碑、重看顶到最前保顺序', () {
      final t0 = DateTime.fromMillisecondsSinceEpoch(100000);
      SectionLibrary at(List<int> ids) => SectionLibrary(
        lists: {
          'asmrHistory': [
            for (final id in ids) {'id': id, 'title': '作品$id'},
          ],
        },
      );

      final first = at([2, 1]).reconciled(now: t0);
      // 重看 1 顶到最前；与旧云端 [2, 1] 合并后顺序仍是 [1, 2]。
      final rewatched = SectionLibrary(
        lists: at([1, 2]).lists,
        meta: first.meta,
      ).reconciled(now: t0.add(const Duration(minutes: 1)));
      final merged = mergeSectionLibraries(rewatched, first, now: t0);
      expect(merged.lists['asmrHistory']!.map((row) => row['id']).toList(), [
        1,
        2,
      ]);

      // 删掉 2 后导出：墓碑挡住云端旧数据里的 2。
      final removed = SectionLibrary(
        lists: at([1]).lists,
        meta: rewatched.meta,
      ).reconciled(now: t0.add(const Duration(minutes: 2)));
      final afterRemove = mergeSectionLibraries(removed, merged, now: t0);
      expect(
        afterRemove.lists['asmrHistory']!.map((row) => row['id']).toList(),
        [1],
      );
    });

    test('sectionLibraryChanged 通知同步监听（触发自动同步）', () async {
      final store = await openStore();
      final events = <bool>[];
      store.addSyncListener(events.add);
      store.sectionLibraryChanged();
      expect(events, [true]);
    });

    test('漫画阅读进度按更新时间合并', () {
      const older = SectionLibrary(
        mangaProgress: {
          'm1': {'photoId': 'p1', 'chapter': 0, 'page': 1, 'updatedAt': 100},
          'm2': {'photoId': 'p2', 'chapter': 0, 'page': 2, 'updatedAt': 100},
        },
      );
      const newer = SectionLibrary(
        mangaProgress: {
          'm1': {'photoId': 'p9', 'chapter': 2, 'page': 5, 'updatedAt': 200},
        },
      );
      final merged = mergeSectionLibraries(older, newer);
      expect(merged.mangaProgress['m1']!['page'], 5);
      expect(merged.mangaProgress['m2']!['page'], 2);
    });
  });
}
