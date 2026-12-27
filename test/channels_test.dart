import 'dart:io';

import 'package:duanju_app/channels/tg_deeplink.dart';
import 'package:duanju_app/channels/tg_filter.dart';
import 'package:duanju_app/channels/tg_models.dart';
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
}
