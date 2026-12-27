import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../channels/channel_playback.dart';
import '../../channels/tg_client.dart';
import '../../channels/tg_models.dart';
import '../../channels/tg_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../player/playback_handle.dart';
import '../player/playback_page.dart';
import '../sections/asmr_page.dart';
import '../shell/app_shell.dart';
import 'channel_image.dart';
import 'tdlib_login_page.dart';

class ChannelPlayerPage extends StatefulWidget {
  const ChannelPlayerPage({
    super.key,
    required this.store,
    required this.post,
    required this.index,
    this.chatId,
    this.titleHint,
  });

  final TgStore store;
  final TgPost post;
  final int index;
  final int? chatId;
  final String? titleHint;

  @override
  State<ChannelPlayerPage> createState() => _ChannelPlayerPageState();
}

class _ChannelPlayerPageState extends State<ChannelPlayerPage> {
  PlaybackHandle? _handle;
  String? _error;
  var _needsLogin = false;
  var _loading = true;

  TgMedia get _media => widget.post.media[widget.index];

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  @override
  void dispose() {
    final handle = _handle;
    if (handle != null) ChannelPlayback.detach(handle.session);
    super.dispose();
  }

  Future<void> _open() async {
    try {
      var playable = _media.video;
      var target = widget.post;
      var targetIndex = widget.index;
      if (playable == null || playable.isEmpty) {
        final ready =
            widget.store.tdlib.status.ready ||
            (widget.store.tdlib.status.starting &&
                await widget.store.tdlib.waitUntilSettled());
        if (!ready) {
          if (!mounted) return;
          setState(() {
            _loading = false;
            _needsLogin = true;
            _error = tr('视频过大，网页预览不提供直链，请登录 TDLib 或在 Telegram 中打开');
          });
          return;
        }
        if (!widget.post.channel.startsWith('td')) {
          final resolved = await widget.store.tdlib.resolvePost(
            widget.post.channel,
            widget.post.msgId,
            chatId: widget.chatId,
          );
          if (resolved != null) {
            widget.store.replacePost(resolved);
            target = resolved;
            targetIndex =
                resolved.media.length > widget.index &&
                    resolved.media[widget.index].video != null
                ? widget.index
                : resolved.media.indexWhere((m) => m.video != null);
            playable = targetIndex >= 0
                ? resolved.media[targetIndex].video
                : null;
          }
        }
      }
      if (playable == null || playable.isEmpty) {
        if (!mounted) return;
        setState(() {
          _loading = false;
          _needsLogin = !widget.store.tdlib.status.ready;
          _error = tr('视频过大，网页预览不提供直链，请登录 TDLib 或在 Telegram 中打开');
        });
        return;
      }
      if (!mounted) return;
      final playback = ChannelPlaybackHost.store;
      if (playback == null) {
        setState(() {
          _loading = false;
          _error = tr('播放器还没准备好');
        });
        return;
      }
      var url = playable;
      if (url.startsWith('tdfile://')) {
        url = await widget.store.tdlib.preparePlayback(url);
      }
      if (!mounted) return;
      final title = target.text.split('\n').first.trim().isEmpty
          ? (widget.titleHint ??
                widget.store.channel(target.channel)?.displayName ??
                '@${target.channel}')
          : target.text.split('\n').first.trim();
      AppScope.of(context).backgroundPlayback?.session?.pause();
      pauseAsmrPlayback();
      final headers = url.startsWith('http')
          ? {'User-Agent': TgClient.ua}
          : const <String, String>{};
      final drama = Drama(
        id: 'channel:${target.channel}:${target.msgId}',
        source: 'channel',
        title: title,
        cover: _media.thumb,
        episodes: 1,
      );
      final detail = DramaDetail(drama, [
        Episode({
          'id': '${target.msgId}',
          'title': title,
          'currentEpisode': 1,
        }, 1),
      ]);
      final handle = PlaybackHandle(
        repository: AppScope.of(context).repository,
        store: playback,
        detail: detail,
        index: 0,
        preopen: false,
        direct: PlaybackPlan(url: url, headers: headers),
      );
      ChannelPlayback.attach(handle.session);
      setState(() {
        _handle = handle;
        _loading = false;
      });
    } catch (e, st) {
      debugPrint('channel video: $e\n$st');
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final handle = _handle;
    final playback = ChannelPlaybackHost.store;
    if (handle != null && playback != null) {
      return PlaybackPage(store: playback, handle: handle);
    }
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(tr('频道')),
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (_media.thumb.isNotEmpty)
            ChannelImage(
              url: _media.thumb,
              tdlib: widget.store.tdlib,
              fit: BoxFit.contain,
              decodeWidth: channelTileDecodeWidth(context),
            ),
          if (_loading) const Center(child: CircularProgressIndicator()),
          if (_error != null)
            Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _error!,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.white),
                    ),
                    if (_needsLogin) ...[
                      const SizedBox(height: 16),
                      FilledButton(
                        onPressed: () => openPage<void>(
                          context,
                          (_) => TdlibLoginPage(store: widget.store),
                        ),
                        child: Text(tr('TDLib 登录')),
                      ),
                    ],
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
