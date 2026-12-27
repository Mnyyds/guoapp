import 'dart:io';

import '../vpn/subscription_manager.dart';
import 'tg_client.dart';

String channelFindProxy(Uri uri) {
  final host = uri.host;
  if (host == '127.0.0.1' || host == 'localhost' || host == '::1') {
    return 'DIRECT';
  }
  return VpnController.instance.findProxyForUtility(uri);
}

HttpClient channelHttpClient() {
  return HttpClient()
    ..userAgent = TgClient.ua
    ..idleTimeout = const Duration(seconds: 15)
    ..maxConnectionsPerHost = 6
    ..findProxy = channelFindProxy;
}

String? channelProxyForUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return null;
  if (channelFindProxy(uri) == 'DIRECT') return null;
  return channelProxyUrl();
}

String? channelProxyUrl() {
  final vpn = VpnController.instance;
  if (vpn.mode != 'direct' && vpn.running && vpn.port > 0) {
    return 'http://127.0.0.1:${vpn.port}';
  }
  return null;
}
