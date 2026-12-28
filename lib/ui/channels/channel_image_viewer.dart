import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../channels/tdlib_bridge.dart';
import '../../channels/tg_models.dart';
import '../../channels/tg_store.dart';
import 'channel_image.dart';

class ChannelImageViewer extends StatefulWidget {
  const ChannelImageViewer({
    super.key,
    required this.images,
    required this.index,
    required this.tdlib,
    required this.previewWidth,
    this.store,
    this.post,
    this.chatId,
  });

  final List<TgMedia> images;
  final int index;
  final TdlibBridge tdlib;
  final int previewWidth;
  final TgStore? store;
  final TgPost? post;
  final int? chatId;

  @override
  State<ChannelImageViewer> createState() => _ChannelImageViewerState();
}

class _ChannelImageViewerState extends State<ChannelImageViewer> {
  late final _page = PageController(initialPage: widget.index);
  late var _index = widget.index;
  late var _images = widget.images;
  var _failed = false;
  var _retry = 0;

  List<String> get _urls => [
    for (final media in _images)
      media.kind == TgMediaKind.photo
          ? media.thumb
          : (media.thumb.isNotEmpty ? media.thumb : media.video ?? ''),
  ];

  @override
  void initState() {
    super.initState();
    unawaited(_resolve());
    ChannelImageBytes.instance.prefetch(
      _urls,
      tdlib: widget.tdlib,
      channel: widget.post?.channel,
      msgId: widget.post?.msgId,
    );
  }

  Future<void> _resolve() async {
    final post = widget.post;
    final store = widget.store;
    if (post == null || store == null || !store.tdlib.status.ready) return;
    final stale = _images.any((m) => m.thumb.startsWith('tdfile://'));
    if (!stale) return;
    final resolved = await store.tdlib.resolvePost(
      post.channel,
      post.msgId,
      chatId: widget.chatId,
    );
    if (resolved == null || !mounted) return;
    store.replacePost(resolved);
    setState(() {
      _images = [
        for (final m in resolved.media)
          if (m.kind == TgMediaKind.photo) m,
      ];
      _failed = false;
    });
  }

  @override
  void dispose() {
    _page.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text('${_index + 1} / ${_images.length}'),
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          PageView.builder(
            controller: _page,
            itemCount: _images.length,
            onPageChanged: (i) {
              setState(() {
                _index = i;
                _failed = false;
              });
              ChannelImageBytes.instance.prefetch(
                _urls.skip(i).take(3),
                tdlib: widget.tdlib,
                channel: widget.post?.channel,
                msgId: widget.post?.msgId,
              );
            },
            itemBuilder: (context, i) {
              final media = _images[i];
              final url = _urls[i];
              final mediaIndex = widget.post == null
                  ? i
                  : widget.post!.media.indexWhere(
                      (m) => m.thumb == media.thumb && m.link == media.link,
                    );
              return RepaintBoundary(
                child: InteractiveViewer(
                  child: Center(
                    child: Hero(
                      tag: 'channel-image-$url',
                      child: _ViewerImage(
                        key: ValueKey('$url-$_retry'),
                        url: url,
                        tdlib: widget.tdlib,
                        previewWidth: widget.previewWidth,
                        channel: widget.post?.channel,
                        msgId: widget.post?.msgId,
                        index: mediaIndex < 0 ? i : mediaIndex,
                        fallback: channelImageFallback(media.thumb, media.link),
                        onFailed: () {
                          if (mounted && i == _index) {
                            setState(() => _failed = true);
                          }
                        },
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
          if (_failed)
            Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    tr('加载失败，点击重试'),
                    style: const TextStyle(color: Colors.white),
                  ),
                  const SizedBox(height: 16),
                  FilledButton(
                    onPressed: () {
                      setState(() {
                        _failed = false;
                        _retry++;
                      });
                      unawaited(_resolve());
                    },
                    child: Text(tr('重试')),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _ViewerImage extends StatefulWidget {
  const _ViewerImage({
    super.key,
    required this.url,
    required this.tdlib,
    required this.previewWidth,
    this.channel,
    this.msgId,
    this.index = 0,
    this.fallback,
    this.onFailed,
  });

  final String url;
  final TdlibBridge tdlib;
  final int previewWidth;
  final String? channel;
  final int? msgId;
  final int index;
  final String? fallback;
  final VoidCallback? onFailed;

  @override
  State<_ViewerImage> createState() => _ViewerImageState();
}

class _ViewerImageState extends State<_ViewerImage> {
  var _full = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _upgrade());
  }

  Future<void> _upgrade() async {
    final Uint8List bytes;
    try {
      bytes =
          ChannelImageBytes.instance.memory(widget.url) ??
          await ChannelImageBytes.instance.load(
            widget.url,
            tdlib: widget.tdlib,
            channel: widget.channel,
            msgId: widget.msgId,
            index: widget.index,
            fallback: widget.fallback,
          );
    } catch (_) {
      widget.onFailed?.call();
      return;
    }
    if (!mounted) return;
    await precacheImage(MemoryImage(bytes), context);
    if (!mounted) return;
    setState(() => _full = true);
  }

  @override
  Widget build(BuildContext context) {
    return ChannelImage(
      url: widget.url,
      tdlib: widget.tdlib,
      fit: BoxFit.contain,
      decodeWidth: _full ? null : widget.previewWidth,
      channel: widget.channel,
      msgId: widget.msgId,
      index: widget.index,
      fallback: widget.fallback,
    );
  }
}
