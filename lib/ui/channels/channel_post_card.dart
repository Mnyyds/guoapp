import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../channels/tg_deeplink.dart';
import '../../channels/tg_filter.dart';
import '../../channels/tg_models.dart';
import '../../channels/channel_media_cache.dart';
import '../../channels/tg_store.dart';
import '../theme/app_theme.dart';
import '../widgets/cover_image.dart';
import '../widgets/group_card.dart';
import 'channel_actions.dart';
import 'channel_image.dart';

class ChannelPostCard extends StatefulWidget {
  const ChannelPostCard({
    super.key,
    required this.post,
    required this.store,
    this.channel,
    this.blocked = false,
    this.focused = false,
    this.chatId,
  });

  final TgPost post;
  final TgChannel? channel;
  final TgStore store;
  final bool blocked;
  final bool focused;
  final int? chatId;

  @override
  State<ChannelPostCard> createState() => _ChannelPostCardState();
}

class _ChannelPostCardState extends State<ChannelPostCard> {
  var _expanded = false;

  Timer? _warm;

  @override
  void initState() {
    super.initState();
    _warm = Timer(const Duration(milliseconds: 350), () {
      if (!mounted) return;
      for (final media in widget.post.media) {
        final playable = media.video;
        if (media.kind != TgMediaKind.photo &&
            playable != null &&
            playable.startsWith('http')) {
          ChannelMediaCache.instance.warmVideo(playable);
        }
      }
    });
  }

  @override
  void dispose() {
    _warm?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.post;
    final colors = Theme.of(context).colorScheme;
    final name = widget.channel?.displayName ?? '@${p.channel}';
    final long = p.text.length > 260 || '\n'.allMatches(p.text).length > 7;
    return RepaintBoundary(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: colors.surfaceContainer,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: widget.focused
                  ? colors.primary
                  : colors.outlineVariant.withValues(alpha: .35),
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    ClipOval(
                      child: SizedBox.square(
                        dimension: 36,
                        child: widget.channel?.avatar.isNotEmpty == true
                            ? ChannelImage(
                                url: widget.channel!.avatar,
                                tdlib: widget.store.tdlib,
                                decodeWidth: 96,
                              )
                            : ColoredBox(
                                color: colors.primary.withValues(alpha: .15),
                                child: Center(
                                  child: Text(name.characters.first),
                                ),
                              ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          color: colors.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (widget.channel?.isAdult == true)
                      Padding(
                        padding: const EdgeInsets.only(left: 6),
                        child: Text(
                          '18+',
                          style: TextStyle(
                            color: colors.error,
                            fontWeight: FontWeight.w700,
                            fontSize: 11,
                          ),
                        ),
                      ),
                    if (widget.blocked)
                      Padding(
                        padding: const EdgeInsets.only(left: 6),
                        child: Text(
                          tr('已屏蔽'),
                          style: TextStyle(
                            color: colors.onSurfaceVariant,
                            fontSize: 11,
                          ),
                        ),
                      ),
                  ],
                ),
                if (p.forwardedFrom.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      tr('转发自 {0}', [p.forwardedFrom]),
                      style: TextStyle(
                        color: colors.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                  ),
                if (p.text.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text.rich(
                    _linkify(context, p),
                    maxLines: _expanded ? null : 8,
                    overflow: _expanded
                        ? TextOverflow.visible
                        : TextOverflow.ellipsis,
                  ),
                  if (!_expanded && long)
                    TextButton(
                      onPressed: () => setState(() => _expanded = true),
                      child: Text(tr('全文')),
                    ),
                ],
                if (p.media.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  _MediaGrid(
                    post: p,
                    store: widget.store,
                    chatId: widget.chatId,
                  ),
                ],
                if (p.preview != null &&
                    (p.preview!.title.isNotEmpty || p.preview!.desc.isNotEmpty))
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: InkWell(
                      onTap: () => routeChannelUrl(
                        context,
                        widget.store,
                        p.preview!.url,
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 3,
                            height: 54,
                            color: colors.primary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (p.preview!.site.isNotEmpty)
                                  Text(
                                    p.preview!.site,
                                    style: TextStyle(
                                      color: colors.primary,
                                      fontSize: 12,
                                    ),
                                  ),
                                if (p.preview!.title.isNotEmpty)
                                  Text(
                                    p.preview!.title,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                if (p.preview!.desc.isNotEmpty)
                                  Text(
                                    p.preview!.desc,
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: colors.onSurfaceVariant,
                                      fontSize: 12,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                for (final b in p.buttons)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: SizedBox(
                      width: double.infinity,
                      child: OutlinedButton(
                        onPressed: () =>
                            routeChannelUrl(context, widget.store, b.url),
                        child: Text(b.text),
                      ),
                    ),
                  ),
                Row(
                  children: [
                    Text(
                      _fmtDate(p.date),
                      style: TextStyle(
                        color: colors.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                    if (p.views.isNotEmpty) ...[
                      const SizedBox(width: 12),
                      Icon(
                        Icons.visibility_outlined,
                        size: 14,
                        color: colors.onSurfaceVariant,
                      ),
                      const SizedBox(width: 3),
                      Text(
                        p.views,
                        style: TextStyle(
                          color: colors.onSurfaceVariant,
                          fontSize: 12,
                        ),
                      ),
                    ],
                    const Spacer(),
                    PopupMenuButton<String>(
                      onSelected: (value) async {
                        switch (value) {
                          case 'block':
                            await showChannelSuggest(context, widget.store, p);
                          case 'link':
                            await copyText(context, p.permalink);
                          case 'text':
                            await copyText(context, p.text);
                          case 'tg':
                            await openExternalTelegram(
                              p.permalink,
                              preferApp: true,
                            );
                        }
                      },
                      itemBuilder: (_) => [
                        PopupMenuItem(value: 'block', child: Text(tr('加入屏蔽…'))),
                        PopupMenuItem(value: 'link', child: Text(tr('复制链接'))),
                        if (p.text.isNotEmpty)
                          PopupMenuItem(value: 'text', child: Text(tr('复制文字'))),
                        PopupMenuItem(
                          value: 'tg',
                          child: Text(tr('在 Telegram 中打开')),
                        ),
                      ],
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  TextSpan _linkify(BuildContext context, TgPost post) {
    final accent = Theme.of(context).colorScheme.primary;
    final spans = <_Span>[];
    void add(int start, int end, String url) {
      if (start < 0 || end > post.text.length || start >= end || url.isEmpty) {
        return;
      }
      if (spans.any((s) => start < s.end && end > s.start)) return;
      spans.add(_Span(start, end, url));
    }

    for (final tl in post.textLinks) {
      add(tl.offset, tl.offset + tl.length, tl.url);
    }
    final raw = RegExp(
      r'''(?:https?://|tg://)[^\s<>"'，。！？；：、（）【】《》「」『』]+|(?<![A-Za-z0-9_/:.])(?:t\.me|telegram\.me|telegram\.dog)/[^\s<>"'，。！？；：、（）【】《》「」『』]+''',
      caseSensitive: false,
    );
    for (final m in raw.allMatches(post.text)) {
      var value = m.group(0)!;
      while (value.isNotEmpty && '.,;:!?]}'.contains(value[value.length - 1])) {
        value = value.substring(0, value.length - 1);
      }
      final url = value.startsWith('http') || value.startsWith('tg:')
          ? value
          : 'https://$value';
      add(m.start, m.start + value.length, url);
    }
    for (final m in RegExp(
      r'(?<![A-Za-z0-9_])@([A-Za-z0-9_]{4,32})(?![A-Za-z0-9_])',
    ).allMatches(post.text)) {
      final name = m.group(1)!;
      if (!TgDeepLink.reserved.contains(name.toLowerCase())) {
        add(m.start, m.end, 'https://t.me/$name');
      }
    }
    spans.sort((a, b) => a.start.compareTo(b.start));
    final children = <InlineSpan>[];
    var cursor = 0;
    for (final s in spans) {
      if (s.start > cursor) {
        children.add(TextSpan(text: post.text.substring(cursor, s.start)));
      }
      children.add(
        TextSpan(
          text: post.text.substring(s.start, s.end),
          style: TextStyle(color: accent),
          recognizer: TapGestureRecognizer()
            ..onTap = () => routeChannelUrl(context, widget.store, s.url),
        ),
      );
      cursor = s.end;
    }
    if (cursor < post.text.length) {
      children.add(TextSpan(text: post.text.substring(cursor)));
    }
    return TextSpan(
      style: Theme.of(context).textTheme.bodyLarge,
      children: children,
    );
  }
}

class _Span {
  const _Span(this.start, this.end, this.url);
  final int start;
  final int end;
  final String url;
}

class _MediaGrid extends StatelessWidget {
  const _MediaGrid({required this.post, required this.store, this.chatId});
  final TgPost post;
  final TgStore store;
  final int? chatId;

  @override
  Widget build(BuildContext context) {
    final media = post.media;
    const cols = 2;
    return Column(
      children: [
        for (var i = 0; i < media.length; i += cols)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              children: [
                for (var j = 0; j < cols; j++)
                  Expanded(
                    child: Padding(
                      padding: EdgeInsets.only(right: j == cols - 1 ? 0 : 4),
                      child: i + j < media.length
                          ? _cell(context, i + j, aspect: 1)
                          : const SizedBox.shrink(),
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  int _tileDecodeWidth(BuildContext context) => channelTileDecodeWidth(context);

  Widget _cell(BuildContext context, int index, {required double aspect}) {
    final m = post.media[index];
    final video = m.kind != TgMediaKind.photo;
    return AspectRatio(
      aspectRatio: aspect,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () =>
              openChannelMedia(context, store, post, index, chatId: chatId),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            clipBehavior: Clip.antiAlias,
            child: Stack(
              fit: StackFit.expand,
              children: [
                Hero(
                  tag: 'channel-image-${m.thumb}',
                  child: ChannelImage(
                    url: m.thumb,
                    tdlib: store.tdlib,
                    decodeWidth: _tileDecodeWidth(context),
                    channel: post.channel,
                    msgId: post.msgId,
                    index: index,
                    fallback: channelImageFallback(m.thumb, m.link),
                  ),
                ),
                if (video)
                  const Center(
                    child: Icon(
                      Icons.play_circle,
                      color: Colors.white,
                      size: 44,
                    ),
                  ),
                if (video && m.duration > 0)
                  Positioned(
                    right: 6,
                    bottom: 6,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.black54,
                        borderRadius: BorderRadius.circular(99),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        child: Text(
                          _clock(m.duration),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

String _fmtDate(int sec) {
  if (sec <= 0) return '';
  final d = DateTime.now().millisecondsSinceEpoch ~/ 1000 - sec;
  if (d < 60) return tr('刚刚');
  if (d < 3600) return tr('{0} 分钟前', [d ~/ 60]);
  if (d < 86400) return tr('{0} 小时前', [d ~/ 3600]);
  final dt = DateTime.fromMillisecondsSinceEpoch(sec * 1000);
  if (dt.year == DateTime.now().year) {
    return tr('{0}月{1}日 {2}:{3}', [
      dt.month,
      dt.day,
      dt.hour.toString().padLeft(2, '0'),
      dt.minute.toString().padLeft(2, '0'),
    ]);
  }
  return tr('{0}年{1}月{2}日', [dt.year, dt.month, dt.day]);
}

String _clock(int s) => s >= 3600
    ? '${s ~/ 3600}:${(s ~/ 60 % 60).toString().padLeft(2, '0')}:${(s % 60).toString().padLeft(2, '0')}'
    : '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';

Future<void> showChannelSuggest(
  BuildContext context,
  TgStore store,
  TgPost post,
) async {
  final sug = TgFilter.suggestions(post);
  final picked = <int>{};
  final custom = TextEditingController();
  var channelOnly = false;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (context) {
      return StatefulBuilder(
        builder: (context, setState) {
          return SafeArea(
            child: Padding(
              padding: EdgeInsets.only(
                left: 16,
                right: 16,
                top: 16,
                bottom: 16 + MediaQuery.viewInsetsOf(context).bottom,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    tr('加入屏蔽'),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 8),
                  if (sug.isEmpty) Text(tr('没有可提取的词或链接')),
                  for (var i = 0; i < sug.length; i++)
                    CheckboxListTile(
                      value: picked.contains(i),
                      title: Text(sug[i].pattern),
                      subtitle: Text(sug[i].kind.label),
                      onChanged: (v) => setState(() {
                        if (v == true) {
                          picked.add(i);
                        } else {
                          picked.remove(i);
                        }
                      }),
                    ),
                  TextField(
                    controller: custom,
                    decoration: InputDecoration(
                      hintText: tr('关键词（以 re: 开头为正则，domain: 为域名）'),
                    ),
                  ),
                  SwitchListTile(
                    title: Text(tr('只对 @{0} 生效', [post.channel])),
                    value: channelOnly,
                    onChanged: (v) => setState(() => channelOnly = v),
                  ),
                  FilledButton(
                    onPressed: () {
                      final ch = channelOnly
                          ? post.channel.toLowerCase()
                          : null;
                      final rules = [
                        for (final i in picked) sug[i].copyWith(channel: ch),
                        ...?TgFilter.importRules(
                          custom.text,
                        )?.rules.map((r) => r.copyWith(channel: ch)),
                      ];
                      for (final r in rules) {
                        store.addRule(r);
                      }
                      Navigator.pop(context);
                    },
                    child: Text(tr('添加')),
                  ),
                ],
              ),
            ),
          );
        },
      );
    },
  );
  custom.dispose();
}
