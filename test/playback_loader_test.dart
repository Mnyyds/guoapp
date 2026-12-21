import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/playback_loader.dart';
import 'package:duanju_app/playback_preloader.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

class _FlakyRepository extends FakeRepository {
  int resolveCalls = 0;
  int failuresLeft = 0;
  String failureCode = '';

  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) async {
    resolveCalls++;
    if (failuresLeft > 0) {
      failuresLeft--;
      throw AppFailure('解析失败', code: failureCode);
    }
    return const PlaybackPlan(url: 'http://127.0.0.1/1', session: 's1');
  }
}

void main() {
  final episode = Episode(const {'currentEpisode': 1}, 1);

  test('resolve failure retries once then succeeds', () async {
    final repository = _FlakyRepository()..failuresLeft = 1;
    final loader = PlaybackLoader(repository, retryDelay: Duration.zero);
    final plan = await loader.load(drama('r1'), episode);
    expect(plan?.session, 's1');
    expect(repository.resolveCalls, 2);
  });

  test('resolve retry stops after max attempts', () async {
    final repository = _FlakyRepository()..failuresLeft = 9;
    final loader = PlaybackLoader(repository, retryDelay: Duration.zero);
    await expectLater(loader.load(drama('r1'), episode), throwsA(anything));
    expect(repository.resolveCalls, PlaybackLoader.maxAttempts);
  });

  test('resolve retry can be disabled and skips login failures', () async {
    final off = _FlakyRepository()..failuresLeft = 1;
    final loader = PlaybackLoader(off, retryDelay: Duration.zero);
    await expectLater(
      loader.load(drama('r1'), episode, retry: false),
      throwsA(anything),
    );
    expect(off.resolveCalls, 1);

    final login = _FlakyRepository()
      ..failuresLeft = 1
      ..failureCode = 'source_login';
    final loginLoader = PlaybackLoader(login, retryDelay: Duration.zero);
    await expectLater(
      loginLoader.load(drama('r1'), episode),
      throwsA(anything),
    );
    expect(login.resolveCalls, 1);
  });

  test('preload waits for a healthy current buffer', () {
    // 旧门槛 1.5 秒领先就预加载抢带宽；现在中段需 8 秒。
    expect(
      preloadBufferReady(
        aheadMs: 1500,
        remainingMs: 60000,
        buffering: false,
        playing: true,
      ),
      isFalse,
    );
    expect(
      preloadBufferReady(
        aheadMs: 8000,
        remainingMs: 60000,
        buffering: false,
        playing: true,
      ),
      isTrue,
    );
    // 片尾放宽到 3 秒，保证切集前来得及。
    expect(
      preloadBufferReady(
        aheadMs: 3000,
        remainingMs: 20000,
        buffering: false,
        playing: true,
      ),
      isTrue,
    );
    expect(
      preloadBufferReady(
        aheadMs: 30000,
        remainingMs: 60000,
        buffering: true,
        playing: true,
      ),
      isFalse,
    );
    expect(
      preloadBufferReady(
        aheadMs: 30000,
        remainingMs: 60000,
        buffering: false,
        playing: false,
      ),
      isFalse,
    );
    // 暂停即使已到片尾也不预加载：非播放不消耗订阅流量。
    expect(
      preloadBufferReady(
        aheadMs: 4000,
        remainingMs: 40000,
        buffering: false,
        playing: false,
      ),
      isFalse,
    );
  });
}
