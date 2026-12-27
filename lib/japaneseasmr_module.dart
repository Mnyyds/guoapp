import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:path_provider/path_provider.dart';

/// JapaneseASMR 模块配置：与 ASMR 模块同机制（main.js 顶部配置块
/// 是唯一数据源，Dart 只解析 JSON 不执行 JS），但只导入 ASMR
/// 分区做第二个源，不进短剧/漫画/动漫，在线仓库/模块列表不显示，
/// 只在 ASMR 内置卡检查更新与分区内源切换出现。
///
/// 加载优先级：文档目录 japaneseasmr-module/main.js（检查更新
/// 下载版）> 内置 asset bundled-modules/japaneseasmr/main.js >
/// 内置默认配置。任一层失败自动落下一层，不抛错。
class JapaneseAsmrModuleConfig {
  const JapaneseAsmrModuleConfig({
    required this.version,
    required this.host,
    required this.hosts,
    required this.referer,
    required this.userAgent,
    required this.listPaths,
    required this.searchPathTemplate,
    required this.detailPathTemplate,
    required this.source,
  });

  final String version;
  final String host;

  /// 镜像域名（不带 scheme），按顺序轮换：主域名 + www。
  /// 源站无官方独立镜像站，仿冒克隆站不进名单。
  final List<String> hosts;
  final String referer;
  final String userAgent;

  /// 六个网站分区（全部/最新/NSFW/SFW/Extreme/Requested）各自的列表路径模板。
  final Map<String, String> listPaths;
  final String searchPathTemplate;
  final String detailPathTemplate;

  /// downloaded / bundled / default。
  final String source;

  static const downloadedDirName = 'japaneseasmr-module';
  static const bundledAsset = 'bundled-modules/japaneseasmr/main.js';
  static const _startMarker = '__ASMR_CONFIG_START__';
  static const _endMarker = '__ASMR_CONFIG_END__';

  static const defaults = JapaneseAsmrModuleConfig(
    version: '1.2.9',
    host: 'japaneseasmr.com',
    hosts: ['japaneseasmr.com', 'www.japaneseasmr.com'],
    referer: 'https://japaneseasmr.com/',
    userAgent:
        'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/130.0 Mobile Safari/537.36',
    listPaths: {
      'all': '/page/{page}/',
      'latest': '/page/{page}/',
      'nsfw': '/category/rating/maniax/page/{page}/',
      'sfw': '/category/rating/sfw/page/{page}/',
      'extreme': '/category/rating/extreme/page/{page}/',
      'requested': '/category/requested/page/{page}/',
    },
    searchPathTemplate: '/search/{query}/page/{page}/',
    detailPathTemplate: '/{id}/',
    source: 'default',
  );

  static JapaneseAsmrModuleConfig? _cached;
  static Future<JapaneseAsmrModuleConfig>? _loading;

  static Future<JapaneseAsmrModuleConfig> current() {
    final cached = _cached;
    if (cached != null) return Future.value(cached);
    return _loading ??= _load().then((config) {
      _cached = config;
      _loading = null;
      return config;
    });
  }

  static void clearCache() {
    _cached = null;
    _loading = null;
  }

  static Future<Directory> moduleDirectory() async {
    final documents = await getApplicationDocumentsDirectory();
    return Directory('${documents.path}/$downloadedDirName');
  }

  static Future<JapaneseAsmrModuleConfig> _load() async {
    try {
      final dir = await moduleDirectory();
      final file = File('${dir.path}/main.js');
      if (await file.exists()) {
        final parsed = tryParse(
          await file.readAsString(),
          source: 'downloaded',
        );
        if (parsed != null) return parsed;
      }
    } catch (_) {}
    try {
      final parsed = tryParse(
        await rootBundle.loadString(bundledAsset),
        source: 'bundled',
      );
      if (parsed != null) return parsed;
    } catch (_) {}
    return defaults;
  }

  static JapaneseAsmrModuleConfig? tryParse(
    String text, {
    String source = 'downloaded',
  }) {
    final start = text.indexOf(_startMarker);
    final end = text.indexOf(_endMarker);
    if (start < 0 || end <= start) return null;
    final block = text.substring(start, end);
    final open = block.indexOf('{');
    final close = block.lastIndexOf('}');
    if (open < 0 || close <= open) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(block.substring(open, close + 1));
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;
    final json = Map<String, dynamic>.from(decoded);

    String text_(String key, String fallback) {
      final value = json[key];
      return value is String && value.trim().isNotEmpty
          ? value.trim()
          : fallback;
    }

    final listPaths = <String, String>{...defaults.listPaths};
    final rawPaths = json['listPaths'];
    if (rawPaths is Map) {
      for (final entry in rawPaths.entries) {
        if (entry.key is String && entry.value is String) {
          listPaths[entry.key as String] = entry.value as String;
        }
      }
    }

    final host = text_(
      'host',
      defaults.host,
    ).replaceFirst(RegExp(r'^https?://'), '').split('/').first;
    // 镜像域名：模块配置 hosts 优先，旧模块没有就主域名+www。
    final hosts = <String>[];
    final rawHosts = json['hosts'];
    if (rawHosts is List) {
      for (final raw in rawHosts) {
        if (raw is! String) continue;
        final h = raw
            .trim()
            .replaceFirst(RegExp(r'^https?://'), '')
            .split('/')
            .first;
        if (h.isNotEmpty && !hosts.contains(h)) hosts.add(h);
      }
    }
    if (hosts.isEmpty) {
      hosts.add(host);
      if (!host.startsWith('www.')) hosts.add('www.$host');
    }
    return JapaneseAsmrModuleConfig(
      version: text_('version', defaults.version),
      host: host,
      hosts: List.unmodifiable(hosts),
      referer: text_('referer', defaults.referer),
      userAgent: text_('userAgent', defaults.userAgent),
      listPaths: Map.unmodifiable(listPaths),
      searchPathTemplate: text_('searchPath', defaults.searchPathTemplate),
      detailPathTemplate: text_('detailPath', defaults.detailPathTemplate),
      source: source,
    );
  }

  /// 下载更新版存进文档目录 japaneseasmr-module/ 并清缓存；
  /// 配置块坏掉抛错且不落盘，旧模块保持可用。
  static Future<JapaneseAsmrModuleConfig> installDownloaded({
    required List<int> manifestBytes,
    required List<int> mainJsBytes,
  }) async {
    final parsed = tryParse(utf8.decode(mainJsBytes));
    if (parsed == null) {
      throw Exception('下载的 JapaneseASMR 模块配置无效，未更新');
    }
    final dir = await moduleDirectory();
    await dir.create(recursive: true);
    await _writeAtomically(File('${dir.path}/manifest.json'), manifestBytes);
    await _writeAtomically(File('${dir.path}/main.js'), mainJsBytes);
    clearCache();
    return current();
  }

  static Future<void> _writeAtomically(File file, List<int> bytes) async {
    final temp = File('${file.path}.tmp');
    await temp.writeAsBytes(bytes, flush: true);
    try {
      await temp.rename(file.path);
    } on FileSystemException {
      if (await file.exists()) await file.delete();
      await temp.rename(file.path);
    }
  }

  String listPath(String order, int page) {
    // 第一页直接走分区根路径：/page/1/ 会 301 跳回分区根，
    // 少一跳也少一次被 Cloudflare 拦的机会。
    var path = listPaths[order] ?? listPaths['latest']!;
    path = page <= 1
        ? path.replaceAll('page/{page}/', '')
        : path.replaceAll('{page}', '$page');
    if (path.isEmpty) path = '/';
    // 查询串 GET 被 Cloudflare 403，WordPress 读 $_REQUEST，
    // 改 POST 表单同参数即通；旧下载模块的 ?orderby= 路径自动转换。
    if (path.contains('?orderby=')) {
      final q = path.split('?').last;
      path = 'POST:/|$q';
    }
    return path;
  }

  String searchPath(String query, int page) => searchPathTemplate
      .replaceAll('{query}', Uri.encodeComponent(query))
      .replaceAll('{page}', '$page');

  String detailPath(Object id) =>
      detailPathTemplate.replaceAll('{id}', Uri.encodeComponent('$id'));
}
