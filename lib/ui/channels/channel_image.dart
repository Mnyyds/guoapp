import 'dart:ui';

import 'package:flutter/material.dart';

import '../../channels/channel_media_cache.dart';
import '../../channels/tdlib_bridge.dart';

class ChannelImage extends StatefulWidget {
  const ChannelImage({
    super.key,
    required this.url,
    required this.tdlib,
    this.fit = BoxFit.cover,
    this.blur = false,
    this.cacheWidth,
  });

  final String url;
  final TdlibBridge tdlib;
  final BoxFit fit;
  final bool blur;
  final int? cacheWidth;

  @override
  State<ChannelImage> createState() => _ChannelImageState();
}

class _ChannelImageState extends State<ChannelImage> {
  ImageProvider? _provider;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(ChannelImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url ||
        oldWidget.cacheWidth != widget.cacheWidth) {
      _provider = null;
      _error = null;
      _resolve();
    }
  }

  Future<void> _resolve() async {
    final url = widget.url;
    if (url.isEmpty) return;
    final cache = ChannelMediaCache.instance;
    final memory = cache.memory(url);
    if (memory != null) {
      _setProvider(MemoryImage(memory));
      return;
    }
    final disk = await cache.diskFile(url);
    final shownFromDisk = disk != null && mounted && widget.url == url;
    if (shownFromDisk) {
      _setProvider(FileImage(disk));
    }
    try {
      final data = await cache.bytes(url, tdlib: widget.tdlib);
      if (!mounted || widget.url != url) return;
      // Disk decode is already on screen. Swapping to the same bytes would
      // decode again and hitch a 120Hz scroll.
      if (!shownFromDisk) _setProvider(MemoryImage(data));
    } catch (e) {
      if (mounted && widget.url == url && _provider == null) {
        setState(() => _error = e);
      }
    }
  }

  void _setProvider(ImageProvider provider) {
    final sized = widget.cacheWidth == null
        ? provider
        : ResizeImage(provider, width: widget.cacheWidth);
    setState(() => _provider = sized);
  }

  @override
  Widget build(BuildContext context) {
    Widget child;
    if (_provider != null) {
      child = Image(
        image: _provider!,
        fit: widget.fit,
        gaplessPlayback: true,
        filterQuality: FilterQuality.low,
        errorBuilder: (_, _, _) => const ColoredBox(color: Color(0x22000000)),
      );
    } else if (_error != null) {
      child = const ColoredBox(color: Color(0x22000000));
    } else {
      child = const ColoredBox(color: Color(0x14000000));
    }
    child = RepaintBoundary(child: child);
    if (!widget.blur) return child;
    return ImageFiltered(
      imageFilter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
      child: child,
    );
  }
}
