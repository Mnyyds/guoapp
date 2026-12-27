import 'package:media_kit/media_kit.dart';

/// Active channel video players. The shell pauses them when the user leaves
/// the channels tab so they do not keep decoding beside drama or ASMR.
class ChannelPlayback {
  ChannelPlayback._();

  static final _players = <Player>{};

  static void attach(Player player) => _players.add(player);

  static void detach(Player player) => _players.remove(player);

  static void pauseAll() {
    for (final player in List<Player>.of(_players)) {
      player.pause();
    }
  }
}
