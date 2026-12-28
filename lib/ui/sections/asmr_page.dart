import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show SynchronousFuture, defaultTargetPlatform, TargetPlatform;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:media_kit/media_kit.dart';

import '../../android_exo_player.dart';
import '../../asmr_module.dart';
import '../../japaneseasmr_module.dart';
import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../media_controls.dart';
import '../../scroll_activity.dart';
import '../../vpn/subscription_manager.dart';
import '../app_scope.dart';
import '../cover_blur.dart';
import '../modules/module_install.dart';
import '../widgets/category_tabs.dart';
import '../widgets/cloudflare_verify.dart' show VerifyWebView, verifyProxyFor;
import '../widgets/choice_panel.dart';
import '../widgets/page_header.dart';
import '../widgets/proxy_header_button.dart';
import '../widgets/pull_refresh.dart';
import 'section_switcher.dart';

/// ASMR 分区：源站域名/路径/UA 全部来自 ASMR 模块配置
/// （下载更新版 > 内置 bundled-modules/asmr/main.js > 默认配置，
/// 见 lib/asmr_module.dart），镜像轮换、加载不了自动快速切换。
int _goodHost = 0;

HttpClient? _sharedClient;
HttpClient get _client => _sharedClient ??= HttpClient()
  ..connectionTimeout = const Duration(seconds: 4)
  ..idleTimeout = const Duration(seconds: 15)
  ..findProxy = (uri) => VpnController.instance.findProxyForModule('asmr', uri);

/// JapaneseASMR 专用连接：域名在国内 5G 直连 DNS 被污染，
/// 解析到假 IP、证书 Hostname mismatch。勾选 ASMR 代理时
/// findProxy 返回本地代理，connectionFactory 只连代理端口，
/// CONNECT+TLS 由 HttpClient 按原域名走节点；直连时用 DoH
/// 解析真实 IP（Cloudflare anycast），Socket 连 IP 后
/// SecureSocket.secure(host: 原域名) 做 SNI+证书校验，
/// 绕开系统 DNS。封面/音频域名同理。
const _jaFallbackIps = <String, List<String>>{
  'japaneseasmr.com': ['104.21.17.157', '172.67.177.18'],
  'pic.weeabo0.xyz': ['172.67.160.170', '104.21.49.77'],
  'v.weeab0o.xyz': ['104.21.65.205', '172.67.192.55'],
};

final _jaDohCache = <String, (DateTime, List<String>)>{};

/// DoH 在途去重：首屏十几张封面同时建连时，此前每条连接各查
/// 一遍 DoH（端点还逐个串行试），全堵在解析上。同一域名只查一次。
final _jaDohInFlight = <String, Future<List<String>>>{};

Future<List<String>> _jaResolve(String host) {
  final hit = _jaDohCache[host];
  if (hit != null && DateTime.now().difference(hit.$1).inMinutes < 30) {
    return Future.value(hit.$2);
  }
  return _jaDohInFlight[host] ??= _jaResolveOnce(host).whenComplete(() {
    _jaDohInFlight.remove(host);
  });
}

Future<List<String>> _jaResolveOnce(String host) async {
  // 国内 DoH 优先（dns.google 在国内易被污染），逐个试。
  const endpoints = [
    'https://doh.pub/dns-query',
    'https://dns.alidns.com/resolve',
    'https://cloudflare-dns.com/dns-query',
    'https://dns.google/resolve',
  ];
  for (final base in endpoints) {
    try {
      final c = HttpClient()..connectionTimeout = const Duration(seconds: 3);
      c.findProxy = (_) => 'DIRECT';
      final req = await c
          .getUrl(Uri.parse('$base?name=$host&type=A'))
          .timeout(const Duration(seconds: 3));
      req.headers.set('Accept', 'application/dns-json');
      final res = await req.close().timeout(const Duration(seconds: 3));
      final body = await res
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 3));
      c.close(force: true);
      if (res.statusCode != 200) continue;
      final answers = (jsonDecode(body) as Map)['Answer'] as List? ?? const [];
      final ips = [
        for (final a in answers)
          if (a is Map && a['type'] == 1) '${a['data']}',
      ].where((ip) => InternetAddress.tryParse(ip) != null).toList();
      if (ips.isNotEmpty) {
        _jaDohCache[host] = (DateTime.now(), ips);
        return ips;
      }
    } catch (_) {}
  }
  return _jaFallbackIps[host] ?? const [];
}

HttpClient? _sharedJaClient;
HttpClient get _jaClient => _sharedJaClient ??= _makeJaClient(8);

/// 优先请求（用户正看的列表/详情/翻页）独立连接池：此前与后台
/// 预加载/详情预取共用 _jaClient 一个池，优先只是绕过任务队列、
/// 绕不过连接池——后台请求超时放弃后仍占槽位，池满时详情
/// getUrl 排队超时、重试再排队，音频一直转圈。独立池真优先。
HttpClient? _sharedJaPriorityClient;
HttpClient get _jaPriorityClient =>
    _sharedJaPriorityClient ??= _makeJaClient(4);

/// JA 封面专用普通 HttpClient：不设 connectionFactory、不做 DoH
/// 解析真实 IP、不设并发闸门/磁盘缓存/在途去重，等价
/// Image.network 的直通路径，只多一层 findProxy 路由：
/// App 内代理开着且 ASMR 勾选 → App 内代理；没开 → 跟随
/// 手机系统代理；都没开 → DIRECT 交系统 DNS。
/// 此前封面走 _jaPriorityClient 的 connectionFactory：直连时
/// DoH 解析真实 IP 后 Socket 连 IP，绕过手机 FlClash 的
/// fake-ip 域名分流（浏览器按域名走节点，App 连真实 IP 被
/// 判直连），DLsite 日本源站直连被拖死，封面永远加载中；
/// 列表 HTML 是 Cloudflare anycast IP 直连能通，所以只有
/// 文字没有封面。普通 client DIRECT 时走系统 DNS，手机开
/// TUN 代理时域名被 fake-ip 接管按规则走节点，与浏览器一致。
HttpClient? _sharedJaCoverClient;
HttpClient get _jaCoverClient => _sharedJaCoverClient ??= HttpClient()
  ..connectionTimeout = const Duration(seconds: 8)
  ..idleTimeout = const Duration(seconds: 60)
  ..maxConnectionsPerHost = 12
  ..findProxy = (uri) =>
      VpnController.instance.findProxyWithSystemFallback('asmr', uri);

/// 封面走与列表 HTML 完全相同的 client/路径（_jaPriorityClient，
/// _makeJaClient 同构造：勾选代理走节点 CONNECT、直连 DoH 解析）。
/// 此前封面源 pic.weeabo0.xyz 在真机永远转圈，多版双路由/独立池
/// 都没修好；现封面源换 DLsite 官方图（见 _jaDlsiteCover），
/// 请求通道与能正常出文字的列表 HTML 一致，不再单独搞一套。
HttpClient _makeJaClient(int maxConnections, {bool forceDirect = false}) {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 8)
    // 长连接保活 60 秒：复用已建好的代理 CONNECT+TLS，
    // 不再每张封面重新握手。
    ..idleTimeout = const Duration(seconds: 60)
    ..maxConnectionsPerHost = maxConnections;
  // 路由优先级：App 内代理开着且 ASMR 勾选 → App 内代理；
  // 没开 → 跟随手机系统代理；手机也没开 → 直连（DoH 解析）。
  // 此前没开 App 内代理时强制 DIRECT，封面直连 DLsite 真机
  // 被拖死一直耳机占位，浏览器走手机代理却秒开。
  client.findProxy = forceDirect
      ? (_) => 'DIRECT'
      : (uri) =>
            VpnController.instance.findProxyWithSystemFallback('asmr', uri);
  client.connectionFactory = (uri, proxyHost, proxyPort) async {
    if (proxyHost != null && proxyPort != null) {
      // 勾选代理：只连本地核心，CONNECT 域名交节点解析。
      return Socket.startConnect(proxyHost, proxyPort);
    }
    final ips = await _jaResolve(uri.host);
    if (ips.isEmpty) return SecureSocket.startConnect(uri.host, uri.port);
    Object? last;
    // 直连最多试 2 个 IP、每个 4 秒：DLsite 等非 anycast 域名
    // 直连不通时此前逐个 IP 等 8 秒，封面排队几分钟不出图
    // 也不报错（只有耳机占位、没有错误小字）。
    for (final ip in ips.take(2)) {
      try {
        final sock = await Socket.connect(
          ip,
          uri.port,
          timeout: const Duration(seconds: 4),
        );
        final secure = await SecureSocket.secure(
          sock,
          host: uri.host,
        ).timeout(const Duration(seconds: 4));
        return ConnectionTask.fromSocket(Future.value(secure), () {});
      } catch (e) {
        last = e;
      }
    }
    throw last ?? SocketException('JapaneseASMR 直连失败 ${uri.host}');
  };
  return client;
}

Future<dynamic> _api(String path) async {
  // 首次调用前确保模块配置已加载（之后走缓存）。
  final config = await AsmrModuleConfig.current();
  final hosts = config.hosts;
  Object? last;
  for (var i = 0; i < hosts.length; i++) {
    // 更新模块后镜像数量可能变少，旧下标先取模防越界。
    final index = (_goodHost % hosts.length + i) % hosts.length;
    try {
      final req = await _client
          .getUrl(Uri.parse('https://${hosts[index]}$path'))
          .timeout(const Duration(seconds: 4));
      req.headers.set('User-Agent', config.userAgent);
      final res = await req.close().timeout(const Duration(seconds: 6));
      if (res.statusCode != 200) throw HttpException('${res.statusCode}');
      final body = await res
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 6));
      _goodHost = index;
      return jsonDecode(body);
    } catch (e) {
      last = e;
    }
  }
  throw last ?? Exception('全部镜像不可用');
}

/// ASMR 封面加载：走与 API 同一条路——镜像轮换 + 节点代理勾选。
/// 此前封面用 Image.network 直连 api.asmr.one，不走代理也不切镜像，
/// 直连不通时网格全是耳机占位、轮盘透出背景（API 因走代理/镜像正常）。
class _AsmrCoverProvider extends ImageProvider<_AsmrCoverProvider> {
  const _AsmrCoverProvider(this.url);
  final String url;

  @override
  Future<_AsmrCoverProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    _AsmrCoverProvider key,
    ImageDecoderCallback decode,
  ) {
    return MultiFrameImageStreamCompleter(
      codec: _load(decode),
      scale: 1,
      debugLabel: url,
    );
  }

  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
    try {
      final bytes = await _fetchCoverBytes(url);
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      return await decode(buffer);
    } catch (_) {
      // 失败别留在图片缓存里：预缓存先失败会毒化同 key 的网格图，
      // 之后永远占位不重试。清掉常见 cacheWidth 的 key。
      final cache = PaintingBinding.instance.imageCache;
      cache.evict(ResizeImage(this, width: _kCoverCacheWidth));
      rethrow;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is _AsmrCoverProvider && other.url == url;

  @override
  int get hashCode => url.hashCode;
}

/// 图片完整性校验：魔数 + 结尾标记。坏缓存（截断/挑战页 HTML）
/// 此前只查魔数，截断 JPEG 头是好的就返回，解码每次失败、
/// 磁盘坏图永远不删，封面永远耳机占位。
bool _isImageBytes(Uint8List b) {
  if (b.length < 12) return false;
  if (b[0] == 0xFF && b[1] == 0xD8) {
    // JPEG 必须以 FF D9 结尾，截断图没有。
    return b[b.length - 2] == 0xFF && b[b.length - 1] == 0xD9;
  }
  if (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) {
    // PNG 以 IEND 块结尾。
    return String.fromCharCodes(b.sublist(b.length - 12)).contains('IEND');
  }
  if (b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) {
    return b[b.length - 1] == 0x3B; // GIF trailer
  }
  // WebP: RIFF....WEBP，RIFF 声明长度+8 应等于实际长度。
  if (b[0] == 0x52 &&
      b[1] == 0x49 &&
      b[2] == 0x46 &&
      b[3] == 0x46 &&
      b[8] == 0x57 &&
      b[9] == 0x45 &&
      b[10] == 0x42 &&
      b[11] == 0x50) {
    final declared = b[4] | (b[5] << 8) | (b[6] << 16) | (b[7] << 24);
    return declared + 8 == b.length;
  }
  return false;
}

/// DLsite 官方封面：按 RJ 号拼 img.dlsite.jp 主图（560x420 JPEG）。
/// 目录桶 = RJ 数字向上取整到千位（RJ01800787 -> RJ01801000，
/// RJ424133 -> RJ425000）。本地实测多个 RJ 全 200、无 UA/Referer
/// 也能下；japaneseasmr.com 域名下同名图 404，pic.weeabo0.xyz
/// 真机永远转圈，故弃用。无 RJ 时返回空，调用方回退原图。
String _jaDlsiteCover(String rj) {
  final m = RegExp(r'^RJ(\d+)$', caseSensitive: false).firstMatch(rj.trim());
  if (m == null) return '';
  final digits = m.group(1)!;
  final bucket = ((int.parse(digits) ~/ 1000) + 1) * 1000;
  final dir = 'RJ${bucket.toString().padLeft(digits.length, '0')}';
  return 'https://img.dlsite.jp/modpub/images2/work/doujin/'
      '$dir/${rj.trim().toUpperCase()}_img_main.jpg';
}

/// JA 封面直通下载：普通 HttpClient 一次请求拿字节，
/// 无闸门、无磁盘缓存、无在途去重（内存图片缓存由
/// ImageProvider 自带）。失败重试一次，重试前重读系统
/// 代理（用户可能刚开手机代理）。
Future<Uint8List> _fetchJaCoverBytes(
  String url,
  Uri uri, {
  int attempts = 2,
}) async {
  final ja = await JapaneseAsmrModuleConfig.current();
  // 发请求前先读好手机系统代理（findProxy 是同步回调）。
  await VpnController.instance.refreshSystemProxy();
  // http 封面统一升 https。
  final target = uri.scheme == 'https'
      ? uri
      : uri.replace(scheme: 'https', port: 443);
  Object? last;
  for (var attempt = 0; attempt < attempts; attempt++) {
    if (attempt > 0) {
      await VpnController.instance.refreshSystemProxy(force: true);
    }
    try {
      return await _fetchJaCoverOnce(target, ja);
    } catch (e) {
      last = e;
      // 证书错误重试同一条直连路不会好，立刻交回上层回退核心路。
      if (e is HandshakeException) break;
    }
  }
  throw last ?? const HttpException('封面加载失败');
}

Future<Uint8List> _fetchJaCoverOnce(
  Uri uri,
  JapaneseAsmrModuleConfig ja,
) async {
  final req = await _jaCoverClient
      .getUrl(uri)
      .timeout(const Duration(seconds: 5));
  req.headers.set('User-Agent', ja.userAgent);
  req.headers.set('Referer', ja.referer);
  // 不声明 avif：Flutter 解不了 AVIF。只收 jpeg/webp/png。
  req.headers.set('Accept', 'image/webp,image/jpeg,image/png,*/*;q=0.8');
  final res = await req.close().timeout(
    const Duration(seconds: 6),
    onTimeout: () {
      req.abort();
      throw TimeoutException('封面响应超时');
    },
  );
  if (res.statusCode != 200) {
    await res.drain<void>();
    throw HttpException('封面 HTTP ${res.statusCode}');
  }
  final bytes = await res
      .fold<BytesBuilder>(BytesBuilder(), (b, chunk) => b..add(chunk))
      .timeout(
        const Duration(seconds: 8),
        onTimeout: () {
          req.abort();
          throw TimeoutException('封面下载超时');
        },
      );
  final data = bytes.takeBytes();
  if (!_isImageBytes(data)) {
    throw const HttpException('封面数据不是图片');
  }
  return data;
}

/// JA 封面核心路注册表：cover URL -> 核心 Drama。
/// 模块封面能走通是因为 Drama 带核心生成的 id
/// （host.dramaId(sourceId)）+ source=japaneseasmr，
/// 核心 cover 按 source 找模块、用 host.fetch 指纹连接
/// 下图。此前分区把 d.id 丢了、自拼 Drama，核心认不出
/// 作品堵住不返回。现 catalog 映射时登记原 Drama。
final _jaCoverDramas = <String, Drama>{};

void _registerJaCoverDrama(Drama d) {
  if (d.cover.isNotEmpty) _jaCoverDramas[d.cover] = d;
  if (d.badge.isNotEmpty) _jaCoverDramas['rj:${d.badge}'] = d;
}

/// 核心 cover 一次尝试：仓库就绪 2 秒、cover 本身不设短超时
/// （由调用方竞速/截止控制），拿到字节校验完整性。
Future<Uint8List> _jaCoreCoverOnce(Drama drama) async {
  final repo = await _jaCoreRepo().timeout(const Duration(seconds: 2));
  final asset = await repo.cover(drama);
  final bytes =
      asset.bytes ??
      (asset.path == null ? null : await File(asset.path!).readAsBytes());
  if (bytes == null || !_isImageBytes(bytes)) {
    throw const HttpException('核心封面数据不可用');
  }
  return bytes;
}

/// 封面竞速：核心路（和模块一样 host.fetch 指纹连接）先跑，
/// 1 秒没回来就并行开 DLsite 直连，先成功者胜——此前核心
/// 死等 4 秒才切直连，慢；直连证书错误又直接报错占位。
/// 现在直连失败（含证书错误）不报错，继续等核心；核心也
/// 失败/超时再重试一次核心（仓库内同图在途会合并，不重复
/// 下），最后才把错误抛给占位小字。
Future<Uint8List> _fetchJaCoverCoreFirst(String url, String dlsite) async {
  final rj = RegExp(
    r'/(RJ\d+)_img',
    caseSensitive: false,
  ).firstMatch(url.isNotEmpty ? url : dlsite)?.group(1)?.toUpperCase();
  final drama =
      _jaCoverDramas[url] ??
      _jaCoverDramas[dlsite] ??
      (rj == null ? null : _jaCoverDramas['rj:$rj']);
  final target = dlsite.isNotEmpty ? dlsite : url;
  if (drama == null || _jaRepo == null) {
    return _fetchJaCoverBytes(target, Uri.parse(target));
  }
  final completer = Completer<Uint8List>();
  Object? coreError;
  Object? directError;
  var coreDone = false;
  var directDone = false;
  void maybeFail() {
    if (coreDone && directDone && !completer.isCompleted) {
      // 两路都失败：证书错误等回退核心再重试一次。
      _jaCoreCoverOnce(drama)
          .timeout(const Duration(seconds: 6))
          .then((b) {
            if (!completer.isCompleted) completer.complete(b);
          })
          .catchError((Object e) {
            if (!completer.isCompleted) {
              completer.completeError(directError ?? coreError ?? e);
            }
          });
    }
  }

  var directStarted = false;
  void startDirect() {
    if (directStarted) return;
    directStarted = true;
    if (completer.isCompleted) {
      directDone = true;
      return;
    }
    _fetchJaCoverBytes(target, Uri.parse(target), attempts: 1)
        .then((b) {
          directDone = true;
          if (!completer.isCompleted) completer.complete(b);
        })
        .catchError((Object e) {
          directDone = true;
          directError = e;
          maybeFail();
        });
  }

  // 核心路：10 秒截止，不堵界面——直连并行竞速。
  _jaCoreCoverOnce(drama)
      .timeout(const Duration(seconds: 10))
      .then((b) {
        coreDone = true;
        if (!completer.isCompleted) completer.complete(b);
      })
      .catchError((Object e) {
        coreDone = true;
        coreError = e;
        startDirect(); // 核心先失败就立刻开直连，不等 1 秒先手
        maybeFail();
      });
  // 直连路：给核心 1 秒先手，没回来就并行开（单次尝试，
  // 证书错误立刻放弃这条路、等核心，不再重试拖时间）。
  Future<void>.delayed(const Duration(seconds: 1), startDirect);
  return completer.future;
}

/// 封面统一解码宽：源图 560 宽。此前网格 480/轮盘详情 900/
/// 任务栏 200 是三个图片缓存 key，同一张图各下载+解码一遍，
/// 横竖切换/进详情/预加载后都像重新加载，还挤爆图片缓存
/// 互相淘汰。现全站一个 key，加载过第一帧同步出图。
const _kCoverCacheWidth = 560;

/// 封面字节缓存（LRU，上限约 64MB）：图片缓存被淘汰或解码
/// key 不同时也不再走网络，字节在手直接解码。预加载下载的
/// 字节也进这里，网格/详情/收藏共用。
final _coverBytesCache = <String, Uint8List>{};
var _coverBytesCacheSize = 0;

String _coverCacheKey(String url) {
  final rj = RegExp(
    r'/(RJ\d+)_img',
    caseSensitive: false,
  ).firstMatch(url)?.group(1);
  final dlsite = _jaDlsiteCover(rj ?? '');
  return dlsite.isNotEmpty ? dlsite : url;
}

void _storeCoverBytes(String key, Uint8List bytes) {
  final old = _coverBytesCache.remove(key);
  if (old != null) _coverBytesCacheSize -= old.length;
  _coverBytesCache[key] = bytes;
  _coverBytesCacheSize += bytes.length;
  while (_coverBytesCacheSize > 64 << 20 && _coverBytesCache.isNotEmpty) {
    final first = _coverBytesCache.keys.first;
    if (first == key) break;
    _coverBytesCacheSize -= _coverBytesCache.remove(first)!.length;
  }
}

final _jaCoverInFlight = <String, Future<Uint8List>>{};

Future<Uint8List> _fetchCoverBytes(String url) {
  final key = _coverCacheKey(url);
  final hit = _coverBytesCache.remove(key);
  if (hit != null) {
    _coverBytesCache[key] = hit; // LRU 刷新
    return SynchronousFuture(hit);
  }
  // 同图在途去重：轮盘/网格/预缓存/详情共享一次下载。
  final pending = _jaCoverInFlight[key];
  if (pending != null) return pending;
  final future = _fetchCoverBytesInner(url).then((bytes) {
    _storeCoverBytes(key, bytes);
    return bytes;
  });
  _jaCoverInFlight[key] = future;
  future.whenComplete(() => _jaCoverInFlight.remove(key)).ignore();
  return future;
}

Future<Uint8List> _fetchCoverBytesInner(String url) async {
  final uri = Uri.parse(url);
  // JapaneseASMR 封面已换 DLsite 官方图（img.dlsite.jp）：不切
  // asmr.one 镜像，走普通 _jaCoverClient 直通（见其注释）。
  if (uri.host.contains('weeabo') ||
      uri.host.contains('japaneseasmr') ||
      uri.host.contains('dlsite.jp')) {
    // 封面和模块一样走核心 cover（host.fetch 指纹连接），
    // 4 秒超时回退 DLsite 主图直连（18:07 真机能加载那条
    // 路），不堵死。旧缓存/收藏里存的 pic 图按 RJ 号现换
    // DLsite 主图。
    final rj = RegExp(
      r'/(RJ\d+)_img',
      caseSensitive: false,
    ).firstMatch(url)?.group(1);
    final dlsite = _jaDlsiteCover(rj ?? '');
    return _fetchJaCoverCoreFirst(url, dlsite);
  }
  final config = await AsmrModuleConfig.current();
  final hosts = config.hosts;
  Object? last;
  for (var i = 0; i < hosts.length; i++) {
    final index = (_goodHost % hosts.length + i) % hosts.length;
    try {
      final target = uri.replace(scheme: 'https', host: hosts[index]);
      final req = await _client
          .getUrl(target)
          .timeout(const Duration(seconds: 4));
      req.headers.set('User-Agent', config.userAgent);
      final res = await req.close().timeout(const Duration(seconds: 6));
      if (res.statusCode != 200) {
        await res.drain<void>();
        throw HttpException('${res.statusCode}');
      }
      final bytes = await res
          .fold<BytesBuilder>(BytesBuilder(), (b, chunk) => b..add(chunk))
          .timeout(const Duration(seconds: 8));
      final data = bytes.takeBytes();
      if (data.length < 100) throw const HttpException('封面数据为空');
      _goodHost = index;
      return data;
    } catch (e) {
      last = e;
    }
  }
  throw last ?? Exception('全部镜像封面不可用');
}

/// 统一 ASMR 封面图（网格/轮盘/收藏/历史/详情/播放/任务栏）。
/// 封面失败原因小字：此前 errorBuilder 全吞错只剩白底，
/// 真机分不清是 403、超时还是证书。占位直接透出。
String _coverErrorText(Object error) {
  if (error is TimeoutException) return '封面超时';
  if (error is HandshakeException) return '封面证书错误';
  if (error is SocketException) return '封面网络错误';
  if (error is HttpException) return error.message;
  final text = '$error';
  return text.length > 40 ? text.substring(0, 40) : text;
}

Widget _coverErrorWidget(Object error) => ColoredBox(
  color: Colors.black12,
  child: Center(
    child: Padding(
      padding: const EdgeInsets.all(6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.headphones_rounded, size: 28),
          const SizedBox(height: 4),
          Text(
            _coverErrorText(error),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 10),
          ),
        ],
      ),
    ),
  ),
);

Widget _asmrCover(
  String url, {
  double? width,
  double? height,
  BoxFit fit = BoxFit.cover,
  int cacheWidth = _kCoverCacheWidth,
  FilterQuality filterQuality = FilterQuality.medium,
  ImageErrorWidgetBuilder? errorBuilder,
  ImageFrameBuilder? frameBuilder,
  bool showErrorText = true,
}) {
  return Image(
    // 统一解码宽（忽略各处旧 cacheWidth 传参）：同一 key 全站命中。
    image: ResizeImage(_AsmrCoverProvider(url), width: _kCoverCacheWidth),
    width: width,
    height: height,
    fit: fit,
    gaplessPlayback: true,
    filterQuality: filterQuality,
    errorBuilder: showErrorText
        ? (_, error, _) => _coverErrorWidget(error)
        : errorBuilder ?? (_, _, _) => const ColoredBox(color: Colors.black26),
    // 加载中占位带小字：此前只有耳机图标，真机分不清是还在
    // 加载、排队还是已失败（失败走 errorBuilder 显示原因）。
    frameBuilder:
        frameBuilder ??
        (_, child, frame, wasSync) => wasSync || frame != null
            ? child
            : const ColoredBox(
                color: Colors.black12,
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.headphones_rounded, color: Colors.black26),
                      SizedBox(height: 4),
                      Text(
                        '封面加载中',
                        style: TextStyle(fontSize: 10, color: Colors.black38),
                      ),
                    ],
                  ),
                ),
              ),
  );
}

class _Work {
  _Work(this.json);
  final Map<String, dynamic> json;
  int get id => json['id'] as int? ?? 0;

  /// 源标记：asmr.one（默认）/ japaneseasmr。两源 id 可能撞号，
  /// 收藏/历史/缓存/播放续播都按 source+id 区分，不串台。
  String get source => 'japaneseasmr';
  bool get isJapanese => source == 'japaneseasmr';
  String get key => '$source:$id';
  String get title => _decodeHtmlEntities(json['title'] as String? ?? '');
  String get circle =>
      (json['circle'] as Map?)?['name'] as String? ??
      json['name'] as String? ??
      '';
  String get coverSmall => cover;
  String get _rawCover =>
      json['mainCoverUrl'] as String? ??
      json['thumbnailCoverUrl'] as String? ??
      '';

  /// JA 封面用 DLsite 官方主图直连（18:07 真机能加载）：
  /// pic 小图真机不通、核心 cover 优先会堵，弃用。旧缓存/
  /// 收藏/历史存的 pic 图按 RJ 号现拼 DLsite 覆盖，不用
  /// 清缓存；无 RJ 才回退原图。
  String get cover {
    final dlsite = _jaDlsiteCover(rj);
    final url = dlsite.isNotEmpty ? dlsite : _rawCover;
    final dramaId = json['_dramaId'] as String? ?? '';
    if (dramaId.isNotEmpty && url.isNotEmpty) {
      _registerJaCoverDrama(
        Drama(
          id: dramaId,
          source: 'japaneseasmr',
          sourceId: 'ja:$id',
          title: title,
          cover: url,
          badge: rj,
        ),
      );
    }
    return url;
  }

  int get duration => json['duration'] as int? ?? 0;
  num get rate => json['rate_average_2dp'] as num? ?? 0;
  String get rj {
    final v = json['source_id'] as String? ?? '';
    if (v.isNotEmpty) return v;
    // 旧缓存 source_id 为空：从封面文件名 RJxxxx_img_main 兜底。
    final m = RegExp(
      r'/(RJ\d+)_img',
      caseSensitive: false,
    ).firstMatch(_rawCover);
    return m?.group(1)?.toUpperCase() ?? '';
  }

  String get release => json['release'] as String? ?? '';
  int get price => json['price'] as int? ?? 0;
  int get dlCount => json['dl_count'] as int? ?? 0;
  List<String> get vas => [
    for (final v in (json['vas'] as List? ?? const []))
      if (v is Map) v['name'] as String? ?? '',
  ].where((v) => v.isNotEmpty).toList();
  List<String> get tags => [
    for (final t in (json['tags'] as List? ?? const []))
      if (t is Map)
        ((t['i18n'] as Map?)?['zh-cn'] as Map?)?['name'] as String? ??
            t['name'] as String? ??
            '',
  ].where((t) => t.isNotEmpty).toList();
}

String _clean(String t) => t.replaceAll(
  RegExp(r'\.(wav|mp3|flac|m4a|ogg|mp4|mkv)$', caseSensitive: false),
  '',
);

String _dur(int s) => s <= 0 ? '' : '${(s / 60).round()}分钟';

/// 音轨时长精确显示（分:秒）：章节时长是时间点相减的精确值，
/// 再向上取整到分钟会多报 1 分钟（190 秒报 4 分钟）。
String _durExact(int s) {
  if (s <= 0) return '';
  final h = s ~/ 3600;
  final m = (s % 3600) ~/ 60;
  final sec = (s % 60).toString().padLeft(2, '0');
  return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$sec' : '$m:$sec';
}

/// JA 标签中英词表：站内标签是英文 slug（ear-licking），
/// 详情显示中文，点标签/中文搜索仍映射回 slug 走站内搜索，
/// 未知标签保留英文原文。
const _jaTagZh = <String, String>{
  'abnormal-perverted': '异常变态',
  'blowjob-fellatio': '口交',
  'breast-sex': '乳交',
  'daily-life': '日常',
  'ear-licking': '舔耳',
  'internal-cumshot': '内射',
  'lovey-dovey-sweet-love': '甜蜜恋爱',
  'slice-of-life-daily-living': '日常生活',
  'smell-fetish': '气味癖',
  'submissive-man': '男性受',
  'whispering': '耳语',
  'oho-voice': '哦吼声',
  'ear-cleaning': '掏耳',
  'ear-blowing': '吹耳',
  'ear-massage': '耳部按摩',
  'tapping': '敲击',
  'scratching': '刮擦',
  'brushing': '刷子',
  'massage': '按摩',
  'shampoo': '洗发',
  'haircut': '理发',
  'sleeping': '睡眠',
  'sleep': '睡眠',
  'lullaby': '摇篮曲',
  'counting': '数数',
  'heartbeat': '心跳',
  'breathing': '呼吸',
  'kissing': '亲吻',
  'kiss': '亲吻',
  'hugging': '拥抱',
  'cuddling': '依偎',
  'lap-pillow': '膝枕',
  'co-sleeping': '同睡',
  'bedtime': '睡前',
  'wake-up': '叫醒',
  'morning': '早晨',
  'night': '夜晚',
  'girlfriend': '女友',
  'boyfriend': '男友',
  'wife': '妻子',
  'husband': '丈夫',
  'older-sister': '姐姐',
  'younger-sister': '妹妹',
  'sister': '姐妹',
  'mother': '妈妈',
  'mom': '妈妈',
  'daughter': '女儿',
  'maid': '女仆',
  'nurse': '护士',
  'teacher': '老师',
  'student': '学生',
  'school': '学校',
  'office': '办公室',
  'childhood-friend': '青梅竹马',
  'friend': '朋友',
  'neighbor': '邻居',
  'landlady': '房东',
  'succubus': '魅魔',
  'vampire': '吸血鬼',
  'witch': '魔女',
  'elf': '精灵',
  'catgirl': '猫娘',
  'bunny-girl': '兔女郎',
  'angel': '天使',
  'demon': '恶魔',
  'goddess': '女神',
  'princess': '公主',
  'queen': '女王',
  'miko': '巫女',
  'nun': '修女',
  'idol': '偶像',
  'vtuber': '虚拟主播',
  'domination': '支配',
  'submissive': '顺从',
  'femdom': '女性支配',
  'sadistic': '施虐',
  'masochistic': '受虐',
  'teasing': '挑逗',
  'bullying': '欺负',
  'hypnosis': '催眠',
  'brainwashing': '洗脑',
  'mind-control': '精神控制',
  'training': '调教',
  'discipline': '管教',
  'punishment': '惩罚',
  'reward': '奖励',
  'praise': '夸奖',
  'scolding': '责骂',
  'yandere': '病娇',
  'tsundere': '傲娇',
  'kuudere': '三无',
  'gentle': '温柔',
  'sweet': '甜蜜',
  'romance': '恋爱',
  'love': '爱',
  'confession': '告白',
  'jealousy': '嫉妒',
  'possessive': '占有欲',
  'masturbation': '自慰',
  'handjob': '手交',
  'footjob': '足交',
  'paizuri': '乳交',
  'titjob': '乳交',
  'fellatio': '口交',
  'cunnilingus': '舔阴',
  'anal': '肛交',
  'vaginal': '阴道',
  'sex': '性爱',
  'intercourse': '交合',
  'creampie': '内射',
  'cumshot': '射精',
  'ejaculation': '射精',
  'orgasm': '高潮',
  'edging': '寸止',
  'denial': '禁止高潮',
  'prostate': '前列腺',
  'nipple': '乳头',
  'breast': '胸部',
  'breasts': '胸部',
  'big-breasts': '巨乳',
  'small-breasts': '贫乳',
  'thighs': '大腿',
  'feet': '脚',
  'foot': '脚',
  'legs': '腿',
  'butt': '臀部',
  'armpit': '腋下',
  'belly': '腹部',
  'navel': '肚脐',
  'tongue': '舌头',
  'mouth': '嘴',
  'saliva': '唾液',
  'sweat': '汗',
  'smell': '气味',
  'scent': '体香',
  'perfume': '香水',
  'roleplay': '角色扮演',
  'story': '剧情',
  'drama': '剧情',
  'voice-drama': '广播剧',
  'situational': '情景',
  'healing': '治愈',
  'relaxation': '放松',
  'comfort': '安慰',
  'encouragement': '鼓励',
  'care': '照顾',
  'pampering': '溺爱',
  'spoiling': '宠溺',
  'motherly': '母性',
  'childish': '幼态',
  'cute': '可爱',
  'sexy': '性感',
  'erotic': '色情',
  'adult': '成人',
  'r18': 'R18',
  'nsfw': '成人',
  'sfw': '全年龄',
  'extreme': '极端',
  'requested': '点播',
  'binaural': '双耳',
  'dummy-head': '人头麦',
  'ku100': 'KU100',
  'stereo': '立体声',
  'high-quality': '高音质',
  'long': '长篇',
  'short': '短篇',
  'series': '系列',
  'compilation': '合集',
  'voice': '声音',
  'va': '声优',
  'circle': '社团',
  'japanese': '日语',
  'english': '英语',
  'chinese': '中文',
  'translation': '翻译',
  'subtitled': '字幕',
  'bath': '洗澡',
  'shower': '淋浴',
  'onsen': '温泉',
  'hot-spring': '温泉',
  'beach': '海边',
  'rain': '雨声',
  'cafe': '咖啡馆',
  'restaurant': '餐厅',
  'hospital': '医院',
  'clinic': '诊所',
  'bar': '酒吧',
  'train': '电车',
  'classroom': '教室',
  'library': '图书馆',
  'home': '家里',
  'room': '房间',
  'fantasy': '奇幻',
  'sci-fi': '科幻',
  'horror': '恐怖',
  'mystery': '悬疑',
  'comedy': '喜剧',
  'schoolgirl': '女学生',
  'uniform': '制服',
  'swimsuit': '泳装',
  'lingerie': '内衣',
  'stockings': '丝袜',
  'glasses': '眼镜',
  'twintails': '双马尾',
  'ponytail': '马尾',
  'older-woman': '年上女性',
  'younger-woman': '年下女性',
  'mature': '成熟',
  'milf': '熟女',
  'loli': '萝莉',
  'shota': '正太',
  'futanari': '扶她',
  'otokonoko': '伪娘',
  'crossdressing': '女装',
  'yuri': '百合',
  'yaoi': '耽美',
  'ntr': 'NTR',
  'cheating': '出轨',
  'affair': '外遇',
  'rape': '强迫',
  'forced': '强迫',
  'bondage': '束缚',
  'restraint': '拘束',
  'blindfold': '蒙眼',
  'gag': '口球',
  'collar': '项圈',
  'leash': '牵绳',
  'pet-play': '宠物扮演',
  'master': '主人',
  'slave': '奴隶',
  'servant': '仆人',
  'asmr': 'ASMR',
  'audio': '音频',
  'sound': '声音',
  'sounds': '声音',
  'mouth-sounds': '口腔音',
  'wet-sounds': '湿润音',
  'licking': '舔舐',
  'sucking': '吸吮',
  'biting': '啃咬',
  'nibbling': '轻咬',
  'stroking': '抚摸',
  'rubbing': '摩擦',
  'tickling': '挠痒',
  'patting': '轻拍',
  'head-patting': '摸头',
  'hair-stroking': '摸头发',
  'back-rubbing': '抚背',
  'full-body': '全身',
  'body': '身体',
  'breast-feeding': '哺乳',
  'breast-milk': '母乳',
  'harem': '后宫',
  'husky-voice': '沙哑嗓音',
  'lots-of-illustrations': '大量插图',
  'pregnancy-impregnation': '怀孕受孕',
  'spit': '吐唾沫',
  'tease': '挑逗',
  'vulgar-moans': '淫荡呻吟',
  'soft-voice': '轻柔嗓音',
  'sexy-voice': '性感嗓音',
  'high-voice': '高音嗓音',
  'mature-voice': '成熟嗓音',
  'calm-voice': '沉稳嗓音',
  'whisper-voice': '耳语声',
  'moans': '呻吟',
  'heavy-breathing': '粗重呼吸',
  'laughing': '笑声',
  'crying': '哭泣',
  'yawning': '打哈欠',
  'singing': '唱歌',
  'storytelling': '讲故事',
  'page-turning': '翻书页',
  'keyboard': '键盘',
  'drawing': '绘画',
  'eating': '吃东西',
  'chewing': '咀嚼',
  'gulping': '大口吞咽',
  'ice': '冰块',
  'rain-sounds': '雨声',
  'waves': '海浪声',
  'crackling': '噼啪声',
  'birds': '鸟鸣',
  'night-sounds': '夜晚环境音',
  'ambient': '环境音',
  'pink-noise': '粉红噪音',
  'fan-noise': '风扇声',
  'bell': '铃铛',
  'music-box': '八音盒',
  'guitar': '吉他',
  'flute': '长笛',
  'heartbeat-sounds': '心跳声',
  'medical': '医疗',
  'eye-exam': '眼科检查',
  'physical-exam': '体检',
  'treatment': '治疗',
  'spa': '水疗',
  'barbershop': '理发店',
  'skincare': '护肤',
  'manicure': '美甲',
  'essential-oil': '精油',
  'back-massage': '背部按摩',
  'shoulder-massage': '肩部按摩',
  'hand-massage': '手部按摩',
  'scalp-massage': '头皮按摩',
  'chiropractic': '整脊',
  'childhood-sweetheart': '青梅竹马恋人',
  'senior': '学姐',
  'kouhai': '后辈',
  'boss': '上司',
  'coworker': '同事',
  'subordinate': '下属',
  'divorced': '离异',
  'newlywed': '新婚',
  'groom': '新郎',
  'fiance': '未婚夫',
  'mistress': '情妇',
  'stepmother': '继母',
  'aunt': '阿姨',
  'grandmother': '奶奶',
  'niece': '侄女',
  'nanny': '保姆',
  'guardian': '监护人',
  'housemate': '同住人',
  'customer': '顾客',
  'patient': '病人',
  'stranger': '陌生人',
  'police': '警察',
  'soldier': '士兵',
  'warrior': '战士',
  'witch-girl': '魔女',
  'dragon-girl': '龙娘',
  'wolf-girl': '狼娘',
  'cow-girl': '牛娘',
  'horse-girl': '马娘',
  'spider-girl': '蜘蛛娘',
  'ghost-girl': '幽灵娘',
  'android': '仿生人',
  'expressionless-deadpan': '面无表情',
  'formal-speech': '敬语',
  'plain-nonpersisting': '清淡干脆',
  'robot-android': '机器人仿生人',
  'alien-girl': '外星娘',
  'dark-elf': '黑暗精灵',
  'orc-girl': '兽人娘',
  'vampire-girl': '吸血鬼娘',
  'kitsune': '狐仙',
  'yokai': '妖怪',
  'demon-girl': '恶魔娘',
  'fallen-angel': '堕天使',
  'priestess': '女祭司',
  'exorcist': '驱魔师',
  'alchemist': '炼金术士',
  'tarot': '塔罗',
  'palm-reading': '看手相',
  'living-room': '客厅',
  'bathroom': '浴室',
  'garden': '花园',
  'forest': '森林',
  'camping': '露营',
  'hotel': '酒店',
  'ryokan': '日式旅馆',
  'villa': '别墅',
  'castle': '城堡',
  'temple': '寺庙',
  'church': '教堂',
  'infirmary': '保健室',
  'pool': '泳池',
  'office-lady': '办公室女郎',
  'elevator': '电梯',
  'bus': '公交车',
  'taxi': '出租车',
  'island': '岛屿',
  'snow': '雪地',
  'summer': '夏天',
  'autumn': '秋天',
  'fireworks': '烟花',
  'halloween': '万圣节',
  'anniversary': '纪念日',
  'date': '约会',
  'picnic': '野餐',
  'movie': '电影',
  'karaoke': '卡拉OK',
  'gaming': '打游戏',
  'yoga': '瑜伽',
  'running': '跑步',
  'dancing': '跳舞',
  'bashful': '羞涩',
  'bold': '大胆',
  'arrogant': '傲慢',
  'cool': '冷酷',
  'kind': '善良',
  'loving': '充满爱意',
  'intense': '激烈',
  'clingy': '粘人',
  'independent': '独立',
  'happy': '开心',
  'angry': '生气',
  'frustrated': '沮丧',
  'helpless': '无助',
  'innocent': '天真',
  'naive': '单纯',
  'playful': '爱玩',
  'perverted': '变态',
  'masochist': '受虐者',
  'submissive-girl': '顺从少女',
  'rebellious': '叛逆',
  'strict': '严厉',
  'lazy': '懒散',
  'drunk': '醉酒',
  'sober': '清醒',
  'fever': '发烧',
  'pregnant': '怀孕',
  'ovulation': '排卵',
  'long-hair': '长发',
  'black-hair': '黑发',
  'red-hair': '红发',
  'white-hair': '白发',
  'blue-hair': '蓝发',
  'purple-hair': '紫发',
  'cat-ears': '猫耳',
  'horns': '角',
  'tail': '尾巴',
  'claws': '爪子',
  'fur': '毛皮',
  'skin': '皮肤',
  'pale-skin': '白皙肌肤',
  'freckles': '雀斑',
  'tattoo': '纹身',
  'earring': '耳环',
  'bracelet': '手链',
  'ribbon': '丝带',
  'headband': '发箍',
  'cap': '帽子',
  'mask': '面具',
  'dress': '连衣裙',
  'miniskirt': '迷你裙',
  'shorts': '短裤',
  'sweater': '毛衣',
  't-shirt': 'T恤',
  'jacket': '外套',
  'pajamas': '睡衣',
  'bathrobe': '浴袍',
  'apron': '围裙',
  'maid-outfit': '女仆装',
  'school-uniform': '校服',
  'office-suit': '职业装',
  'yukata': '浴衣',
  'bunny-suit': '兔女郎装',
  'dog-costume': '犬装',
  'sheep-costume': '羊装',
  'witch-costume': '魔女装',
  'swimwear': '泳装',
  'one-piece-swimsuit': '连体泳衣',
  'underwear': '内衣',
  'panties': '内裤',
  'garter': '吊袜带',
  'thigh-highs': '过膝袜',
  'barefoot': '光脚',
  'boots': '靴子',
  'sandals': '凉鞋',
  'scarf': '围巾',
  'ear-lick': '舔耳',
  'ear-kiss': '亲耳',
  'cheek-kiss': '亲脸颊',
  'lip-kiss': '亲嘴唇',
  'french-kiss': '法式接吻',
  'face-licking': '舔脸',
  'foot-licking': '舔脚',
  'finger-sucking': '吸手指',
  'hair-play': '玩头发',
  'face-touching': '摸脸',
  'arm-hugging': '抱手臂',
  'front-hugging': '正面抱',
  'face-sitting': '坐脸',
  'riding': '骑乘',
  'dry-humping': '隔衣摩擦',
  'breast-sucking': '吸乳',
  'nipple-sucking': '吸乳头',
  'belly-rubbing': '摸肚子',
  'armpit-licking': '舔腋下',
  'tear-licking': '舔眼泪',
  'spoon-feeding': '喂饭',
  'pacifier': '奶嘴',
  'baby-talk': '婴儿语',
  'scratching-back': '挠背',
  'foot-tickling': '挠脚心',
  'belly-tickling': '挠肚子',
  'wrestling': '摔跤',
  'slapping': '扇耳光',
  'hair-pulling': '扯头发',
  'marking': '留印记',
  'scratching-skin': '抓皮肤',
  'squeezing': '挤压',
  'proposal': '求婚',
  'breakup': '分手',
  'first-love': '初恋',
  'love-triangle': '三角恋',
  'possessive-girlfriend': '占有欲女友',
  'tsundere-girlfriend': '傲娇女友',
  'clingy-girlfriend': '粘人女友',
  'mother-complex': '母控',
  'shotacon': '正太控',
  'male-submissive': '男性顺从',
  'gentle-femdom': '温柔支配',
  'pet-training': '宠物调教',
  'cat-training': '猫化调教',
  'hypnosis-training': '催眠调教',
  'degeneration': '退化',
  'age-regression': '年龄退化',
  'gender-swap': '性转',
  'possession': '附身',
  'invisibility': '隐形',
  'spell': '咒语',
  'aphrodisiac': '春药',
  'poison': '毒药',
  'experiment': '实验',
  'prison': '监狱',
  'kidnapping': '绑架',
  'escape': '逃脱',
  'battle': '战斗',
  'quest': '冒险',
  'journey': '旅途',
  'vacation': '度假',
  'camping-trip': '露营旅行',
  'beach-date': '海边约会',
  'study-date': '学习约会',
  'homework': '作业',
  'interview': '面试',
  'performance': '表演',
  'live-stream': '直播',
  'phone-call': '电话',
  'diary': '日记',
  'confession-letter': '情书',
  'mp3': 'MP3',
  'ogg': 'OGG',
  'lossless': '无损',
  '24bit': '24位',
  '96khz': '96kHz',
  '3d-audio': '3D音频',
  '360-audio': '360音频',
  'choice': '选项',
  'loop': '循环',
  'bonus-track': '特典音轨',
  'free-talk': '闲聊',
  'making-of': '制作花絮',
  'commentary': '解说',
  'sample-voice': '试听',
  'full-version': '完整版',
  'limited': '限定版',
  'remake': '重制',
  'prequel': '前传',
  'spin-off': '外传',
  'best-of': '精选集',
  'popular': '热门',
  'ranking': '排行榜',
  'award': '获奖',
  'collaboration': '联动',
  'illustration': '插图',
  'cover-art': '封面图',
  'wallpaper': '壁纸',
  'comic': '漫画',
  'novel': '小说',
  'writer': '编剧',
  'composer': '作曲',
  'recording': '录音',
  'mastering': '母带',
  'circle-name': '社团名',
  'voice-actress': '女声优',
  'multiple-voices': '多声线',
  'trio': '三人',
  'solo': '单人',
  'older-brother': '哥哥',
  'brother': '兄弟',
  'son': '儿子',
  'nephew': '侄子',
  'boy': '男孩',
  'man': '男人',
  'lady': '女士',
  'child': '孩子',
  'toddler': '幼儿',
  'adult-woman': '成年女性',
  'businessman': '商人',
  'manager': '经理',
  'president': '社长',
  'executive': '高管',
  'receptionist': '前台',
  'waitress': '女服务员',
  'baker': '面包师',
  'librarian': '图书管理员',
  'artist': '艺术家',
  'dancer': '舞者',
  'actress': '女演员',
  'streamer': '主播',
  'gamer': '玩家',
  'engineer': '工程师',
  'researcher': '研究员',
  'principal': '校长',
  'athlete': '运动员',
  'gymnast': '体操选手',
  'fighter': '格斗家',
  'wrestler': '摔跤手',
  'band': '乐队',
  'rapper': '说唱歌手',
  'a-voice-that-wants-to-heal-you': '想治愈你的声音',
  'abandonment-play': '放置Play',
  'ability': '超能力',
  'abnormal': '异常/变态',
  'abnormal-masturbation-works': '异常自慰作品',
  'abnormal-situation-hypnosis-series': '异常情境催眠',
  'absolute-submission-to-little-sister': '对妹妹绝对服从',
  'absolutely-wont-cheat': '绝不出轨',
  'abuse': '虐待',
  'academic-fantasy': '学园奇幻',
  'accent': '口音',
  'adult-baby-succubi': '成人宝宝魅魔',
  'adult-books-on-tape': '成人有声书',
  'adult-broadcaster': '成人主播',
  'adult-only-voice-drama': '成人限定音声剧',
  'adult-oriented-voice-products': '成人向音声作品',
  'adult-voice': '成人音声',
  'adult-voice-drama': '成人音声剧',
  'after-princess-stories': '公主之后的故事',
  'afterschool-club-series': '放学后社团',
  'age-disparity': '年龄差',
  'aggressive-submissive': '主动顺从型',
  'agony': '痛苦煎熬',
  'ahegao-gapeface': '阿嘿颜',
  'all-daddy': '全爸爸系',
  'altered-sense-of-normal': '常识改变',
  'alternate-world-series': '异世界',
  'amaenbo-series': '撒娇',
  'amasister': '撒娇妹妹',
  'an-encouragement-of-alcohol': '劝酒',
  'androids-cyborgs': '机器人/改造人',
  'angel-demon': '天使与恶魔',
  'anilingus': '舔肛',
  'animal-anmin-series': '动物安眠',
  'animal-ears': '兽耳',
  'animal-pet': '宠物',
  'anime': '动漫',
  'anthology': '合集',
  'aphrodisiac-tentacle-assault': '催情触手袭击',
  'apologies-to-my-boyfriend': '向男友道歉',
  'apparition': '幽灵',
  'aqua-alta-ear-cleaning': '水声采耳',
  'aquarium-date': '水族馆约会',
  'arab': '阿拉伯',
  'archaic-japanese': '古日语',
  'army-uniform': '军装',
  'ashamed': '羞耻',
  'asmr-fapsupport-series': 'ASMR自慰辅助',
  'asmr-x-hypnosis-audio': 'ASMR催眠音声',
  'asphyxiation': '窒息',
  'assjob': '臀交',
  'astounding-co-sleeping-series': '同床共眠',
  'audio-girlfriend-series': '音声女友',
  'audio-works-ntr-decadence-immoral': 'NTR颓废不道德音声',
  'ayakashi-nostalgia': '妖怪怀旧',
  'babied-and-made-fun-of-by-oneesan': '被姐姐当宝宝逗弄',
  'babyplay': '婴儿Play',
  'back-washing': '擦背',
  'background-music': '背景音乐',
  'bad-end': '坏结局',
  'bad-gals': '坏辣妹',
  'bad-girl': '坏女孩',
  'bakamesu-brainwash': '笨蛋雌性洗脑',
  'ball-busting': '踢蛋/蛋蛋折磨',
  'ball-licking': '舔蛋',
  'bar-envelop': '酒吧',
  'bathing': '洗澡',
  'battle-fuck': '战斗做爱',
  'battle-fuk': '战斗做爱',
  'be-my-buddy': '做我的伙伴',
  'beast-buddies': '兽人伙伴',
  'beastkin': '兽人',
  'become-a-dog': '变成狗',
  'being-sweetly-teased-by-my-big-sisters-friend': '被姐姐的朋友甜蜜调戏',
  'bestiality': '兽交',
  'bewitching-inn': '魅惑旅馆',
  'binaural-audio': '双耳音声',
  'binaural-hi-fi': '双耳高保真',
  'binaural-impregnation': '双耳受孕',
  'binaural-ntr-report-series': '双耳NTR报告',
  'binaural-sound': '双耳声',
  'birdcage': '鸟笼',
  'bisexual': '双性恋',
  'bitch-slut': '贱母狗/荡妇',
  'bitter-sweet-adolescent-situations': '酸甜青春情境',
  'bizarre-eccentric': '奇异怪诞',
  'bl': 'BL/耽美',
  'blonde-hair': '金发',
  'blood-bleeding': '流血',
  'blood-bride': '血之新娘',
  'bloody-endings': '血腥结局',
  'bloomers-buruma': '灯笼裤/运动短裤',
  'blue-collar-worker': '蓝领工人',
  'body-modification': '身体改造',
  'body-size-disparity': '体型差',
  'body-writing': '身体涂字',
  'bokukko': '仆娘',
  'boyish-girl': '少年气女孩',
  'boys-love': 'BL/耽美',
  'boyxboy-idol-collection': '男男偶像合集',
  'brain-retarding-audio': '降智音声',
  'brain-trance': '脑内恍惚',
  'brainwashing-noise': '洗脑噪音',
  'bratty-futanari-succubus-teo': '雌小鬼扶她魅魔',
  'breast-smother': '埋胸窒息',
  'bride': '新娘',
  'brown-hair': '棕发',
  'brunette-hair': '深棕发',
  'bss': 'BSS/被抢先上',
  'bss-thwarted-love': 'BSS/恋情受挫',
  'bubme-seduction': '诱惑',
  'bukkake': '颜射/喷精',
  'burping': '打嗝',
  'business-like': '公事公办',
  'businesslike-maid': '公事公办女仆',
  'busty-big-sister-pleasuring-herself': '巨乳姐姐自慰',
  'butler': '管家/执事',
  'buttocks': '臀部',
  'by-your-side': '在你身边',
  'call-me': '打给我/叫我',
  'call-me-queen': '叫我女王',
  'candy-licking': '舔糖',
  'captivity': '囚禁',
  'captured': '被俘',
  'car-sex': '车震',
  'carbonated-water-sounds': '碳酸水声',
  'cat-fight': '女人打架',
  'cat-i-picked-became-a-girl-so': '捡到的猫变成了女孩',
  'cg-voice': 'CG音声',
  'chairperson': '委员长/主席',
  'chastity-belt': '贞操带',
  'cheating-adultery': '出轨/通奸',
  'cheerleader': '啦啦队',
  'childbirth': '分娩',
  'childhood-friend-foley': '青梅竹马拟音',
  'chinese-language': '中文',
  'chirarism-peeping': '若隐若现/偷窥',
  'christmas': '圣诞节',
  'chubby-fat': '微胖/肉感',
  'class-president': '班长',
  'classmate-colleague': '同学/同事',
  'clingy-dominant': '黏人强势型',
  'clit-teasing': '挑逗阴蒂',
  'close-to-the-ears-binaural': '贴耳双耳声',
  'clothed': '穿衣',
  'clothes-changing-dress-up': '换装',
  'club-music-hypnosis': '夜店音乐催眠',
  'club-underground': '地下俱乐部',
  'clumsy-girl': '笨拙女孩',
  'coercion-compulsion': '胁迫强制',
  'cohabitation': '同居',
  'cohabitation-lover': '同居恋人',
  'collapse-of-the-hero': '英雄崩坏',
  'collar-chain-restraints': '项圈锁链束缚',
  'colon-stimulation': '结肠刺激',
  'colors': '色彩',
  'committee-of-taking-male-virginity': '夺走男性贞操委员会',
  'company-president': '公司社长',
  'compilations': '合集',
  'completely-becoming-a-girl': '完全变成女孩',
  'confessing-series': '告白',
  'confined-love': '囚禁之爱',
  'consensual-sex': '合意性交',
  'cooking-gourmet': '料理美食',
  'cool-attitude-dominant': '冷淡强势型',
  'cool-attitude-submissive': '冷淡顺从型',
  'coprophagia': '食粪',
  'coquettish-seduction': '撒娇诱惑',
  'corrupted-morals': '道德败坏',
  'corruption': '堕落',
  'cosplay': 'Cosplay',
  'cosplay-asmr': 'Cosplay ASMR',
  'countdown': '倒计时',
  'country-of-slaves': '奴隶之国',
  'courtesans-of-the-earlobe': '耳垂娼妇',
  'cousin-complex': '表亲情结',
  'crime-gangster': '犯罪/黑帮',
  'critical-essay': '评论随笔',
  'cross-dressing-as-a-woman': '女装',
  'cross-section-view': '透视剖面',
  'cuckolded-confession-of-xx': '被绿告白',
  'cuckoldry-netorare': 'NTR/被寝取',
  'cuckoldry-netorase': 'NTR/寝取愿望',
  'cuckoldry-netori': '寝取他人',
  'cum-dump': '精液垃圾桶',
  'cum-holding-exam': '忍精考试',
  'cum-swallowing': '吞精',
  'cumsquirt-harem': '喷潮后宫',
  'cuntboy': '扶她少年',
  'cyberpunk-asmr': '赛博朋克ASMR',
  'day-off-with-series': '一起度过休息日',
  'days': '日常',
  'deadpan': '面无表情',
  'decadent-immoral': '颓废不道德',
  'deeply-loved-by-not-human-voice': '被非人深爱',
  'deepthroat': '深喉',
  'defeated-by-monsters-lost-all-money': '被怪物打败输光钱',
  'defeated-hero-series': '战败英雄',
  'deflowering': '破处',
  'delinquent-hoodlum': '不良少年',
  'delusional-experiences': '妄想体验',
  'demonstrations': '演示',
  'denied-orgasm': '禁止高潮',
  'depressing': '抑郁阴暗',
  'depression-depressing': '抑郁',
  'desirable-situations': '理想情境',
  'devote-your-body-to-making-eroge': '为做黄油献身',
  'dialect': '方言',
  'dialect-girl-series': '方言女孩',
  'dialect-language': '方言',
  'dialect-oneesan': '方言姐姐',
  'dialect-series': '方言',
  'diaper': '尿布',
  'diligent-man-submissive': '勤勉顺从男',
  'diligent-submissive': '勤勉顺从型',
  'dirty-black-magic': '污秽黑魔法',
  'dirty-talk': '污言秽语',
  'dirty-talking-maid': '说脏话的女仆',
  'disgrace-research-center-assessment-test': '耻辱研究中心测评',
  'disgusted-face': '嫌弃脸',
  'do-as-told-series': '照吩咐做',
  'doctor': '医生',
  'dog-eat-dog-era': '弱肉强食时代',
  'doll-girl': '人偶女孩',
  'dom-sub-au': 'Dom/Sub世界观',
  'dominant-girl': '强势女孩',
  'dominant-girls-academy-series': '强势女孩学园',
  'dominant-to-faint-heart': '对胆小者强势',
  'dominatrix-wife-series': '女王妻子',
  'double-earlicking': '双人舔耳',
  'double-hand-job': '双手打飞机',
  'double-triple-voice': '双重/三重声音',
  'downer': '阴郁系',
  'downer-sleeping-beauty': '阴郁睡美人',
  'drama-making': '制作广播剧',
  'dream-in-succubus': '梦中魅魔',
  'drinking-at-home-bathing': '在家喝酒洗澡',
  'drooling': '流口水',
  'drug': '药物',
  'drugged-sex-voices': '下药做爱声',
  'drugs': '药物',
  'drunk-girl': '醉酒女孩',
  'dry-orgasm': '干高潮',
  'dub-con': '暧昧合意',
  'ear-cleaning-club': '采耳部',
  'ear-cleaning-hypnotism-audio': '采耳催眠音声',
  'ear-cleaning-salon': '采耳沙龙',
  'ear-licking-focus': '专注舔耳',
  'ear-licking-specialties': '舔耳专长',
  'ear-licking-world': '舔耳世界',
  'ear-x-machine': '耳朵×机器',
  'edging-fap-support-app': '寸止自慰辅助应用',
  'egg-laying': '产卵',
  'egg-production': '产卵',
  'egocentric': '自我中心',
  'ejaculated-to-death-series': '射精致死',
  'ejaculation-control-voice-drama': '射精控制音声剧',
  'ejaculation-management-aka-love': '射精管理',
  'ejaculation-sound': '射精声',
  'electrocution': '电击',
  'elf-fairy': '精灵妖精',
  'elf-paradise': '精灵乐园',
  'elf-san': '精灵小姐',
  'elven-junior-schoolmate': '精灵学妹',
  'emotional-maid-work': '情感女仆工作',
  'emotional-touching': '感人',
  'emotionless': '无感情',
  'encounter': '相遇',
  'encouragement-specialist': '鼓励专家',
  'enema': '灌肠',
  'english-script': '英文剧本',
  'english-words-phrases': '英文单词短语',
  'enkou-jk-twins-series': '援交JK双子',
  'entertainer-idol-model': '艺人偶像模特',
  'ephebophilia-shonen-ai': '少年爱',
  'epic-historical': '史诗历史',
  'erotic-sexual-denial': '情欲否定',
  'evangelist': '传教士',
  'evangelist-asmr': '传教士ASMR',
  'eve': '夏娃/前夜',
  'everything-about-you': '关于你的一切',
  'evil-female-executive': '邪恶女高管',
  'excessive-love-absorption': '过度爱意吸收',
  'excessive-love-hell': '过度爱意地狱',
  'excessive-love-interrogation': '过度爱意审问',
  'executioner': '处刑人',
  'exhibition': '露出/展示',
  'experience-series': '体验',
  'exploited-weakness-series': '利用弱点',
  'expressionless': '无表情',
  'facesitting': '坐脸',
  'facial-cumshot': '颜射',
  'fairy-garden': '妖精花园',
  'fairy-tale-refreshment-series': '童话治愈',
  'family': '家人',
  'fap-support-audio': '自慰辅助音声',
  'fap-support-series': '自慰辅助',
  'fapdol': '自慰偶像',
  'fapdol-music': '自慰偶像音乐',
  'fapfap-endurance-test': '自慰耐力测试',
  'fappable-audio-series': '可自慰音声',
  'fapsupport-series': '自慰辅助',
  'farting': '放屁',
  'father': '父亲',
  'fe-angels': '女性天使',
  'fellatio-cafe-series': '口交咖啡馆',
  'fellatio-maniacs': '口交狂',
  'fellatio-only': '纯口交',
  'fem-corruption': '女性堕落',
  'female-doctor': '女医生',
  'female-dominance': '女性支配',
  'female-dominant-masochist-oriented-series': '女性支配/M男向',
  'female-heroine-only': '纯女主角',
  'female-protagonist': '女主角',
  'female-teacher': '女教师',
  'femdom-sweet-sub-m-male-voice': '女S甜蜜调教M男声',
  'feminization': '女性化',
  'femme-fatale': '蛇蝎美人',
  'femme-man': '女性化男性',
  'fermented-love-slow-mo': '发酵之爱慢动作',
  'fetish': '恋物癖',
  'fetish-other': '其他恋物',
  'fetishist-works-with-volume': '大容量恋物作品',
  'fetishistic-insta-cum-works': '恋物秒射作品',
  'fetishistic-instacum-series': '恋物秒射',
  'fiendish-brutal': '凶残残暴',
  'fight': '战斗',
  'fighting-martial-arts': '格斗武术',
  'findom': '金钱支配',
  'fingering': '指交',
  'fire': '火',
  'first-experience': '初体验',
  'first-round': '第一回合',
  'fisting-fist-sex': '拳交',
  'flat': '平坦/贫乳',
  'flirty-dirty-couples-living-together': '调情淫荡情侣同居',
  'flirty-dirty-sweety-sweet-audio-works': '调情淫荡甜蜜音声',
  'flirty-lovey-series': '调情恩爱',
  'floriography': '花语',
  'florist': '花店店员',
  'flow-list': '流程列表',
  'flower': '花',
  'flowers-of-memory-binding-dreams': '记忆之花束缚梦境',
  'foley-series': '拟音',
  'foot-job': '足交',
  'for-women': '女性向',
  'forbidden-sins': '禁忌之罪',
  'forced-feminization-femgasm-training': '强制女性化高潮训练',
  'forced-masturbation-of-consecutive-ejaculations': '强制连续射精自慰',
  'forced-pregnancy-birth-series': '强制怀孕分娩',
  'foreign-objects': '异物',
  'foreigner': '外国人',
  'forty-five': '四十五',
  'four-seasons-mahoroba-inn': '四季旅馆',
  'four-sisters-sex': '四姐妹做爱',
  'foxgirl': '狐娘',
  'front-and-back': '前后',
  'full-course-fellatio': '全套口交',
  'fully-encourage-you': '全力鼓励你',
  'furry': '兽人/福瑞',
  'furry-red-light-district': '兽人红灯区',
  'futanari-corruption': '扶她堕落',
  'futanari-devil': '扶她恶魔',
  'futanari-hermaphrodite': '扶她双性',
  'futanari-men-galore': '大量扶她男',
  'future-girl-series': '未来女孩',
  'gag-joke': '搞笑段子',
  'gal': '辣妹',
  'game-over': '游戏结束',
  'game-with': '一起玩游戏',
  'gangbang': '轮奸/群交',
  'gay': '男同',
  'gekokujo-the-lower-rules-the-higher': '下克上',
  'gentle-m-sensuality': '温柔M感',
  'genuine-girlfriend-series': '真女友',
  'getting-along-with-youkai': '与妖怪相处',
  'ghost': '幽灵',
  'giantess': '巨大娘',
  'girl': '女孩',
  'girls': '女孩们',
  'girls-side': '女生视角',
  'giving-fellatio-while': '边口交边做',
  'gland-juice': '腺液',
  'glans-stimulation': '龟头刺激',
  'glans-teasing': '挑逗龟头',
  'go-to-the-wonderful-days': '前往美好日子',
  'god-goddess': '神/女神',
  'goddess-of-accommodation-series': '住宿女神',
  'gothic-lolita': '哥特萝莉',
  'group-sex': '群交',
  'guided-masturbation': '引导自慰',
  'gum-chewing': '嚼口香糖',
  'gut-punch': '腹部重击',
  'gym-clothes': '体操服',
  'hair-dryer-noise': '吹风机声',
  'hair-washing': '洗头',
  'haircutting': '理发',
  'hairjob': '头发摩擦',
  'hairless': '无毛',
  'hakata-dialect': '博多方言',
  'hand-job': '手交/打飞机',
  'happy-days': '快乐日子',
  'happy-prism': '快乐棱镜',
  'happy-valentine': '情人节快乐',
  'hardcore-rape-series': '硬核强奸',
  'healing-iyashi': '治愈',
  'healing-of-king': '国王的治愈',
  'heartwarming': '暖心',
  'hentai': '变态/色情',
  'her-real-thoughts': '她的真实想法',
  'hero-assault': '英雄袭击',
  'hero-temptation': '英雄诱惑',
  'heroine-voice': '女主角声音',
  'heroines-corruption-report': '女主角堕落报告',
  'heroinesnightmare': '女主角噩梦',
  'heterosexual-nonke': '异性恋',
  'hidden': '隐藏',
  'high-school-girl': '女高中生',
  'high-school-girl-s': '女高中生',
  'history': '历史',
  'honey-holiday': '甜蜜假期',
  'honey-jam': '蜂蜜果酱',
  'honey-trap': '美人计',
  'honey-trap-land': '美人计乐园',
  'honeybunny': '甜心宝贝',
  'honorific-speech': '敬语',
  'host': '男公关/主持人',
  'hot-burning': '火热燃烧',
  'hot-sex': '火热做爱',
  'hotspring': '温泉',
  'housewife': '家庭主妇',
  'housewife-hypnosis-app': '主妇催眠应用',
  'humanoid-robot': '人形机器人',
  'humming': '哼唱',
  'hypno-arubaito': '催眠打工',
  'hypno-multi-series': '多重催眠',
  'hypnosis-audio': '催眠音声',
  'hypnosis-series': '催眠',
  'hypnosis-voice': '催眠声音',
  'hypnosis-works-of-art': '催眠艺术作品',
  'hypnotic-asmr': '催眠ASMR',
  'hypnotic-voice': '催眠声音',
  'hypnotic-voice-drama': '催眠音声剧',
  'i-lose-series': '我输了系列',
  'i-want-you': '我想要你',
  'idol-on-the-side': '兼职偶像',
  'idol-series': '偶像系列',
  'illusion': '幻觉',
  'immersed-in-sex-series': '沉浸式性爱系列',
  'imouto': '妹妹',
  'improvisation-series': '即兴系列',
  'incest': '乱伦',
  'incest-stepsisters-niece': '乱伦·继姐妹/侄女',
  'incurable-stereophonic-ear-cleaning': '无可救药的立体声掏耳',
  'infantilism-play': '婴儿化玩法',
  'infantilization': '婴儿化',
  'infatuation': '迷恋',
  'ingo-na-ero-voice': '淫语色情语音',
  'ingo-na-etc': '淫语等',
  'ingo-na-hatsu-ecchi': '淫语初次色色',
  'ingo-na-jukujo': '淫语熟女',
  'ingo-na-monster-musume': '淫语魔物娘',
  'ingo-na-onechan': '淫语姐姐',
  'ingo-na-osananajimi': '淫语青梅竹马',
  'ingo-na-senpai': '淫语前辈',
  'inner-voice': '内心声音',
  'insect-noises': '虫鸣声',
  'insect-sex': '昆虫性交',
  'instant-corrupt': '瞬间堕落',
  'intellectual': '知性',
  'interracial-sex': '跨种族性交',
  'interspecies-sex': '异种性交',
  'irrumatio': '强制深喉',
  'isekai': '异世界',
  'it-turned-out-my-host-family-were-perverts': '寄宿家庭原来都是变态',
  'iya-iya-series': '不要不要系列',
  'iyashi-cure-series': '治愈系列',
  'jerk-off-friend': '自慰朋友',
  'jk': '女高中生',
  'jk-healing-club': '女高中生治愈社团',
  'jk-mama-series': '女高中生妈妈系列',
  'jk-refresh': '女高中生清新治愈',
  'jk-succubus': '女高中生魅魔',
  'jock': '体育生',
  'jock-athlete-sports': '体育生/运动员',
  'joi-clinic': 'JOI诊所',
  'joi-school': 'JOI学校',
  'junior-and-senior-students': '后辈与前辈',
  'junior-senior': '后辈与前辈',
  'just-pure-oral-action': '纯口交',
  'kamikakushi': '神隐',
  'kansai-dialect': '关西方言',
  'kemo-animalization-transfur': '兽化/动物化变身',
  'kimono-japanese-clothes': '和服',
  'kiss-of-death': '死亡之吻',
  'kissing-the-petal': '亲吻花瓣',
  'kittycat-companion': '小猫陪伴',
  'kleptomania': '盗窃癖',
  'knee-socks': '及膝袜',
  'knight': '骑士',
  'kouhai-girls': '后辈女生',
  'kunoichi-ninja-girl': '女忍者',
  'kusuguri-short-works': '挠痒短篇作品',
  'lamia': '蛇女',
  'languid': '慵懒',
  'large-cock': '大鸡巴',
  'laughter': '笑声',
  'leggings': '紧身裤',
  'leotard': '紧身衣',
  'lesbian': '女同性恋',
  'level-drain-church': '等级吸取教会',
  'lewd-journey-record': '淫荡之旅记录',
  'lewd-oneechan': '淫荡姐姐',
  'lewd-word-mama': '淫语妈妈',
  'lez-kiss': '女同接吻',
  'library-nerd': '图书馆书呆子',
  'lick-wife': '舔妻子',
  'life-goes-on': '生活继续',
  'life-with-asmr': '与ASMR一起生活',
  'little-magic': '小魔法',
  'live2dxasmr': 'Live2D×ASMR',
  'living-together': '同居',
  'loincloth': '兜裆布',
  'lonely': '寂寞',
  'lordly-manner-dominant': '高傲支配型',
  'lotion': '润滑液',
  'lots-of-burping': '大量打嗝',
  'lots-of-white-cream-juices': '大量白色奶油汁液',
  'love-comedy-romcom': '恋爱喜剧',
  'love-educate': '恋爱教育',
  'love-hotel': '情人旅馆',
  'love-m-type-men-series': '喜爱M男系列',
  'love-sickness': '相思病',
  'love-whisper-cousin': '恋爱耳语·表亲',
  'love-whisper-daughter': '恋爱耳语·女儿',
  'love-whisper-elder-sister': '恋爱耳语·姐姐',
  'love-whisper-kouhai': '恋爱耳语·后辈',
  'love-whisper-mother': '恋爱耳语·母亲',
  'love-whisper-sempai': '恋爱耳语·前辈',
  'love-whisper-student': '恋爱耳语·学生',
  'love-whisper-younger-sister': '恋爱耳语·妹妹',
  'lovebeast': '爱之兽',
  'lovers': '恋人',
  'lovey-dovey-whispers-series': '恩爱耳语系列',
  'm-for-manipulation': '操控的M',
  'machine-sex': '机器性交',
  'madam-lovers': '夫人恋人',
  'madness': '疯狂',
  'magao': '认真脸',
  'magic': '魔法',
  'magic-operated-doll': '魔法操纵人偶',
  'magic-series': '魔法系列',
  'magical-girl': '魔法少女',
  'magical-girl-series': '魔法少女系列',
  'magician-witch': '魔法师/女巫',
  'maid-in-paradise': '天堂女仆',
  'maid-manor-rebellion-diary': '女仆庄园叛乱日记',
  'maid-san-series': '女仆系列',
  'maiden-mansion': '少女宅邸',
  'maids-in-mansion': '宅邸女仆',
  'mainline': '主线',
  'male-cumdump': '男精液容器',
  'male-homosexuality': '男同性恋',
  'male-pregnancy-delivery': '男性怀孕分娩',
  'male-protagonist': '男主角',
  'male-voice': '男声',
  'mama-gets-you-off-in-15-minutes': '妈妈15分钟让你射',
  'man-middle-age': '中年男人',
  'maniac': '狂热者',
  'married-person': '已婚者',
  'married-woman': '人妻',
  'married-woman-series': '人妻系列',
  'marshmallow': '棉花糖',
  'masochism-desiring': '渴望受虐',
  'masochist-oriented-audio-series': '面向M的音频系列',
  'masochist-planner': 'M策划者',
  'masochist-softcore-masochist-oriented': '轻度面向M',
  'master-and-servant': '主仆',
  'masturbation-prohibited': '禁止自慰',
  'masturbation-support': '自慰支援',
  'mature-woman': '熟女',
  'mature-woman-milf': '熟女/MILF',
  'mazo-situ-series': 'M情境系列',
  'mentally-unstable': '精神不稳定',
  'mermaid': '美人鱼',
  'merry-merry-christmas': '圣诞快乐',
  'mesugaki': '雌小鬼',
  'mfm': '男男女',
  'middle-aged-man': '中年男性',
  'middle-aged-submissive': '中年顺从型',
  'military': '军事',
  'milk': '母乳',
  'milking': '挤奶/榨精',
  'miko-miko-dreaming': '巫女做梦',
  'mimikaki-kanojo': '掏耳女友',
  'mimikano': '掏耳女友',
  'mimikiss': '耳朵亲吻',
  'mirage': '幻影',
  'mischievous-submissive': '调皮的顺从型',
  'missing': '失踪',
  'mistress-maid': '女主人女仆',
  'moan-imitation': '呻吟模仿',
  'mob-sex': '路人群交',
  'moe': '萌',
  'molestation': '痴汉猥亵',
  'mommie': '妈妈',
  'monmusu-series': '魔物娘系列',
  'monochrome': '黑白',
  'mononoke-in-love-series': '与妖怪恋爱系列',
  'monster': '怪物',
  'monster-musume': '魔物娘',
  'multi-monster-mega-breasts': '多怪物巨乳',
  'muscular': '肌肉型',
  'mutual-unrequited-love': '互相单恋',
  'my-darling': '我的亲爱的',
  'my-partner': '我的伴侣',
  'my-secretary-series': '我的秘书系列',
  'my-sweet-darlin': '我的甜心',
  'my-sweet-lord': '我的甜心主人',
  'mysterious-soothing': '神秘治愈',
  'naked-co-sleeping-series': '裸体同睡系列',
  'naked-punishment': '裸体惩罚',
  'natural-airhead': '天然呆',
  'naughty': '调皮色色',
  'naughty-hero': '色色英雄',
  'naughty-lewd': '调皮淫荡',
  'necogurashi': '与猫生活',
  'nekomimi-cat-ears': '猫耳',
  'nekomimimi': '猫耳',
  'nekonomimi': '猫耳',
  'nekonomimiko': '猫耳娘',
  'nipple-fondling': '揉乳头',
  'nipple-licking': '舔乳头',
  'nipple-penetration': '乳头插入',
  'nipple-play': '乳头玩法',
  'nipple-teasing': '挑逗乳头',
  'nipple-teasing-series': '挑逗乳头系列',
  'nipple-teasing-works': '挑逗乳头作品',
  'nipple-training-by-twin-sisters': '双胞胎姐妹乳头调教',
  'nipples-areola': '乳头/乳晕',
  'no-male': '无男性',
  'no-penetrative-sex': '无插入性交',
  'no-pubic-hair': '无阴毛',
  'no-reverse': '无逆推',
  'non-fiction-real-story': '非虚构真实故事',
  'non-human': '非人类',
  'non-human-series': '非人类系列',
  'non-verbal-affection-series': '无言的爱意系列',
  'nonhuman-monster-girl': '非人魔物娘',
  'not-aware-of-being-hypnotized': '不知自己被催眠',
  'not-human-series-all-ages': '非人类系列·全年龄',
  'nyan-nyan': '喵喵',
  'nymphos-who-make-you-cum-in-x-seconds': '几秒让你射的痴女',
  'occult': '灵异神秘学',
  'office-workplace': '办公室职场',
  'offline-mating-with-cosplayer': '与Coser线下交配',
  'ol': '办公室女郎',
  'older-stepsister': '继姐',
  'omegaverse': 'ABO世界观',
  'on-transferring-to-an-isolated-island': '转学到孤岛',
  'onahole': '飞机杯',
  'onani-helper': '自慰助手',
  'one-sided-domination-by-non-human-girls': '非人少女单方面支配',
  'one-x-shota-voice-drama': '姐姐×正太语音剧',
  'oneesan': '姐姐',
  'oneesan-older-girl-older-sister': '大姐姐',
  'onenightlove': '一夜情',
  'onesan-gives-affectionate-torments': '姐姐的宠爱折磨',
  'onesan-voice': '姐姐的声音',
  'oral-cumshot': '口内射精',
  'ordered-compelled': '命令强迫',
  'orgy-artwork': '群交作品',
  'orgy-sex': '群交',
  'otoko-no-ko': '伪娘',
  'otoko-no-ko-climax': '伪娘高潮',
  'otoko-no-ko-masturbation': '伪娘自慰',
  'otome': '乙女',
  'outdoor': '户外',
  'outdoor-exposure': '户外露出',
  'outdoor-sex': '户外性交',
  'oyakodon': '母女丼',
  'paid-date-confessions': '付费约会告白',
  'paradise': '乐园',
  'partner-swapping': '换伴侣',
  'pe-uniform': '体操服',
  'pectorals-man-boobs': '胸肌/男乳',
  'peeing-oneself': '尿裤子失禁',
  'personality-excretion': '人格排泄',
  'personification': '拟人化',
  'pervertification-brainwashing': '变态化洗脑',
  'petite': '娇小',
  'petrifaction': '石化',
  'phimosis': '包茎',
  'phimosis-masturbation-assistance': '包茎自慰辅助',
  'piercings-accessories': '穿刺饰品',
  'pig-nose-maniacs': '猪鼻狂热者',
  'pillow-talk-lewd-slut': '枕边话·淫荡荡妇',
  'pillow-talk-the-wedding-night': '枕边话·新婚夜',
  'plain-girl-turns-into-a-tan-gyal-slut': '朴素女孩变成黑皮辣妹荡妇',
  'playboy': '花花公子',
  'please-eat-me': '请吃掉我',
  'pleasure-corruption': '快感堕落',
  'police-detective': '警察/侦探',
  'porngay': '色情男同',
  'positive-affirmation-talks': '肯定鼓励话语',
  'postcum-teasing-consecutive-ejaculation-audio': '射后挑逗连续射精音频',
  'power-bottom': '强势受',
  'pre-mature-ejaculation-rta-champion': '早泄RTA冠军',
  'precocious-bitch-sadist-imouto': '早熟荡妇抖S妹妹',
  'predictable-story': '可预测剧情',
  'pregnant-woman': '孕妇',
  'prem-jac-gene-eradication-plan': '早泄基因根除计划',
  'premium-foley-series': '高级拟音系列',
  'prince-royalty': '王子/王室',
  'prone-bone': '俯卧后入式',
  'prostate-massage': '前列腺按摩',
  'prostitution-paid-dating': '卖淫/付费约会',
  'protected-by-a-vampire-in-the-demon-realm': '在魔界被吸血鬼保护',
  'pubic-hair-armpit-hair': '阴毛/腋毛',
  'public-xxx': '公共场所色色',
  'pure-love': '纯爱',
  '1-week-masturbation': '一周自慰',
  '10minutes': '10分钟',
  '3000-registered-commemorative-works': '注册3000纪念作品',
  '3d-works': '3D作品',
  'queen-princess': '女王公主',
  'quiet-sleep': '安静睡眠',
  'r-15': 'R15',
  'r-15-audio': 'R15音频',
  'r-18-healing-cure-series': 'R18治愈系列',
  'radioero': '色情广播',
  'rain-and-heart-sounds': '雨声与心跳声',
  'rainy-day': '雨天',
  'real-elder-brother': '亲哥哥',
  'real-elder-sister': '亲姐姐',
  'real-experience-series': '真实体验系列',
  'real-masturbation': '真实自慰',
  'real-seduction': '真实诱惑',
  'real-vomiting': '真实呕吐',
  'realistic-financial-domination': '现实向金钱支配',
  'realistic-sex': '现实向性爱',
  'reasonable-pack': '超值合集',
  'red-light-green-light': '红灯绿灯游戏',
  'relative-matter': '亲属题材',
  'relax-and-be-healed': '放松治愈',
  'relaxation-delivery': '上门放松服务',
  'relaxing-ejaculation-control': '放松射精控制',
  'rental-sex-boyfriend': '租借男友',
  'results-of-my-confession-of-love': '告白结果',
  'reverse-anal': '反向肛交',
  'reverse-cuckoldry': '逆寝取',
  'reverse-harem': '逆后宫',
  'reverse-living-with-isekai-fantasy-denizen': '与异世界居民反向同居',
  'reverse-ntr': '逆NTR',
  'reverse-rape': '逆推强迫',
  'reverse-rped-with-gusto-doujin-voice-for-masochists': '被强迫的受虐向同人音声',
  'reversible': '攻受可逆',
  'rimjob': '舔肛',
  'rpg-maker': 'RPG制作大师',
  'rubber': '橡胶',
  'ruined-orgasm': '高潮破坏',
  'rural-jk': '乡下JK',
  'ryona-brutal': '残虐凌辱',
  's-ukebena-f-utanari-fantasy-fap-support': 'S受扶他幻想自慰辅助',
  'sailor-style-uniform': '水手服',
  'salaried-worker': '上班族',
  'same-sex-physical-contact-male': '男性同性身体接触',
  'scary-series': '恐怖系列',
  'scatology': '排泄物癖',
  'school-academy': '学校学院',
  'school-council': '学生会',
  'school-nurse': '校医护士',
  'school-swimwear': '学校泳装',
  'scottish-fables': '苏格兰寓言',
  'screaming': '尖叫',
  'second-round': '第二轮',
  'secret-fondling': '秘密爱抚',
  'secretary': '秘书',
  'seduction': '诱惑',
  'seduction-peaceful-sleep-cumsuckery': '诱惑安眠榨精',
  'seductive-means': '诱惑手段',
  'seductive-submissive': '诱惑型受',
  'seinen': '青年向',
  'seishun-ecchi': '青春色情',
  'selection': '精选合集',
  'self-swallowing': '自吞',
  'semen-paradise': '精液天堂',
  'senpai': '前辈',
  'sensory-deprivation': '感官剥夺',
  'sensory-hypnosis': '感官催眠',
  'serial-product': '系列作品',
  'serious': '严肃认真',
  'service': '服务侍奉',
  'service-dans-le-manoir': '庄园服务',
  'sex-change-transsexual': '性别转换',
  'sex-drive': '性欲',
  'sex-industry-soapland': '性产业泡泡浴',
  'sexual-bondage': '性束缚',
  'sexual-education-series': '性教育系列',
  'sexual-teasing': '性挑逗',
  'sexual-training': '性训练调教',
  'sexually-talented-android': '性技高超的机器人',
  'sexuanimal': '性兽',
  'sexy-sex-life-with-in-a-parallel-world': '平行世界性感生活',
  'sf': '科幻',
  'shame-humiliation': '羞耻羞辱',
  'shaming': '羞辱',
  'sharing-is-caring': '分享即关爱',
  'she-helps-the-whole-class-release-their-sexual-frustrations': '帮全班释放性欲',
  'she-likes-em-young': '她喜欢年轻的',
  'sheep-counting': '数羊',
  'sheeps-ear-cleaning-hq': '绵羊采耳',
  'shemale': '扶她',
  'shiny-rain': '闪亮的雨',
  'shojo-manga': '少女漫画',
  'shonen-manga': '少年漫画',
  'short-fap-focused-works': '短篇自慰特化作品',
  'short-hair': '短发',
  'short-hair-male': '短发男性',
  'short-skirt': '短裙',
  'short-time-story': '短时故事',
  'shrine-maiden': '巫女',
  'shrine-maiden-succubus-lure': '巫女魅魔诱惑',
  'shyness': '害羞',
  'simple-voice': '简单音声',
  'siritori': '文字接龙',
  'sister-days': '姐妹日常',
  'sister-in-law': '义姐妹',
  'sister-nun': '修女姐姐',
  'sisters': '姐妹',
  'situation': '情境',
  'situation-h': '色情情境',
  'situation-series': '情境系列',
  'situation-voice': '情境音声',
  'sky': '天空',
  'slave-girl': '女奴',
  'slaves-of-sisters-onaho': '姐妹的飞机杯奴隶',
  'sleep-aid': '助眠',
  'sleep-induction': '睡眠诱导',
  'sleep-sex': '睡眠性爱',
  'sleep-sharing-friend': '同睡朋友',
  'sleeping-sounds': '睡眠声音',
  'sleeping-together': '一起睡觉',
  'slender': '苗条纤细',
  'slightly-healing-series': '微治愈系列',
  'slime-girl': '史莱姆娘',
  'sloven-oneechan': '邋遢姐姐',
  'slow-slow-xxx': '慢慢来色情',
  'slutty-ladies': '放荡女性',
  'slutty-seduction-series': '放荡诱惑系列',
  'sm': 'SM调教',
  'smegma': '包皮垢',
  'socks': '袜子',
  'soft-biting': '轻咬',
  'soft-ecchi': '轻度色情',
  'soft-punishment-series': '温柔惩罚系列',
  'softcore-eroticism': '软色情',
  'soku-nyon': '即刻女体化',
  'sokunuki-ingo': '即拔淫语',
  'soothe-sleep-girl': '安抚入睡少女',
  'soothing-girl': '治愈少女',
  'soothing-girlfriend-series': '治愈女友系列',
  'soothing-society': '治愈系',
  'sound-of-sex': '性爱声音',
  'sound-sleeping-ear-cleaning-voice': '熟睡采耳音声',
  'sow-companion': '母猪伙伴',
  'space': '太空空间',
  'spanking': '打屁股',
  'sperm-management': '精子管理',
  'spoiled-and-cumsqueezed': '被宠爱榨精',
  'sports': '运动',
  'spunk-farm': '精液农场',
  'squeaking': '吱吱声',
  'squeezed-hero': '被榨的英雄',
  'squirting-gushing': '喷水潮吹',
  'ss': '短篇故事',
  'staying-at-home-with-niini': '与哥哥宅家',
  'stealthy': '偷偷摸摸',
  'stellar-calendar': '星历',
  'stout-and-sturdy': '结实强壮',
  'stretch-expansion': '拉伸扩张',
  'strong-willed-dominant': '强势攻',
  'strong-willed-submissive': '强势受',
  'study-shikoshiko': '学习自慰',
  'stun-gun': '电击枪',
  'submissive-female': '顺从女性',
  'subs': '字幕/受方',
  'successive-orgasms': '连续高潮',
  'succubus-hypnosis': '魅魔催眠',
  'succubus-incubus': '魅魔梦魔',
  'suit': '西装',
  'sumata': '素股',
  'sunny': '晴天',
  'supersize': '超大尺寸',
  'suspense': '悬疑',
  'swallowing': '吞咽',
  'sweet-as-sugar': '甜如糖',
  'sweet-love': '甜蜜恋爱',
  'sweet-lover': '甜蜜恋人',
  'sweet-lovey-dovey-sex-with-ryouka': '甜蜜恩爱性爱',
  'sweet-slowly-life': '甜蜜慢生活',
  'sweet-spoiling-and-scolding-service': '甜蜜宠溺与责骂服务',
  'sweety-sweet-series': '甜蜜系列',
  'tailjob': '尾巴性交',
  'tall-person': '高个子',
  'tanned-skin-suntan': '晒黑皮肤',
  'tantric-endurance': '密宗忍耐',
  'teachers': '教师',
  'technical-book': '技术书籍',
  'teens-love': '少女恋爱',
  'teeth-brushing': '刷牙',
  'temporary-pet': '临时宠物',
  'temptation-game': '诱惑游戏',
  'tempting-submissive-love-restraint': '诱惑顺从的爱之束缚',
  'tenko': '天狐',
  'tenshi-natural': '天然天使',
  'tentacle': '触手',
  'tentacled-capsule': '触手胶囊',
  'the-all-play': '全部玩法',
  'the-crossdresser': '女装者',
  'the-xth-section-of-pleasure-hell': '快乐地狱第X层',
  'thighjob': '腿交',
  'this-cute-voice-actress-is-my-girlfriend': '可爱声优是我的女友',
  'tickling-seduction': '挠痒诱惑',
  'time-rotor': '时间转子',
  'time-series': '时间系列',
  'time-stopping': '时间停止',
  'tiny-breasts': '小胸',
  'today-to-tonight': '从今天到今晚',
  'together-with-oneesan': '与姐姐一起',
  'tokyo-healing-place-side-road': '东京治愈之地小路',
  'too-needy-girlfriend': '太黏人的女友',
  'torture': '拷问折磨',
  'totally-dominant': '完全支配',
  'totally-happy': '完全幸福',
  'touch-feel': '触摸感受',
  'toys': '玩具',
  'trains': '电车',
  'trance-suggestion': '恍惚暗示',
  'trance-suggestion-voice': '恍惚暗示音声',
  'transformation': '变身转化',
  'transforming-girl': '变身少女',
  'trap': '伪娘陷阱',
  'true-voice-actress-series': '真声优系列',
  'ts-asmr': 'TS性转ASMR',
  'ts-series': 'TS性转系列',
  'tsurupeta': '平胸娇小',
  'tuning-fork': '音叉',
  'twin-jks': '双胞胎JK',
  'twin-schoolgirls-sweet-slow-jerk-off-series': '双胞胎女学生甜蜜慢速自慰系列',
  'twin-sisters-lodging': '双胞胎姐妹寄宿',
  'twin-tail': '双马尾',
  'twins': '双胞胎',
  'ultra-lewd-audio-with-bonus-art': '附赠插图的超淫乱音频',
  'unbirth': '逆分娩',
  'uncle-stepfather': '叔叔继父',
  'unescapism-heroine': '无法逃脱的女主角',
  'unknown': '未知',
  'unlucky-love': '不幸的爱',
  'upper-class-girl': '上流社会少女',
  'upskirt-spy-photo': '裙底偷拍',
  'urethra': '尿道',
  'urethra-insertion': '尿道插入',
  'urination-peeing': '排尿',
  'urophagi': '饮尿癖',
  'urophagia': '饮尿癖',
  'vanilla': '纯爱',
  'vanilla-sex': '纯爱性爱',
  'vanity': '虚荣',
  'veranda-girl': '阳台少女',
  'verbal-abuse': '言语辱骂',
  'verbal-brothel-frustr': '言语风俗店',
  'verbal-humiliation': '言语羞辱',
  'very-mean': '非常刻薄',
  'vibrator': '震动棒',
  'victimgirls': '受害少女',
  'video': '视频',
  'villain': '反派',
  'villainess': '女反派',
  'violation': '侵犯',
  'violence': '暴力',
  'virgin-female': '处女',
  'virgin-male': '处男',
  'virgin-onanism': '处男自慰',
  'voice-actress-masturbation': '声优自慰',
  'voice-audio-series': '音声音频系列',
  'voice-drama-for-masochists': '受虐向音声剧',
  'voice-dramas-for-extreme-masochists': '极端受虐向音声剧',
  'voice-works': '音声作品',
  'voices-of-seduction': '诱惑之声',
  'voluptuous-plump': '丰满肉感',
  'vomit': '呕吐',
  'voraphilia': '吞食癖',
  'vore': '吞食',
  'vs-lewd-girl-fap-support-battle': '对淫乱少女自慰辅助对决',
  'vtuber-original-production': 'VTuber原创制作',
  'wanko-doggy': '小狗式',
  'war-battlefield': '战争战场',
  'washing-machine-series': '洗衣机系列',
  'water-sounds': '水声',
  'weak-willed-dominant': '弱气攻',
  'welcome-back-girlfriend': '迎接回家的女友',
  'welcome-home-sex': '欢迎回家性爱',
  'whip-rope-candle': '鞭绳蜡烛',
  'whipping': '鞭打',
  'whisper-feel': '耳语感受',
  'whisper-girlfriend': '耳语女友',
  'whisper-house': '耳语小屋',
  'whisper-series': '耳语系列',
  'whispering-cumpump': '耳语榨精',
  'white-cat': '白猫',
  'white-coat': '白大褂',
  'wholesome': '健康纯爱',
  'widow': '寡妇',
  'wife-milf-series': '妻子熟女系列',
  'wind-chimes': '风铃',
  'womans-viewpoint': '女性视角',
  'womb-bank': '子宫银行',
  'womb-tattoo-lust-crest': '子宫纹身淫纹',
  'women-who-love-shota-virgins': '喜欢正太处男的女性',
  'womens-viewpoint': '女性视角',
  'working-woman': '职场女性',
  'wrestler-fighter': '摔跤手格斗家',
  'writing': '写作',
  'x': 'X',
  'xxxprince': '色情王子',
  'yaritai-houdai-harem': '想做就做的后宫',
  'you-mustnt-make-a-sound': '不许出声',
  'you-mustnt-say-a-word': '不许说话',
  'youkai': '妖怪',
  'young-man': '年轻男子',
  'younger-brother': '弟弟',
  'younger-dominant': '年下攻',
  'younger-stepsister': '义妹',
  'your-pure-girlfriend': '你的纯洁女友',
  'yours-personally': '专属于你',
  'youtube-works': 'YouTube作品',
  'yuki-onna': '雪女',
  'yuri-ecchi-audio-works': '百合色情音频作品',
  'yuri-erotic-ear-cleaning-voice': '百合色情采耳音声',
  'yuri-fuck-from-home': '在家百合性爱',
  'yuri-girls-love': '百合少女爱',
  'zanmai-series': '沉浸系列',
  'zenbu-series': '全部系列',
  'zombie': '僵尸',
};

/// 标签归一成 slug：DB 标签是英文名（Ear Licking 【耳舐め】），
/// 列表标签已是 slug。去括号、转小写、非字母数字换连字符。
String _jaTagSlug(String tag) => tag
    .replaceAll(RegExp(r'【[^】]*】'), '')
    .trim()
    .toLowerCase()
    .replaceAll(RegExp(r"['’]"), '')
    .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
    .replaceAll(RegExp(r'^-+|-+$'), '');

/// 标签显示名：词表命中显示中文，未知保留英文原文。
String _jaTagLabel(String tag) => _jaTagZh[_jaTagSlug(tag)] ?? tag;

/// 中文搜索词 -> slug：精确命中词表中文值（或别名）才映射，
/// 其余原样搜索（RJ 号/社团/声优/日文标题不受影响）。
String _jaSearchSlug(String query) {
  final q = query.trim();
  for (final e in _jaTagZh.entries) {
    if (e.value == q) return e.key;
  }
  return q;
}

/// ASMR 收藏/历史：只存 ASMR 作品，SharedPreferences JSON 持久化。
class _AsmrLibrary {
  static final changed = ValueNotifier<int>(0);
  // asmr.one 沿用旧键（备份兼容）；JapaneseASMR 独立键，两源不串。
  static String _favKey(String source) =>
      source == 'japaneseasmr' ? 'asmrJaFavorites' : 'asmrFavorites';
  static String _recentKey(String source) =>
      source == 'japaneseasmr' ? 'asmrJaRecent' : 'asmrRecent';
  // 解析缓存：收藏/历史页 build 与 isFavorite 反复调用时不重复
  // jsonDecode 整表（键仍是 ASMR 独立键，与其他分区互不串）。
  static final _parsed = <String, (String, List<_Work>)>{};

  static List<_Work> _load(LocalStore store, String key) {
    try {
      final raw = store.preferences.getString(key);
      if (raw == null || raw.isEmpty) return [];
      final hit = _parsed[key];
      if (hit != null && hit.$1 == raw) return [...hit.$2];
      final list = [
        for (final e in jsonDecode(raw) as List)
          if (e is Map) _Work(Map<String, dynamic>.from(e)),
      ];
      _parsed[key] = (raw, list);
      return [...list];
    } catch (_) {
      return [];
    }
  }

  static Future<void> _save(
    LocalStore store,
    String key,
    List<_Work> works,
  ) async {
    await store.preferences.setString(
      key,
      jsonEncode([for (final w in works) w.json]),
    );
    changed.value++;
    store.sectionLibraryChanged();
  }

  static List<_Work> favorites(
    LocalStore store, [
    String source = 'japaneseasmr',
  ]) => _load(store, _favKey(source));
  static List<_Work> recent(
    LocalStore store, [
    String source = 'japaneseasmr',
  ]) => _load(store, _recentKey(source));
  static bool isFavorite(LocalStore store, _Work work) =>
      favorites(store, work.source).any((w) => w.id == work.id);

  static Future<bool> toggleFavorite(LocalStore store, _Work work) async {
    final list = favorites(store, work.source);
    final exists = list.any((w) => w.id == work.id);
    if (exists) {
      list.removeWhere((w) => w.id == work.id);
    } else {
      list.insert(0, work);
    }
    await _save(store, _favKey(work.source), list);
    return !exists;
  }

  static Future<void> recordRecent(LocalStore store, _Work work) async {
    final list = recent(store, work.source)
      ..removeWhere((w) => w.id == work.id);
    list.insert(0, work);
    await _save(store, _recentKey(work.source), list.take(100).toList());
  }
}

/// 「我的-最近观看」ASMR 横排：只读 asmrRecent，与其他分区互不串台。
/// 样式对齐漫画/动漫 SectionRecentRow 横排卡片。
/// ASMR 是限制级分区：与漫画/动漫共用 CoverBlurScope，
/// 开屏模糊「仅限制级」/「全部」时自动模糊，眼睛开关全局同步
/// （手动关临时看清、再点恢复模糊，与其他分区一致）。
bool _asmrBlurred(BuildContext context) =>
    CoverBlurScope.of(context)?.sectionBlurred ?? false;

Widget _maybeBlurAsmrCover(BuildContext context, Widget child) {
  if (!_asmrBlurred(context)) return child;
  return ClipRect(
    child: SizedBox.expand(
      child: RepaintBoundary(
        child: ImageFiltered(
          imageFilter: ui.ImageFilter.blur(
            sigmaX: 18,
            sigmaY: 18,
            tileMode: ui.TileMode.clamp,
          ),
          child: child,
        ),
      ),
    ),
  );
}

/// 头顶眼睛开关：与短剧/漫画/动漫同一全局状态。
Widget _asmrBlurToggle(BuildContext context, LocalStore store) {
  if (!store.blurCoversButton) return const SizedBox.shrink();
  final blur = CoverBlurScope.of(context);
  if (blur == null) return const SizedBox.shrink();
  final on = blur.mode != CoverBlur.off;
  return IconButton(
    tooltip: on ? '显示封面' : '模糊封面',
    icon: Icon(on ? Icons.visibility_off_outlined : Icons.visibility_outlined),
    onPressed: blur.onToggle,
  );
}

class AsmrRecentRow extends StatelessWidget {
  const AsmrRecentRow({super.key, required this.store});
  final LocalStore store;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
    valueListenable: _AsmrLibrary.changed,
    builder: (context, _, _) {
      final items = _AsmrLibrary.recent(
        store,
        'japaneseasmr',
      ).take(20).toList();
      if (items.isEmpty) {
        return const Padding(
          padding: EdgeInsets.symmetric(horizontal: 16),
          child: Text('还没有 ASMR 观看记录'),
        );
      }
      const width = 168.0;
      const coverHeight = width * 3 / 4;
      return SizedBox(
        height: coverHeight + 50,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          scrollCacheExtent: const ScrollCacheExtent.pixels(800),
          padding: const EdgeInsets.symmetric(horizontal: 16),
          itemCount: items.length,
          separatorBuilder: (_, _) => const SizedBox(width: 10),
          itemBuilder: (context, i) {
            final w = items[i];
            return RepaintBoundary(
              child: SizedBox(
                width: width,
                child: InkWell(
                  onTap: () => Navigator.of(context, rootNavigator: true).push(
                    MaterialPageRoute<void>(
                      builder: (_) => _AsmrDetail(work: w, store: store),
                    ),
                  ),
                  borderRadius: BorderRadius.circular(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(14),
                        child: SizedBox(
                          width: width,
                          height: coverHeight,
                          child: _maybeBlurAsmrCover(
                            context,
                            _asmrCover(
                              w.cover,
                              fit: BoxFit.cover,
                              cacheWidth: 480,
                              errorBuilder: (_, _, _) => const ColoredBox(
                                color: Colors.black26,
                                child: Icon(Icons.headphones_rounded),
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        w.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      );
    },
  );
}

Widget _badge(String text) => Container(
  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
  decoration: BoxDecoration(
    color: Colors.black54,
    borderRadius: BorderRadius.circular(8),
  ),
  child: Text(text, style: const TextStyle(color: Colors.white, fontSize: 12)),
);

Widget _chip(String text, Color color, {VoidCallback? onTap}) => Material(
  color: color,
  borderRadius: BorderRadius.circular(10),
  child: InkWell(
    onTap: onTap,
    borderRadius: BorderRadius.circular(10),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Text(text, style: const TextStyle(fontSize: 12)),
    ),
  ),
);

class AsmrPage extends StatefulWidget {
  const AsmrPage({super.key, required this.store, this.subTab = 0});
  final LocalStore store;

  /// 0 ASMR / 1 收藏 / 2 历史（共用底栏控制，同漫画/动漫）。
  final int subTab;
  @override
  State<AsmrPage> createState() => _AsmrPageState();
}

final _orderCache = <String, List<_Work>>{};

const _orders = ['all', 'latest', 'nsfw', 'sfw', 'extreme', 'requested'];

/// 轮盘每日精选：以当天日期（年月日）为种子，从 NSFW+Extreme 池里
/// 确定性洗牌挑 8 部。当天种子不变，刷新/重进（缓存恢复）选出的
/// 都是同一批；第二天种子变，自动换一批。池子不足 8 部时回退全部。
const _heroCount = 8;

int _daySeed(DateTime day) => day.year * 10000 + day.month * 100 + day.day;

/// 确定性伪随机（splitmix32）：同种子必出同序列，不依赖
/// dart:math Random 的实现细节，跨版本/重启结果一致。
class _SeededRandom {
  _SeededRandom(int seed) : _state = seed & 0xFFFFFFFF;
  int _state;

  int nextInt(int max) {
    _state = (_state + 0x9E3779B9) & 0xFFFFFFFF;
    var z = _state;
    z = ((z ^ (z >> 16)) * 0x21F0AAAD) & 0xFFFFFFFF;
    z = ((z ^ (z >> 15)) * 0x735A2D97) & 0xFFFFFFFF;
    z ^= z >> 15;
    return z % max;
  }
}

List<_Work> _dailyHeroWorks(Iterable<_Work> pool, int seed) {
  // NSFW/Extreme 两池合并去重，并按 id 排序定序：池子排名顺序
  // 刷新时浮动也不改变洗牌输入，同日同池必选出同一批。
  final byId = <int, _Work>{};
  for (final w in pool) {
    byId.putIfAbsent(w.id, () => w);
  }
  final items = byId.values.toList()..sort((a, b) => a.id.compareTo(b.id));
  if (items.length <= _heroCount) return items;
  final rng = _SeededRandom(seed);
  // Fisher-Yates 种子洗牌。
  for (var i = items.length - 1; i > 0; i--) {
    final j = rng.nextInt(i + 1);
    final tmp = items[i];
    items[i] = items[j];
    items[j] = tmp;
  }
  return items.take(_heroCount).toList();
}

/// 第一页持久化缓存：进分区先显示缓存，后台静默刷新替换，不转圈。
/// 只存用到的字段（标签历史等大字段剔除），SharedPreferences 不臃肿。
Map<String, dynamic> _slimJson(_Work w) => {
  'id': w.id,
  '_source': w.source,
  'title': w.title,
  'name': w.circle,
  'mainCoverUrl': w.json['mainCoverUrl'],
  'thumbnailCoverUrl': w.json['thumbnailCoverUrl'],
  'duration': w.duration,
  'source_id': w.rj,
  'release': w.release,
  'dl_count': w.dlCount,
  'rate_average_2dp': w.rate,
  'vas': [
    for (final v in w.vas) {'name': v},
  ],
  'tags': [
    for (final t in w.tags) {'name': t},
  ],
};

List<_Work> _readPersisted(LocalStore store, String order) {
  try {
    final raw = store.preferences.getString('asmrPageCache.$order');
    if (raw == null || raw.isEmpty) return [];
    return [
      for (final e in jsonDecode(raw) as List)
        if (e is Map) _Work(Map<String, dynamic>.from(e)),
    ];
  } catch (_) {
    return [];
  }
}

void _persistFirstPage(LocalStore store, String order, List<_Work> list) {
  if (list.isEmpty) return;
  unawaited(
    store.preferences.setString(
      'asmrPageCache.$order',
      jsonEncode([for (final w in list.take(20)) _slimJson(w)]),
    ),
  );
}

/// JapaneseASMR 源：WordPress 站，REST 需登录，走页面 HTML 解析
/// （与模块 main.js parseList/parseDetail 同规则）。请求带浏览器
/// UA+Referer（无头 Cloudflare 403），走同一 _client 跟随代理勾选。
/// JA 请求队列：排序 POST 服务端实测 ~9 秒才回（热门/推荐/发售
/// 不可缓存），此前后台预加载串行 3 路要 ~27 秒才齐，用户切到
/// 没预加载好的分区就干等。现后台 2 路并发（不再 4 路突发，
/// 查询串 GET 已改 POST 不触发 Cloudflare 挑战），用户正在看的
/// 列表/详情/翻页走优先通道直接发；同路径在途去重，预加载和
/// 切分区撞同一页只发一次请求。
final _jaJobs = <({String path, Completer<String> done})>[];
var _jaRunning = 0;
var _jaPriorityRunning = 0;
final _jaHtmlInFlight = <String, Future<String>>{};

/// Cloudflare 403 冷却：任一路（核心指纹/直连）撞 403 后，
/// 全局暂停新请求几秒再发。此前翻页 403 后 0.4/1 秒快速
/// 重试、同时预加载四栏+详情预取还在突发请求，越撞越拦，
/// 第二页直接报「HTTP 403（Cloudflare 拦截）」。
DateTime? _jaCooldownUntil;

/// 镜像域名轮换：源站没有官方独立镜像站（japaneseasmr.org
/// 等是仿冒克隆站，不用），可轮换的是本站主域名与 www
/// 域名（同一站、模块白名单内）。撞 403/断连自动换下一个
/// 域名重试，成功后记住该域名后续先走它；验证页也开
/// 当前域名，cf_clearance 与请求域名对齐。
var _jaHostIndex = 0;

String _jaCurrentHost(JapaneseAsmrModuleConfig config) =>
    config.hosts[_jaHostIndex % config.hosts.length];

void _jaNote403() {
  final until = DateTime.now().add(const Duration(seconds: 3));
  if (_jaCooldownUntil == null || until.isAfter(_jaCooldownUntil!)) {
    _jaCooldownUntil = until;
  }
}

Future<void> _jaWaitCooldown() async {
  final until = _jaCooldownUntil;
  if (until == null) return;
  final wait = until.difference(DateTime.now());
  if (wait > Duration.zero) await Future<void>.delayed(wait);
}

bool _jaIs403(Object e) =>
    e.toString().contains('403') ||
    e.toString().contains('429') ||
    e.toString().contains('Cloudflare') ||
    e.toString().contains('Just a moment');

/// 手动验证入口判定：直连撞 403 后改走核心重试，核心因
/// japaneseasmr 站源被禁用（不作短剧源显示）抛「当前用户
/// 没有此操作权限」，把真正的 403 盖住，错误里没有 403/
/// Cloudflare 字样，按钮就不显示。权限文案在 ASMR 分区
/// 同样按被拦处理、显示入口。不能并进 _jaIs403：核心每次
/// 先试都会抛权限文案，并进去会次次触发 3 秒冷却拖慢直连。
bool _jaNeedsVerify(String error) =>
    _jaIs403(error) ||
    error.contains('当前用户没有此操作权限') ||
    error.contains("isn't allowed to do this");

/// 站点 Cookie 保存：浏览器靠 Cookie 保持 Cloudflare 放行
/// 状态，Dart HttpClient 默认不存，每次翻页都是「新访客」，
/// 更容易被判机器人。保存响应 Set-Cookie 后续请求带上。
final _jaCookies = <String, String>{};
var _jaCookiesLoaded = false;
var _jaCookiesPushed = false;

/// Cookie 持久化：此前只存内存，重启 App 就丢 cf_clearance，
/// 刚验证过一会又要验证。落 SharedPreferences，启动恢复后
/// 再回传核心（核心 verifiedCookies 也是内存态），直连与
/// 核心指纹两路都带上。凭证本身仍会过期/换 IP 失效。
void _jaLoadCookies(LocalStore store) {
  if (_jaCookiesLoaded) return;
  _jaCookiesLoaded = true;
  try {
    final raw = store.preferences.getString('asmr.jaCookies.v1');
    if (raw == null || raw.isEmpty) return;
    final map = jsonDecode(raw) as Map<String, dynamic>;
    map.forEach((k, v) {
      if (v is String && v.isNotEmpty) _jaCookies[k] = v;
    });
  } catch (_) {}
}

void _jaSaveCookies() {
  final store = _jaStore;
  if (store == null) return;
  unawaited(
    store.preferences.setString('asmr.jaCookies.v1', jsonEncode(_jaCookies)),
  );
}

void _jaSetCookie(String name, String value) {
  if (name.isEmpty || value.isEmpty) return;
  if (_jaCookies[name] == value) return;
  _jaCookies[name] = value;
  _jaSaveCookies();
}

String get _jaCookieHeader =>
    _jaCookies.entries.map((e) => '${e.key}=${e.value}').join('; ');

/// 把已保存 Cookie 回传核心，核心请求才带 cf_clearance。
Future<void> _jaPushCookiesToCore() async {
  final repo = _jaRepo;
  if (repo == null || _jaCookies.isEmpty) return;
  try {
    final config = await JapaneseAsmrModuleConfig.current();
    // 两个镜像域名都回传：核心轮换到哪个域名都带 cf_clearance。
    for (final host in config.hosts) {
      await repo.setVerifiedCookies('https://$host/', _jaCookieHeader);
    }
  } catch (_) {}
}

/// JA 核心模块通道：列表/详情/搜索经核心
/// catalog/detail 调内置 japaneseasmr 模块的
/// host.fetch 指纹连接（用户 japanese-asmr 模块同款，
/// 真机能走通）；Dart 直连只作核心失败兜底。
AppRepository? _jaRepo;
LocalStore? _jaStore;

void _captureJaRepo(BuildContext context, LocalStore store) {
  _jaRepo = AppScope.of(context).repository;
  _jaStore = store;
  _jaLoadCookies(store);
  if (!_jaCookiesPushed && _jaCookies.isNotEmpty) {
    _jaCookiesPushed = true;
    unawaited(_jaPushCookiesToCore());
  }
}

Future<AppRepository> _jaCoreRepo() async {
  final repo = _jaRepo;
  final store = _jaStore;
  if (repo == null || store == null) {
    throw StateError('JA 核心仓库未就绪');
  }
  await ensureJapaneseAsmrCoreModule(repo, store);
  return repo;
}

_Work _jaWorkFromDrama(Drama d) {
  var vas = <String>[];
  var tags = d.tags;
  try {
    final extra = jsonDecode(d.description) as Map<String, dynamic>;
    vas = (extra['vas'] as List? ?? const []).whereType<String>().toList();
    final t = (extra['tags'] as List? ?? const []).whereType<String>().toList();
    if (t.isNotEmpty) tags = t;
  } catch (_) {}
  final id = int.tryParse(d.sourceId.replaceFirst('ja:', '')) ?? 0;
  _registerJaCoverDrama(d);
  return _Work({
    'id': id,
    '_dramaId': d.id,
    '_source': 'japaneseasmr',
    'title': d.title,
    'name': d.category,
    'mainCoverUrl': d.cover,
    'source_id': d.badge,
    'vas': [
      for (final v in vas) {'name': v},
    ],
    'tags': [
      for (final t in tags) {'name': t},
    ],
    'duration': 0,
  });
}

Future<List<_Work>> _jaCoreCatalog(String order, int page) async {
  await _jaWaitCooldown();
  final repo = await _jaCoreRepo();
  try {
    final result = await repo.catalog(
      'japaneseasmr',
      page: page,
      category: order,
    );
    return result.items.map(_jaWorkFromDrama).toList();
  } catch (e) {
    if (_jaIs403(e)) _jaNote403();
    rethrow;
  }
}

Future<List<_Work>> _jaCoreSearch(String query, int page) async {
  await _jaWaitCooldown();
  final repo = await _jaCoreRepo();
  try {
    final result = await repo.catalog('japaneseasmr', page: page, query: query);
    return result.items.map(_jaWorkFromDrama).toList();
  } catch (e) {
    if (_jaIs403(e)) _jaNote403();
    rethrow;
  }
}

/// JA 搜索/点标签统一入口：核心 search 返回空（不抛错）时此前
/// 直接空白、还把空结果缓存住，点标签永远一片空白。现核心
/// 空/失败都落直连搜索；标签是 slug（whispering/oho-voice）
/// 再落站内标签归档页 /tag/{slug}/；带【日文】的 DB 标签
/// （Submissive Man 【男性受け】）简化后再搜一次。
Future<List<_Work>> _jaSearchWorks(String query, int page) async {
  final q = _jaSearchSlug(query);
  // 几路都撞 403 时把 403 抛给页面显示手动验证入口；
  // 此前一律返回空列表，搜索页只显示「没有搜到」。
  Object? blocked;
  void note(Object e) {
    if (_jaIs403(e)) blocked = e;
  }

  // 直连已撞 403：同站其他路径照样拦，不再逐个慢试，
  // 立马抛给页面出手动验证按钮。
  void noteDirect(Object e) {
    note(e);
    if (_jaIs403(e)) throw e;
  }

  try {
    final core = await _jaCoreSearch(q, page);
    if (core.isNotEmpty) return core;
  } catch (e) {
    note(e);
  }
  final config = await JapaneseAsmrModuleConfig.current();
  Future<List<_Work>> direct(String path) async =>
      _parseJaList(await _jaHtml(path, priority: true));
  // 标签 slug 必须先走标签归档页：站内 /search/{slug}/ 只搜
  // 标题，生僻标签只回 1~2 条就翻到底，归档页却有几十页，
  // 此前搜索非空就不落归档页，用户看到「没有更多了」其实还有。
  if (RegExp(r'^[a-z0-9][a-z0-9-]*$').hasMatch(q)) {
    try {
      final found = await direct(
        page <= 1 ? '/tag/$q/' : '/tag/$q/page/$page/',
      );
      if (found.isNotEmpty) return found;
    } catch (e) {
      note(e);
    }
  }
  try {
    final found = await direct(config.searchPath(q, page));
    if (found.isNotEmpty) return found;
  } catch (e) {
    note(e);
  }
  final simple = q
      .replaceAll(RegExp(r'【[^】]*】'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (simple.isNotEmpty && simple != q) {
    try {
      final found = await direct(config.searchPath(simple, page));
      if (found.isNotEmpty) return found;
    } catch (e) {
      noteDirect(e);
    }
    final slug = simple.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-');
    if (RegExp(r'^[a-z0-9][a-z0-9-]*[a-z0-9]$').hasMatch(slug)) {
      try {
        return await direct(
          page <= 1 ? '/tag/$slug/' : '/tag/$slug/page/$page/',
        );
      } catch (e) {
        note(e);
      }
    }
  }
  if (blocked != null) throw blocked!;
  return const [];
}

Future<
  ({
    List<_Track> tracks,
    List<String> tags,
    String rj,
    String circle,
    List<String> vas,
  })
>
_jaCoreDetail(_Work work) async {
  final repo = await _jaCoreRepo();
  final config = await JapaneseAsmrModuleConfig.current();
  final detail = await repo.detail(
    Drama(
      id: 'ja:${work.id}',
      source: 'japaneseasmr',
      sourceId: 'ja:${work.id}',
      title: work.title,
      cover: work.cover,
    ),
  );
  final mapped = _jaWorkFromDrama(detail.drama);
  final headers = {'User-Agent': config.userAgent, 'Referer': config.referer};
  return (
    tracks: [
      for (final e in detail.episodes)
        if ((e.raw['pageUrl'] as String? ?? '').isNotEmpty)
          _Track(
            e.title,
            e.raw['pageUrl'] as String,
            (e.raw['duration'] as num?)?.toInt() ?? 0,
            headers: headers,
            start: (e.raw['start'] as num?)?.toInt() ?? 0,
          ),
    ],
    tags: mapped.tags,
    rj: mapped.rj,
    circle: mapped.circle,
    vas: mapped.vas,
  );
}

Future<String> _jaHtml(String path, {bool priority = false, int attempts = 3}) {
  final inFlight = _jaHtmlInFlight[path];
  if (inFlight != null) {
    // 用户正看的页撞上还在排队的预加载：把那路提前直接发，
    // 不让用户陪预加载排队。
    if (priority) {
      final queued = _jaJobs.indexWhere((j) => j.path == path);
      if (queued >= 0) {
        final job = _jaJobs.removeAt(queued);
        _jaPriorityRunning++;
        _jaHtmlOnce(path, attempts: attempts, priority: true)
            .then(job.done.complete, onError: job.done.completeError)
            .whenComplete(() {
              _jaPriorityRunning--;
              _pumpJaQueue();
            });
      }
    }
    return inFlight;
  }
  final Future<String> future;
  if (priority) {
    _jaPriorityRunning++;
    future = _jaHtmlOnce(path, attempts: attempts, priority: true).whenComplete(
      () {
        _jaPriorityRunning--;
        _pumpJaQueue();
      },
    );
  } else {
    final done = Completer<String>();
    _jaJobs.add((path: path, done: done));
    _pumpJaQueue();
    future = done.future;
  }
  _jaHtmlInFlight[path] = future;
  return future.whenComplete(() => _jaHtmlInFlight.remove(path));
}

void _pumpJaQueue() {
  // 优先请求在跑时后台不开新路，把带宽/服务端让给用户正看的页；
  // 无优先请求时后台只 1 路预加载：2 路+核心指纹+详情预取
  // 突发曾把翻页撞进 Cloudflare 403，降速换稳定。
  while (_jaPriorityRunning == 0 && _jaRunning < 1 && _jaJobs.isNotEmpty) {
    _jaRunning++;
    final job = _jaJobs.removeAt(0);
    // 预加载只试 2 次：失败静默保留缓存，不长时间占队列。
    _jaHtmlOnce(
      job.path,
      attempts: 2,
    ).then(job.done.complete, onError: job.done.completeError).whenComplete(() {
      _jaRunning--;
      _pumpJaQueue();
    });
  }
}

Future<String> _jaHtmlOnce(
  String path, {
  int attempts = 3,
  bool priority = false,
}) async {
  // 与封面同一路由优先级：发请求前读好手机系统代理。
  await VpnController.instance.refreshSystemProxy();
  final config = await JapaneseAsmrModuleConfig.current();
  Object? last;
  // 镜像轮换：每次尝试换下一个域名（主域名/www）。优先请求
  // 每个域名只试一次、换域名只等 300ms，两个都不过立马抛
  // 给页面显示手动验证，不慢等；后台仍长退避降速。
  final total = priority ? config.hosts.length : attempts;
  final startIndex = _jaHostIndex;
  for (var attempt = 0; attempt < total; attempt++) {
    final hostIndex = (startIndex + attempt) % config.hosts.length;
    final host = config.hosts[hostIndex];
    if (attempt > 0) {
      // 403/挑战长退避（2.5 秒、5 秒）：快速重试只会让
      // Cloudflare 把 IP 判得更死；普通网络错误短退避。
      // 优先请求换镜像域名不等长退避，只间隔 300ms。
      final challenged = last != null && _jaIs403(last);
      await Future<void>.delayed(
        priority
            ? const Duration(milliseconds: 300)
            : challenged
            ? Duration(milliseconds: attempt == 1 ? 2500 : 5000)
            : Duration(milliseconds: attempt == 1 ? 400 : 1000),
      );
    }
    // 其他路刚撞 403 时先冷却，不跟着一起撞。用户正看的
    // 优先请求不等冷却：刷新撞 403 要立马出手动验证按钮，
    // 不慢等几秒才显示。
    if (!priority) await _jaWaitCooldown();
    try {
      // POST:/|a=b 形式：排序参数走 POST 表单，避开 Cloudflare
      // 对查询串的 403（WordPress 读 $_REQUEST，效果同 GET）。
      var reqPath = path;
      String? formBody;
      if (reqPath.startsWith('POST:')) {
        final rest = reqPath.substring(5);
        final bar = rest.indexOf('|');
        reqPath = rest.substring(0, bar);
        formBody = rest.substring(bar + 1);
      }
      final uri = Uri.parse('https://$host$reqPath');
      final client = priority ? _jaPriorityClient : _jaClient;
      final req =
          await (formBody == null ? client.getUrl(uri) : client.postUrl(uri))
              .timeout(const Duration(seconds: 8));
      req.followRedirects = true;
      req.maxRedirects = 5;
      // 完整浏览器请求头：真机 5G 直连只带 UA+Referer 时
      // Cloudflare 更容易判机器人拦下。
      req.headers.set('User-Agent', config.userAgent);
      req.headers.set('Referer', 'https://$host/');
      req.headers.set(
        'Accept',
        'text/html,application/xhtml+xml,application/xml;q=0.9,'
            'image/avif,image/webp,image/apng,*/*;q=0.8',
      );
      req.headers.set('Accept-Language', 'ja,en-US;q=0.9,en;q=0.8');
      req.headers.set(
        'sec-ch-ua',
        '"Chromium";v="130", "Google Chrome";v="130", "Not?A_Brand";v="99"',
      );
      req.headers.set('sec-ch-ua-mobile', '?1');
      req.headers.set('sec-ch-ua-platform', '"Android"');
      req.headers.set('Sec-Fetch-Dest', 'document');
      req.headers.set('Sec-Fetch-Mode', 'navigate');
      req.headers.set('Sec-Fetch-Site', 'same-origin');
      req.headers.set('Sec-Fetch-User', '?1');
      req.headers.set('Upgrade-Insecure-Requests', '1');
      if (_jaCookies.isNotEmpty) {
        req.headers.set('Cookie', _jaCookieHeader);
      }
      if (formBody != null) {
        req.headers.contentType = ContentType(
          'application',
          'x-www-form-urlencoded',
        );
        req.write(formBody);
      }
      final HttpClientResponse res;
      final String body;
      try {
        res = await req.close().timeout(const Duration(seconds: 12));
        body = await res
            .transform(utf8.decoder)
            .join()
            .timeout(const Duration(seconds: 8));
      } catch (_) {
        // 超时必须 abort 释放连接池槽位，否则放弃的请求占死池子，
        // 后面的详情/翻页全排队转圈。
        req.abort();
        rethrow;
      }
      for (final cookie in res.cookies) {
        _jaSetCookie(cookie.name, cookie.value);
      }
      final challenged =
          body.contains('Just a moment') ||
          body.contains('challenges.cloudflare.com') ||
          body.contains('cf-chl');
      if (res.statusCode == 403 || res.statusCode == 429 || challenged) {
        _jaNote403();
      }
      if (res.statusCode != 200 || challenged) {
        throw HttpException(
          'JapaneseASMR HTTP ${res.statusCode}'
          '${challenged ? '（Cloudflare 拦截）' : ''} $path',
        );
      }
      if (body.length < 1000) {
        throw HttpException('JapaneseASMR 响应为空 $path');
      }
      // 记住成功的镜像域名，后续请求先走它。
      _jaHostIndex = hostIndex;
      return body;
    } catch (e) {
      last = e;
      // 优先请求撞 403 先换镜像域名再试一次，两个域名都
      // 不过才抛给页面显示手动验证按钮，不慢等长退避
      // （核心路已先自动试过）；后台仍长退避降速。
    }
  }
  throw last ?? Exception('JapaneseASMR 请求失败 $path');
}

/// 手动过验证：403 自动重试仍过不了时，打开网站 WebView
/// 让用户点 Cloudflare 验证框。通过后 Cookie（cf_clearance）
/// 合并进直连请求、清冷却，回来自动重试翻页。
Future<bool> _openJaVerify(BuildContext context, String path) async {
  final config = await JapaneseAsmrModuleConfig.current();
  var clean = path;
  if (clean.startsWith('POST:')) {
    clean = clean.substring(5).split('|').first;
  }
  if (!context.mounted) return false;
  final url = 'https://${_jaCurrentHost(config)}$clean';
  // 验证页与列表请求同一路由：App 内代理勾选 ASMR 时 WebView
  // 也走本地代理，不然 challenges.cloudflare.com 直连到不了、
  // 只报不兼容不给验证框；没开跟随手机代理/直连。
  final proxy = await verifyProxyFor('asmr', url);
  if (!context.mounted) return false;
  final ok = await Navigator.of(context, rootNavigator: true).push<bool>(
    MaterialPageRoute(
      builder: (_) =>
          _JaVerifyPage(url: url, userAgent: config.userAgent, proxy: proxy),
    ),
  );
  if (ok == true) {
    _jaCooldownUntil = null;
    _jaSaveCookies();
    // 此前只合并直连 Cookie，核心指纹路没拿到 cf_clearance，
    // 回来重试走核心照样 403、反复要验证。两路都回传。
    await _jaPushCookiesToCore();
  }
  return ok == true;
}

class _JaVerifyPage extends StatefulWidget {
  const _JaVerifyPage({
    required this.url,
    required this.userAgent,
    required this.proxy,
  });
  final String url;
  final String userAgent;
  final String proxy;
  @override
  State<_JaVerifyPage> createState() => _JaVerifyPageState();
}

class _JaVerifyPageState extends State<_JaVerifyPage> {
  static const _channel = MethodChannel('duanju/ja_verify');
  var _passed = false;
  var _status = '正在打开网站，出现验证框时点一下';

  @override
  void initState() {
    super.initState();
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onError') {
        if (mounted) {
          setState(() => _status = '网站打开失败：${call.arguments}，点下面回来重试');
        }
        return;
      }
      if (call.method != 'onPageFinished' || !mounted) return;
      final args = (call.arguments as Map?) ?? const {};
      final title = '${args['title'] ?? ''}';
      final cookies = '${args['cookies'] ?? ''}';
      for (final pair in cookies.split(';')) {
        final i = pair.indexOf('=');
        if (i > 0) {
          _jaSetCookie(
            pair.substring(0, i).trim(),
            pair.substring(i + 1).trim(),
          );
        }
      }
      final challenged =
          title.contains('Just a moment') || title.contains('请稍候');
      if (!challenged && cookies.contains('cf_clearance')) {
        setState(() {
          _passed = true;
          _status = '验证通过，正在回来重试';
        });
        await Future<void>.delayed(const Duration(milliseconds: 600));
        if (mounted) Navigator.of(context).pop(true);
      } else if (!challenged && title.isNotEmpty) {
        setState(() {
          _passed = true;
          _status = '页面已打开，点下面「完成验证」回来重试';
        });
      }
    });
  }

  @override
  void dispose() {
    _channel.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isAndroid = defaultTargetPlatform == TargetPlatform.android;
    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surface,
      appBar: AppBar(title: const Text('网站验证')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Text(_status, textAlign: TextAlign.center),
          ),
          Expanded(
            child: isAndroid
                ? VerifyWebView(
                    url: widget.url,
                    userAgent: widget.userAgent,
                    proxy: widget.proxy,
                  )
                : Center(child: Text('请在浏览器打开验证：\n${widget.url}')),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: Text(_passed ? '完成验证，回来重试' : '已点验证，回来重试'),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 403 错误旁的「打开网站验证」按钮；非 403 不显示。
Widget _jaVerifyButton(
  LocalStore store,
  BuildContext context,
  String error,
  Future<String> Function() pathOf,
  Future<void> Function() retry,
) {
  // 设置开关关闭只有自动重试，不显示手动入口。
  if (!store.manualVerify || !_jaNeedsVerify(error)) {
    return const SizedBox.shrink();
  }
  return TextButton.icon(
    onPressed: () async {
      final path = await pathOf();
      if (!context.mounted) return;
      if (await _openJaVerify(context, path)) await retry();
    },
    icon: const Icon(Icons.verified_user_rounded),
    label: const Text('打开网站验证'),
  );
}

/// 错误透出具体原因（状态码/超时/断网），不再只有「加载不了」。
String _loadErrorText(Object e) {
  if (e is HttpException) return e.message;
  if (e is TimeoutException) return '请求超时';
  if (e is SocketException) return '网络不通（${e.osError?.message ?? e.message}）';
  return '$e';
}

/// HTML 实体解码：十进制（&#9989;）、十六进制（&#x2705; -> ✅）
/// 与命名实体；循环两遍解双重编码（&amp;#x2705;）。
String _decodeHtmlEntities(String raw) {
  var s = raw;
  for (var i = 0; i < 2; i++) {
    final before = s;
    s = s
        .replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);', caseSensitive: false), (
          m,
        ) {
          final code = int.tryParse(m.group(1)!, radix: 16) ?? -1;
          return code >= 0 && code <= 0x10FFFF
              ? String.fromCharCode(code)
              : m.group(0)!;
        })
        .replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
          final code = int.tryParse(m.group(1)!) ?? -1;
          return code >= 0 && code <= 0x10FFFF
              ? String.fromCharCode(code)
              : m.group(0)!;
        })
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'")
        .replaceAll('&nbsp;', ' ');
    if (s == before) break;
  }
  return s;
}

String _stripHtml(String raw) => _decodeHtmlEntities(
  raw.replaceAll(RegExp(r'<[^>]+>'), ' '),
).replaceAll(RegExp(r'\s+'), ' ').trim();

List<_Work> _parseJaList(String html) {
  final works = <_Work>[];
  for (final block in html.split('site-archive-post').skip(1)) {
    final idM = RegExp(r'post-(\d+)').firstMatch(block);
    final titleM = RegExp(
      r'entry-title[^>]*>\s*<a[^>]*>([\s\S]*?)</a>',
    ).firstMatch(block);
    if (idM == null || titleM == null) continue;
    final coverM = RegExp(
      r'data-src="(https?://[^"]+\.(?:jpg|jpeg|png|webp)[^"]*)"',
      caseSensitive: false,
    ).firstMatch(block);
    // 老作品卡片没有 [RJ..]：RJ 在「RJ Code: RJ307977」或封面
    // 文件名 RJ307977_img_main.jpg 里，逐个兜底，别留空徽章。
    final rjM =
        RegExp(r'\[(RJ\d+)\]', caseSensitive: false).firstMatch(block) ??
        RegExp(r'RJ Code:\s*(RJ\d+)', caseSensitive: false).firstMatch(block) ??
        RegExp(r'/(RJ\d+)_img', caseSensitive: false).firstMatch(block);
    final cvM = RegExp(
      r'CV:\s*([^<]+)',
      caseSensitive: false,
    ).firstMatch(block);
    final circleM = RegExp(r'\[\d{6}\]\[([^\]]+)\]').firstMatch(block);
    // 社团兜底：卡片分类链接最后一项（NSFW/Requested 除外），
    // 老作品 [日期][社团] 格式不存在时靠它，详情不再空白芯片。
    final cats = RegExp(r'rel="category tag">([^<]+)</a>')
        .allMatches(block)
        .map((m) => _stripHtml(m.group(1)!))
        .where((c) => c.isNotEmpty && c != 'NSFW' && c != 'Requested')
        .toList();
    final tagCls = RegExp(r'^[^"]*"').firstMatch(block)?.group(0) ?? '';
    final tags = RegExp(r'tag-([a-z0-9-]+)')
        .allMatches(tagCls)
        .map((m) => m.group(1)!)
        .where((t) => int.tryParse(t) == null && t != 'asmr')
        .toList();
    works.add(
      _Work({
        'id': int.parse(idM.group(1)!),
        '_source': 'japaneseasmr',
        'title': _stripHtml(titleM.group(1)!),
        'name': circleM?.group(1) ?? (cats.isEmpty ? '' : cats.last),
        'mainCoverUrl': _jaDlsiteCover(rjM?.group(1) ?? '').isNotEmpty
            ? _jaDlsiteCover(rjM?.group(1) ?? '')
            : coverM?.group(1) ?? '',
        'source_id': rjM?.group(1)?.toUpperCase() ?? '',
        'vas': [
          if (cvM != null) {'name': _stripHtml(cvM.group(1)!)},
        ],
        'tags': [
          for (final t in tags) {'name': t},
        ],
        'duration': 0,
      }),
    );
  }
  return works;
}

/// 详情解析：音频直链 + 章节 + RJ/社团/声优补全。
/// 新作品是 HLS（.m3u8）+ 章节表；老作品没有 m3u8，是
/// <video title descr><source mp3><source m4a> 多音轨
/// （本篇 + 特典），此前只认 m3u8 导致音频为空。
/// 两套播放器（玩家1/2）各一份，URL 去重合并。
({
  List<_Track> tracks,
  List<String> tags,
  String rj,
  String circle,
  List<String> vas,
})
_parseJaDetail(String html, _Work work, JapaneseAsmrModuleConfig config) {
  // 元信息：meta description「[RJ..] [社团] [标题] CV」最全，
  // 注释里 rjcode=/cv= 兜底，列表没解析到的在这里补上。
  final descM = RegExp(
    r'<meta name="description" content="\[?(RJ\d+)\]?\s*\[([^\]]+)\]',
    caseSensitive: false,
  ).firstMatch(html);
  final rj =
      descM?.group(1)?.toUpperCase() ??
      RegExp(
        r"rjcode='(RJ\d+)'",
        caseSensitive: false,
      ).firstMatch(html)?.group(1)?.toUpperCase() ??
      work.rj;
  final circle = descM?.group(2)?.trim() ?? work.circle;
  final cvM = RegExp(r"cv\s*=\s*'([^']+)'").firstMatch(html);
  final vas = cvM == null
      ? work.vas
      : [
          _stripHtml(cvM.group(1)!).replaceAll(RegExp(r'【[^】]*】'), '').trim(),
        ].where((v) => v.isNotEmpty).toList();
  final tagsM = RegExp(r'DB TAGS = ([^\n]+)').firstMatch(html);
  final tags = tagsM == null
      ? const <String>[]
      : tagsM
            .group(1)!
            .split(',')
            .map((t) => t.trim())
            .where((t) => t.isNotEmpty)
            .toList();
  // 音频候选：<video title descr> 的 source、<audio src>、
  // 裸 URL 兜底。同名不同格式（mp3/m4a）只留一条，优先
  // m3u8 > mp3 > m4a；空格转 %20（特典「RJ.. B.mp3」）。
  final candidates = <({String title, String url})>[];
  void addCandidate(String title, String rawUrl) {
    final url = _stripHtml(rawUrl).replaceAll(' ', '%20');
    if (url.isEmpty) return;
    final base = url
        .split('/')
        .last
        .replaceAll(
          RegExp(r'\.(m3u8|mp3|m4a|wav|ogg)$', caseSensitive: false),
          '',
        );
    final rank = url.endsWith('.m3u8')
        ? 0
        : url.endsWith('.mp3')
        ? 1
        : 2;
    final i = candidates.indexWhere(
      (c) =>
          c.url
              .split('/')
              .last
              .replaceAll(
                RegExp(r'\.(m3u8|mp3|m4a|wav|ogg)$', caseSensitive: false),
                '',
              ) ==
          base,
    );
    if (i < 0) {
      candidates.add((title: title, url: url));
    } else {
      final oldRank = candidates[i].url.endsWith('.m3u8')
          ? 0
          : candidates[i].url.endsWith('.mp3')
          ? 1
          : 2;
      if (rank < oldRank) candidates[i] = (title: title, url: url);
    }
  }

  for (final m in RegExp(
    r'<video[^>]*title="([^"]*)"[^>]*descr="([^"]*)"[^>]*>([\s\S]*?)</video>',
  ).allMatches(html)) {
    final title = _stripHtml(m.group(2)!).isNotEmpty
        ? _stripHtml(m.group(2)!)
        : _stripHtml(m.group(1)!);
    for (final src in RegExp(
      r'<source[^>]*src="([^"]+)"',
    ).allMatches(m.group(3)!)) {
      addCandidate(title, src.group(1)!);
    }
  }
  for (final m in RegExp(r'<audio[^>]*src="([^"]+)"').allMatches(html)) {
    addCandidate(rj.isEmpty ? work.title : rj, m.group(1)!);
  }
  for (final m in RegExp(
    r'https?://[^\s"'
    "'"
    r'<>]+\.(?:m3u8|mp3|m4a)',
  ).allMatches(html)) {
    addCandidate(rj.isEmpty ? work.title : rj, m.group(0)!);
  }
  // 章节曲目表：data-track-title + data-value（起始秒），同源
  // 多条音轨，点击跳对应时间。两套播放器表格重复，去重。
  final chapters = <({String title, int start})>[];
  final seenCh = <String>{};
  for (final m in RegExp(
    r'data-track-title="([^"]+)"[^>]*data-value="(\d+)"',
  ).allMatches(html)) {
    final title = _stripHtml(m.group(1)!);
    final start = int.parse(m.group(2)!);
    if (title.isNotEmpty && seenCh.add('$title@$start')) {
      chapters.add((title: title, start: start));
    }
  }
  chapters.sort((a, b) => a.start.compareTo(b.start));
  final headers = {'User-Agent': config.userAgent, 'Referer': config.referer};
  final tracks = <_Track>[];
  if (candidates.isNotEmpty && chapters.isNotEmpty) {
    // 主音源 = 第一条候选（本篇）；其余（特典等）章节之后追加。
    final main = candidates.first;
    for (var i = 0; i < chapters.length; i++) {
      tracks.add(
        _Track(
          chapters[i].title,
          main.url,
          // 末章时长先 0，详情拿到总时长后补 总时长-起始。
          i + 1 < chapters.length
              ? chapters[i + 1].start - chapters[i].start
              : 0,
          headers: headers,
          start: chapters[i].start,
        ),
      );
    }
    for (final c in candidates.skip(1)) {
      tracks.add(_Track(c.title, c.url, 0, headers: headers));
    }
  } else {
    for (var i = 0; i < candidates.length; i++) {
      tracks.add(
        _Track(
          candidates[i].title.isEmpty
              ? (rj.isEmpty ? work.title : rj)
              : candidates[i].title,
          candidates[i].url,
          0,
          headers: headers,
        ),
      );
    }
  }
  return (tracks: tracks, tags: tags, rj: rj, circle: circle, vas: vas);
}

/// JA 总时长：m3u8 累加 EXTINF（变体列表先取第一条）；
/// mp3 按 CBR 文件大小/码率估算。末章时长与详情总时长靠它，
/// 详情页本身不给总时长。
Future<int> _jaTotalDuration(String url, Map<String, String> headers) async {
  try {
    final uri = Uri.parse(url);
    if (url.contains('.m3u8')) {
      var text = await _jaFetchText(uri, headers);
      if (text.contains('#EXT-X-STREAM-INF')) {
        final variant = text
            .split('\n')
            .map((l) => l.trim())
            .firstWhere(
              (l) => l.isNotEmpty && !l.startsWith('#'),
              orElse: () => '',
            );
        if (variant.isEmpty) return 0;
        text = await _jaFetchText(uri.resolve(variant), headers);
      }
      var total = 0.0;
      for (final m in RegExp(r'#EXTINF:([\d.]+)').allMatches(text)) {
        total += double.tryParse(m.group(1)!) ?? 0;
      }
      return total.round();
    }
    if (url.contains('.mp3')) {
      final head = await _jaClient
          .headUrl(uri)
          .timeout(const Duration(seconds: 8));
      headers.forEach(head.headers.set);
      final headRes = await head.close().timeout(const Duration(seconds: 8));
      final size = headRes.contentLength;
      await headRes.drain<void>();
      if (size <= 0) return 0;
      final req = await _jaClient
          .getUrl(uri)
          .timeout(const Duration(seconds: 8));
      headers.forEach(req.headers.set);
      req.headers.set('Range', 'bytes=0-4095');
      final res = await req.close().timeout(const Duration(seconds: 8));
      final bytes = await res
          .fold<BytesBuilder>(BytesBuilder(), (b, c) => b..add(c))
          .timeout(const Duration(seconds: 8))
          .then((b) => b.takeBytes());
      // 找 MP3 帧同步头，读码率（MPEG1/2 Layer III 表）。
      const brV1 = [
        0,
        32,
        40,
        48,
        56,
        64,
        80,
        96,
        112,
        128,
        160,
        192,
        224,
        256,
        320,
      ];
      const brV2 = [
        0,
        8,
        16,
        24,
        32,
        40,
        48,
        56,
        64,
        80,
        96,
        112,
        128,
        144,
        160,
      ];
      for (var i = 0; i + 3 < bytes.length; i++) {
        if (bytes[i] != 0xFF || (bytes[i + 1] & 0xE0) != 0xE0) continue;
        final version = (bytes[i + 1] >> 3) & 3;
        final layer = (bytes[i + 1] >> 1) & 3;
        final brIndex = (bytes[i + 2] >> 4) & 15;
        if (version == 1 || layer != 1 || brIndex == 0 || brIndex == 15) {
          continue;
        }
        final kbps = version == 3 ? brV1[brIndex] : brV2[brIndex];
        if (kbps <= 0) continue;
        return (size * 8 / (kbps * 1000)).round();
      }
    }
  } catch (_) {
    // 拿不到总时长就保持空白，不挡播放。
  }
  return 0;
}

Future<String> _jaFetchText(Uri uri, Map<String, String> headers) async {
  final req = await _jaClient.getUrl(uri).timeout(const Duration(seconds: 8));
  headers.forEach(req.headers.set);
  final res = await req.close().timeout(const Duration(seconds: 8));
  if (res.statusCode != 200) {
    await res.drain<void>();
    throw HttpException('${res.statusCode}');
  }
  return res.transform(utf8.decoder).join().timeout(const Duration(seconds: 8));
}

class _AsmrPageState extends State<AsmrPage> {
  final _scroll = ScrollController();
  final _search = TextEditingController();
  var _works = <_Work>[];
  var _page = 0;
  var _loading = false;
  var _hasMore = true;
  var _error = '';
  var _loadMoreError = '';
  var _order = 'all';

  /// 当前源：asmr.one / japaneseasmr（头顶图标切换，排版不变）。
  final _source = 'japaneseasmr';
  bool get _isJa => _source == 'japaneseasmr';

  /// 缓存键按源隔离；asmr.one 沿用旧键兼容已存缓存。
  String _ck(String order) => _ckFor(_source, order);
  String _ckFor(String source, String order) =>
      source == 'japaneseasmr' ? 'japaneseasmr:$order' : order;
  int get _fullPage => _isJa ? 14 : 20;
  var _tab = 'all';
  var _query = '';
  final _hero = ValueNotifier<int>(0);
  var _heroWorks = <_Work>[];

  /// 当前轮盘是哪天的种子选的（年月日拼成的整数，0=还没选）。
  var _heroDay = 0;
  var _verticalCover = false;
  var _busy = false;
  final _refreshingOrders = <String>{};
  final _lastRefresh = <String, DateTime>{};

  /// 加载中切分区/切分区时的待办重置：当前请求完再补跑，
  /// 不再直接丢弃导致切过去一片空白要手动下拉。
  var _pendingReset = false;
  var _pendingLoadMore = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _captureJaRepo(context, widget.store);
  }

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() {
      if (_scroll.position.extentAfter < 1200) _load();
    });
    // 先恢复持久化缓存，第一帧就有内容，不转圈；后台静默刷新。
    for (final order in _orders) {
      // 内存缓存优先：持久缓存只补缺，不覆盖已翻页的完整列表。
      if ((_orderCache[_ck(order)] ?? const []).isEmpty) {
        final cached = _readPersisted(widget.store, _ck(order));
        if (cached.isNotEmpty) _orderCache[_ck(order)] = cached;
      }
    }
    // 旧版 Maniax 缓存迁到 NSFW（同一分类改名），不重新加载。
    if ((_orderCache[_ck('nsfw')] ?? const []).isEmpty) {
      final old = _readPersisted(widget.store, _ck('maniax'));
      if (old.isNotEmpty) _orderCache[_ck('nsfw')] = old;
    }
    // 「全部」无缓存时用旧版「最新」首页缓存兜底。
    if ((_orderCache[_ck('all')] ?? const []).isEmpty &&
        (_orderCache[_ck('latest')] ?? const []).isNotEmpty) {
      _orderCache[_ck('all')] = _orderCache[_ck('latest')]!;
    }
    final first = _orderCache[_ck(_order)];
    final hadCache = first != null && first.isNotEmpty;
    if (hadCache) {
      _works = [...first];
      _page = 1;
    }
    // 缓存恢复时轮盘也按当天种子从 NSFW/Extreme 缓存选，不沿用昨天的；
    // 无缓存时等 NSFW/Extreme 数据回来再选（见 _refreshOrder/_load）。
    _refreshHero();
    if (hadCache || _heroWorks.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _precacheCovers(_works);
      });
    }
    // 只加载当前栏：此前进分区还串行预拉成人/全年龄/极端/点播
    // 四栏，请求密更易撞 Cloudflare 验证。其他栏点过去才拉
    // （有缓存先显示缓存再静默刷新）；轮盘用已有缓存池，
    // 没有就用「全部」兜底，不为轮盘多发请求。
    unawaited(_load(reset: true, silent: hadCache));
  }

  /// 按当天日期种子从 NSFW/Extreme 缓存池选轮盘 8 部。
  /// 当天已选过直接返回 false：下拉刷新、后台静默刷新、
  /// 切分区都不换批；跨天后下一次触发自动按新种子重选。
  /// 返回是否换了新一批。
  bool _refreshHero() {
    final seed = _daySeed(DateTime.now());
    if (_heroDay == seed && _heroWorks.isNotEmpty) return false;
    final picked = _dailyHeroWorks([
      ...?_orderCache[_ck('nsfw')],
      ...?_orderCache[_ck('extreme')],
      // NSFW/Extreme 还没预加载回来时用全部兜底，轮盘不等网络。
      if ((_orderCache[_ck('nsfw')] ?? const []).isEmpty)
        ...?_orderCache[_ck('all')],
    ], seed);
    if (picked.isEmpty) return false;
    _heroWorks = picked;
    _heroDay = seed;
    _hero.value = 0;
    return true;
  }

  // 预缓存队列：全局限并发 8 + 去重 + 滚动中暂停开新任务。
  // 此前每分区刷新各 precache 22 张 900 宽封面、4 分区并行
  // 近 90 路网络+解码一起抢，挤爆共享图片缓存也拖卡滚动。
  static final _precacheQueue = <(String, int)>[];
  static final _precacheQueued = <String>{};
  static var _precacheRunning = 0;

  void _precacheCovers(List<_Work> list) {
    // hero 前 4 张（轮播当前+邻张）+ 网格前 14 张（一整页）；
    // 与网格/详情同 cacheWidth 900，命中不重解码。
    // 新一批插队首：用户刚切到的分区封面优先于旧队列里
    // 还没预上的，旧的超上限从队尾丢。
    final batch = <(String, int)>[];
    // 轮盘只在「全部」栏显示：不在当前栏就不预它的封面。
    for (final w in _order == 'all' ? _heroWorks.take(4) : const <_Work>[]) {
      if (w.cover.isEmpty ||
          _coverBytesCache.containsKey(_coverCacheKey(w.cover)) ||
          !_precacheQueued.add(w.cover)) {
        continue;
      }
      batch.add((w.cover, _kCoverCacheWidth));
    }
    for (final w in list.take(14)) {
      if (w.cover.isEmpty ||
          _coverBytesCache.containsKey(_coverCacheKey(w.cover)) ||
          !_precacheQueued.add(w.cover)) {
        continue;
      }
      batch.add((w.cover, _kCoverCacheWidth));
    }
    _precacheQueue.insertAll(0, batch);
    while (_precacheQueue.length > 48) {
      _precacheQueued.remove(_precacheQueue.removeLast().$1);
    }
    _pumpPrecache();
    // 详情不预取：此前还串行预拉前 3 部详情音轨，多发请求
    // 更易撞验证。点进详情才现拉（有缓存直接显示）。
  }

  void _pumpPrecache() {
    if (!mounted) return;
    if (ScrollPauseGate.isScrolling) {
      ScrollPauseGate.runWhenIdle(_pumpPrecache, _pumpPrecache);
      return;
    }
    while (_precacheRunning < 8 && _precacheQueue.isNotEmpty) {
      final (url, width) = _precacheQueue.removeAt(0);
      _precacheRunning++;
      precacheImage(
        ResizeImage(_AsmrCoverProvider(url), width: width),
        context,
      ).catchError((_) {}).whenComplete(() {
        _precacheRunning--;
        _precacheQueued.remove(url);
        _pumpPrecache();
      });
    }
  }

  Future<List<_Work>> _fetchWorks(
    String order,
    int page, [
    String? source,
    bool priority = false,
  ]) async {
    if ((source ?? _source) == 'japaneseasmr') {
      try {
        final core = await _jaCoreCatalog(order, page);
        if (core.isNotEmpty) return core;
        // 核心返回空不直接判到底：可能是挑战页解析为空，
        // 落直连确认；真到底直连也空，再返回空。
      } catch (_) {}
      final ja = await JapaneseAsmrModuleConfig.current();
      try {
        final list = _parseJaList(
          await _jaHtml(ja.listPath(order, page), priority: priority),
        );
        if (list.isEmpty && page == 1) {
          throw const HttpException('JapaneseASMR 列表解析为空（可能被 Cloudflare 拦截）');
        }
        return list;
      } catch (e) {
        if (!_jaIs403(e)) rethrow;
        // 直连撞 403：冷却后改走核心指纹连接重试一次
        // （指纹与直连 TLS 特征不同，常能过），不再把
        // 403 直接甩给用户点重试。核心也失败时透出直连的
        // 原始 403：核心因站源禁用抛「当前用户没有此操作
        // 权限」，盖住 403 后手动验证按钮认不出、不显示。
        _jaNote403();
        // 用户刷新/翻页（priority）撞 403 立马透出显示手动
        // 验证按钮，不再冷却+核心重试慢等；后台预加载才重试。
        if (priority) rethrow;
        await _jaWaitCooldown();
        try {
          final core = await _jaCoreCatalog(order, page);
          if (core.isNotEmpty || page > 1) return core;
        } catch (_) {}
        rethrow;
      }
    }
    final config = await AsmrModuleConfig.current();
    final data =
        await _api(config.worksPath(order, page, 20)) as Map<String, dynamic>;
    return (data[config.worksKey] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(_Work.new)
        .toList();
  }

  Future<void> _refreshOrder(
    String order, {
    bool throttle = false,
    bool priority = false,
  }) async {
    final src = _source;
    String ck(String o) => _ckFor(src, o);
    if (_refreshingOrders.contains(ck(order))) return;
    final last = _lastRefresh[ck(order)];
    // 网站分区均为普通 GET 分类页，静默刷新统一 60 秒节流。
    const throttleWindow = Duration(seconds: 60);
    if (throttle &&
        last != null &&
        DateTime.now().difference(last) < throttleWindow) {
      return;
    }
    _refreshingOrders.add(ck(order));
    try {
      final list = await _fetchWorks(order, 1, src, priority);
      _lastRefresh[ck(order)] = DateTime.now();
      if (list.isEmpty) return;
      // 已翻页的长列表只换新第一页、保留后面页，不截断缓存：
      // 切走再切回还是原来翻到的位置和内容。
      final old = _orderCache[ck(order)] ?? const <_Work>[];
      final seen = {for (final w in list) w.key};
      _orderCache[ck(order)] = old.length > list.length
          ? [
              ...list,
              for (final w in old.skip(list.length))
                if (seen.add(w.key)) w,
            ]
          : list;
      _persistFirstPage(widget.store, ck(order), list);
      if (!mounted) return;
      // 正看着这个分区且还没翻页时，直接替换为新数据；
      // NSFW/Extreme 数据回来时顺带按当天种子选轮盘（当天已选则不变）。
      final viewing =
          src == _source && _order == order && _query.isEmpty && _page <= 1;
      if (viewing || _heroDay != _daySeed(DateTime.now())) {
        setState(() {
          if (viewing) {
            _works = [...list];
            _page = 1;
            _hasMore = list.length >= _fullPage;
            _loading = false;
            _error = '';
          }
          _refreshHero();
        });
      }
      // 只预当前栏封面：刷新期间切走的栏不预，点过去再预。
      if (viewing) _precacheCovers(list);
    } catch (e) {
      // 静默刷新失败保留缓存，不打扰；正看着且无内容时才报错，
      // 并停掉转圈（切源无缓存时靠这条路径加载）。
      if (mounted &&
          src == _source &&
          _order == order &&
          _query.isEmpty &&
          (_works.isEmpty || _jaNeedsVerify(_loadErrorText(e)))) {
        setState(() {
          _loading = false;
          _error = '加载不了，下拉重试\n${_loadErrorText(e)}';
        });
      }
    } finally {
      _refreshingOrders.remove(ck(order));
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    _search.dispose();
    _hero.dispose();
    super.dispose();
  }

  Future<void> _load({bool reset = false, bool silent = false}) async {
    if (_busy) {
      // 上一源/分区的请求还没回来就切了：记下待办，完事补跑，
      // 不丢弃（此前直接 return，切过去空白还要手动下拉）。
      // 翻页同理：滑到底时正忙就丢弃、之后不再触发，
      // 表现为滑一点就不加载了。
      if (reset) {
        _pendingReset = true;
      } else {
        _pendingLoadMore = true;
      }
      return;
    }
    if (!_hasMore && !reset) return;
    final order = _order;
    final query = _query;
    final src = _source;
    if (reset && query.isEmpty) {
      if (_refreshingOrders.contains(_ckFor(src, order))) return;
      _refreshingOrders.add(_ckFor(src, order));
    }
    _busy = true;
    if (!silent || reset && query.isNotEmpty) {
      setState(() {
        if (!silent) _loading = true;
        if (reset && !silent) {
          _works.clear();
          _page = 0;
          _hasMore = true;
          _error = '';
        }
      });
    }
    final next = reset ? 1 : _page + 1;
    try {
      final config = await AsmrModuleConfig.current();
      final list = query.isEmpty
          ? await _fetchWorks(order, next, src, !silent)
          : src == 'japaneseasmr'
          ? await _jaSearchWorks(query, next)
          : ((await _api(config.searchPath(query, order, next, 20))
                            as Map<String, dynamic>)[config.worksKey]
                        as List? ??
                    const [])
                .whereType<Map<String, dynamic>>()
                .map(_Work.new)
                .toList();
      if (reset && query.isEmpty) {
        _lastRefresh[_ckFor(src, order)] = DateTime.now();
        _persistFirstPage(widget.store, _ckFor(src, order), list);
      }
      if (!mounted) return;
      final current = src == _source && order == _order && query == _query;
      if (current) {
        var added = list.length;
        setState(() {
          _page = next;
          if (reset) {
            _works = [...list];
          } else {
            final seen = {for (final w in _works) w.key};
            final fresh = list.where((w) => seen.add(w.key)).toList();
            added = fresh.length;
            _works.addAll(fresh);
          }
          _loadMoreError = '';
          if (query.isEmpty) {
            _orderCache[_ckFor(src, order)] = [..._works];
          }
          // 轮盘只按当天种子从热门/推荐池选：刷新不换批，
          // 跨天或首次数据到位时才（重）选。
          _refreshHero();
          // 短页不再判到底（搜索/解析少一条会误报没有更多），
          // 拉到空页或整页重复才停。
          _hasMore = list.isNotEmpty && (reset || added > 0);
          _loading = false;
          _error = '';
        });
        _precacheCovers(list);
        // 追加后仍贴着底部（新页被去重/内容太短）时滚动监听
        // 不会再触发，主动续拉下一页，不停在底部转圈/空白。
        if (!reset && _hasMore && added < _fullPage) {
          // 续拉降速：间隔 900ms 再拉下一页，连发翻页请求
          // 是 Cloudflare 403 的直接诱因之一。
          unawaited(
            Future<void>.delayed(const Duration(milliseconds: 900), () {
              if (mounted &&
                  !_busy &&
                  _scroll.hasClients &&
                  _scroll.position.extentAfter < 1200) {
                unawaited(_load());
              }
            }),
          );
        }
      } else if (reset && query.isEmpty) {
        // 刷新期间切走了：只更新该分区缓存，不动当前页面；
        // 若是热门/推荐且轮盘还没按当天选，顺带选好。
        _orderCache[_ckFor(src, order)] = [...list];
        if (_heroDay != _daySeed(DateTime.now())) {
          setState(() {
            _refreshHero();
          });
        }
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        if (_works.isEmpty || (reset && _jaNeedsVerify(_loadErrorText(e)))) {
          // 刷新失败但有缓存内容时此前静默无入口，用户在顶部
          // 看不到验证按钮；403 时顶部横幅直接显示。
          _error = '加载不了，下拉重试\n${_loadErrorText(e)}';
        } else if (!reset) {
          // 翻页失败不再静默：底部显示原因，点一下重试。
          _loadMoreError = _loadErrorText(e);
        }
      });
    } finally {
      _busy = false;
      // 请求期间切了分区/源时 current 分支不走，转圈没人清，
      // 底部 spinner 会一直挂着；这里兜底清掉。
      if (mounted && _loading && !_pendingReset) {
        setState(() => _loading = false);
      }
      if (reset && query.isEmpty) _refreshingOrders.remove(_ckFor(src, order));
      if (_pendingReset && mounted) {
        _pendingReset = false;
        _pendingLoadMore = false;
        unawaited(_load(reset: true, silent: _works.isNotEmpty));
      } else if (mounted &&
          _hasMore &&
          _loadMoreError.isEmpty &&
          _scroll.hasClients &&
          _scroll.position.extentAfter < 1200 &&
          (_pendingLoadMore || !reset)) {
        // 还贴着底部就续拉下一页，不等用户再滑一次才触发；
        // 间隔 900ms 降速，不连发撞 Cloudflare。
        _pendingLoadMore = false;
        unawaited(
          Future<void>.delayed(const Duration(milliseconds: 900), () {
            if (mounted &&
                !_busy &&
                _hasMore &&
                _loadMoreError.isEmpty &&
                _scroll.hasClients &&
                _scroll.position.extentAfter < 1200) {
              unawaited(_load());
            }
          }),
        );
      } else {
        _pendingLoadMore = false;
      }
    }
  }

  Widget _libraryPage(BuildContext context, bool favorites) {
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        top: false,
        bottom: false,
        child: Column(
          children: [
            HideTopOnScroll(
              frosted: false,
              child: PageHeader(
                frosted: false,
                title: favorites ? '收藏' : '历史',
                actions: [
                  const ProxyHeaderButton(style: ProxyHeaderStyle.standard),
                  _asmrBlurToggle(context, widget.store),
                  IconButton(
                    tooltip: _verticalCover ? '横向封面' : '竖向封面',
                    icon: Icon(
                      _verticalCover
                          ? Icons.crop_portrait_rounded
                          : Icons.crop_landscape_rounded,
                    ),
                    onPressed: () =>
                        setState(() => _verticalCover = !_verticalCover),
                  ),
                ],
              ),
            ),
            Expanded(
              child: PullRefresh(
                onRefresh: () async {
                  _AsmrLibrary.changed.value++;
                },
                child: ValueListenableBuilder<int>(
                  valueListenable: _AsmrLibrary.changed,
                  builder: (context, _, _) {
                    final works = favorites
                        ? _AsmrLibrary.favorites(widget.store, _source)
                        : _AsmrLibrary.recent(widget.store, _source);
                    if (works.isEmpty) {
                      return Center(
                        child: Text(
                          favorites ? '还没有收藏的 ASMR' : '还没有历史观看的 ASMR',
                        ),
                      );
                    }
                    return GridView.builder(
                      key: ValueKey(_verticalCover),
                      scrollCacheExtent: const ScrollCacheExtent.pixels(700),
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 96),
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: _verticalCover ? 3 : 2,
                        mainAxisSpacing: 16,
                        crossAxisSpacing: 12,
                        childAspectRatio: _verticalCover ? .72 : .82,
                      ),
                      itemCount: works.length,
                      itemBuilder: (context, i) {
                        final w = works[i];
                        return InkWell(
                          onTap: () =>
                              Navigator.of(context, rootNavigator: true).push(
                                MaterialPageRoute(
                                  builder: (_) =>
                                      _AsmrDetail(work: w, store: widget.store),
                                ),
                              ),
                          child: Card(
                            clipBehavior: Clip.antiAlias,
                            margin: EdgeInsets.zero,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Stack(
                                  children: [
                                    AspectRatio(
                                      aspectRatio: _verticalCover ? 1 : 4 / 3,
                                      child: _maybeBlurAsmrCover(
                                        context,
                                        _asmrCover(
                                          w.cover,
                                          fit: BoxFit.cover,
                                          width: double.infinity,
                                          cacheWidth: 480,
                                          errorBuilder: (_, _, _) => ColoredBox(
                                            color:
                                                colors.surfaceContainerHighest,
                                            child: const Icon(
                                              Icons.headphones_rounded,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    if (!_verticalCover && w.rj.isNotEmpty)
                                      Positioned(
                                        top: 8,
                                        left: 8,
                                        child: _badge(w.rj),
                                      ),
                                    if (favorites)
                                      Positioned(
                                        top: 4,
                                        right: 4,
                                        child: IconButton(
                                          tooltip: '取消收藏',
                                          icon: const Icon(
                                            Icons.favorite_rounded,
                                            color: Colors.red,
                                          ),
                                          onPressed: () {
                                            flyCoverToDock(
                                              context,
                                              dockId: 'nav-asmr-fav',
                                              adding: false,
                                              cover: _asmrCover(
                                                w.cover,
                                                fit: BoxFit.cover,
                                              ),
                                            );
                                            _AsmrLibrary.toggleFavorite(
                                              widget.store,
                                              w,
                                            );
                                          },
                                        ),
                                      ),
                                  ],
                                ),
                                Padding(
                                  padding: const EdgeInsets.all(10),
                                  child: SizedBox(
                                    height: _verticalCover ? 34 : 62,
                                    child: Text(
                                      w.title,
                                      maxLines: _verticalCover ? 2 : 5,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 13,
                                        height: 1.2,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.subTab == 1) return _libraryPage(context, true);
    if (widget.subTab == 2) return _libraryPage(context, false);
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        top: false,
        bottom: false,
        child: Column(
          children: [
            HideTopOnScroll(
              frosted: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  PageHeader(
                    frosted: false,
                    title: 'ASMR',
                    titleTrailing: const SectionArrow(),
                    actions: [
                      const ProxyHeaderButton(style: ProxyHeaderStyle.standard),
                      _asmrBlurToggle(context, widget.store),
                      IconButton(
                        tooltip: '搜索',
                        icon: const Icon(Icons.search_rounded),
                        onPressed: () async {
                          final v = await showDialog<String>(
                            context: context,
                            builder: (context) => AlertDialog(
                              title: const Text('搜索 ASMR'),
                              content: TextField(
                                controller: _search,
                                autofocus: true,
                                decoration: const InputDecoration(
                                  hintText: '作品 / RJ号 / 声优',
                                ),
                                onSubmitted: (v) => Navigator.pop(context, v),
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(context, ''),
                                  child: const Text('清空'),
                                ),
                                FilledButton(
                                  onPressed: () =>
                                      Navigator.pop(context, _search.text),
                                  child: const Text('搜索'),
                                ),
                              ],
                            ),
                          );
                          if (v != null) {
                            _query = v.trim();
                            _load(reset: true);
                          }
                        },
                      ),
                      IconButton(
                        tooltip: _verticalCover ? '横向封面' : '竖向封面',
                        icon: Icon(
                          _verticalCover
                              ? Icons.crop_portrait_rounded
                              : Icons.crop_landscape_rounded,
                        ),
                        onPressed: () =>
                            setState(() => _verticalCover = !_verticalCover),
                      ),
                    ],
                  ),
                  CategoryTabs<String>(
                    hideFocusRing: true,
                    options: const [
                      ChoiceOption('all', '全部'),
                      ChoiceOption('latest', '最新'),
                      ChoiceOption('nsfw', '成人'),
                      ChoiceOption('sfw', '全年龄'),
                      ChoiceOption('extreme', '极端'),
                      ChoiceOption('requested', '点播'),
                    ],
                    selected: _tab,
                    onSelected: (order) {
                      _tab = order;
                      final real = order;
                      _order = real;
                      // 「全部」与「最新」同为网站首页：互用缓存，
                      // 切过去不重新加载。
                      final cached =
                          _orderCache[_ck(real)] ??
                          (real == 'latest'
                              ? _orderCache[_ck('all')]
                              : real == 'all'
                              ? _orderCache[_ck('latest')]
                              : null);
                      if (_query.isEmpty &&
                          cached != null &&
                          cached.isNotEmpty) {
                        setState(() {
                          _works = [...cached];
                          _page = (_works.length / _fullPage).ceil();
                          _hasMore = true;
                          _error = '';
                          // 切回「全部」时轮盘仍是当天那批；
                          // 跨天了才按新种子重选。
                          _refreshHero();
                        });
                        // 先显示缓存，后台静默刷新（60 秒内不重复刷）。
                        unawaited(_refreshOrder(real, throttle: true));
                      } else {
                        _load(reset: true);
                      }
                    },
                  ),
                ],
              ),
            ),
            Expanded(
              child: PullRefresh(
                onRefresh: () => _load(
                  reset: true,
                  silent: _works.isNotEmpty && _query.isEmpty,
                ),
                child: _works.isEmpty
                    ? ListView(
                        padding: EdgeInsets.zero,
                        children: [
                          SizedBox(
                            height: 320,
                            child: Center(
                              child: _loading
                                  ? const CircularProgressIndicator()
                                  : Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          _error.isEmpty ? '暂无内容' : _error,
                                          textAlign: TextAlign.center,
                                        ),
                                        _jaVerifyButton(
                                          widget.store,
                                          context,
                                          _error,
                                          () async =>
                                              (await JapaneseAsmrModuleConfig.current())
                                                  .listPath(_order, 1),
                                          () => _load(reset: true),
                                        ),
                                      ],
                                    ),
                            ),
                          ),
                        ],
                      )
                    : CustomScrollView(
                        controller: _scroll,
                        // 懒加载 sliver 网格：此前 ListView+shrinkWrap
                        // 网格全量建卡（翻页越多越卡），cacheExtent
                        // 2400 还多解码数屏封面。现只建可见+700px。
                        scrollCacheExtent: const ScrollCacheExtent.pixels(700),
                        slivers: [
                          if (_error.isNotEmpty)
                            SliverToBoxAdapter(
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  16,
                                  8,
                                  16,
                                  0,
                                ),
                                child: Column(
                                  children: [
                                    Text(_error, textAlign: TextAlign.center),
                                    _jaVerifyButton(
                                      widget.store,
                                      context,
                                      _error,
                                      () async =>
                                          (await JapaneseAsmrModuleConfig.current())
                                              .listPath(_order, 1),
                                      () => _load(reset: true),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          if (_heroWorks.isNotEmpty && _order == 'all')
                            SliverToBoxAdapter(
                              child: SizedBox(
                                height: 272,
                                child: PageView.builder(
                                  itemCount: _heroWorks.length,
                                  onPageChanged: (i) => _hero.value = i,
                                  itemBuilder: (context, i) {
                                    final w = _heroWorks[i];
                                    return Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        16,
                                        8,
                                        16,
                                        4,
                                      ),
                                      child: InkWell(
                                        onTap: () =>
                                            Navigator.of(
                                              context,
                                              rootNavigator: true,
                                            ).push(
                                              MaterialPageRoute(
                                                builder: (_) => _AsmrDetail(
                                                  work: w,
                                                  store: widget.store,
                                                ),
                                              ),
                                            ),
                                        child: ClipRRect(
                                          borderRadius: BorderRadius.circular(
                                            20,
                                          ),
                                          child: Stack(
                                            fit: StackFit.expand,
                                            children: [
                                              _maybeBlurAsmrCover(
                                                context,
                                                _asmrCover(
                                                  w.cover,
                                                  fit: BoxFit.cover,
                                                  errorBuilder: (_, _, _) =>
                                                      const ColoredBox(
                                                        color: Colors.black26,
                                                      ),
                                                ),
                                              ),
                                              const DecoratedBox(
                                                decoration: BoxDecoration(
                                                  gradient: LinearGradient(
                                                    begin: Alignment.topCenter,
                                                    end: Alignment.bottomCenter,
                                                    colors: [
                                                      Colors.transparent,
                                                      Colors.black87,
                                                    ],
                                                  ),
                                                ),
                                              ),
                                              Positioned(
                                                left: 14,
                                                right: 14,
                                                bottom: 12,
                                                child: Column(
                                                  crossAxisAlignment:
                                                      CrossAxisAlignment.start,
                                                  children: [
                                                    Text(
                                                      w.title,
                                                      maxLines: 3,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      style: const TextStyle(
                                                        color: Colors.white,
                                                        fontWeight:
                                                            FontWeight.w800,
                                                        fontSize: 16,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                ),
                              ),
                            ),
                          if (_heroWorks.isNotEmpty && _order == 'all')
                            SliverToBoxAdapter(
                              child: ValueListenableBuilder<int>(
                                valueListenable: _hero,
                                builder: (context, hero, _) => Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    for (var i = 0; i < _heroWorks.length; i++)
                                      AnimatedContainer(
                                        duration: const Duration(
                                          milliseconds: 250,
                                        ),
                                        margin: const EdgeInsets.symmetric(
                                          horizontal: 3,
                                          vertical: 6,
                                        ),
                                        width: i == hero ? 18 : 6,
                                        height: 6,
                                        decoration: BoxDecoration(
                                          color: i == hero
                                              ? colors.primary
                                              : colors.outlineVariant,
                                          borderRadius: BorderRadius.circular(
                                            99,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          SliverPadding(
                            padding: const EdgeInsets.fromLTRB(12, 8, 12, 96),
                            sliver: SliverGrid.builder(
                              key: ValueKey(_verticalCover),
                              gridDelegate:
                                  SliverGridDelegateWithFixedCrossAxisCount(
                                    crossAxisCount: _verticalCover ? 3 : 2,
                                    mainAxisSpacing: 16,
                                    crossAxisSpacing: 12,
                                    childAspectRatio: _verticalCover
                                        ? .72
                                        : .82,
                                  ),
                              itemCount:
                                  _works.length +
                                  ((_loading || _loadMoreError.isNotEmpty)
                                      ? 1
                                      : 0),
                              itemBuilder: (context, i) {
                                if (i >= _works.length) {
                                  if (_loading) {
                                    return const Center(
                                      child: CircularProgressIndicator(),
                                    );
                                  }
                                  return Center(
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        InkWell(
                                          onTap: () {
                                            setState(() => _loadMoreError = '');
                                            unawaited(_load());
                                          },
                                          child: Text(
                                            '加载失败，点这里重试\n$_loadMoreError',
                                            textAlign: TextAlign.center,
                                          ),
                                        ),
                                        _jaVerifyButton(
                                          widget.store,
                                          context,
                                          _loadMoreError,
                                          () async =>
                                              (await JapaneseAsmrModuleConfig.current())
                                                  .listPath(_order, _page + 1),
                                          () async {
                                            setState(() => _loadMoreError = '');
                                            await _load();
                                          },
                                        ),
                                      ],
                                    ),
                                  );
                                }
                                final w = _works[i];
                                // 懒加载后不再每卡入场动画：滚动中新建卡
                                // 反复淡入位移是掉帧与闪烁来源。
                                return InkWell(
                                  onTap: () =>
                                      Navigator.of(
                                        context,
                                        rootNavigator: true,
                                      ).push(
                                        MaterialPageRoute(
                                          builder: (_) => _AsmrDetail(
                                            work: w,
                                            store: widget.store,
                                          ),
                                        ),
                                      ),
                                  child: Card(
                                    clipBehavior: Clip.antiAlias,
                                    margin: EdgeInsets.zero,
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Stack(
                                          children: [
                                            AspectRatio(
                                              aspectRatio: _verticalCover
                                                  ? 1
                                                  : 4 / 3,
                                              child: _maybeBlurAsmrCover(
                                                context,
                                                _asmrCover(
                                                  w.cover,
                                                  fit: BoxFit.cover,
                                                  width: double.infinity,
                                                  cacheWidth: 480,
                                                  errorBuilder: (_, _, _) =>
                                                      ColoredBox(
                                                        color: colors
                                                            .surfaceContainerHighest,
                                                        child: const Icon(
                                                          Icons
                                                              .headphones_rounded,
                                                        ),
                                                      ),
                                                ),
                                              ),
                                            ),
                                            if (!_verticalCover &&
                                                w.rj.isNotEmpty)
                                              Positioned(
                                                top: 8,
                                                left: 8,
                                                child: _badge(w.rj),
                                              ),
                                          ],
                                        ),
                                        Padding(
                                          padding: const EdgeInsets.all(10),
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              SizedBox(
                                                height: _verticalCover
                                                    ? 34
                                                    : 62,
                                                child: Text(
                                                  w.title,
                                                  maxLines: _verticalCover
                                                      ? 2
                                                      : 5,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: const TextStyle(
                                                    fontSize: 13,
                                                    height: 1.2,
                                                    fontWeight: FontWeight.w700,
                                                  ),
                                                ),
                                              ),
                                              const SizedBox(height: 6),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),
                        ],
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Track {
  _Track(
    this.title,
    this.url,
    this.duration, {
    this.video = false,
    this.headers,
    this.start = 0,
  });
  final String title;
  final String url;

  /// 可变：JA 末章时长等总时长拿到后补（总时长-起始）。
  int duration;
  final bool video;

  /// 章节起始秒（JapaneseASMR 同源多章节），播放从此跳入。
  final int start;

  /// JapaneseASMR HLS 需 UA+Referer，否则 Cloudflare 403。
  final Map<String, String>? headers;
}

void _flatten(dynamic node, List<_Track> out, Set<String> seen) {
  if (node is List) {
    for (final c in node) {
      _flatten(c, out, seen);
    }
  } else if (node is Map) {
    if (node['type'] == 'audio' || node['type'] == 'video') {
      final url =
          node['streamLowQualityUrl'] as String? ??
          node['mediaStreamUrl'] as String? ??
          '';
      final title = node['title'] as String? ?? '';
      if (url.isNotEmpty && seen.add(title)) {
        out.add(
          _Track(
            title,
            url,
            int.tryParse('${node['duration'] ?? 0}'.split('.').first) ?? 0,
            video: node['type'] == 'video',
          ),
        );
      }
    }
    _flatten(node['children'], out, seen);
  }
}

class _AsmrDetail extends StatefulWidget {
  const _AsmrDetail({required this.work, required this.store});
  final _Work work;
  final LocalStore store;
  @override
  State<_AsmrDetail> createState() => _AsmrDetailState();
}

final _trackCache = <String, List<_Track>>{};

class _AsmrDetailState extends State<_AsmrDetail> {
  List<_Track>? _tracks;
  var _error = '';
  var _showBack = true;
  var _favorite = false;

  @override
  void initState() {
    super.initState();
    _favorite = _AsmrLibrary.isFavorite(widget.store, widget.work);
    _AsmrLibrary.recordRecent(widget.store, widget.work);
    _tracks = _trackCache[widget.work.key];
    // 音轨缓存命中直接用：此前缓存了还每次重拉详情 HTML，
    // 退出再进详情又要等一遍。音轨/章节不会变，不必刷新。
    if (_tracks != null && _tracks!.isNotEmpty) return;
    _loadTracks();
  }

  /// 详情音轨加载；403 手动验证回来后靠它重试。
  void _loadTracks() {
    if (widget.work.isJapanese) {
      () async {
            try {
              return await _jaCoreDetail(widget.work);
            } catch (_) {}
            final config = await JapaneseAsmrModuleConfig.current();
            final html = await _jaHtml(
              config.detailPath(widget.work.id),
              priority: true,
            );
            return _parseJaDetail(html, widget.work, config);
          }()
          .then((result) async {
            // 列表没解析到的 RJ/社团/声优/标签，详情补全。
            if (result.rj.isNotEmpty) {
              widget.work.json['source_id'] = result.rj;
            }
            if (result.circle.isNotEmpty) {
              widget.work.json['name'] = result.circle;
            }
            if (result.vas.isNotEmpty && widget.work.vas.isEmpty) {
              widget.work.json['vas'] = [
                for (final v in result.vas) {'name': v},
              ];
            }
            if (result.tags.isNotEmpty &&
                (widget.work.json['tags'] as List? ?? const []).isEmpty) {
              widget.work.json['tags'] = [
                for (final t in result.tags) {'name': t},
              ];
            }
            _trackCache[widget.work.key] = result.tracks;
            if (mounted) setState(() => _tracks = result.tracks);
            // 总时长：补详情时长空白 + 末章时长（总时长-起始）。
            if (result.tracks.isNotEmpty) {
              final main = result.tracks.first;
              final total = await _jaTotalDuration(
                main.url,
                main.headers ?? const {},
              ).timeout(const Duration(seconds: 12), onTimeout: () => 0);
              if (total > 0) {
                widget.work.json['duration'] = total;
                for (final t in result.tracks) {
                  if (t.url == main.url && t.duration <= 0) {
                    t.duration = total - t.start;
                  }
                }
                if (mounted) setState(() {});
              }
            }
          })
          .catchError((Object e) {
            if (mounted) {
              setState(() => _error = '音轨加载失败，下拉重试\n${_loadErrorText(e)}');
            }
          });
    } else {
      AsmrModuleConfig.current()
          .then((config) => _api(config.tracksPath(widget.work.id)))
          .then((data) {
            final out = <_Track>[];
            _flatten(data, out, {});
            _trackCache[widget.work.key] = out;
            if (mounted) setState(() => _tracks = out);
          })
          .catchError((_) {
            if (mounted) setState(() => _error = '音轨加载失败，全部镜像不可用');
          });
    }
  }

  Widget _trackCard(_Track t, int i, ColorScheme colors, bool video) => Card(
    margin: const EdgeInsets.only(bottom: 10),
    child: ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      leading: CircleAvatar(
        backgroundColor: video
            ? colors.secondaryContainer
            : colors.primaryContainer,
        child: video ? const Icon(Icons.videocam_rounded) : Text('${i + 1}'),
      ),
      title: Text(
        _clean(t.title),
        maxLines: 2,
        style: const TextStyle(fontWeight: FontWeight.w600),
      ),
      subtitle: Text(_durExact(t.duration)),
      trailing: Icon(
        Icons.play_circle_fill_rounded,
        color: colors.primary,
        size: 34,
      ),
      onTap: () => Navigator.of(context, rootNavigator: true).push(
        MaterialPageRoute(
          builder: (_) => _AsmrPlayer(
            work: widget.work,
            tracks: _tracks!,
            index: i,
            store: widget.store,
          ),
        ),
      ),
    ),
  );

  void _searchTag(String q) {
    if (q.trim().isEmpty) return;
    Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute(
        builder: (_) => _AsmrSearchPage(
          query: q,
          store: widget.store,
          source: widget.work.source,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final w = widget.work;
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: Colors.transparent,
      extendBodyBehindAppBar: true,
      body: Stack(
        fit: StackFit.expand,
        children: [
          Positioned.fill(
            child: IgnorePointer(
              child: RepaintBoundary(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    // 先垫底色+渐变（同短剧详情）：封面未解码时不透出
                    // 自定义背景闪一下，模糊图再叠上来。
                    ColoredBox(color: colors.surface),
                    ImageFiltered(
                      imageFilter: ui.ImageFilter.blur(
                        sigmaX: 24,
                        sigmaY: 24,
                        tileMode: ui.TileMode.clamp,
                      ),
                      child: _asmrCover(
                        w.cover,
                        fit: BoxFit.cover,
                        // 与首页网格/预加载同 cacheWidth 900，命中缓存
                        // 第一帧就有图，不重新解码闪烁（原 200 未预缓存）。
                        frameBuilder: (_, child, frame, wasSync) =>
                            wasSync || frame != null
                            ? AnimatedOpacity(
                                opacity: 1,
                                duration: const Duration(milliseconds: 300),
                                child: child,
                              )
                            : const SizedBox.expand(),
                        showErrorText: false,
                        errorBuilder: (_, _, _) =>
                            ColoredBox(color: colors.surface),
                      ),
                    ),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            colors.surface.withValues(alpha: .30),
                            colors.surface.withValues(alpha: .62),
                            colors.surface.withValues(alpha: .92),
                            colors.surface,
                            colors.surface,
                          ],
                          stops: const [0, .28, .5, .68, 1],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          NotificationListener<ScrollUpdateNotification>(
            onNotification: (n) {
              final delta = n.scrollDelta ?? 0;
              final show = n.metrics.pixels <= 0 || delta < -2;
              final hide = delta > 2 && n.metrics.pixels > 60;
              if ((show && !_showBack) || (hide && _showBack)) {
                setState(() => _showBack = show);
              }
              return false;
            },
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 110, 16, 180),
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(24),
                  child: AspectRatio(
                    aspectRatio: 4 / 3,
                    child: _asmrCover(
                      w.cover,
                      fit: BoxFit.cover,
                      filterQuality: FilterQuality.high,
                      errorBuilder: (_, _, _) => ColoredBox(
                        color: colors.surfaceContainerHighest,
                        child: const Icon(Icons.headphones_rounded, size: 64),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  w.title,
                  style: const TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                if (w.duration > 0) ...[
                  const SizedBox(height: 10),
                  Text('🕐 ${_dur(w.duration)}'),
                ],
                if (w.circle.isNotEmpty || w.vas.isNotEmpty) ...[
                  const SizedBox(height: 18),
                  const Text(
                    '社团 | 声优',
                    style: TextStyle(fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      if (w.circle.isNotEmpty)
                        _chip(
                          w.circle,
                          Colors.white,
                          onTap: () => _searchTag(w.circle),
                        ),
                      for (final va in w.vas)
                        _chip(va, Colors.white, onTap: () => _searchTag(va)),
                    ],
                  ),
                ],
                if (w.tags.isNotEmpty) ...[
                  const SizedBox(height: 18),
                  const Text(
                    '标签',
                    style: TextStyle(fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final t in w.tags)
                        _chip(
                          _jaTagLabel(t),
                          Colors.white,
                          onTap: () => _searchTag(t),
                        ),
                    ],
                  ),
                ],
                const SizedBox(height: 18),
                const Text('音频', style: TextStyle(fontWeight: FontWeight.w800)),
                const SizedBox(height: 8),
                if (_tracks == null)
                  Padding(
                    padding: const EdgeInsets.all(32),
                    child: Center(
                      child: _error.isEmpty
                          ? const CircularProgressIndicator()
                          : Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(_error, textAlign: TextAlign.center),
                                // 错误下方直接显示手动验证按钮，
                                // 与主页/搜索页一致。
                                _jaVerifyButton(
                                  widget.store,
                                  context,
                                  _error,
                                  () async =>
                                      (await JapaneseAsmrModuleConfig.current())
                                          .detailPath(widget.work.id),
                                  () async {
                                    setState(() => _error = '');
                                    _loadTracks();
                                  },
                                ),
                              ],
                            ),
                    ),
                  )
                else
                  for (var i = 0; i < _tracks!.length; i++)
                    if (!_tracks![i].video)
                      _trackCard(_tracks![i], i, colors, false),
                if (_tracks != null && _tracks!.any((t) => t.video)) ...[
                  const SizedBox(height: 18),
                  const Text(
                    '视频',
                    style: TextStyle(fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 8),
                  for (var i = 0; i < _tracks!.length; i++)
                    if (_tracks![i].video)
                      _trackCard(_tracks![i], i, colors, true),
                ],
              ],
            ),
          ),
          Positioned(
            left: 12,
            top: MediaQuery.paddingOf(context).top + 8,
            child: AnimatedSlide(
              offset: _showBack ? Offset.zero : const Offset(0, -1.6),
              duration: const Duration(milliseconds: 240),
              curve: Curves.easeOutCubic,
              child: AnimatedOpacity(
                opacity: _showBack ? 1 : 0,
                duration: const Duration(milliseconds: 200),
                child: IgnorePointer(
                  ignoring: !_showBack,
                  child: IconButton(
                    icon: const Icon(Icons.arrow_back_rounded),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            right: 12,
            top: MediaQuery.paddingOf(context).top + 8,
            child: AnimatedSlide(
              offset: _showBack ? Offset.zero : const Offset(0, -1.6),
              duration: const Duration(milliseconds: 240),
              curve: Curves.easeOutCubic,
              child: AnimatedOpacity(
                opacity: _showBack ? 1 : 0,
                duration: const Duration(milliseconds: 200),
                child: IgnorePointer(
                  ignoring: !_showBack,
                  child: IconButton(
                    tooltip: _favorite ? '取消收藏' : '收藏',
                    icon: Icon(
                      _favorite
                          ? Icons.favorite_rounded
                          : Icons.favorite_border_rounded,
                      color: _favorite ? Colors.red : null,
                    ),
                    onPressed: () async {
                      flyCoverToDock(
                        context,
                        dockId: 'nav-asmr-fav',
                        adding: !_favorite,
                        cover: _asmrCover(w.cover, fit: BoxFit.cover),
                      );
                      final fav = await _AsmrLibrary.toggleFavorite(
                        widget.store,
                        w,
                      );
                      if (mounted) setState(() => _favorite = fav);
                    },
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AsmrSearchPage extends StatefulWidget {
  const _AsmrSearchPage({
    required this.query,
    required this.store,
    this.source = 'japaneseasmr',
  });
  final String query;
  final LocalStore store;
  final String source;
  @override
  State<_AsmrSearchPage> createState() => _AsmrSearchPageState();
}

class _AsmrSearchPageState extends State<_AsmrSearchPage> {
  static final _cache = <String, List<_Work>>{};
  final _scroll = ScrollController();
  List<_Work>? _works;
  var _error = '';
  var _page = 1;
  var _hasMore = false;
  var _loadingMore = false;
  var _pendingLoadMore = false;
  var _loadMoreError = '';

  /// JA 站内一页 14 条；asmr.one 搜索一页 40 条。
  int get _fullPage => widget.source == 'japaneseasmr' ? 14 : 40;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() {
      if (_scroll.hasClients && _scroll.position.extentAfter < 1200) {
        _loadMore();
      }
    });
    final hit = _cache[widget.query];
    if (hit != null) {
      _works = hit;
      _page = (hit.length / _fullPage).ceil().clamp(1, 1 << 30);
      // 缓存条数不是整页 = 上次已翻到底；整页则可能还有下一页，
      // 滑到底再拉一次确认（空页即停，不无限转圈）。
      _hasMore = hit.isNotEmpty;
      _maybeContinue();
      return;
    }
    _loadFirst();
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<List<_Work>> _fetchPage(int page) async {
    if (widget.source == 'japaneseasmr') {
      return _jaSearchWorks(widget.query, page);
    }
    final config = await AsmrModuleConfig.current();
    final data = await _api(
      config.searchPath(widget.query, 'create_date', page, 40),
    );
    return ((data as Map)[config.worksKey] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(_Work.new)
        .toList();
  }

  void _loadFirst() {
    _fetchPage(1)
        .then((works) {
          if (!mounted) return;
          final list = [...works];
          // 空结果不缓存：此前首次失败/空被缓存，之后点同一
          // 标签永远空白，连重试机会都没有。
          if (list.isNotEmpty) _cache[widget.query] = list;
          setState(() {
            _works = list;
            _page = 1;
            // 短页也可能还有下一页（源站/解析少一条），
            // 只在拉到空页/整页重复时停，别提前「没有更多了」。
            _hasMore = list.isNotEmpty;
          });
          _maybeContinue();
        })
        .catchError((Object e) {
          if (mounted) setState(() => _error = '$e');
        });
  }

  /// 追加后仍贴着底部（首屏太短/新页去重后太短）时滚动监听
  /// 不会再触发，主动续拉下一页，与主页翻页同逻辑。
  void _maybeContinue() {
    // 续拉间隔 900ms 降速，与主页翻页一致，不连发撞 403。
    unawaited(
      Future<void>.delayed(const Duration(milliseconds: 900), () {
        if (mounted &&
            !_loadingMore &&
            _hasMore &&
            _loadMoreError.isEmpty &&
            _scroll.hasClients &&
            _scroll.position.extentAfter < 1200) {
          unawaited(_loadMore());
        }
      }),
    );
  }

  Future<void> _loadMore() async {
    if (_works == null || _works!.isEmpty || !_hasMore) return;
    if (_loadingMore) {
      // 正忙时滑到底不丢请求，忙完补拉。
      _pendingLoadMore = true;
      return;
    }
    _loadingMore = true;
    if (mounted) {
      setState(() => _loadMoreError = '');
    }
    final next = _page + 1;
    try {
      final list = await _fetchPage(next);
      if (!mounted) return;
      final seen = {
        for (final w in _works!) w.id != 0 ? w.key : '${w.title}|${w.cover}',
      };
      final fresh = list
          .where((w) => seen.add(w.id != 0 ? w.key : '${w.title}|${w.cover}'))
          .toList();
      setState(() {
        _page = next;
        _works!.addAll(fresh);
        // 空页/短页/整页全重复 = 到底，停拉，避免底部无限转圈。
        _hasMore = list.isNotEmpty && fresh.isNotEmpty;
      });
      if (_works!.isNotEmpty) _cache[widget.query] = _works!;
      if (fresh.length < _fullPage) _maybeContinue();
    } catch (e) {
      if (mounted) {
        setState(() => _loadMoreError = _loadErrorText(e));
      }
    } finally {
      _loadingMore = false;
      if (mounted) setState(() {});
      if (_pendingLoadMore && _hasMore && _loadMoreError.isEmpty) {
        _pendingLoadMore = false;
        _maybeContinue();
      } else {
        _pendingLoadMore = false;
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(_jaTagLabel(widget.query))),
    body: _works == null
        ? Center(
            child: _error.isEmpty
                ? const CircularProgressIndicator()
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(_error, textAlign: TextAlign.center),
                      _jaVerifyButton(
                        widget.store,
                        context,
                        _error,
                        () async => (await JapaneseAsmrModuleConfig.current())
                            .searchPath(_jaSearchSlug(widget.query), 1),
                        () async {
                          setState(() => _error = '');
                          _loadFirst();
                        },
                      ),
                    ],
                  ),
          )
        : _works!.isEmpty
        ? const Center(child: Text('没有搜到，换个标签试试'))
        : CustomScrollView(
            controller: _scroll,
            scrollCacheExtent: const ScrollCacheExtent.pixels(700),
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
                sliver: SliverGrid.builder(
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2,
                    crossAxisSpacing: 12,
                    mainAxisSpacing: 16,
                    childAspectRatio: .82,
                  ),
                  itemCount: _works!.length,
                  itemBuilder: (context, i) {
                    final w = _works![i];
                    return GestureDetector(
                      onTap: () =>
                          Navigator.of(context, rootNavigator: true).push(
                            MaterialPageRoute(
                              builder: (_) =>
                                  _AsmrDetail(work: w, store: widget.store),
                            ),
                          ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(16),
                            child: AspectRatio(
                              aspectRatio: 4 / 3,
                              child: _maybeBlurAsmrCover(
                                context,
                                _asmrCover(
                                  w.cover,
                                  fit: BoxFit.cover,
                                  cacheWidth: 480,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            w.title,
                            maxLines: 4,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 96),
                  child: Center(
                    child: _loadMoreError.isNotEmpty
                        ? Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              TextButton(
                                onPressed: _loadMore,
                                child: Text('加载失败，点一下重试\n$_loadMoreError'),
                              ),
                              _jaVerifyButton(
                                widget.store,
                                context,
                                _loadMoreError,
                                () async =>
                                    (await JapaneseAsmrModuleConfig.current())
                                        .searchPath(
                                          _jaSearchSlug(widget.query),
                                          _page + 1,
                                        ),
                                () async {
                                  setState(() => _loadMoreError = '');
                                  await _loadMore();
                                },
                              ),
                            ],
                          )
                        : _loadingMore || _hasMore
                        ? const Padding(
                            padding: EdgeInsets.all(12),
                            child: CircularProgressIndicator(),
                          )
                        : const Text('没有更多了'),
                  ),
                ),
              ),
            ],
          ),
  );
}

/// ASMR 全局播放会话：退出播放页后（开启「退出后继续播放」时）
/// 播放器不销毁，由这里持有，首页底栏任务栏继续控制；
/// 与 MediaControls 后台播放共用同一 Player 实例。
class _AsmrPlayback extends ChangeNotifier with WidgetsBindingObserver {
  static final instance = _AsmrPlayback._();
  _AsmrPlayback._();

  Player? player;
  _Work? work;
  List<_Track> tracks = const [];
  var index = 0;
  var rate = 1.0;
  LocalStore? store;

  /// 最后一次非零播放位置：暂停/退后台时 position 流可能发 0，
  /// 显示和通知栏用它兜底，避免进度跳回 0 秒。切歌/停止清零，
  /// 主动 seek（含拖到 0）以 seek 目标为准。
  var lastPosition = Duration.zero;

  /// 当前应显示的位置：暂停且流报 0 时用 [lastPosition]。
  /// 这是源文件绝对位置，章节显示要再减章起始（见 [chapterPosition]）。
  Duration get displayPosition {
    final state = player?.state;
    if (state == null) return lastPosition;
    if (state.position == Duration.zero && !state.playing) {
      return lastPosition;
    }
    return state.position;
  }

  /// 当前音轨是同源多章节（JA 一条 HLS 切多章）或带起始偏移：
  /// 进度按本章独立显示，不再整条音频合在一起。
  /// asmr.one 独立音轨 start=0 且无同源兄弟，不受影响。
  bool get _isChapter =>
      tracks.isNotEmpty &&
      (track.start > 0 ||
          tracks.any((t) => t.url == track.url && t.start != track.start));

  /// 本章时长：非末章 = 下一章起始-本章起始；末章 = 源总时长
  /// -起始（播放器时长优先，详情补的 track.duration 兜底）。
  /// 非章节 = 源时长（播放器优先，音轨元数据兜底）。
  Duration get chapterDuration {
    if (tracks.isEmpty) return Duration.zero;
    if (_isChapter) {
      if (index + 1 < tracks.length &&
          tracks[index + 1].url == track.url &&
          tracks[index + 1].start > track.start) {
        return Duration(seconds: tracks[index + 1].start - track.start);
      }
      final total = player?.state.duration ?? Duration.zero;
      if (total > Duration(seconds: track.start)) {
        return total - Duration(seconds: track.start);
      }
      if (track.duration > 0) return Duration(seconds: track.duration);
      return Duration.zero;
    }
    final total = player?.state.duration ?? Duration.zero;
    return total > Duration.zero ? total : Duration(seconds: track.duration);
  }

  /// 绝对位置 -> 本章相对位置（0 到本章长，钳制两端）。
  Duration chapterPositionFor(Duration absolute) {
    if (tracks.isEmpty) return absolute;
    var rel = absolute - Duration(seconds: track.start);
    if (rel < Duration.zero) rel = Duration.zero;
    final dur = chapterDuration;
    if (dur > Duration.zero && rel > dur) rel = dur;
    return rel;
  }

  /// 当前本章相对位置，播放页/通知栏进度用这个。
  Duration get chapterPosition => chapterPositionFor(displayPosition);

  /// true = 已退出播放页、任务栏显示中。
  var docked = false;
  var _observing = false;
  final _subs = <StreamSubscription<dynamic>>[];

  _Track get track => tracks[index];
  bool get active => player != null && work != null && tracks.isNotEmpty;
  bool get _background =>
      store?.playbackPreferences.backgroundPlaybackFor('asmr') ?? false;
  bool get _keepOnExit =>
      store?.playbackPreferences.keepPlayingOnExitFor('asmr') ?? false;

  void _notifyLater() => scheduleMicrotask(notifyListeners);

  /// 打开播放页时接管：同作品且任务栏续播中则不重开当前音轨，
  /// 否则（新作品/点选新音轨）从 [index] 重新播放。
  void attach(
    _Work work,
    List<_Track> tracks,
    int index,
    LocalStore store, {
    bool resume = false,
  }) {
    this.store = store;
    if (active && this.work!.key == work.key) {
      docked = false;
      this.tracks = tracks;
      _notifyLater();
      if (resume) {
        // 任务栏点回：续播原位置，不重开、不跳章。
        syncMedia();
      } else {
        // 详情点章节：从该章起始播，哪怕点的正是当前章
        // （此前同序号直接续播，停在最后就跳到最后）。
        go(index);
      }
      return;
    }
    _teardown();
    this.work = work;
    this.tracks = tracks;
    this.index = index;
    rate = 1.0;
    lastPosition = Duration.zero;
    docked = false;
    final player = Player(
      configuration: const PlayerConfiguration(),
      platformPlayer: AndroidExoPlayer(
        configuration: const PlayerConfiguration(),
      ),
    );
    this.player = player;
    if (!_observing) {
      WidgetsBinding.instance.addObserver(this);
      _observing = true;
    }
    _subs.add(
      player.stream.completed.listen((done) {
        if (!done) return;
        if (this.index + 1 < this.tracks.length) {
          go(this.index + 1);
        } else if (docked) {
          stop();
        }
      }),
    );
    _subs.add(
      player.stream.playing.listen((_) {
        syncMedia();
        notifyListeners();
      }),
    );
    _subs.add(
      player.stream.position.listen((pos) {
        if (pos > Duration.zero) lastPosition = pos;
        // 同源章节自动推进：播过下一章起始点就切标题/序号。
        // 用会话字段不用 attach 参数（参数 index/tracks 是快照，
        // 此前 index++ 只加了局部变量，序号永远不推进）。
        var advanced = false;
        while (this.index + 1 < this.tracks.length &&
            this.tracks[this.index + 1].url == track.url &&
            this.tracks[this.index + 1].start > track.start &&
            pos.inSeconds >= this.tracks[this.index + 1].start) {
          // 播完本章自动下一章：同源不重开流，位置正好落在
          // 下一章起始，相对进度从 0 开始。
          this.index++;
          advanced = true;
        }
        if (advanced) notifyListeners();
        // 章节组末章后面接特典等异源音轨：本章时长播满就切
        // 下一条从 0 播，不等整条源文件播完（completed）。
        if (_isChapter &&
            this.index + 1 < this.tracks.length &&
            this.tracks[this.index + 1].url != track.url) {
          final dur = chapterDuration;
          if (dur > Duration.zero &&
              pos >= Duration(seconds: track.start) + dur) {
            go(this.index + 1);
            return;
          }
        }
        syncMedia();
      }),
    );
    _subs.add(player.stream.duration.listen((_) => syncMedia()));
    _open();
    syncMedia();
  }

  void _open() {
    player
        ?.open(
          Media(
            track.url,
            httpHeaders: track.headers,
            start: track.start > 0 ? Duration(seconds: track.start) : null,
            extras: const {'proxyModule': 'asmr'},
          ),
        )
        .catchError((_) {});
    if (rate != 1.0) player?.setRate(rate);
  }

  void go(int i) {
    if (!active || i < 0 || i >= tracks.length) return;
    final sameSource = tracks[i].url == track.url && player != null;
    index = i;
    // 起始点钳制：不超总时长（超了 ExoPlayer 直接到结尾）。
    var target = Duration(seconds: track.start);
    final total = player?.state.duration ?? Duration.zero;
    if (total > Duration.zero && target >= total) {
      target = total - const Duration(seconds: 1);
    }
    lastPosition = target;
    if (sameSource) {
      // 同 HLS 章节切换只跳时间，不重开流。
      player?.seek(target);
      player?.play();
    } else {
      _open();
    }
    notifyListeners();
    syncMedia();
  }

  /// [position] 是本章相对位置（滑杆/通知栏拖动）：映射回源文件
  /// 绝对位置 = 章起始 + 相对，并钳制在本章内，拖不到别章去。
  /// 非章节 start=0，与原来绝对 seek 一致。
  void seek(Duration position) {
    if (tracks.isEmpty) return;
    var rel = position < Duration.zero ? Duration.zero : position;
    final dur = chapterDuration;
    if (dur > Duration.zero && rel > dur) rel = dur;
    final absolute = Duration(seconds: track.start) + rel;
    lastPosition = absolute;
    player?.seek(absolute);
    syncMedia();
  }

  void setRate(double value) {
    rate = value;
    player?.setRate(value);
    syncMedia();
  }

  /// 退出播放页：开启退出续播则停靠任务栏继续播，否则停播销毁。
  void leavePage() {
    if (!active) return;
    if (_keepOnExit) {
      docked = true;
      _notifyLater();
      syncMedia();
    } else {
      stop();
    }
  }

  void stop() {
    lastPosition = Duration.zero;
    _teardown();
    work = null;
    tracks = const [];
    docked = false;
    _notifyLater();
  }

  void _teardown() {
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs.clear();
    if (_observing) {
      WidgetsBinding.instance.removeObserver(this);
      _observing = false;
    }
    MediaControls.instance.release(this);
    unawaited(player?.dispose() ?? Future.value());
    player = null;
  }

  void syncMedia() {
    final player = this.player;
    if (player == null || work == null || tracks.isEmpty) return;
    final controls = MediaControls.instance;
    final state = player.state;
    if (!_background) {
      controls.track(this, state.playing, _mediaCommand);
      return;
    }
    controls.update(
      this,
      MediaState(
        title: _clean(track.title),
        subtitle: work!.title,
        artwork: work!.cover,
        active: true,
        playing: state.playing,
        // 通知栏/锁屏也按本章独立进度，与播放页一致；
        // 通知栏拖动 seek 回来的也是相对位置（见 seek）。
        position: chapterPosition,
        duration: chapterDuration,
        rate: rate,
        hasPrevious: index > 0,
        hasNext: index + 1 < tracks.length,
      ),
      _mediaCommand,
    );
  }

  void _mediaCommand(MediaCommand command, Duration? position) {
    final player = this.player;
    if (player == null) return;
    switch (command) {
      case MediaCommand.play:
        player.play();
      case MediaCommand.pause:
        player.pause();
      case MediaCommand.toggle:
        player.playOrPause();
      case MediaCommand.next:
        go(index + 1);
      case MediaCommand.previous:
        go(index - 1);
      case MediaCommand.seek:
        if (position != null) seek(position);
    }
    syncMedia();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if ((state == AppLifecycleState.paused ||
            state == AppLifecycleState.hidden) &&
        !_background) {
      player?.pause();
    }
    syncMedia();
  }
}

void pauseAsmrPlayback() {
  _AsmrPlayback.instance.player?.pause();
}

/// 首页底栏上方 ASMR 播放任务栏，样式对齐短剧 DockedPlaybackBar。
class AsmrDockedBar extends StatelessWidget {
  const AsmrDockedBar({
    super.key,
    required this.store,
    this.bottomInset = false,
  });
  final LocalStore store;
  final bool bottomInset;

  @override
  Widget build(BuildContext context) {
    final session = _AsmrPlayback.instance;
    return ListenableBuilder(
      listenable: session,
      builder: (context, _) {
        final show = session.active && session.docked;
        return AnimatedSwitcher(
          duration: const Duration(milliseconds: 260),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          transitionBuilder: (child, animation) => FadeTransition(
            opacity: animation,
            child: SlideTransition(
              position: Tween(
                begin: const Offset(0, 0.6),
                end: Offset.zero,
              ).animate(animation),
              child: child,
            ),
          ),
          child: show
              ? _AsmrBarContent(
                  key: const ValueKey('asmr-docked-bar'),
                  session: session,
                  store: store,
                  bottomInset: bottomInset,
                )
              : const SizedBox.shrink(key: ValueKey('asmr-docked-bar-none')),
        );
      },
    );
  }
}

class _AsmrBarContent extends StatelessWidget {
  const _AsmrBarContent({
    super.key,
    required this.session,
    required this.store,
    required this.bottomInset,
  });
  final _AsmrPlayback session;
  final LocalStore store;
  final bool bottomInset;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final work = session.work!;
    return SafeArea(
      top: false,
      bottom: bottomInset,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: dark ? 0.35 : 0.12),
                blurRadius: 24,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(20),
            child: BackdropFilter(
              filter: ui.ImageFilter.blur(sigmaX: 24, sigmaY: 24),
              child: Material(
                color: colors.surfaceContainerHigh.withValues(
                  alpha: dark ? 0.72 : 0.82,
                ),
                child: InkWell(
                  onTap: () => Navigator.of(context, rootNavigator: true).push(
                    MaterialPageRoute(
                      builder: (_) => _AsmrPlayer(
                        work: work,
                        tracks: session.tracks,
                        index: session.index,
                        store: store,
                        resume: true,
                      ),
                    ),
                  ),
                  child: SizedBox(
                    height: 58,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(8, 6, 4, 6),
                      child: Row(
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(9),
                            child: _asmrCover(
                              work.cover,
                              width: 46,
                              height: 46,
                              fit: BoxFit.cover,
                              cacheWidth: 200,
                              showErrorText: false,
                              errorBuilder: (_, _, _) => ColoredBox(
                                color: colors.surfaceContainerHighest,
                                child: const Icon(Icons.headphones_rounded),
                              ),
                            ),
                          ),
                          const SizedBox(width: 11),
                          Expanded(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              spacing: 2,
                              children: [
                                Text(
                                  _clean(session.track.title),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.titleSmall?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                Text(
                                  work.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: colors.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          StreamBuilder<bool>(
                            stream: session.player!.stream.playing,
                            initialData: session.player!.state.playing,
                            builder: (context, snapshot) {
                              final playing = snapshot.data ?? false;
                              return IconButton(
                                tooltip: playing ? '暂停' : '播放',
                                onPressed: session.player!.playOrPause,
                                icon: Icon(
                                  playing
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                  size: 28,
                                ),
                              );
                            },
                          ),
                          IconButton(
                            tooltip: '停止播放',
                            onPressed: session.stop,
                            icon: Icon(
                              Icons.close_rounded,
                              size: 22,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AsmrPlayer extends StatefulWidget {
  const _AsmrPlayer({
    required this.work,
    required this.tracks,
    required this.index,
    required this.store,
    this.resume = false,
  });

  /// true = 任务栏点回续播；false = 详情点选章节从起始播。
  final bool resume;
  final LocalStore store;
  final _Work work;
  final List<_Track> tracks;
  final int index;
  @override
  State<_AsmrPlayer> createState() => _AsmrPlayerState();
}

class _AsmrPlayerState extends State<_AsmrPlayer> {
  final _session = _AsmrPlayback.instance;
  Player get _player => _session.player!;
  int get _index => _session.index;
  double get _rate => _session.rate;
  _Track get _track => _session.track;

  @override
  void initState() {
    super.initState();
    _session.attach(
      widget.work,
      widget.tracks,
      widget.index,
      widget.store,
      resume: widget.resume,
    );
    _session.addListener(_changed);
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _session.removeListener(_changed);
    _session.leavePage();
    super.dispose();
  }

  void _go(int i) => _session.go(i);

  String _fmt(Duration d) {
    final h = d.inHours;
    final m = (d.inMinutes % 60).toString().padLeft(2, '0');
    final sec = (d.inSeconds % 60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$sec' : '$m:$sec';
  }

  @override
  Widget build(BuildContext context) {
    final w = widget.work;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          RepaintBoundary(
            child: ImageFiltered(
              imageFilter: ui.ImageFilter.blur(sigmaX: 48, sigmaY: 48),
              child: _asmrCover(
                w.cover,
                fit: BoxFit.cover,
                cacheWidth: 480,
                showErrorText: false,
              ),
            ),
          ),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Color(0x59000000),
                  Colors.transparent,
                  Color(0xB3000000),
                ],
                stops: [0, .45, 1],
              ),
            ),
          ),
          SafeArea(
            child: Column(
              children: [
                Row(
                  children: [
                    IconButton(
                      icon: const Icon(
                        Icons.keyboard_arrow_down_rounded,
                        color: Colors.white,
                        size: 32,
                      ),
                      onPressed: () => Navigator.pop(context),
                    ),
                    IconButton(
                      icon: const Icon(Icons.home_rounded, color: Colors.white),
                      onPressed: () =>
                          Navigator.popUntil(context, (r) => r.isFirst),
                    ),
                    const Expanded(
                      child: Text(
                        'ASMR',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white, fontSize: 18),
                      ),
                    ),
                    const SizedBox(width: 96),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(24),
                    child: AspectRatio(
                      aspectRatio: 4 / 3,
                      child: _asmrCover(w.cover, fit: BoxFit.cover),
                    ),
                  ),
                ),
                const Spacer(),
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 110),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _clean(_track.title),
                        maxLines: 2,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 26,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        w.vas.join(' · '),
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 16,
                        ),
                      ),
                      const SizedBox(height: 18),
                      StreamBuilder<Duration>(
                        stream: _player.stream.position,
                        initialData: _session.displayPosition,
                        builder: (context, snap) {
                          final raw = snap.data;
                          final absolute =
                              (raw == null ||
                                  (raw == Duration.zero &&
                                      !_player.state.playing))
                              ? _session.lastPosition
                              : raw;
                          // 每章独立：位置 = 实际 - 章起始，
                          // 总时长 = 本章时长，不再整条音频合一起。
                          final pos = _session.chapterPositionFor(absolute);
                          final total = _session.chapterDuration;
                          return Column(
                            children: [
                              SliderTheme(
                                data: SliderThemeData(
                                  trackHeight: 2,
                                  thumbShape: const RoundSliderThumbShape(
                                    enabledThumbRadius: 7,
                                  ),
                                  overlayShape: SliderComponentShape.noOverlay,
                                  activeTrackColor: Colors.white,
                                  inactiveTrackColor: Colors.white38,
                                  thumbColor: Colors.white,
                                ),
                                child: Slider(
                                  value: total.inMilliseconds == 0
                                      ? 0
                                      : (pos.inMilliseconds /
                                                total.inMilliseconds)
                                            .clamp(0, 1)
                                            .toDouble(),
                                  onChanged: total.inMilliseconds == 0
                                      ? null
                                      : (v) => _session.seek(
                                          Duration(
                                            milliseconds:
                                                (v * total.inMilliseconds)
                                                    .round(),
                                          ),
                                        ),
                                ),
                              ),
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Text(
                                    _fmt(pos),
                                    style: const TextStyle(
                                      color: Colors.white70,
                                    ),
                                  ),
                                  Text(
                                    _fmt(total),
                                    style: const TextStyle(
                                      color: Colors.white70,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          );
                        },
                      ),
                      const SizedBox(height: 18),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          TextButton(
                            onPressed: () =>
                                _session.setRate(_rate >= 2 ? .5 : _rate + .25),
                            child: Text(
                              '${_rate}x',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 20,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          IconButton(
                            iconSize: 42,
                            icon: const Icon(
                              Icons.skip_previous_rounded,
                              color: Colors.white,
                            ),
                            onPressed: () => _go(_index - 1),
                          ),
                          StreamBuilder<bool>(
                            stream: _session.player!.stream.playing,
                            initialData: _session.player!.state.playing,
                            builder: (context, snap) => IconButton(
                              iconSize: 72,
                              icon: Icon(
                                (snap.data ?? _session.player!.state.playing)
                                    ? Icons.pause_rounded
                                    : Icons.play_arrow_rounded,
                                color: Colors.white,
                              ),
                              onPressed: _player.playOrPause,
                            ),
                          ),
                          IconButton(
                            iconSize: 42,
                            icon: const Icon(
                              Icons.skip_next_rounded,
                              color: Colors.white,
                            ),
                            onPressed: () => _go(_index + 1),
                          ),
                          IconButton(
                            iconSize: 32,
                            icon: const Icon(
                              Icons.queue_music_rounded,
                              color: Colors.white,
                            ),
                            onPressed: () => Navigator.pop(context),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
