import 'dart:async';
import 'dart:io';

import 'channel_http.dart';

class ChannelMediaCache {
  ChannelMediaCache._();
  static final instance = ChannelMediaCache._();

  final _warmedVideos = <String>{};
  var _paused = false;

  void pausePrefetch() => _paused = true;
  void resumePrefetch() => _paused = false;
  void syncProxy() {}

  void warmVideo(String url) {
    if (_paused || !url.startsWith('http') || !_warmedVideos.add(url)) return;
    unawaited(_prefetchVideo(url));
  }

  Future<void> _prefetchVideo(String url) async {
    final client = channelHttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-524287');
      final res = await req.close().timeout(const Duration(seconds: 8));
      await res.drain<void>();
    } catch (_) {
    } finally {
      client.close(force: true);
    }
  }
}
