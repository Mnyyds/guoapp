import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../../channels/channel_http.dart';
import '../../channels/tdlib_bridge.dart';
import '../../core_bridge.dart';
import '../../cover_loader.dart';
import '../widgets/cover_image.dart';

int channelTileDecodeWidth(BuildContext context) {
  final tile = (MediaQuery.sizeOf(context).width - 60) / 2;
  return (tile * MediaQuery.devicePixelRatioOf(context)).round().clamp(
    160,
    1200,
  );
}

class ChannelImageBytes {
  ChannelImageBytes._();
  static final instance = ChannelImageBytes._();

  final _memory = <String, Uint8List>{};
  final _inflight = <String, Future<Uint8List>>{};
  var _paused = false;
  Directory? _dir;

  void pause() => _paused = true;
  void resume() => _paused = false;
  bool get paused => _paused;
  int get inflightCount => _inflight.length;

  void syncProxy() {}

  Uint8List? memory(String url) => _memory[url];

  Future<Uint8List> load(
    String url, {
    TdlibBridge? tdlib,
    String? channel,
    int? msgId,
    int index = 0,
    String? fallback,
  }) {
    final hit = _memory[url];
    if (hit != null) return Future.value(hit);
    return _inflight.putIfAbsent(url, () async {
      try {
        final file = await _disk(url);
        if (file.existsSync()) {
          final data = await file.readAsBytes();
          _remember(url, data);
          return data;
        }
        final data = await _fetch(
          url,
          tdlib,
          channel: channel,
          msgId: msgId,
          index: index,
          fallback: fallback,
        ).timeout(const Duration(seconds: 20));
        await file.writeAsBytes(data, flush: false);
        _remember(url, data);
        return data;
      } finally {
        _inflight.remove(url);
      }
    });
  }

  void prefetch(Iterable<String> urls, {TdlibBridge? tdlib}) {
    if (_paused) return;
    var started = 0;
    for (final url in urls) {
      if (url.isEmpty || _memory.containsKey(url)) continue;
      if (started >= 8) break;
      started++;
      CoverLoader.enqueue(() async {
        final bytes = await load(url, tdlib: tdlib);
        return CoverAsset.memory(bytes);
      });
    }
  }

  Future<Uint8List> _fetch(
    String url,
    TdlibBridge? tdlib, {
    String? channel,
    int? msgId,
    int index = 0,
    String? fallback,
  }) async {
    if (url.startsWith('tdfile://')) {
      if (tdlib == null) throw StateError('TDLib unavailable');
      try {
        final local =
            await tdlib.localFile(url) ??
            await tdlib.downloadFile(
              url,
              channel: channel,
              msgId: msgId,
              index: index,
            );
        return File(local).readAsBytes();
      } catch (_) {
        final web = fallback;
        if (web != null &&
            (web.startsWith('http://') || web.startsWith('https://'))) {
          return await _fetch(web, tdlib);
        }
        rethrow;
      }
    }
    final client = channelHttpClient();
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

  Future<File> _disk(String url) async {
    final dir = _dir ??= Directory(
      path.join(
        (await getApplicationSupportDirectory()).path,
        'channels',
        'media',
      ),
    );
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return File(path.join(dir.path, sha1.convert(url.codeUnits).toString()));
  }

  void _remember(String url, Uint8List data) {
    _memory[url] = data;
    while (_memory.length > 80) {
      _memory.remove(_memory.keys.first);
    }
  }
}

class ChannelImage extends StatefulWidget {
  const ChannelImage({
    super.key,
    required this.url,
    required this.tdlib,
    this.fit = BoxFit.cover,
    this.decodeWidth = CoverImage.defaultDecodeWidth,
    this.channel,
    this.msgId,
    this.index = 0,
    this.fallback,
  });

  final String url;
  final TdlibBridge tdlib;
  final BoxFit fit;
  final int? decodeWidth;
  final String? channel;
  final int? msgId;
  final int index;
  final String? fallback;

  @override
  State<ChannelImage> createState() => _ChannelImageState();
}

class _ChannelImageState extends State<ChannelImage> {
  Uint8List? _bytes;
  CoverRequest? _request;
  var _retried = false;

  @override
  void initState() {
    super.initState();
    _bytes = ChannelImageBytes.instance.memory(widget.url);
    if (_bytes == null) _load();
  }

  @override
  void didUpdateWidget(ChannelImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _request?.cancel();
      _retried = false;
      _bytes = ChannelImageBytes.instance.memory(widget.url);
      if (_bytes == null) _load();
    }
  }

  @override
  void dispose() {
    _request?.cancel();
    super.dispose();
  }

  void _load() {
    final url = widget.url;
    if (url.isEmpty) return;
    final request = CoverLoader.enqueue(() async {
      final bytes = await ChannelImageBytes.instance.load(
        url,
        tdlib: widget.tdlib,
        channel: widget.channel,
        msgId: widget.msgId,
        index: widget.index,
        fallback: widget.fallback,
      );
      return CoverAsset.memory(bytes);
    });
    _request = request;
    request.asset.then(
      (asset) async {
        final bytes = asset.bytes;
        if (!mounted || widget.url != url || bytes == null) return;
        final width = widget.decodeWidth;
        if (width != null) {
          await ResizeImage.resizeIfNeeded(width, null, MemoryImage(bytes));
        }
        if (!mounted || widget.url != url) return;
        setState(() => _bytes = bytes);
      },
      onError: (_) {
        if (!mounted || widget.url != url || _retried) return;
        _retried = true;
        Future<void>.delayed(const Duration(milliseconds: 400), () {
          if (!mounted || widget.url != url || _bytes != null) return;
          _load();
        });
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    if (bytes == null) {
      return const ColoredBox(color: Color(0x14000000));
    }
    return Image.memory(
      bytes,
      fit: widget.fit,
      gaplessPlayback: true,
      filterQuality: FilterQuality.low,
      cacheWidth: widget.decodeWidth,
      excludeFromSemantics: true,
    );
  }
}
