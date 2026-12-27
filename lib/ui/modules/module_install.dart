import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path_provider/path_provider.dart';

import '../../app_language.dart';
import '../../asmr_module.dart';
import '../../japaneseasmr_module.dart';
import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../source_modules.dart';
import '../../vpn/subscription_manager.dart';
import '../app_scope.dart';
import '../widgets/focus_ring.dart';

Future<String?> applyModuleInstall(
  AppRepository repository,
  LocalStore store,
  SourceModule module, {
  bool enable = true,
}) async {
  final id = await repository.installModule(module.token);
  if (enable && !module.installed) {
    await store.setSourceEnabled(id, true);
  }
  final site = SourceSite.byId(id);
  if (site.devices && !await repository.sourceDevices(id)) {
    try {
      if (!await repository.sourceDevices(id, register: true)) {
        throw AppFailure(tr('设备注册未完成'));
      }
    } catch (failure) {
      return tr('{0} 已安装，但{1}；下次打开应用时会再次注册', [module.name, failure]);
    }
  }
  if (site.account) {
    try {
      final account = await repository.sourceAccount(id);
      if (account.guest && !account.loggedIn) {
        final result = await repository.ensureGuestSourceAccount(id);
        if (!result.loggedIn) {
          throw AppFailure(tr('游客账号注册未完成'));
        }
      }
    } catch (failure) {
      return tr('{0} 已安装，但{1}；稍后可在模块页手动登录', [module.name, failure]);
    }
  }
  return null;
}

/// 逐个顺序安装一批条目（本地文件多选无上限时用）：单个失败不中断
/// 其余，[onProgress] 报告第几个/共几个，汇总成功数、失败明细与
/// 安装警告。[install] 返回警告文本或 null，抛错记为该条失败。
Future<({int succeeded, List<String> failures, List<String> warnings})>
installSequentially<T>(
  List<T> items, {
  required String Function(T item) nameOf,
  required Future<String?> Function(T item) install,
  bool Function()? canContinue,
  void Function(int index, int total, T item)? onProgress,
}) async {
  var succeeded = 0;
  final failures = <String>[];
  final warnings = <String>[];
  for (var i = 0; i < items.length; i++) {
    if (canContinue != null && !canContinue()) break;
    final item = items[i];
    onProgress?.call(i, items.length, item);
    try {
      final warning = await install(item);
      succeeded++;
      if (warning != null) warnings.add(warning);
    } catch (failure) {
      failures.add(tr('{0}：{1}', [nameOf(item), failure]));
    }
  }
  return (succeeded: succeeded, failures: failures, warnings: warnings);
}

Future<({int succeeded, int failed, String message})> installIndexedModules(
  AppRepository repository,
  LocalStore store,
  List<ModuleIndexEntry> entries, {
  bool enable = true,
  String? verb,
  bool Function()? canContinue,
}) async {
  final failures = <String>[];
  final notices = <String>[];
  var succeeded = 0;
  for (final entry in entries) {
    if (canContinue != null && !canContinue()) break;
    try {
      final warning = await applyModuleInstall(
        repository,
        store,
        await prepareIndexEntry(repository, entry),
        enable: enable,
      );
      succeeded++;
      if (warning != null) notices.add(warning);
    } catch (failure) {
      failures.add(tr('{0}：{1}', [entry.name, failure]));
    }
  }
  final message = succeeded == 0 && failures.isNotEmpty
      ? tr('站源{0}失败：{1}', [verb ?? tr('安装'), failures.join(tr('；'))])
      : [
          tr('已{0} {1} 个站源', [verb ?? tr('安装'), succeeded]),
          if (failures.isNotEmpty)
            tr('{0} 个失败：{1}', [failures.length, failures.join(tr('；'))]),
          ...notices,
        ].join(tr('，'));
  return (succeeded: succeeded, failed: failures.length, message: message);
}

Future<void> offerRestoredModules(
  BuildContext context,
  LocalStore store,
) async {
  final wanted = store.takeRestoredModules();
  if (wanted.isEmpty || !store.profile.admin || store.locked) return;
  final epoch = store.profileEpoch;
  final repository = AppScope.of(context).repository;
  final messenger = ScaffoldMessenger.of(context);
  final List<ModuleIndexEntry> entries;
  final List<String> unknown;
  try {
    final installed = {
      for (final module in await repository.modules()) module.id,
    };
    final latest = <String, ModuleIndexEntry>{};
    for (final entry in (await repository.moduleIndex()).entries) {
      final current = latest[entry.id];
      if (current == null ||
          isNewerModuleVersion(entry.version, current.version)) {
        latest[entry.id] = entry;
      }
    }
    final missing = [
      for (final id in wanted)
        if (!installed.contains(id)) id,
    ];
    entries = [for (final id in missing) ?latest[id]];
    unknown = [
      for (final id in missing)
        if (!latest.containsKey(id)) id,
    ];
  } catch (failure) {
    messenger.showSnackBar(
      SnackBar(content: Text(tr('无法读取模块仓库，备份里的模块未安装：{0}', [failure]))),
    );
    return;
  }
  if (entries.isEmpty ||
      !context.mounted ||
      !store.profile.admin ||
      store.locked ||
      store.profileEpoch != epoch) {
    return;
  }
  final chosen = await showDialog<List<ModuleIndexEntry>>(
    context: context,
    builder: (_) => BatchInstallDialog(
      entries: entries,
      title: tr('安装备份里的模块？'),
      message: [
        tr('备份里有 {0} 个模块本机还没有安装，安装后按备份里的站源开关启用。', [entries.length]),
        if (unknown.isNotEmpty) tr('另有 {0} 个模块不在仓库里，需要手动安装。', [unknown.length]),
      ].join(''),
    ),
  );
  if (chosen == null ||
      chosen.isEmpty ||
      !context.mounted ||
      !store.profile.admin ||
      store.locked ||
      store.profileEpoch != epoch) {
    return;
  }
  messenger.showSnackBar(
    SnackBar(content: Text(tr('正在安装 {0} 个模块', [chosen.length]))),
  );
  final result = await installIndexedModules(
    repository,
    store,
    chosen,
    enable: false,
    canContinue: () =>
        store.profile.admin && !store.locked && store.profileEpoch == epoch,
  );
  if (context.mounted && store.profileEpoch == epoch) {
    messenger.showSnackBar(SnackBar(content: Text(result.message)));
  }
}

class BatchInstallDialog extends StatefulWidget {
  const BatchInstallDialog({
    super.key,
    required this.entries,
    required this.title,
    required this.message,
  });
  final List<ModuleIndexEntry> entries;
  final String title;
  final String message;

  @override
  State<BatchInstallDialog> createState() => _BatchInstallDialogState();
}

class _BatchInstallDialogState extends State<BatchInstallDialog> {
  // 默认全选，取消勾选的就是不安装的。
  late final _selected = {for (final entry in widget.entries) entry.id};

  List<ModuleIndexEntry> get _chosen => [
    for (final entry in widget.entries)
      if (_selected.contains(entry.id)) entry,
  ];

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final entries = widget.entries;
    final adult = _chosen.where((entry) => entry.adult).length;
    return AlertDialog(
      title: Text(widget.title),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8,
          children: [
            Text(widget.message),
            Text(tr('勾选的会逐个安装，取消勾选的不安装。')),
            Row(
              spacing: 8,
              children: [
                Text(tr('已选 {0}/{1}', [_selected.length, entries.length])),
                const Spacer(),
                TextButton(
                  onPressed: () => setState(
                    () => _selected.addAll(entries.map((e) => e.id)),
                  ),
                  child: Text(tr('全选')),
                ),
                TextButton(
                  onPressed: () => setState(_selected.clear),
                  child: Text(tr('全不选')),
                ),
              ],
            ),
            for (final entry in entries)
              Row(
                spacing: 4,
                children: [
                  Checkbox(
                    value: _selected.contains(entry.id),
                    visualDensity: VisualDensity.compact,
                    onChanged: (value) => setState(() {
                      if (value == true) {
                        _selected.add(entry.id);
                      } else {
                        _selected.remove(entry.id);
                      }
                    }),
                  ),
                  Expanded(
                    child: Text(
                      '${entry.name} · ${entry.version}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: _selected.contains(entry.id)
                            ? null
                            : colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                  if (entry.adult)
                    Text(tr('限制级'), style: TextStyle(color: colors.error)),
                ],
              ),
            if (adult > 0)
              Text(
                tr('包含 {0} 个限制级站源。', [adult]),
                style: TextStyle(color: colors.error),
              ),
            Text(tr('安装失败的会跳过，完成后提示结果。')),
          ],
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context),
            child: Text(tr('取消')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton(
            onPressed: _selected.isEmpty
                ? null
                : () => Navigator.pop(context, _chosen),
            child: Text(
              _selected.length == entries.length
                  ? tr('全部安装')
                  : tr('安装所选 {0} 个', [_selected.length]),
            ),
          ),
        ),
      ],
    );
  }
}

/// 原仓库条目走原生索引下载；带仓库的条目（Mnyyds / 内置红果上游）
/// 实时拉仓库 main 分支的 manifest.json + main.js 打包后走本地文件
/// 安装，装的永远是最新版。
Future<SourceModule> prepareIndexEntry(
  AppRepository repository,
  ModuleIndexEntry entry,
) async {
  // 自定义订阅条目带直链 zip / manifest.json 地址时优先直下，
  // 不再误走原仓库索引。
  if (entry.downloadUrl.isNotEmpty) {
    if (entry.downloadUrl.endsWith('manifest.json')) {
      final base = entry.downloadUrl.substring(
        0,
        entry.downloadUrl.length - 'manifest.json'.length,
      );
      return _prepareManifestPair(
        repository,
        entry,
        await _get(entry.downloadUrl),
        await _get('${base}main.js'),
      );
    }
    return repository.prepareModule(url: entry.downloadUrl);
  }
  if (entry.repo.isEmpty) {
    return repository.prepareModule(indexed: entry.id, bundled: entry.bundled);
  }
  // 订阅 format1：repo 的 tag（无 tag 用 main）下 path 子目录
  // 里的 manifest.json + main.js，带 sha256 时逐个校验。
  final ref = entry.tag.isEmpty ? 'main' : entry.tag;
  final manifest = await _fetchRepoFile(
    entry.repo,
    'manifest.json',
    ref: ref,
    path: entry.path,
  );
  final code = await _fetchRepoFile(
    entry.repo,
    'main.js',
    ref: ref,
    path: entry.path,
  );
  return _prepareManifestPair(repository, entry, manifest, code);
}

Future<SourceModule> _prepareManifestPair(
  AppRepository repository,
  ModuleIndexEntry entry,
  List<int> manifest,
  List<int> code,
) async {
  for (final (name, bytes) in [
    ('manifest.json', manifest),
    ('main.js', code),
  ]) {
    final expected = entry.checksums[name]?.trim().toLowerCase() ?? '';
    if (expected.isNotEmpty && sha256.convert(bytes).toString() != expected) {
      throw Exception(tr('{0} 的 {1} 校验不通过，未安装', [entry.name, name]));
    }
  }
  final dir = await getTemporaryDirectory();
  final file = File('${dir.path}/repo-${entry.id}-${entry.version}.zip');
  await file.writeAsBytes(
    _storedZip([('manifest.json', manifest), ('main.js', code)]),
  );
  return repository.prepareModule(file: file.path);
}

/// 内置模块上游：实时拉 main 分支 manifest，供内置区右上角刷新
/// 比版本、拉最新版更新内置模块。只有红果 Triner/hg_module 是
/// 内置模块；漫画、动漫不是模块，是内置的漫画/动漫分区源
/// （见下方分区检查），不再内置 mh18 / Hanime1 仓库模块。
Future<ModuleIndexEntry> fetchBundledEntry(String repo, String owner) async {
  final raw = await _fetchRepoFile(repo, 'manifest.json');
  final json = jsonDecode(utf8.decode(raw)) as Map<String, dynamic>;
  final id = json['id'] as String? ?? '';
  final name = json['name'] as String? ?? '';
  if (id.isEmpty || name.isEmpty) {
    throw Exception('上游内置模块清单无效');
  }
  return ModuleIndexEntry(
    id: id,
    name: name,
    version: json['version'] as String? ?? '',
    description: json['description'] as String? ?? '',
    repo: repo,
    owner: owner,
    adult: json['adult'] == true,
    bundled: true,
  );
}

Future<List<ModuleIndexEntry>> fetchBundledEntries() async {
  final results = await Future.wait([
    fetchBundledEntry('Triner/hg_module', 'Triner'),
  ]);
  return results;
}

/// 漫画分区（内置分区，非模块）：源禁漫天堂 JM 接口，
/// 分区/解析参考 Breeze。当前参考版本随 APP 内置，
/// 右上角刷新时查上游 Breeze 最新 Release 比版本，
/// 有新版提示手动更新（分区随 APP 更新，不装模块）。
const mangaSectionVersion = '3.1.4';
const mangaSectionSource = '禁漫天堂 JM';

Future<String> fetchMangaSectionLatestVersion() =>
    _fetchLatestReleaseVersion('breeze-project-org/Breeze');

/// 动漫分区（内置分区，非模块）：源 hanime123.one 直连，
/// 界面与解析参考 Han1meViewer。当前参考版本随 APP 内置，
/// 右上角刷新时查上游 Han1meViewer 最新 Release 比版本，
/// 有新版提示手动更新（分区随 APP 更新，不装模块）。
const animeSectionVersion = '1.7.0';
const animeSectionSource = 'hanime123.one';

/// ASMR 分区（内置分区）：源 asmr.one 及镜像站轮换，默认未安装，
/// 去模块「内置」安装后才出现在分区切换里（且需限制级开）；
/// 卸载后分区消失，但下载的模块文件保留，重装不用重下。
/// 域名/路径/UA 来自 ASMR 模块配置（内置
/// bundled-modules/asmr/main.js，检查更新可下载新版替换，
/// 见 lib/asmr_module.dart）；下面版本号只是配置未加载前的
/// 显示兜底，实际显示用已装模块版本（下载版优先）。
const asmrSectionVersion = '1.0.0';
const asmrSectionSource = 'asmr.one';

/// ASMR 模块更新仓库：main 分支根目录 manifest.json + main.js。
const asmrModuleRepo = 'Mnyyds/asmr';

Future<String> fetchAnimeSectionLatestVersion() =>
    _fetchLatestReleaseVersion('anglesgirl/Han1meViewer');

Future<String> _fetchLatestReleaseVersion(String repo) async {
  // 不走 api.github.com：未登录 API 每 IP 每小时 60 次，共享出口
  // （代理节点/运营商 NAT）极易 403 限流，检查更新必失败。
  // 改请求 github.com 的 releases/latest，它 302 跳到最新 tag 页，
  // 从 Location 解析版本，无 API 限流。
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..findProxy = VpnController.instance.findProxyForUtility;
  try {
    final request = await client.getUrl(
      Uri.parse('https://github.com/$repo/releases/latest'),
    );
    request.followRedirects = false;
    request.headers.set(HttpHeaders.userAgentHeader, 'guoapp');
    final response = await request.close().timeout(const Duration(seconds: 15));
    await response.drain<void>();
    final location = response.headers.value(HttpHeaders.locationHeader) ?? '';
    final match = RegExp(r'(\d+\.\d+\.\d+)').firstMatch(location);
    if (match == null) {
      throw Exception('上游分区版本无效 HTTP ${response.statusCode}');
    }
    return match.group(1)!;
  } finally {
    client.close(force: true);
  }
}

/// ASMR 模块检查更新：拉更新仓库 main 分支 manifest.json
/// （raw.githubusercontent.com 优先，失败自动换 jsdelivr 等
/// 镜像，见 _fetchRepoFile），返回仓库最新版本号。
/// 仓库不存在/拉取失败/清单无效时抛错，调用方回退源站可达检查，
/// 不报错刷屏。
Future<String> fetchAsmrModuleLatestVersion() async {
  final raw = await _fetchRepoFile(asmrModuleRepo, 'manifest.json');
  final json = jsonDecode(utf8.decode(raw)) as Map<String, dynamic>;
  final version = json['version'] as String? ?? '';
  if (version.trim().isEmpty) {
    throw Exception('ASMR 模块清单无效');
  }
  return version.trim();
}

/// 真下载 ASMR 模块新版：拉 manifest.json + main.js，校验
/// main.js 配置块可解析且版本与 manifest 一致后，才存进文档
/// 目录 asmr-module/ 替换旧文件并清配置缓存（下次进分区即用
/// 新域名/路径，不用重启）。校验不过抛错且不落盘，旧模块
/// 保持可用。返回更新后的版本号。
Future<String> downloadAsmrModuleUpdate() async {
  final manifestBytes = await _fetchRepoFile(asmrModuleRepo, 'manifest.json');
  final mainJsBytes = await _fetchRepoFile(asmrModuleRepo, 'main.js');
  final manifest =
      jsonDecode(utf8.decode(manifestBytes)) as Map<String, dynamic>;
  final manifestVersion = (manifest['version'] as String? ?? '').trim();
  final parsed = AsmrModuleConfig.tryParse(utf8.decode(mainJsBytes));
  if (parsed == null) {
    throw Exception('下载的 ASMR 模块配置无效，未更新');
  }
  if (manifestVersion.isNotEmpty && parsed.version != manifestVersion) {
    throw Exception(
      'ASMR 模块版本不一致（清单 $manifestVersion / 配置 ${parsed.version}），未更新',
    );
  }
  final config = await AsmrModuleConfig.installDownloaded(
    manifestBytes: manifestBytes,
    mainJsBytes: mainJsBytes,
  );
  return config.version;
}

/// ASMR 源站可达检查（更新仓库拉不到时的回退提示）：
/// 按当前模块配置的镜像域名+列表路径逐个探，可达即视为
/// 已是最新版。
/// JapaneseASMR 模块：只导入 ASMR 分区做第二源，不进其他分区，
/// 在线仓库/模块列表不显示，只在 ASMR 内置卡检查更新。
const japaneseAsmrSectionVersion = '1.0.0';
const japaneseAsmrSectionSource = 'japaneseasmr.com';
const japaneseAsmrModuleRepo = 'Mnyyds/japaneseasmr';

Future<String> fetchJapaneseAsmrModuleLatestVersion() async {
  final raw = await _fetchRepoFile(japaneseAsmrModuleRepo, 'manifest.json');
  final json = jsonDecode(utf8.decode(raw)) as Map<String, dynamic>;
  final version = json['version'] as String? ?? '';
  if (version.trim().isEmpty) throw Exception('JapaneseASMR 模块清单无效');
  return version.trim();
}

Future<String> downloadJapaneseAsmrModuleUpdate() async {
  final manifestBytes = await _fetchRepoFile(
    japaneseAsmrModuleRepo,
    'manifest.json',
  );
  final mainJsBytes = await _fetchRepoFile(japaneseAsmrModuleRepo, 'main.js');
  final manifest =
      jsonDecode(utf8.decode(manifestBytes)) as Map<String, dynamic>;
  final manifestVersion = (manifest['version'] as String? ?? '').trim();
  final parsed = JapaneseAsmrModuleConfig.tryParse(utf8.decode(mainJsBytes));
  if (parsed == null) {
    throw Exception('下载的 JapaneseASMR 模块配置无效，未更新');
  }
  if (manifestVersion.isNotEmpty && parsed.version != manifestVersion) {
    throw Exception(
      'JapaneseASMR 模块版本不一致（清单 $manifestVersion / 配置 ${parsed.version}），未更新',
    );
  }
  final config = await JapaneseAsmrModuleConfig.installDownloaded(
    manifestBytes: manifestBytes,
    mainJsBytes: mainJsBytes,
  );
  return config.version;
}

/// JA 核心模块确保安装：ASMR 分区数据/封面经核心
/// catalog/detail/cover 调本模块 host.fetch 指纹连接
/// （与用户 japanese-asmr 模块同一条路，Dart 直连真机
/// 封面/列表走不通）。内置 asset 打包 zip 走本地文件
/// 安装；已装同版跳过，版本不同覆盖更新。不启用为
/// 短剧站源（只供 ASMR 分区调用）。
Future<void>? _jaCoreEnsuring;
Future<void> ensureJapaneseAsmrCoreModule(
  AppRepository repository,
  LocalStore store,
) {
  return _jaCoreEnsuring ??= () async {
    try {
      final manifestBytes = (await rootBundle.load(
        'bundled-modules/japaneseasmr/manifest.json',
      )).buffer.asUint8List();
      final mainJsBytes = (await rootBundle.load(
        'bundled-modules/japaneseasmr/main.js',
      )).buffer.asUint8List();
      final version =
          (jsonDecode(utf8.decode(manifestBytes))
                  as Map<String, dynamic>)['version']
              as String? ??
          '';
      final installed = (await repository.modules()).where(
        (m) => m.id == 'japaneseasmr' && m.installed,
      );
      if (installed.isNotEmpty && installed.first.version == version) return;
      final dir = await getTemporaryDirectory();
      final file = File('${dir.path}/japaneseasmr-$version.zip');
      await file.writeAsBytes(
        _storedZip([
          ('manifest.json', manifestBytes),
          ('main.js', mainJsBytes),
        ]),
      );
      final prepared = await repository.prepareModule(file: file.path);
      await repository.installModule(prepared.token);
      await store.setSourceEnabled('japaneseasmr', false);
    } catch (_) {
      _jaCoreEnsuring = null;
      rethrow;
    }
  }();
}

Future<bool> checkAsmrSectionReachable() async {
  final config = await AsmrModuleConfig.current();
  for (final host in config.hosts) {
    try {
      await _get('https://$host${config.worksPath('create_date', 1, 1)}');
      return true;
    } catch (_) {}
  }
  return false;
}

/// 实时列 Mnyyds 的公开仓库（除 guoapp 本身），逐个读 manifest.json；
/// 没有 manifest 的仓库自动跳过，新建模块仓库刷新后自动出现。
Future<List<ModuleIndexEntry>> fetchMnyydsModuleIndex() async {
  var names = _mnyydsKnownRepos;
  try {
    final raw = await _get(
      'https://api.github.com/users/Mnyyds/repos?per_page=100',
    );
    final repos = jsonDecode(utf8.decode(raw)) as List;
    final live = [
      for (final row in repos)
        if (row is Map &&
            row['name'] is String &&
            row['name'] != 'guoapp' &&
            // ASMR 两源模块只进 ASMR 分区，不进在线仓库/其他分区。
            row['name'] != 'asmr' &&
            row['name'] != 'japaneseasmr')
          row['name'] as String,
    ];
    if (live.isNotEmpty) names = live;
  } catch (_) {
    // GitHub API 限流时用已知仓库名单，manifest 仍实时拉最新版。
  }
  final entries = await Future.wait([
    for (final name in names) _mnyydsEntry(name),
  ]);
  return [for (final entry in entries) ?entry]
    ..sort((a, b) => a.name.compareTo(b.name));
}

Future<ModuleIndexEntry?> _mnyydsEntry(String repo) async {
  try {
    final raw = await _fetchRepoFile('Mnyyds/$repo', 'manifest.json');
    final json = jsonDecode(utf8.decode(raw)) as Map<String, dynamic>;
    final id = json['id'] as String? ?? '';
    final name = json['name'] as String? ?? '';
    if (id.isEmpty || name.isEmpty) return null;
    return ModuleIndexEntry(
      id: id,
      name: name,
      version: json['version'] as String? ?? '',
      description: json['description'] as String? ?? '',
      repo: 'Mnyyds/$repo',
      owner: 'Mnyyds',
      adult: json['adult'] == true,
    );
  } catch (_) {
    // 仓库根目录只有 zip、没有 manifest/main.js 时，列 zip 直接装。
    try {
      final raw = await _get(
        'https://data.jsdelivr.com/v1/packages/gh/Mnyyds/$repo@main',
      );
      final json = jsonDecode(utf8.decode(raw)) as Map<String, dynamic>;
      final zips = [
        for (final row in json['files'] as List? ?? const [])
          if (row is Map &&
              row['name'] is String &&
              (row['name'] as String).endsWith('.zip'))
            row['name'] as String,
      ]..sort();
      if (zips.isEmpty) return null;
      final zip = zips.last;
      final match = RegExp(r'^(.*)-(\d+\.\d+\.\d+)\.zip$').firstMatch(zip);
      return ModuleIndexEntry(
        id: match?.group(1) ?? repo,
        name: match?.group(1) ?? repo,
        version: match?.group(2) ?? '',
        repo: 'Mnyyds/$repo',
        owner: 'Mnyyds',
        adult: true,
        downloadUrl:
            'https://cdn.jsdelivr.net/gh/Mnyyds/$repo@main/${Uri.encodeComponent(zip)}',
      );
    } catch (_) {
      return null;
    }
  }
}

Future<List<int>> _fetchRepoFile(
  String repo,
  String name, {
  String ref = 'main',
  String path = '',
}) async {
  Object? last;
  // 带时间戳绕 CDN 缓存，仓库刚更新也能拉到最新 manifest/main.js。
  final bust = DateTime.now().millisecondsSinceEpoch;
  final dir = path.trim().replaceAll(RegExp(r'^/+|/+$'), '');
  final file = dir.isEmpty ? name : '$dir/$name';
  for (final address in [
    'https://raw.githubusercontent.com/$repo/$ref/$file?v=$bust',
    'https://cdn.jsdelivr.net/gh/$repo@$ref/$file?v=$bust',
    'https://fastly.jsdelivr.net/gh/$repo@$ref/$file?v=$bust',
    'https://gh-proxy.org/https://raw.githubusercontent.com/$repo/$ref/$file',
  ]) {
    try {
      return await _get(address);
    } catch (failure) {
      last = failure;
    }
  }
  throw last ?? Exception('下载 $name 失败');
}

Future<List<int>> _get(String address) async {
  // 模块包下载（GitHub 等）：代理运行中走本地代理，未运行恢复环境默认。
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..findProxy = VpnController.instance.findProxyForUtility;
  try {
    final request = await client.getUrl(Uri.parse(address));
    request.headers.set(HttpHeaders.userAgentHeader, 'guoapp');
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    final response = await request.close().timeout(const Duration(seconds: 15));
    if (response.statusCode != 200) {
      throw Exception('HTTP ${response.statusCode}');
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      bytes.add(chunk);
      if (bytes.length > 8 << 20) throw Exception('文件过大');
    }
    return bytes.takeBytes();
  } finally {
    client.close(force: true);
  }
}

/// 最小 stored（不压缩）zip，够原生 archive/zip 读取 manifest+main.js。
List<int> _storedZip(List<(String, List<int>)> files) {
  final out = BytesBuilder(copy: false);
  final central = BytesBuilder(copy: false);
  void u16(BytesBuilder b, int v) => b.add([v & 0xff, (v >> 8) & 0xff]);
  void u32(BytesBuilder b, int v) =>
      b.add([v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff]);
  for (final (name, data) in files) {
    final nameBytes = utf8.encode(name);
    final crc = _crc32(data);
    final offset = out.length;
    u32(out, 0x04034b50);
    u16(out, 20);
    u16(out, 0x800); // UTF-8 文件名
    u16(out, 0); // stored
    u16(out, 0);
    u16(out, 0x21); // 1980-01-01
    u32(out, crc);
    u32(out, data.length);
    u32(out, data.length);
    u16(out, nameBytes.length);
    u16(out, 0);
    out.add(nameBytes);
    out.add(data);
    u32(central, 0x02014b50);
    u16(central, 20);
    u16(central, 20);
    u16(central, 0x800);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0x21);
    u32(central, crc);
    u32(central, data.length);
    u32(central, data.length);
    u16(central, nameBytes.length);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0);
    u32(central, 0);
    u32(central, offset);
    central.add(nameBytes);
  }
  final centralBytes = central.takeBytes();
  final centralOffset = out.length;
  out.add(centralBytes);
  u32(out, 0x06054b50);
  u16(out, 0);
  u16(out, 0);
  u16(out, files.length);
  u16(out, files.length);
  u32(out, centralBytes.length);
  u32(out, centralOffset);
  u16(out, 0);
  return out.takeBytes();
}

int _crc32(List<int> data) {
  var crc = 0xffffffff;
  for (final byte in data) {
    crc ^= byte;
    for (var i = 0; i < 8; i++) {
      crc = (crc >> 1) ^ (0xedb88320 & -(crc & 1));
    }
  }
  return crc ^ 0xffffffff;
}

/// 自定义订阅：输入链接拉模块列表。兼容格式：
/// - format1 索引 {"format":1,"modules":[{id,name,version,repo,tag,path,sha256,adult}]}
///   （如 RongleXie/guoapp-modules-index 的 index.json，安装时按
///   repo@tag/path 拉 manifest.json + main.js 并校验 sha256）；
/// - JSON 数组 / {"modules"|"entries"|"data":[...]}，条目可带
///   downloadUrl（.zip 直链或 manifest.json 地址）或 repo+tag+path；
/// - 单个 manifest.json 地址；
/// - GitHub 仓库地址（owner/repo）或用户地址（列其全部模块仓库）；
/// - 纯文本每行一个 .zip / manifest.json / GitHub 仓库链接。
/// 返回订阅名与条目（条目已打上 subscription 标记，删订阅时清）。
Future<({String name, List<ModuleIndexEntry> entries})> fetchCustomSubscription(
  String rawUrl,
) async {
  var url = rawUrl.trim();
  if (url.isEmpty) throw Exception(tr('订阅链接为空'));
  if (!url.contains('://')) url = 'https://$url';
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) {
    throw Exception(tr('订阅链接无效：{0}', [rawUrl]));
  }
  List<ModuleIndexEntry> mark(List<ModuleIndexEntry> entries) => [
    for (final e in entries) e.copyWith(subscription: url),
  ];

  // GitHub 仓库 / 用户地址。
  if (uri.host == 'github.com' || uri.host == 'www.github.com') {
    final parts = uri.pathSegments.where((p) => p.isNotEmpty).toList();
    if (parts.length == 1) {
      final owner = parts.single;
      final raw = await _get(
        'https://api.github.com/users/$owner/repos?per_page=100',
      );
      final repos = jsonDecode(utf8.decode(raw)) as List;
      final names = [
        for (final row in repos)
          if (row is Map && row['name'] is String) row['name'] as String,
      ];
      final entries = await Future.wait([
        for (final name in names) _githubRepoEntry('$owner/$name'),
      ]);
      final found = [for (final e in entries) ?e];
      if (found.isEmpty) {
        throw Exception(tr('这个 GitHub 用户下没找到模块仓库'));
      }
      return (name: owner, entries: mark(found));
    }
    if (parts.length >= 2) {
      final repo =
          '${parts[0]}/${parts[1].replaceFirst(RegExp(r'\.git$'), '')}';
      final entry = await _githubRepoEntry(repo);
      if (entry == null) {
        throw Exception(tr('这个仓库里没找到 manifest.json 或模块 zip'));
      }
      return (name: repo, entries: mark([entry]));
    }
  }

  final text = utf8.decode(await _get(url), allowMalformed: true).trim();
  // JSON 索引（format1 等）。
  try {
    final decoded = jsonDecode(text);
    final rows = switch (decoded) {
      List list => list,
      Map map =>
        (map['modules'] ?? map['entries'] ?? map['data'] ?? map['list'])
            as List?,
      _ => null,
    };
    if (rows != null) {
      final entries = [
        for (final row in rows)
          if (row is Map)
            ?_subscriptionEntry(Map<String, dynamic>.from(row), uri),
      ];
      if (entries.isEmpty) throw Exception(tr('订阅里没有可用模块'));
      final name = decoded is Map
          ? '${decoded['name'] ?? decoded['title'] ?? ''}'.trim()
          : '';
      return (
        name: name.isEmpty ? _subscriptionName(uri) : name,
        entries: mark(entries),
      );
    }
    if (decoded is Map && decoded['id'] != null && decoded['name'] != null) {
      // 单个 manifest：下载地址就是本链接（同目录 main.js 配对）。
      final entry = _subscriptionEntry(
        Map<String, dynamic>.from(decoded),
        uri,
        selfManifest: url,
      );
      if (entry != null) {
        return (name: entry.name, entries: mark([entry]));
      }
    }
  } on FormatException {
    // 不是 JSON，走纯文本逐行解析。
  }
  // 纯文本：每行一个链接。
  final entries = <ModuleIndexEntry>[];
  for (final line in text.split(RegExp(r'\r?\n'))) {
    final link = line.trim();
    if (link.isEmpty || link.startsWith('#')) continue;
    final match = RegExp(r'https?://\S+').firstMatch(link);
    if (match == null) continue;
    final address = match.group(0)!;
    final entry = _linkEntry(address);
    if (entry != null) entries.add(entry);
  }
  if (entries.isEmpty) {
    throw Exception(
      tr('没解析出模块。订阅需是 format1 索引（modules 数组）、模块列表 JSON、manifest.json 或 zip 直链'),
    );
  }
  return (name: _subscriptionName(uri), entries: mark(entries));
}

String _subscriptionName(Uri uri) {
  final parts = uri.pathSegments.where((p) => p.isNotEmpty).toList();
  // raw.githubusercontent.com/owner/repo/branch/index.json → owner/repo
  if (uri.host == 'raw.githubusercontent.com' && parts.length >= 2) {
    return '${parts[0]}/${parts[1]}';
  }
  return parts.isEmpty ? uri.host : '${uri.host}/${parts.last}';
}

ModuleIndexEntry? _subscriptionEntry(
  Map<String, dynamic> json,
  Uri base, {
  String selfManifest = '',
}) {
  String str(String key) => '${json[key] ?? ''}'.trim();
  var download = str('downloadUrl');
  if (download.isEmpty) download = str('download_url');
  if (download.isEmpty) download = str('zip');
  if (download.isEmpty) download = str('manifest');
  if (download.isEmpty) download = str('manifestUrl');
  if (download.isEmpty && str('url').isNotEmpty) download = str('url');
  if (download.isNotEmpty && !download.contains('://')) {
    download = base.resolve(download).toString();
  }
  if (download.isEmpty) download = selfManifest;
  final repo = str('repo');
  var id = str('id');
  var name = str('name');
  if (name.isEmpty) name = str('title');
  if (id.isEmpty && download.isNotEmpty) {
    id = _linkEntry(download)?.id ?? '';
  }
  if (name.isEmpty) name = id;
  if (id.isEmpty || name.isEmpty) return null;
  if (download.isEmpty && repo.isEmpty) return null;
  return ModuleIndexEntry(
    id: id,
    name: name,
    version: str('version'),
    description: str('description').isEmpty ? str('desc') : str('description'),
    repo: repo,
    owner: repo.contains('/') ? repo.split('/').first : str('owner'),
    downloadUrl: download,
    adult: json['adult'] == true,
    tag: str('tag'),
    path: str('path'),
    checksums: (json['sha256'] as Map? ?? const {}).map(
      (k, v) => MapEntry('$k', '$v'),
    ),
  );
}

ModuleIndexEntry? _linkEntry(String address) {
  final uri = Uri.tryParse(address);
  if (uri == null) return null;
  final file = uri.pathSegments.isEmpty ? '' : uri.pathSegments.last;
  if (file.endsWith('.zip')) {
    final stem = file.substring(0, file.length - 4);
    final match = RegExp(r'^(.*)-(\d+\.\d+\.\d+.*)$').firstMatch(stem);
    return ModuleIndexEntry(
      id: match?.group(1) ?? stem,
      name: match?.group(1) ?? stem,
      version: match?.group(2) ?? '',
      downloadUrl: address,
      adult: true,
    );
  }
  if (file == 'manifest.json') {
    final parts = uri.pathSegments.where((p) => p.isNotEmpty).toList();
    final id = parts.length >= 2 ? parts[parts.length - 2] : 'module';
    return ModuleIndexEntry(
      id: id,
      name: id,
      version: '',
      downloadUrl: address,
      adult: true,
    );
  }
  return null;
}

/// GitHub 仓库条目：根目录 manifest.json 优先，没有则列 zip 直装。
Future<ModuleIndexEntry?> _githubRepoEntry(String repo) async {
  final owner = repo.split('/').first;
  try {
    final raw = await _fetchRepoFile(repo, 'manifest.json');
    final json = jsonDecode(utf8.decode(raw)) as Map<String, dynamic>;
    final id = json['id'] as String? ?? '';
    final name = json['name'] as String? ?? '';
    if (id.isEmpty || name.isEmpty) return null;
    return ModuleIndexEntry(
      id: id,
      name: name,
      version: json['version'] as String? ?? '',
      description: json['description'] as String? ?? '',
      repo: repo,
      owner: owner,
      adult: json['adult'] == true,
    );
  } catch (_) {
    try {
      final raw = await _get(
        'https://data.jsdelivr.com/v1/packages/gh/$repo@main',
      );
      final json = jsonDecode(utf8.decode(raw)) as Map<String, dynamic>;
      final zips = [
        for (final row in json['files'] as List? ?? const [])
          if (row is Map &&
              row['name'] is String &&
              (row['name'] as String).endsWith('.zip'))
            row['name'] as String,
      ]..sort();
      if (zips.isEmpty) return null;
      final zip = zips.last;
      final match = RegExp(r'^(.*)-(\d+\.\d+\.\d+)\.zip$').firstMatch(zip);
      return ModuleIndexEntry(
        id: match?.group(1) ?? repo.split('/').last,
        name: match?.group(1) ?? repo.split('/').last,
        version: match?.group(2) ?? '',
        repo: repo,
        owner: owner,
        adult: true,
        downloadUrl:
            'https://cdn.jsdelivr.net/gh/$repo@main/${Uri.encodeComponent(zip)}',
      );
    } catch (_) {
      return null;
    }
  }
}

const _mnyydsKnownRepos = [
  'ai2048',
  'aigo',
  'airugutv',
  'chaoliuav',
  'chengguo',
  'hanime1',
  'hongguo',
  'hongguonew2',
  'hsck123',
  'huadu',
  'jable',
  'lvguo-duanju',
  'mh18',
  'missav',
  'youzi',
  'zh-asmr-merged',
];
