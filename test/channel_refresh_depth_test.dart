import 'dart:async';
import 'dart:io';

import 'package:duanju_app/channels/tg_client.dart';
import 'package:duanju_app/channels/tg_models.dart';
import 'package:duanju_app/channels/tg_store.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/channels/channel_image.dart';
import 'package:duanju_app/ui/channels/channels_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'support/fakes.dart';

class _SupportPath extends PathProviderPlatform {
  @override
  Future<String?> getApplicationSupportPath() async =>
      Directory.systemTemp.createTempSync('guo-channel-test').path;
}

String _pageHtml(int start) {
  final posts = [
    for (var id = start; id > start - 20 && id > 0; id--)
      '''
<div class="tgme_widget_message_wrap">
<div class="tgme_widget_message" data-post="demo/$id">
  <div class="tgme_widget_message_text">post $id refreshed</div>
  <time datetime="2026-01-01T00:00:00+00:00"></time>
</div>
</div>
''',
  ].join();
  final next = start - 20;
  return '''
<html><body>
$posts
<link rel="prev" href="/s/demo?before=$next">
</body></html>
''';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  PathProviderPlatform.instance = _SupportPath();

  test('post page links are not used as image fallbacks', () {
    expect(
      channelImageFallback(
        'https://cdn5.telesco.pe/file/abc',
        'https://t.me/demo/1',
      ),
      'https://cdn5.telesco.pe/file/abc',
    );
    expect(channelImageFallback('tdfile://9', 'https://t.me/demo/1'), isNull);
    expect(channelImageHttpUrl('https://t.me/demo/1'), isFalse);
  });

  test('viewport refresh reloads the visible message window', () async {
    final requested = <String>[];
    final client = TgClient()
      ..fixture = (url) async {
        requested.add(url);
        final before = int.tryParse(
          Uri.parse(url).queryParameters['before'] ?? '',
        );
        final start = before == null ? 200 : before - 1;
        return (_pageHtml(start), url);
      };
    final store = TgStore(client: client);
    store.loaded = true;
    store.channels.add(TgChannel(username: 'demo', title: 'Demo'));
    store.posts['demo'] = [
      for (var id = 200; id >= 40; id--)
        TgPost(
          channel: 'demo',
          msgId: id,
          date: id,
          text: 'post $id',
          media: [
            TgMedia(
              kind: TgMediaKind.video,
              thumb: 'tdfile://$id?r=r$id',
              video: 'tdfile://${id + 1000}?r=v$id',
              link: 'https://t.me/demo/$id',
            ),
          ],
        ),
    ];
    store.before['demo'] = 40;
    final around = [
      for (final post in store.posts['demo']!)
        if (post.msgId <= 110 && post.msgId >= 100) post,
    ];
    await store.refreshWindow('demo', around);
    expect(requested, isNotEmpty);
    expect(requested.last, contains('before=111'));
    expect(store.posts['demo']!.any((post) => post.msgId == 40), isTrue);
    expect(store.before['demo'], 40);
    expect(
      store.posts['demo']!
          .where((post) => post.msgId <= 50)
          .every((post) => post.media.single.video!.startsWith('tdfile://')),
      isTrue,
    );
  });

  test('history of 150 posts keeps playback refs on the oldest videos', () async {
    final client = TgClient()
      ..fixture = (url) async {
        final before = int.tryParse(
          Uri.parse(url).queryParameters['before'] ?? '',
        );
        final start = before == null ? 180 : before - 1;
        return (_pageHtml(start), url);
      };
    final store = TgStore(client: client);
    store.loaded = true;
    store.channels.add(TgChannel(username: 'demo', title: 'Demo'));
    store.before['demo'] = 180;
    store.posts['demo'] = [
      for (var id = 180; id > 160; id--)
        TgPost(
          channel: 'demo',
          msgId: id,
          date: id,
          text: 'post $id',
          media: [
            TgMedia(
              kind: TgMediaKind.video,
              thumb: 'tdfile://$id?r=thumb$id',
              video: 'tdfile://${id + 500}?r=video$id',
              link: 'https://t.me/demo/$id',
            ),
          ],
        ),
    ];
    while ((store.posts['demo']?.length ?? 0) < 150 &&
        store.before['demo'] != null) {
      await store.loadMore('demo');
    }
    final posts = store.posts['demo']!;
    expect(posts.length, greaterThanOrEqualTo(150));
    final oldest = [...posts]..sort((a, b) => a.msgId.compareTo(b.msgId));
    expect(oldest.first.msgId, lessThan(40));
    for (final post in oldest.take(8)) {
      expect(post.msgId, greaterThan(0));
    }
    for (final post in posts.where((post) => post.msgId > 160)) {
      expect(post.media.first.video, startsWith('tdfile://'));
    }
  });

  testWidgets('refresh tap works deep in history while an older page loads', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final requested = <String>[];
    final gate = Completer<void>();
    var blockOlder = false;
    final client = TgClient()
      ..fixture = (url) async {
        requested.add(url);
        if (blockOlder) await gate.future;
        final before = int.tryParse(
          Uri.parse(url).queryParameters['before'] ?? '',
        );
        final start = before == null ? 200 : before - 1;
        return (_pageHtml(start), url);
      };
    final store = TgStore(client: client);
    store.loaded = true;
    store.channels.add(TgChannel(username: 'demo', title: 'Demo'));
    store.posts['demo'] = [
      for (var id = 200; id > 80; id--)
        TgPost(channel: 'demo', msgId: id, date: id, text: 'post $id'),
    ];
    store.before['demo'] = 81;
    store.fetchedAt['demo'] = DateTime.now().millisecondsSinceEpoch;

    await tester.pumpWidget(
      AppScope(
        repository: FakeRepository(),
        formFactor: FormFactor.phone,
        child: MaterialApp(home: ChannelsPage(store: store)),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final scrollable = tester.state<ScrollableState>(
      find.byType(Scrollable).last,
    );
    scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
    await tester.pump();

    blockOlder = true;
    final pending = store.loadMore('demo');
    await tester.pump();

    final refresh = find.byTooltip('刷新');
    expect(refresh, findsOneWidget);
    final beforeTap = requested.length;
    await tester.tap(refresh);
    await tester.pump();
    expect(tester.takeException(), isNull);
    final spin = tester.widget<RotationTransition>(
      find.descendant(of: refresh, matching: find.byType(RotationTransition)),
    );
    expect(spin.turns.isAnimating, isTrue);
    gate.complete();
    await pending.timeout(const Duration(seconds: 5));
    await tester.pump(const Duration(milliseconds: 700));
    expect(requested.length, greaterThan(beforeTap));
    expect(requested.any((url) => url.contains('before=')), isTrue);
  });
}
