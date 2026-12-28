import 'package:duanju_app/channels/tg_models.dart';
import 'package:duanju_app/channels/tg_store.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/channels/channel_image.dart';
import 'package:duanju_app/ui/channels/channel_image_viewer.dart';
import 'package:duanju_app/ui/channels/channel_player_page.dart';
import 'package:duanju_app/ui/channels/channel_post_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

TgPost _videoPost({String? url}) => TgPost(
  channel: 'vam3d',
  msgId: 7,
  text: 'clip',
  media: [
    TgMedia(
      kind: TgMediaKind.video,
      thumb: 'video-thumb',
      video: url,
      duration: 247,
      link: 'https://t.me/vam3d/7',
    ),
  ],
);

TgPost _photoPost() => TgPost(
  channel: 'vam3d',
  msgId: 8,
  media: [const TgMedia(kind: TgMediaKind.photo, thumb: 'photo-thumb')],
);

Widget _app(Widget child) => AppScope(
  repository: FakeRepository(),
  formFactor: FormFactor.phone,
  child: MaterialApp(home: Scaffold(body: child)),
);

void main() {
  testWidgets('tapping a web video tile opens the player route', (
    tester,
  ) async {
    final store = TgStore();
    await tester.pumpWidget(
      _app(
        ChannelPostCard(
          post: _videoPost(url: 'https://cdn.example/a.mp4'),
          store: store,
        ),
      ),
    );
    await tester.tap(find.byIcon(Icons.play_circle));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(ChannelPlayerPage), findsOneWidget);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pump();
  });

  testWidgets('tapping a video without a web url opens the player route', (
    tester,
  ) async {
    final store = TgStore();
    await tester.pumpWidget(
      _app(ChannelPostCard(post: _videoPost(), store: store)),
    );
    await tester.tap(find.byIcon(Icons.play_circle));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(ChannelPlayerPage), findsOneWidget);
    await tester.pump();
    expect(find.text('TDLib 登录'), findsOneWidget);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pump();
  });

  testWidgets('video, image and menu taps work after leaving and returning', (
    tester,
  ) async {
    final store = TgStore();
    var visible = true;
    tester.view.physicalSize = const Size(800, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      AppScope(
        repository: FakeRepository(),
        formFactor: FormFactor.phone,
        child: MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) {
              return Scaffold(
                body: Column(
                  children: [
                    TextButton(
                      onPressed: () => setState(() => visible = !visible),
                      child: const Text('switch'),
                    ),
                    Expanded(
                      child: TickerMode(
                        enabled: visible,
                        child: Offstage(
                          offstage: !visible,
                          child: ListView(
                            children: [
                              ChannelPostCard(
                                post: _videoPost(
                                  url: 'https://cdn.example/a.mp4',
                                ),
                                store: store,
                              ),
                              ChannelPostCard(post: _photoPost(), store: store),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );

    await tester.tap(find.text('switch'));
    await tester.pump();
    await tester.tap(find.text('switch'));
    await tester.pump();

    await tester.tap(find.byIcon(Icons.play_circle));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(ChannelPlayerPage), findsOneWidget);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.byType(ChannelImage).last);
    await tester.tap(find.byType(ChannelImage).last);
    await tester.pumpAndSettle();
    expect(find.byType(ChannelImageViewer), findsOneWidget);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.more_vert).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('加入屏蔽…'), findsOneWidget);
  });
}
