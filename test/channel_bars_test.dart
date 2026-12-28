import 'dart:io';

import 'package:duanju_app/channels/tg_models.dart';
import 'package:duanju_app/channels/tg_store.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/channels/channels_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'support/fakes.dart';

class _SupportPath extends PathProviderPlatform {
  @override
  Future<String?> getApplicationSupportPath() async =>
      Directory.systemTemp.createTempSync('guo-channel-bars').path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  PathProviderPlatform.instance = _SupportPath();

  Future<List<ScrollNotification>> pumpFeed(WidgetTester tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final store = TgStore();
    store.loaded = true;
    store.channels.add(TgChannel(username: 'demo', title: 'Demo'));
    store.channels.add(TgChannel(username: 'other', title: 'Other'));
    store.posts['demo'] = [
      for (var id = 80; id > 0; id--)
        TgPost(channel: 'demo', msgId: id, date: id, text: 'post $id'),
    ];
    store.posts['other'] = [
      for (var id = 40; id > 0; id--)
        TgPost(channel: 'other', msgId: id, date: id, text: 'other $id'),
    ];
    store.before['demo'] = null;
    store.before['other'] = null;
    store.fetchedAt['demo'] = DateTime.now().millisecondsSinceEpoch;
    store.fetchedAt['other'] = DateTime.now().millisecondsSinceEpoch;

    final seen = <ScrollNotification>[];
    await tester.pumpWidget(
      AppScope(
        repository: FakeRepository(),
        formFactor: FormFactor.phone,
        child: MaterialApp(
          home: NotificationListener<ScrollNotification>(
            onNotification: (notification) {
              seen.add(notification);
              return false;
            },
            child: ChannelsPage(store: store),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    seen.clear();
    return seen;
  }

  testWidgets('drag and fling forward ballistic scroll updates', (tester) async {
    final seen = await pumpFeed(tester);
    await tester.fling(find.byType(Scrollable).last, const Offset(0, -500), 2500);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    expect(
      seen.whereType<ScrollUpdateNotification>().any((n) => n.dragDetails == null),
      isTrue,
    );
    await tester.pumpAndSettle();
    expect(seen.whereType<ScrollEndNotification>(), isNotEmpty);
  });

  testWidgets('drag that stops midway settles when released', (tester) async {
    final seen = await pumpFeed(tester);
    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(Scrollable).last),
    );
    await gesture.moveBy(const Offset(0, -180));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(seen.whereType<ScrollEndNotification>(), isNotEmpty);
  });

  testWidgets('fling interrupted by a new drag does not settle first', (
    tester,
  ) async {
    final seen = await pumpFeed(tester);
    await tester.fling(find.byType(Scrollable).last, const Offset(0, -500), 2500);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 32));
    seen.clear();
    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(Scrollable).last),
    );
    await tester.pump();
    expect(seen.whereType<ScrollEndNotification>(), isEmpty);
    await gesture.moveBy(const Offset(0, -40));
    await tester.pump();
    expect(
      seen.whereType<ScrollStartNotification>().any((n) => n.dragDetails != null),
      isTrue,
    );
    expect(seen.whereType<ScrollEndNotification>(), isEmpty);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(seen.whereType<ScrollEndNotification>(), isNotEmpty);
  });

  testWidgets('switching channel tabs does not move the bars', (tester) async {
    final seen = await pumpFeed(tester);
    await tester.tap(find.text('Other'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      seen.whereType<ScrollUpdateNotification>().where(
        (n) => n.metrics.axis == Axis.vertical,
      ),
      isEmpty,
    );
  });
}
