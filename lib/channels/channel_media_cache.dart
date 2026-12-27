import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import 'tdlib_bridge.dart';
import 'tg_client.dart';
import 'tg_models.dart';

class ChannelMediaCache {
  ChannelMediaCache._();
  static final instance = ChannelMediaCache._();

  static const _memoryLimit = 80;
  static const _downloadLimit = 6;

  final _memory = <String, Uint8List>{};
  final _inflight = <String, Future<Uint8List>>{};
  final _wait = <Completer<void>>[];
  var _running = 0;
  Directory? _dir;

  Future<Directory> _folder() async {
    if (_dir != null) return _dir!;
    final root = await getApplicationSupportDirectory();
    final dir = Directory(path.join(root.path, 'channels', 'media'));
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return _dir = dir;
  }

  String _key(String url) => sha1.convert(url.codeUnits).toString();

  Uint8List? memory(String url) {
    final hit = _memory.remove(url);
    if (hit == null) return null;
    _memory[url] = hit;
    return hit;
  }

  Future<File?> diskFile(String url) async {
    final file = File(path.join((await _folder()).path, _key(url)));
    return file.existsSync() ? file : null;
  }

  Future<Uint8List> bytes(String url, {TdlibBridge? tdlib}) {
    final cached = memory(url);
    if (cached != null) return Future.value(cached);
    return _inflight.putIfAbsent(url, () async {
      try {
        final disk = await diskFile(url);
        if (disk != null) {
          final data = await disk.readAsBytes();
          _remember(url, data);
          return data;
        }
        await _acquire();
        try {
          final data = await _download(url, tdlib);
          final file = File(path.join((await _folder()).path, _key(url)));
          await file.writeAsBytes(data, flush: false);
          _remember(url, data);
          unawaited(_trimDisk());
          return data;
        } finally {
          _release();
        }
      } finally {
        _inflight.remove(url);
      }
    });
  }

  Future<void> prefetch(Iterable<String> urls, {TdlibBridge? tdlib}) async {
    for (final url in urls) {
      if (url.isEmpty || memory(url) != null) continue;
      unawaited(bytes(url, tdlib: tdlib).catchError((_) => Uint8List(0)));
    }
  }

  void prefetchPosts(Iterable<TgPost> posts, {TdlibBridge? tdlib}) {
    final urls = <String>[];
    for (final post in posts) {
      for (final media in post.media) {
        if (media.thumb.isNotEmpty) urls.add(media.thumb);
      }
      final preview = post.preview?.image;
      if (preview != null && preview.isNotEmpty) urls.add(preview);
    }
    unawaited(prefetch(urls, tdlib: tdlib));
  }

  void prefetchAround(List<String> urls, int index, {TdlibBridge? tdlib}) {
    final nearby = <String>[
      if (index >= 0 && index < urls.length) urls[index],
      if (index + 1 < urls.length) urls[index + 1],
      if (index - 1 >= 0) urls[index - 1],
      if (index + 2 < urls.length) urls[index + 2],
    ];
    unawaited(prefetch(nearby, tdlib: tdlib));
  }

  Future<void> prefetchVideo(String url) async {
    if (!url.startsWith('http')) return;
    final client = HttpClient()..userAgent = TgClient.ua;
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

  Future<Uint8List> _download(String url, TdlibBridge? tdlib) async {
    if (url.startsWith('tdfile://')) {
      if (tdlib == null) throw StateError('TDLib unavailable');
      final local = await tdlib.localFile(url) ?? await tdlib.downloadFile(url);
      return File(local).readAsBytes();
    }
    final client = HttpClient()..userAgent = TgClient.ua;
    try {
      final req = await client.getUrl(Uri.parse(url));
      final res = await req.close().timeout(const Duration(seconds: 20));
      if (res.statusCode < 200 || res.statusCode > 299) {
        throw HttpException('HTTP ${res.statusCode}', uri: Uri.parse(url));
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in res) {
        builder.add(chunk);
      }
      return builder.takeBytes();
    } finally {
      client.close(force: true);
    }
  }

  void _remember(String url, Uint8List data) {
    _memory.remove(url);
    _memory[url] = data;
    while (_memory.length > _memoryLimit) {
      _memory.remove(_memory.keys.first);
    }
  }

  Future<void> _trimDisk() async {
    final dir = await _folder();
    final files = dir.listSync().whereType<File>().toList()
      ..sort((a, b) => a.statSync().modified.compareTo(b.statSync().modified));
    var total = files.fold<int>(0, (sum, file) => sum + file.lengthSync());
    const limit = 180 * 1024 * 1024;
    for (final file in files) {
      if (total <= limit) break;
      total -= file.lengthSync();
      try {
        file.deleteSync();
      } catch (_) {}
    }
  }

  Future<void> _acquire() async {
    if (_running < _downloadLimit) {
      _running++;
      return;
    }
    final waiter = Completer<void>();
    _wait.add(waiter);
    await waiter.future;
  }

  void _release() {
    if (_wait.isNotEmpty) {
      _wait.removeAt(0).complete();
    } else {
      _running--;
    }
  }
}
