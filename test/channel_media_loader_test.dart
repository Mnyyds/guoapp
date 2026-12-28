import 'dart:async';

import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/cover_loader.dart';
import 'package:duanju_app/ui/channels/channel_image.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('failed channel image work releases the loader slot', () async {
    final started = <int>[];
    final gates = <int, Completer<CoverAsset>>{};
    CoverRequest start(int index) => CoverLoader.enqueue(() {
      started.add(index);
      return (gates[index] = Completer<CoverAsset>()).future;
    });

    final requests = [for (var index = 0; index < 5; index++) start(index)];
    expect(started, [0, 1, 2, 3]);

    gates[0]!.completeError(StateError('download failed'));
    await expectLater(requests[0].asset, throwsStateError);
    await Future<void>.delayed(Duration.zero);
    expect(started, [0, 1, 2, 3, 4]);

    requests[1].cancel();
    for (final entry in gates.entries) {
      if (!entry.value.isCompleted) {
        entry.value.complete(const CoverAsset.memory(null));
      }
    }
    await Future.wait([
      for (final request in requests.skip(1))
        request.asset.then<void>((_) {}, onError: (_) {}),
    ]);
  });

  test('prefetch stays paused until the player closes', () {
    final images = ChannelImageBytes.instance;
    images.resume();
    images.pause();
    expect(images.paused, isTrue);
    images.prefetch(['https://example.invalid/thumb.jpg']);
    expect(images.inflightCount, 0);
    images.resume();
    expect(images.paused, isFalse);
  });
}
