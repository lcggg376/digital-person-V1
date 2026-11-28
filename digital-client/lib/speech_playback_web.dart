import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import 'speech_playback.dart';

web.AudioContext? _context;
Future<Object?>? _activation;

bool supportsBrowserVoiceCapture() =>
    web.window.isSecureContext &&
    web.window.navigator.hasProperty('mediaDevices'.toJS).toDart;

// The context that is resumed during the tap also plays the deferred WAV.
void activateLearningAudio() {
  try {
    final context = _context ??= web.AudioContext();
    _activation = context.resume().toDart.then<Object?>(
      (_) => null,
      onError: (Object error) => error,
    );
  } catch (error) {
    _activation = Future.value(error);
  }
}

SpeechPlayback? activatedSpeechPlayback() {
  final context = _context;
  final activation = _activation;
  if (context == null || activation == null) return null;
  final player = _WebSpeechPlayback(context, activation);
  return SpeechPlayback(
    completed: player.completed.stream,
    positions: player.positions.stream,
    interrupted: player.interrupted.stream,
    events: const Stream.empty(),
    play: player.play,
    stop: player.stop,
    dispose: player.dispose,
  );
}

class _WebSpeechPlayback {
  _WebSpeechPlayback(this.context, this.activation);

  final web.AudioContext context;
  final Future<Object?> activation;
  final completed = StreamController<void>();
  final positions = StreamController<Duration>();
  final interrupted = StreamController<void>();
  final stopped = Completer<Object?>();
  web.AudioBufferSourceNode? source;
  Timer? ticker;

  Future<void> play(Uint8List bytes) async {
    final problem = await Future.any([activation, stopped.future]);
    if (stopped.isCompleted) return;
    if (problem != null || context.state != 'running') {
      throw StateError('浏览器音频未获授权，请点击重播');
    }
    // Web Audio takes ownership of the input buffer. Keep the original WAV
    // available to the controller for mouth amplitude and cue timestamps.
    final buffer = await context
        .decodeAudioData(Uint8List.fromList(bytes).buffer.toJS)
        .toDart;
    if (stopped.isCompleted) return;
    if (context.state != 'running') throw StateError('浏览器音频已暂停');
    final node = source = context.createBufferSource()..buffer = buffer;
    node.connect(context.destination);
    node.onended = ((web.Event _) {
      detach();
      if (!stopped.isCompleted) completed.add(null);
    }).toJS;
    final startedAt = context.currentTime;
    node.start();
    ticker = Timer.periodic(const Duration(milliseconds: 32), (_) {
      if (context.state != 'running') {
        interrupted.add(null);
        return;
      }
      positions.add(
        Duration(
          microseconds: ((context.currentTime - startedAt) * 1000000).round(),
        ),
      );
    });
  }

  web.AudioBufferSourceNode? detach() {
    ticker?.cancel();
    ticker = null;
    final node = source;
    source = null;
    node?.onended = null;
    node?.disconnect();
    return node;
  }

  Future<void> stop() async {
    if (stopped.isCompleted) return;
    stopped.complete(null);
    detach()?.stop();
  }

  Future<void> dispose() async {
    await stop();
    await Future.wait([
      completed.close(),
      positions.close(),
      interrupted.close(),
    ]);
  }
}
