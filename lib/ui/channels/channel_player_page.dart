import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../playback_preferences.dart';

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

  String? _streamRef;

  @override
  void initState() {
    super.initState();
    ChannelImageBytes.instance.pause();
    unawaited(_open());
  }

  @override
  void dispose() {
    final handle = _handle;
    if (handle != null) ChannelPlayback.detach(handle.session);
    final stream = _streamRef;
    if (stream != null) unawaited(widget.store.tdlib.releasePlayback(stream));
    ChannelImageBytes.instance.resume();
    super.dispose();
  }

  Future<PlaybackPlan> _preparePlan(
    TgPost target,
    int targetIndex,
    String playable,
  ) async {
    var url = playable;
    if (url.startsWith('tdfile://')) {
      final engine =
          ChannelPlaybackHost.store?.playbackPreferences.androidEngine;
      final loopback =
          engine == AndroidPlayerEngine.mpv ||
          defaultTargetPlatform != TargetPlatform.android;
      try {
        url = await widget.store.tdlib.preparePlayback(
          url,
          channel: target.channel,
          msgId: target.msgId,
          index: targetIndex,
          loopback: loopback,
        );
      } catch (_) {
        final resolved = await widget.store.tdlib.resolvePost(
          target.channel,
          target.msgId,
          chatId: widget.chatId,
        );
        final fresh = resolved == null
            ? null
            : (targetIndex < resolved.media.length
                  ? resolved.media[targetIndex].video
                  : resolved.media
                        .map((m) => m.video)
                        .whereType<String>()
                        .firstOrNull);
        if (resolved != null) widget.store.replacePost(resolved);
        if (fresh == null || fresh.isEmpty) {
          final web = await widget.store.webPost(target.channel, target.msgId);
          final webUrl = web == null
              ? null
              : (targetIndex < web.media.length
                    ? web.media[targetIndex].video ??
                          web.media[targetIndex].thumb
                    : web.media
                          .map((m) => m.video ?? m.thumb)
                          .where((u) => u.startsWith('http'))
                          .firstOrNull);
          if (webUrl == null || !webUrl.startsWith('http')) rethrow;
          url = webUrl;
        } else {
          url = fresh.startsWith('tdfile://')
              ? await widget.store.tdlib.preparePlayback(
                  fresh,
                  channel: target.channel,
                  msgId: target.msgId,
                  index: targetIndex,
                  loopback: loopback,
                )
              : fresh;
        }
      }
      _streamRef = url.contains('/tdfile/') || url.startsWith('tdfile://')
          ? url
          : null;
    }
    final headers = url.startsWith('http') && !url.contains('127.0.0.1')
        ? {'User-Agent': TgClient.ua}
        : const <String, String>{};
    return PlaybackPlan(url: url, headers: headers);
  }

  Future<void> _open() async {
    try {
      var playable = _media.video;
      var target = widget.post;
      var targetIndex = widget.index;
      final webVideo = channelVideoNeedsTdlib(
        playable,
        tdlibReady: widget.store.tdlib.status.ready,
      );
      if (webVideo && widget.store.tdlib.status.ready) {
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
      final source = playable;
      final plan = await _preparePlan(target, targetIndex, source);
      if (!mounted) return;
      final title = target.text.split('\n').first.trim().isEmpty
          ? (widget.titleHint ??
                widget.store.channel(target.channel)?.displayName ??
                '@${target.channel}')
          : target.text.split('\n').first.trim();
      AppScope.of(context).backgroundPlayback?.session?.pause();
      pauseAsmrPlayback();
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
        direct: plan,
        refreshDirect: () => _preparePlan(target, targetIndex, source),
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
        _error = tr('加载失败，点击重试');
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
              channel: widget.post.channel,
              msgId: widget.post.msgId,
              index: widget.index,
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
                    if (!_needsLogin) ...[
                      const SizedBox(height: 16),
                      FilledButton(
                        onPressed: () {
                          setState(() {
                            _loading = true;
                            _error = null;
                          });
                          unawaited(_open());
                        },
                        child: Text(tr('重试')),
                      ),
                    ],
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
