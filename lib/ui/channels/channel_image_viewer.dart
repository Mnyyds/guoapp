import 'dart:async';

import 'package:flutter/material.dart';

import '../../channels/tdlib_bridge.dart';
import '../../channels/tg_models.dart';
import 'channel_image.dart';

class ChannelImageViewer extends StatefulWidget {
  const ChannelImageViewer({
    super.key,
    required this.images,
    required this.index,
    required this.tdlib,
    required this.previewWidth,
  });

  final List<TgMedia> images;
  final int index;
  final TdlibBridge tdlib;
  final int previewWidth;

  @override
  State<ChannelImageViewer> createState() => _ChannelImageViewerState();
}

class _ChannelImageViewerState extends State<ChannelImageViewer> {
  late final _page = PageController(initialPage: widget.index);
  late var _index = widget.index;

  List<String> get _urls => [
    for (final media in widget.images)
      media.kind == TgMediaKind.photo
          ? media.thumb
          : (media.thumb.isNotEmpty ? media.thumb : media.video ?? ''),
  ];

  @override
  void initState() {
    super.initState();
    ChannelImageBytes.instance.prefetch(_urls, tdlib: widget.tdlib);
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
        title: Text('${_index + 1} / ${widget.images.length}'),
      ),
      body: PageView.builder(
        controller: _page,
        itemCount: widget.images.length,
        onPageChanged: (i) {
          setState(() => _index = i);
          ChannelImageBytes.instance.prefetch(_urls, tdlib: widget.tdlib);
        },
        itemBuilder: (context, i) {
          final url = _urls[i];
          return RepaintBoundary(
            child: InteractiveViewer(
              child: Center(
                child: Hero(
                  tag: 'channel-image-$url',
                  child: _ViewerImage(
                    url: url,
                    tdlib: widget.tdlib,
                    previewWidth: widget.previewWidth,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _ViewerImage extends StatefulWidget {
  const _ViewerImage({
    required this.url,
    required this.tdlib,
    required this.previewWidth,
  });

  final String url;
  final TdlibBridge tdlib;
  final int previewWidth;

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
    final bytes =
        ChannelImageBytes.instance.memory(widget.url) ??
        await ChannelImageBytes.instance.load(widget.url, tdlib: widget.tdlib);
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
    );
  }
}
