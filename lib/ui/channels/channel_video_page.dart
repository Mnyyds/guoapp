import 'dart:async';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../channels/channel_media_cache.dart';
import '../../channels/channel_playback.dart';
import '../../channels/tdlib_bridge.dart';
import '../../channels/tg_client.dart';
import '../player/playback_handle.dart';
import '../widgets/page_header.dart';
import 'channel_image.dart';

class ChannelVideoPage extends StatefulWidget {
  const ChannelVideoPage({
    super.key,
    required this.title,
    required this.source,
    required this.tdlib,
    this.poster = '',
  });

  final String title;
  final String source;
  final TdlibBridge tdlib;
  final String poster;

  @override
  State<ChannelVideoPage> createState() => _ChannelVideoPageState();
}

class _ChannelVideoPageState extends State<ChannelVideoPage>
    with WidgetsBindingObserver {
  Player? _player;
  VideoController? _video;
  String? _error;
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.poster.isNotEmpty) {
      unawaited(
        ChannelMediaCache.instance.bytes(widget.poster, tdlib: widget.tdlib),
      );
    }
    unawaited(_open());
  }

  Future<void> _open() async {
    try {
      ensureMediaKitInitialized();
      var url = widget.source;
      if (url.startsWith('tdfile://')) {
        url = await widget.tdlib.preparePlayback(url);
      } else if (url.startsWith('http')) {
        unawaited(ChannelMediaCache.instance.prefetchVideo(url));
      }
      final player = Player(
        configuration: const PlayerConfiguration(bufferSize: 48 * 1024 * 1024),
      );
      ChannelPlayback.attach(player);
      final video = VideoController(player);
      if (mounted) {
        setState(() {
          _player = player;
          _video = video;
        });
      }
      await player.open(
        Media(
          url,
          httpHeaders: url.startsWith('http')
              ? {'User-Agent': TgClient.ua}
              : null,
        ),
        play: true,
      );
      if (!mounted) {
        ChannelPlayback.detach(player);
        await player.dispose();
        return;
      }
      setState(() => _ready = true);
    } catch (e) {
      final player = _player;
      if (player != null) ChannelPlayback.detach(player);
      if (mounted) setState(() => _error = '$e');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      unawaited(_player?.pause() ?? Future.value());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    final player = _player;
    if (player != null) ChannelPlayback.detach(player);
    unawaited(player?.pause() ?? Future.value());
    unawaited(player?.dispose() ?? Future.value());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: GlassAppBar(title: Text(widget.title)),
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (widget.poster.isNotEmpty)
            ChannelImage(
              url: widget.poster,
              tdlib: widget.tdlib,
              fit: BoxFit.contain,
            ),
          if (_error != null)
            Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _error!,
                  style: const TextStyle(color: Colors.white),
                ),
              ),
            )
          else if (_video != null)
            Video(controller: _video!),
          if (!_ready && _error == null)
            const Center(child: CircularProgressIndicator()),
        ],
      ),
    );
  }
}
