import '../local_store.dart';
import '../playback_session.dart';

class ChannelPlaybackHost {
  static LocalStore? store;
}

class ChannelPlayback {
  ChannelPlayback._();

  static final _sessions = <PlaybackSession>{};

  static void attach(PlaybackSession session) => _sessions.add(session);

  static void detach(PlaybackSession session) => _sessions.remove(session);

  static void pauseAll() {
    for (final session in List<PlaybackSession>.of(_sessions)) {
      session.pause();
    }
  }
}
