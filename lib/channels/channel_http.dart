import 'dart:io';

import '../vpn/subscription_manager.dart';
import 'tg_client.dart';

const channelProxyModule = 'channels';

String channelFindProxy(Uri uri) {
  final host = uri.host;
  if (host == '127.0.0.1' || host == 'localhost' || host == '::1') {
    return 'DIRECT';
  }
  final vpn = VpnController.instance;
  if (vpn.moduleUsesProxy(channelProxyModule)) {
    return 'PROXY 127.0.0.1:${vpn.port}';
  }
  return 'DIRECT';
}

HttpClient channelHttpClient() {
  return HttpClient()
    ..userAgent = TgClient.ua
    ..idleTimeout = const Duration(seconds: 15)
    ..maxConnectionsPerHost = 6
    ..findProxy = channelFindProxy;
}

HttpClient? _channelImageClient;

HttpClient channelImageHttpClient() {
  return _channelImageClient ??= channelHttpClient();
}

void resetChannelImageHttpClient() {
  _channelImageClient?.close(force: true);
  _channelImageClient = null;
}

String? channelProxyForUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return null;
  if (channelFindProxy(uri) == 'DIRECT') return null;
  return channelProxyUrl();
}

String? channelProxyUrl() {
  final vpn = VpnController.instance;
  if (vpn.moduleUsesProxy(channelProxyModule)) {
    return 'http://127.0.0.1:${vpn.port}';
  }
  return null;
}

int channelTdlibProxyPort() {
  final vpn = VpnController.instance;
  if (vpn.moduleUsesProxy(channelProxyModule)) return vpn.port;
  return 0;
}
