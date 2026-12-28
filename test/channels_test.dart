import 'dart:io';

import 'package:duanju_app/channels/channel_http.dart';
import 'package:duanju_app/channels/tg_deeplink.dart';
import 'package:duanju_app/channels/tg_filter.dart';
import 'package:duanju_app/channels/tg_models.dart';
import 'package:duanju_app/channels/tdlib_bridge.dart';
import 'package:duanju_app/channels/tg_store.dart';
import 'package:duanju_app/channels/tg_parser.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('channel names accept usernames and t.me links', () {
    expect(TgChannel.normalize('telegram'), 'telegram');
    expect(TgChannel.normalize('@durov'), 'durov');
    expect(TgChannel.normalize('https://t.me/s/telegram'), 'telegram');
    expect(TgChannel.normalize('t.me/telegram/123'), 'telegram');
    expect(TgChannel.normalize('ab'), isNull);
    expect(TgChannel.normalize('bad name'), isNull);
  });

  test('parser reads the public telegram preview fixture', () {
    final html = File('test/fixtures/tg_telegram.html').readAsStringSync();
    final page = TgParser.page(html, 'telegram');
    expect(page.info?.title, isNotEmpty);
    expect(page.posts, isNotEmpty);
    expect(page.before, 441);
    expect(page.posts.first.msgId, greaterThan(page.posts.last.msgId));
    expect(
      page.posts.any((p) => p.text.isNotEmpty || p.media.isNotEmpty),
      isTrue,
    );
  });

  test('block rules hide ads and user keywords', () {
    final ad = TgPost(
      channel: 'demo',
      msgId: 1,
      text: '#广告 点击官网注册领取彩金',
      links: ['https://spam.example/x'],
    );
    expect(TgFilter.heuristic(ad).blocked, isTrue);

    final post = TgPost(channel: 'demo', msgId: 2, text: '今晚更新两集');
    final rules = [TgRule(kind: TgRuleKind.keyword, pattern: '更新')];
    expect(TgFilter.verdict(post, rules, heuristics: false).blocked, isTrue);
    expect(TgFilter.verdict(post, const [], heuristics: true).blocked, isFalse);
  });

  test('deep links classify channels bots invites and private posts', () {
    expect(TgDeepLink.parse('https://t.me/durov'), isA<TgChannelLink>());
    expect(
      (TgDeepLink.parse('https://t.me/durov/12') as TgChannelLink).msgId,
      12,
    );
    expect(TgDeepLink.parse('https://t.me/+AbCdEf'), isA<TgInviteLink>());
    expect(
      (TgDeepLink.parse('https://t.me/c/123456/9') as TgPrivateLink).msgId,
      9,
    );
    expect(
      TgDeepLink.parse('https://t.me/samplebot?start=hello'),
      isA<TgBotDeepLink>(),
    );
    expect(TgDeepLink.parse('@telegram'), isA<TgChannelLink>());
  });

  test('telegram links map to the app url before the browser', () {
    expect(
      telegramLaunchFor('https://t.me/durov')?.appUrl,
      'tg://resolve?domain=durov',
    );
    expect(
      telegramLaunchFor('t.me/durov/12')?.appUrl,
      'tg://resolve?domain=durov&post=12',
    );
    expect(
      telegramLaunchFor('https://t.me/joinchat/AbCdEf')?.appUrl,
      'tg://join?invite=AbCdEf',
    );
    expect(
      telegramLaunchFor('https://t.me/+AbCdEf')?.appUrl,
      'tg://join?invite=AbCdEf',
    );
    expect(
      telegramLaunchFor('https://t.me/samplebot?start=hello')?.appUrl,
      'tg://resolve?domain=samplebot&start=hello',
    );
    expect(telegramLaunchFor('https://mypikpak.com/s/abc'), isNull);
  });

  test('web and tdlib album ids collapse to one post', () {
    TgMedia photo(String link) =>
        TgMedia(kind: TgMediaKind.photo, thumb: link, link: link);
    final web = TgPost(
      channel: 'Seele_WW_Leak',
      msgId: 12607,
      date: 1700000000,
      text: 'album',
      media: [
        photo('https://t.me/Seele_WW_Leak/12607'),
        photo('https://t.me/Seele_WW_Leak/12607'),
        photo('https://t.me/Seele_WW_Leak/12607'),
        photo('https://t.me/Seele_WW_Leak/12607'),
      ],
    );
    final tdlib = TgPost(
      channel: 'Seele_WW_Leak',
      msgId: 12610,
      date: 1700000000,
      text: 'album',
      media: [
        TgMedia(
          kind: TgMediaKind.photo,
          thumb: 'tdfile://1',
          link: 'https://t.me/Seele_WW_Leak/12607',
        ),
        TgMedia(
          kind: TgMediaKind.photo,
          thumb: 'tdfile://2',
          link: 'https://t.me/Seele_WW_Leak/12608',
        ),
        TgMedia(
          kind: TgMediaKind.photo,
          thumb: 'tdfile://3',
          link: 'https://t.me/Seele_WW_Leak/12609',
        ),
        TgMedia(
          kind: TgMediaKind.photo,
          thumb: 'tdfile://4',
          link: 'https://t.me/Seele_WW_Leak/12610',
        ),
      ],
    );
    final merged = collapseAlbumDuplicates([web, tdlib]);
    expect(merged, hasLength(1));
    expect(merged.single.msgId, 12607);
    expect(merged.single.media.first.thumb, 'tdfile://1');

    final repost = TgPost(
      channel: 'Seele_WW_Leak',
      msgId: 12700,
      date: 1700003600,
      text: 'album',
      media: [
        photo('https://t.me/Seele_WW_Leak/12700'),
        photo('https://t.me/Seele_WW_Leak/12701'),
        photo('https://t.me/Seele_WW_Leak/12702'),
        photo('https://t.me/Seele_WW_Leak/12703'),
      ],
    );
    expect(collapseAlbumDuplicates([web, repost]), hasLength(2));
  });

  test(
    'local tdlib stream stays direct even when channels use the node proxy',
    () {
      expect(
        channelFindProxy(
          Uri.parse('http://127.0.0.1:4321/tdfile/9?c=demo&m=7'),
        ),
        'DIRECT',
      );
    },
  );

  test('tdlib page timeout is not treated as a channel that cannot open', () {
    expect(channelTdlibPageTimeout, const Duration(seconds: 45));
    expect(
      channelTdlibCannotOpen('TimeoutException after 0:00:08.000000'),
      isFalse,
    );
    expect(
      channelTdlibCannotOpen(
        '@demo 是私有频道或你没有访问权限（CHANNEL_PRIVATE），需要先用这个账号加入。',
      ),
      isTrue,
    );
    expect(
      channelVideoNeedsTdlib('https://cdn.example/v.mp4', tdlibReady: true),
      isTrue,
    );
    expect(
      channelVideoNeedsTdlib('tdfile://9?r=abc', tdlibReady: true),
      isFalse,
    );
  });

  test('loadMore replaces stale cached file ids with the fresh tdlib page', () {
    final cached = TgPost(
      channel: 'AIguoman18',
      msgId: 40,
      date: 1,
      text: 'old',
      media: [
        TgMedia(
          kind: TgMediaKind.video,
          thumb: 'tdfile://3?r=thumb',
          video: 'tdfile://4?r=video',
          duration: 12,
        ),
      ],
    );
    final fresh = TgPost(
      channel: 'AIguoman18',
      msgId: 40,
      date: 1,
      text: 'old',
      media: [
        TgMedia(
          kind: TgMediaKind.video,
          thumb: 'tdfile://80?r=thumb',
          video: 'tdfile://81?r=video',
          duration: 12,
        ),
      ],
    );
    adoptChannelPostFiles(cached, fresh);
    expect(cached.media.single.video, 'tdfile://81?r=video');
    expect(cached.media.single.thumb, 'tdfile://80?r=thumb');

    final loadMore = TgPost(
      channel: 'AIguoman18',
      msgId: 12,
      media: [
        TgMedia(
          kind: TgMediaKind.video,
          thumb: 'tdfile://90?r=later-thumb',
          video: 'tdfile://91?r=later-video',
        ),
      ],
    );
    expect(loadMore.media.single.video, startsWith('tdfile://91'));
  });

  test('tdlib ready hides the web preview unavailable card', () {
    const message = '@AIguoman18 的网页预览不可用（频道关闭了网页预览或不是公开频道）。可「在 Telegram 中打开」。';
    expect(
      channelFeedErrorVisible(
        error: message,
        tdlibReady: true,
        previewUnavailable: message,
      ),
      isFalse,
    );
    expect(
      channelFeedErrorVisible(
        error: message,
        tdlibReady: false,
        previewUnavailable: message,
      ),
      isTrue,
    );
    expect(
      channelFeedErrorVisible(
        error: '无法打开该频道',
        tdlibReady: true,
        previewUnavailable: message,
      ),
      isTrue,
    );
  });
}
