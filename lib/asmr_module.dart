import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:path_provider/path_provider.dart';

/// ASMR 模块配置：模块 main.js 顶部的配置块是唯一数据源，
/// Dart 侧只解析这一块 JSON，不执行 JS。
///
/// main.js 约定格式（配置块必须是纯 JSON）：
///
/// ```js
/// // __ASMR_CONFIG_START__
/// const ASMR_MODULE_CONFIG = {"version":"1.0.0","hosts":["api.asmr.one"],
///   "worksPath":"/api/works?order={order}&sort=desc&page={page}&pageSize={pageSize}&subtitle=0",
///   "searchPath":"/api/search/{query}?order={order}&sort=desc&page={page}&pageSize={pageSize}&subtitle=0",
///   "tracksPath":"/api/tracks/{id}","worksKey":"works",
///   "userAgent":"Mozilla/5.0"};
/// // __ASMR_CONFIG_END__
/// ```
///
/// 路径模板占位：{order} {page} {pageSize} {query} {id}，
/// {query} 替换前做 Uri.encodeComponent。
///
/// 加载优先级：应用文档目录 asmr-module/main.js（检查更新下载的
/// 新版）> 内置 asset bundled-modules/asmr/main.js > 本文件里的
/// 内置默认配置。任一层缺失/解析失败都自动落到下一层，不抛错，
/// 保证源站换域名/换路径时只要更新模块文件即可，旧包也不会崩。
class AsmrModuleConfig {
  const AsmrModuleConfig({
    required this.version,
    required this.hosts,
    required this.worksPathTemplate,
    required this.searchPathTemplate,
    required this.tracksPathTemplate,
    required this.worksKey,
    required this.userAgent,
    required this.source,
  });

  /// 模块版本（下载版优先，卡片显示与比更新都用它）。
  final String version;

  /// 源站镜像域名（不带 scheme），按顺序轮换。
  final List<String> hosts;

  final String worksPathTemplate;
  final String searchPathTemplate;
  final String tracksPathTemplate;

  /// 列表/搜索响应里作品数组的键名。
  final String worksKey;

  final String userAgent;

  /// 配置来源：downloaded（文档目录下载版）/ bundled（内置 asset）
  /// / default（内置默认配置兜底）。
  final String source;

  bool get fromDownloaded => source == 'downloaded';

  static const downloadedDirName = 'asmr-module';
  static const bundledAsset = 'bundled-modules/asmr/main.js';
  static const _startMarker = '__ASMR_CONFIG_START__';
  static const _endMarker = '__ASMR_CONFIG_END__';

  /// 内置默认配置：与当前内置模块 1.0.0 一致，模块文件缺失或
  /// 配置块坏掉时兜底，ASMR 分区照常能用。
  static const defaults = AsmrModuleConfig(
    version: '1.0.0',
    hosts: [
      'api.asmr.one',
      'api.asmr-100.com',
      'api.asmr-200.com',
      'api.asmr-300.com',
    ],
    worksPathTemplate:
        '/api/works?order={order}&sort=desc&page={page}&pageSize={pageSize}&subtitle=0',
    searchPathTemplate:
        '/api/search/{query}?order={order}&sort=desc&page={page}&pageSize={pageSize}&subtitle=0',
    tracksPathTemplate: '/api/tracks/{id}',
    worksKey: 'works',
    userAgent: 'Mozilla/5.0',
    source: 'default',
  );

  static AsmrModuleConfig? _cached;
  static Future<AsmrModuleConfig>? _loading;

  /// 当前生效配置（进程内缓存，首次调用才读文件）。
  static Future<AsmrModuleConfig> current() {
    final cached = _cached;
    if (cached != null) return Future.value(cached);
    return _loading ??= _load().then((config) {
      _cached = config;
      _loading = null;
      return config;
    });
  }

  /// 清缓存：下载更新替换模块文件后调用，下次 current() 重读。
  static void clearCache() {
    _cached = null;
    _loading = null;
  }

  static Future<AsmrModuleConfig> reload() {
    clearCache();
    return current();
  }

  /// 下载更新版模块的存放目录：文档目录 asmr-module/。
  /// 卸载 ASMR 分区不删这里，重装不用重新下载。
  static Future<Directory> moduleDirectory() async {
    final documents = await getApplicationDocumentsDirectory();
    return Directory('${documents.path}/$downloadedDirName');
  }

  static Future<AsmrModuleConfig> _load() async {
    // 1) 下载更新版优先。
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
    } catch (_) {
      // 下载版读不了/解析失败，落到内置版，不让坏文件拖垮分区。
    }
    // 2) 内置 asset。
    try {
      final parsed = tryParse(
        await rootBundle.loadString(bundledAsset),
        source: 'bundled',
      );
      if (parsed != null) return parsed;
    } catch (_) {
      // asset 缺失（旧包/未打包模块）时落到默认配置。
    }
    // 3) 内置默认配置兜底。
    return defaults;
  }

  /// 从 main.js 源码解析配置块；无配置块或 JSON 坏掉返回 null。
  /// 单个字段缺失/类型不对时该字段回退默认值，其余字段照常生效。
  static AsmrModuleConfig? tryParse(
    String text, {
    String source = 'downloaded',
  }) => _tryParse(text, source);

  static AsmrModuleConfig? _tryParse(String text, String source) {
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

    String path(String key, String fallback) {
      final value = text_(key, fallback);
      return value.startsWith('/') ? value : '/$value';
    }

    final hosts = <String>[];
    final rawHosts = json['hosts'];
    if (rawHosts is List) {
      for (final raw in rawHosts) {
        if (raw is! String) continue;
        // 容错：配置里写了 https:// 前缀或尾随路径也归一成域名。
        final host = raw
            .trim()
            .replaceFirst(RegExp(r'^https?://'), '')
            .split('/')
            .first
            .trim();
        if (host.isNotEmpty && !hosts.contains(host)) hosts.add(host);
      }
    }

    return AsmrModuleConfig(
      version: text_('version', defaults.version),
      hosts: hosts.isEmpty ? defaults.hosts : List.unmodifiable(hosts),
      worksPathTemplate: path('worksPath', defaults.worksPathTemplate),
      searchPathTemplate: path('searchPath', defaults.searchPathTemplate),
      tracksPathTemplate: path('tracksPath', defaults.tracksPathTemplate),
      worksKey: text_('worksKey', defaults.worksKey),
      userAgent: text_('userAgent', defaults.userAgent),
      source: source,
    );
  }

  /// 把下载到的 manifest.json + main.js 存进文档目录 asmr-module/
  /// 并清配置缓存，返回新配置。写入前先解析校验：配置块坏掉直接
  /// 抛错且不落盘，旧模块保持可用（不拿坏文件替换好文件）。
  static Future<AsmrModuleConfig> installDownloaded({
    required List<int> manifestBytes,
    required List<int> mainJsBytes,
  }) async {
    final parsed = _tryParse(utf8.decode(mainJsBytes), 'downloaded');
    if (parsed == null) {
      throw Exception('下载的 ASMR 模块配置无效，未更新');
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
      // 个别平台 rename 不能覆盖已有文件：删旧的再改名。
      if (await file.exists()) await file.delete();
      await temp.rename(file.path);
    }
  }

  String worksPath(String order, int page, int pageSize) => worksPathTemplate
      .replaceAll('{order}', Uri.encodeComponent(order))
      .replaceAll('{page}', '$page')
      .replaceAll('{pageSize}', '$pageSize');

  String searchPath(String query, String order, int page, int pageSize) =>
      searchPathTemplate
          .replaceAll('{query}', Uri.encodeComponent(query))
          .replaceAll('{order}', Uri.encodeComponent(order))
          .replaceAll('{page}', '$page')
          .replaceAll('{pageSize}', '$pageSize');

  String tracksPath(Object id) =>
      tracksPathTemplate.replaceAll('{id}', Uri.encodeComponent('$id'));
}
