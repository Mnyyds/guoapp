import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app_language.dart';
import 'channel_image.dart';
import '../../channels/tg_deeplink.dart';
import '../../channels/tg_models.dart';
import '../../channels/channel_playback.dart';
import '../../channels/tg_client.dart';
import '../../channels/tg_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../player/playback_handle.dart';
import '../player/playback_page.dart';
import '../sections/asmr_page.dart';
import '../shell/app_shell.dart';
import 'channel_image_viewer.dart';
import 'channel_preview_page.dart';
import 'tdlib_chat_page.dart';
import 'tdlib_login_page.dart';

Future<void> openExternalTelegram(String url, {bool preferApp = false}) async {
  final deep = TgDeepLink.parse(url);
  if (preferApp && deep?.tgNativeUrl != null) {
    final tg = Uri.parse(deep!.tgNativeUrl!);
    if (await canLaunchUrl(tg)) {
      await launchUrl(tg, mode: LaunchMode.externalApplication);
      return;
    }
  }
  final normalized = url.startsWith('http') || url.startsWith('tg:')
      ? url
      : url.startsWith('//')
      ? 'https:$url'
      : 'https://$url';
  await launchUrl(Uri.parse(normalized), mode: LaunchMode.externalApplication);
}

Future<void> routeChannelUrl(
  BuildContext context,
  TgStore store,
  String raw,
) async {
  final deep = TgDeepLink.parse(raw);
  switch (deep) {
    case TgBotDeepLink(:final link):
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        builder: (_) => _BotSheet(store: store, link: link),
      );
    case TgChannelLink(:final username, :final msgId):
      await openPage<void>(
        context,
        (_) => ChannelPreviewPage(
          store: store,
          username: username,
          focusMsgId: msgId,
        ),
      );
    case TgPrivateLink(:final chatId):
      if (!store.tdlib.status.ready) {
        if (store.tdlib.status.starting) await store.tdlib.waitUntilSettled();
      }
      if (!context.mounted) return;
      if (!store.tdlib.status.ready) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(tr('私有频道链接需先登录 TDLib'))));
        await openPage<void>(context, (_) => TdlibLoginPage(store: store));
        return;
      }
      await openPage<void>(
        context,
        (_) => TdlibChatPage(store: store, chatId: chatId, title: tr('频道')),
      );
    case TgInviteLink(:final link):
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        builder: (_) => _InviteSheet(store: store, link: link),
      );
    case null:
      await openExternalTelegram(raw);
  }
}

Future<void> openChannelMedia(
  BuildContext context,
  TgStore store,
  TgPost post,
  int index, {
  int? chatId,
  String? titleHint,
}) async {
  final media = post.media[index];
  if (media.kind == TgMediaKind.photo) {
    final photos = [
      for (final m in post.media)
        if (m.kind == TgMediaKind.photo) m,
    ];
    final start = photos
        .indexWhere((m) => m.id == media.id)
        .clamp(0, photos.length - 1);
    final previewWidth = channelTileDecodeWidth(context);
    ChannelImageBytes.instance.prefetch([
      for (final photo in photos) photo.thumb,
    ], tdlib: store.tdlib);
    final preview = ChannelImageBytes.instance.memory(photos[start].thumb);
    if (preview != null) {
      await precacheImage(
        ResizeImage.resizeIfNeeded(previewWidth, null, MemoryImage(preview)),
        context,
      );
      if (!context.mounted) return;
    }
    await Navigator.of(context, rootNavigator: true).push(
      PageRouteBuilder<void>(
        opaque: true,
        transitionDuration: const Duration(milliseconds: 160),
        reverseTransitionDuration: const Duration(milliseconds: 140),
        pageBuilder: (_, _, _) => ChannelImageViewer(
          images: photos,
          index: start,
          tdlib: store.tdlib,
          previewWidth: previewWidth,
        ),
        transitionsBuilder: (_, animation, _, child) =>
            FadeTransition(opacity: animation, child: child),
      ),
    );
    return;
  }
  var playable = media.video;
  var target = post;
  var targetIndex = index;
  if (playable == null) {
    final ready =
        store.tdlib.status.ready ||
        (store.tdlib.status.starting && await store.tdlib.waitUntilSettled());
    if (ready && !post.channel.startsWith('td')) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(tr('正在通过 TDLib 获取视频…'))));
      }
      final resolved = await store.tdlib.resolvePost(post.channel, post.msgId);
      if (resolved != null) {
        store.replacePost(resolved);
        target = resolved;
        targetIndex =
            resolved.media.length > index && resolved.media[index].video != null
            ? index
            : resolved.media.indexWhere((m) => m.video != null);
        playable = targetIndex >= 0 ? resolved.media[targetIndex].video : null;
      }
    }
  }
  if (playable == null) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('视频过大，网页预览不提供直链，请登录 TDLib 或在 Telegram 中打开'))),
      );
    }
    await openExternalTelegram(
      media.link.isEmpty ? post.permalink : media.link,
      preferApp: true,
    );
    return;
  }
  if (!context.mounted) return;
  final title = target.text.split('\n').first.trim().isEmpty
      ? (titleHint ??
            store.channel(target.channel)?.displayName ??
            '@${target.channel}')
      : target.text.split('\n').first.trim();
  AppScope.of(context).backgroundPlayback?.session?.pause();
  pauseAsmrPlayback();
  final playback = ChannelPlaybackHost.store;
  if (playback == null) return;
  var url = playable;
  if (url.startsWith('tdfile://')) {
    url = await store.tdlib.preparePlayback(url);
  }
  if (!context.mounted) return;
  final headers = url.startsWith('http')
      ? {'User-Agent': TgClient.ua}
      : const <String, String>{};
  final drama = Drama(
    id: 'channel:${target.channel}:${target.msgId}',
    source: 'channel',
    title: title,
    cover: media.thumb,
    episodes: 1,
  );
  final detail = DramaDetail(drama, [
    Episode({'id': '${target.msgId}', 'title': title, 'currentEpisode': 1}, 1),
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
  try {
    await openPage<void>(
      context,
      (_) => PlaybackPage(store: playback, handle: handle),
    );
  } finally {
    ChannelPlayback.detach(handle.session);
  }
}

class _BotSheet extends StatefulWidget {
  const _BotSheet({required this.store, required this.link});
  final TgStore store;
  final TgBotLink link;

  @override
  State<_BotSheet> createState() => _BotSheetState();
}

class _BotSheetState extends State<_BotSheet> {
  List<TgPost> _posts = const [];
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (!widget.store.tdlib.status.ready) {
      setState(() {
        _loading = false;
        _error = tr('与机器人交互需要先登录 TDLib');
      });
      return;
    }
    try {
      final posts = await widget.store.tdlib.startBot(
        widget.link.bot,
        widget.link.payload,
      );
      if (mounted) {
        setState(() {
          _posts = posts;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _loading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '@${widget.link.bot}',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 12),
            if (_loading) const Center(child: CircularProgressIndicator()),
            if (_error != null) Text(_error!),
            if (_error != null && !widget.store.tdlib.status.ready)
              TextButton(
                onPressed: () {
                  Navigator.pop(context);
                  openPage<void>(
                    context,
                    (_) => TdlibLoginPage(store: widget.store),
                  );
                },
                child: Text(tr('去登录 TDLib')),
              ),
            for (final p in _posts.take(8))
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(p.text.isEmpty ? tr('（无文字）') : p.text),
              ),
            TextButton(
              onPressed: () =>
                  openExternalTelegram(widget.link.webUrl, preferApp: true),
              child: Text(tr('在 Telegram 中打开')),
            ),
          ],
        ),
      ),
    );
  }
}

class _InviteSheet extends StatefulWidget {
  const _InviteSheet({required this.store, required this.link});
  final TgStore store;
  final String link;

  @override
  State<_InviteSheet> createState() => _InviteSheetState();
}

class _InviteSheetState extends State<_InviteSheet> {
  Map<String, dynamic>? _info;
  String? _error;
  bool _busy = true;

  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check() async {
    if (!widget.store.tdlib.status.ready) {
      setState(() {
        _busy = false;
        _error = tr('加入邀请链接需要先登录 TDLib');
      });
      return;
    }
    try {
      final info = await widget.store.tdlib.checkInvite(widget.link);
      if ((info['chatId'] as num?)?.toInt() != 0 && mounted) {
        Navigator.pop(context);
        await openPage<void>(
          context,
          (_) => TdlibChatPage(
            store: widget.store,
            chatId: (info['chatId'] as num).toInt(),
            title: info['title'] as String? ?? tr('频道'),
          ),
        );
        return;
      }
      if (mounted) {
        setState(() {
          _info = info;
          _busy = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _busy = false;
        });
      }
    }
  }

  Future<void> _join() async {
    setState(() => _busy = true);
    try {
      final chat = await widget.store.tdlib.joinInvite(widget.link);
      if (!mounted) return;
      Navigator.pop(context);
      await openPage<void>(
        context,
        (_) => TdlibChatPage(
          store: widget.store,
          chatId: chat.id,
          title: chat.title.isEmpty ? tr('频道') : chat.title,
        ),
      );
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(tr('邀请链接'), style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            if (_busy) const Center(child: CircularProgressIndicator()),
            if (_info != null) ...[
              Text(_info!['title'] as String? ?? ''),
              Text(tr('{0} 位成员', [_info!['memberCount'] ?? 0])),
              FilledButton(onPressed: _join, child: Text(tr('加入并在应用内打开'))),
            ],
            if (_error != null) Text(_error!),
            if (!widget.store.tdlib.status.ready)
              TextButton(
                onPressed: () {
                  Navigator.pop(context);
                  openPage<void>(
                    context,
                    (_) => TdlibLoginPage(store: widget.store),
                  );
                },
                child: Text(tr('去登录 TDLib')),
              ),
            TextButton(
              onPressed: () =>
                  openExternalTelegram(widget.link, preferApp: true),
              child: Text(tr('在 Telegram 中打开')),
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> copyText(BuildContext context, String text) async {
  await Clipboard.setData(ClipboardData(text: text));
  if (context.mounted) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(tr('已复制'))));
  }
}
