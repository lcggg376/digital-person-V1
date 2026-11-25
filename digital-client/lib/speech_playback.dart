import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';

class SpeechPlayback {
  const SpeechPlayback({
    required this.completed,
    required this.positions,
    required this.interrupted,
    required this.events,
    required this.play,
    required this.stop,
    required this.dispose,
  });

  factory SpeechPlayback.fromPlayer(AudioPlayer player) => SpeechPlayback(
    completed: player.onPlayerComplete,
    positions: player.onPositionChanged,
    interrupted: player.onPlayerStateChanged
        .where(
          (state) =>
              state == PlayerState.paused || state == PlayerState.stopped,
        )
        .map((_) {}),
    events: player.eventStream.map((_) {}),
    play: (bytes) => player.play(BytesSource(bytes, mimeType: 'audio/wav')),
    stop: player.stop,
    dispose: player.dispose,
  );

  final Stream<void> completed, interrupted, events;
  final Stream<Duration> positions;
  final Future<void> Function(Uint8List) play;
  final Future<void> Function() stop, dispose;
}
