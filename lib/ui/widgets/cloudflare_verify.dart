import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../../vpn/subscription_manager.dart';
import '../app_scope.dart';

/// 全 App 模块手动过 Cloudflare 验证：模块加载被拦（403/挑战页）
/// 且设置里「手动验证」开关打开时，错误旁显示入口。打开站点
/// WebView 让用户点验证框，通过后 Cookie 回传核心（模块请求
/// 自动带上），回来自动重试。开关关闭只有自动重试，不显示入口。

bool isCloudflareBlock(String error) {
  final text = error.toLowerCase();
  return text.contains('403') ||
      text.contains('cloudflare') ||
      text.contains('just a moment') ||
      text.contains('cf-chl') ||
      text.contains('人机验证');
}

/// 验证 WebView UA：与模块请求常用的 Android Chrome UA 对齐
/// （cf_clearance 绑 UA+IP）。此前通用入口伪装 Mac Chrome 150，
/// 在 Android WebView 里平台/Client Hints 对不上，Cloudflare
/// 挑战脚本直接判「浏览器扩展或网络配置不兼容」不给验证框。
const _verifyUserAgent =
    'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/130.0 Mobile Safari/537.36';

/// 验证页应走的代理（http://host:port，空=直连/跟随系统）：
/// 与内容请求同一路由——App 内代理开着且该模块勾选走 App 内
/// 本地代理，没开跟随手机系统代理，都没开直连。WebView 此前
/// 不接 App 内代理，只开 App 内代理时主站能开、
/// challenges.cloudflare.com 直连到不了，报不兼容没验证框。
Future<String> verifyProxyFor(String entryId, String url) async {
  final vpn = VpnController.instance;
  await vpn.refreshSystemProxy();
  final uri = Uri.tryParse(url);
  if (uri == null) return '';
  final decision = vpn.findProxyWithSystemFallback(entryId, uri);
  final match = RegExp(r'^PROXY\s+(.+)$').firstMatch(decision.trim());
  return match == null ? '' : 'http://${match.group(1)!.trim()}';
}

/// 验证 WebView：必须用混合合成（initExpensiveAndroidView），
/// 默认 AndroidView 的虚拟显示渲染 WebView 会白屏不加载；
/// 底色垫白不透出自定义背景图。
class VerifyWebView extends StatelessWidget {
  const VerifyWebView({
    super.key,
    required this.url,
    required this.userAgent,
    this.proxy = '',
  });
  final String url;
  final String userAgent;

  /// http://host:port，空=不覆盖（直连/系统代理/TUN）。
  final String proxy;
  static const _viewType = 'duanju/ja_verify_webview';
  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: Colors.white,
      child: PlatformViewLink(
        viewType: _viewType,
        surfaceFactory: (context, controller) => AndroidViewSurface(
          controller: controller as AndroidViewController,
          gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{
            Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
          },
          hitTestBehavior: PlatformViewHitTestBehavior.opaque,
        ),
        onCreatePlatformView: (params) {
          final controller = PlatformViewsService.initExpensiveAndroidView(
            id: params.id,
            viewType: _viewType,
            layoutDirection:
                Directionality.maybeOf(context) ?? TextDirection.ltr,
            creationParams: <String, Object>{
              'url': url,
              'userAgent': userAgent,
              'proxy': proxy,
            },
            creationParamsCodec: const StandardMessageCodec(),
            onFocus: () => params.onFocusChanged(true),
          );
          controller.addOnPlatformViewCreatedListener(
            params.onPlatformViewCreated,
          );
          controller.create();
          return controller;
        },
      ),
    );
  }
}

class CloudflareVerifyButton extends StatelessWidget {
  const CloudflareVerifyButton({
    super.key,
    required this.store,
    required this.error,
    required this.source,
    required this.retry,
  });

  final LocalStore store;
  final String error;

  /// 模块/站源 id，用来向核心要站点首页地址。
  final String source;
  final Future<void> Function() retry;

  @override
  Widget build(BuildContext context) {
    if (!store.manualVerify || source.isEmpty || !isCloudflareBlock(error)) {
      return const SizedBox.shrink();
    }
    return TextButton.icon(
      onPressed: () async {
        final repository = AppScope.of(context).repository;
        var url = '';
        try {
          url = await repository.moduleSiteUrl(source);
        } catch (_) {}
        if (url.isEmpty || !context.mounted) return;
        final proxy = await verifyProxyFor(source, url);
        if (!context.mounted) return;
        final ok = await Navigator.of(context, rootNavigator: true).push<bool>(
          MaterialPageRoute(
            builder: (_) => _CloudflareVerifyPage(url: url, proxy: proxy),
          ),
        );
        if (ok == true) await retry();
      },
      icon: const Icon(Icons.verified_user_rounded),
      label: Text(tr('打开网站验证')),
    );
  }
}

class _CloudflareVerifyPage extends StatefulWidget {
  const _CloudflareVerifyPage({required this.url, required this.proxy});
  final String url;
  final String proxy;
  @override
  State<_CloudflareVerifyPage> createState() => _CloudflareVerifyPageState();
}

class _CloudflareVerifyPageState extends State<_CloudflareVerifyPage> {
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
      if (cookies.isNotEmpty) {
        try {
          await AppScope.of(
            context,
          ).repository.setVerifiedCookies(widget.url, cookies);
        } catch (_) {}
      }
      if (!mounted) return;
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
      // 自定义背景会把 scaffold 底色变透明，验证页必须不透明，
      // 不然背景图透出来、WebView 白屏看不清。
      backgroundColor: Theme.of(context).colorScheme.surface,
      appBar: AppBar(title: Text(tr('网站验证'))),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Text(tr(_status), textAlign: TextAlign.center),
          ),
          Expanded(
            child: isAndroid
                ? VerifyWebView(
                    url: widget.url,
                    userAgent: _verifyUserAgent,
                    proxy: widget.proxy,
                  )
                : Center(child: Text('请在浏览器打开验证：\n${widget.url}')),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: Text(tr(_passed ? '完成验证，回来重试' : '已点验证，回来重试')),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
