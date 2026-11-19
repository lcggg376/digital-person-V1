import 'dart:async';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:digital_companion_demo/demo_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:record/record.dart';

import 'demo_controller_test.dart' as fixture;

class DelayedRecorder extends fixture.TestRecorder {
  final startGate = Completer<Stream<Uint8List>>();
  void Function(RecordConfig)? configChanged;
  @override
  Future<void> setOnConfigChanged(void Function(RecordConfig)? callback) async {
    configChanged = callback;
  }

  @override
  Future<Stream<Uint8List>> startStream(RecordConfig config) async {
    starts++;
    return startGate.future;
  }
}

class LateEventsPlayer extends fixture.TestPlayer {
  final events = StreamController<AudioEvent>.broadcast();
  @override
  Stream<AudioEvent> get eventStream => events.stream;
  // A boundary double that can deliver queued platform events after disposal.
  @override
  Future<void> dispose() async {}
  Future<void> closeEvents() async {
    await super.dispose();
    await events.close();
  }
}

class SlowDisposePlayer extends fixture.TestPlayer {
  final disposal = Completer<void>();
  @override
  Future<void> dispose() async {
    await disposal.future;
    await super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'late completed-player cleanup cannot clear a new playback state',
    () async {
      final first = SlowDisposePlayer();
      final next = fixture.TestPlayer();
      var created = 0;
      final demo = DemoController(
        recorder: fixture.TestRecorder(),
        createPlayer: () => created++ == 0 ? first : next,
        client: MockClient(
          (_) async => http.Response.bytes(fixture.sampleWav(), 200),
        ),
      );
      addTearDown(() async {
        demo.dispose();
        await fixture.flush();
      });
      await demo.readAnswer('old');
      first.complete.add(null);
      await fixture.flush();
      await demo.stop();
      await demo.readAnswer('new');
      first.disposal.complete();
      await fixture.flush();
      expect(next.active, true);
      expect(demo.playing, true);
      expect(demo.busy, true);
      expect(demo.status, '正在回答');
      expect(demo.subtitle, 'new');
    },
  );

  test('cancelled playback startup cannot stop the next read-aloud', () async {
    final player = LateEventsPlayer();
    final replacement = fixture.TestPlayer();
    var created = 0;
    final gate = Completer<void>();
    player.startGate = gate;
    final demo = DemoController(
      recorder: fixture.TestRecorder(),
      createPlayer: () => created++ == 0 ? player : replacement,
      client: MockClient(
        (_) async => http.Response.bytes(fixture.sampleWav(), 200),
      ),
    );
    addTearDown(() async {
      demo.dispose();
      await fixture.flush();
      await player.closeEvents();
    });
    final old = demo.readAnswer('旧回答');
    await fixture.flush();
    await demo.stop();
    await demo.readAnswer('新回答');
    expect(replacement.active, true);
    replacement.positions.add(const Duration(milliseconds: 100));
    await fixture.flush();
    final currentMouth = demo.mouth;
    player.positions.add(const Duration(milliseconds: 4000));
    player.complete.add(null);
    player.states.add(PlayerState.stopped);
    player.events.addError(Exception('old audio failure'));
    gate.complete();
    await old;
    await fixture.flush();
    expect(replacement.active, true);
    expect(player.active, false);
    expect(demo.subtitle, '新回答');
    expect(demo.playing, true);
    expect(demo.busy, true);
    expect(demo.error, isEmpty);
    expect(demo.mouth, currentMouth);
  });

  test('closing voice during recorder startup leaves text available', () async {
    final recorder = DelayedRecorder();
    final player = fixture.TestPlayer();
    final socket = fixture.TestSocket();
    final demo = DemoController(
      recorder: recorder,
      createPlayer: () => player,
      connect: (_) => socket,
      client: MockClient(
        (_) async => http.Response(
          '{"assistant_text":"文字正常"}',
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      ),
    );
    addTearDown(() async {
      demo.dispose();
      await fixture.flush();
    });
    await demo.toggleVoice();
    socket.event(demo, 'session.ready');
    await fixture.flush();
    socket.event(demo, 'capture.resume');
    await fixture.flush();
    expect(recorder.starts, 1);
    await demo.closeVoice();
    socket.event(demo, 'turn.completed');
    recorder.startGate.complete(recorder.frames.stream);
    await Future<void>.delayed(const Duration(milliseconds: 350));
    expect(demo.voiceOn, false);
    expect(demo.busy, false);
    await demo.sendText('改用文字');
    expect(demo.messages.last['content'], '文字正常');
  });

  test(
    'late recorder startup failure does not discard a new text answer',
    () async {
      final recorder = DelayedRecorder();
      final socket = fixture.TestSocket();
      final response = Completer<http.Response>();
      final demo = DemoController(
        recorder: recorder,
        createPlayer: fixture.TestPlayer.new,
        connect: (_) => socket,
        client: MockClient((_) => response.future),
      );
      addTearDown(() async {
        demo.dispose();
        await fixture.flush();
      });
      await demo.toggleVoice();
      socket.event(demo, 'session.ready');
      await fixture.flush();
      socket.event(demo, 'capture.resume');
      await fixture.flush();
      await demo.closeVoice();
      final pending = demo.sendText('文字问题');
      await fixture.flush();
      recorder.configChanged?.call(
        const RecordConfig(encoder: AudioEncoder.wav),
      );
      recorder.startGate.completeError(Exception('旧录音失败'));
      await fixture.flush();
      response.complete(http.Response('{"assistant_text":"kept"}', 200));
      await pending;
      expect(demo.messages.last['content'], 'kept');
      expect(demo.error, isEmpty);
    },
  );

  for (final fault in ['disconnect', 'error']) {
    test(
      'idle voice socket $fault does not discard a new text answer',
      () async {
        final response = Completer<http.Response>();
        final socket = fixture.TestSocket();
        final demo = DemoController(
          recorder: fixture.TestRecorder(),
          createPlayer: fixture.TestPlayer.new,
          connect: (_) => socket,
          client: MockClient((_) => response.future),
        );
        addTearDown(() async {
          demo.dispose();
          await fixture.flush();
        });
        await demo.toggleVoice();
        socket.event(demo, 'session.ready');
        await fixture.flush();
        socket.event(demo, 'capture.resume');
        await fixture.flush();
        await demo.closeVoice();
        final pending = demo.sendText('文字问题');
        await fixture.flush();
        if (fault == 'disconnect') {
          await socket.incoming.close();
        } else {
          socket.incoming.addError(Exception('旧语音连接失败'));
        }
        await fixture.flush();
        response.complete(http.Response('{"assistant_text":"kept"}', 200));
        await pending;
        expect(demo.messages.last['content'], 'kept');
        expect(demo.error, isEmpty);
      },
    );
  }

  test(
    'old connection completion does not clear a replacement voice session',
    () async {
      final old = fixture.TestSocket();
      final replacement = fixture.TestSocket();
      var connections = 0;
      final demo = DemoController(
        recorder: fixture.TestRecorder(),
        createPlayer: fixture.TestPlayer.new,
        connect: (_) => connections++ == 0 ? old : replacement,
      );
      addTearDown(() async {
        demo.dispose();
        await fixture.flush();
      });
      await demo.toggleVoice();
      old.event(demo, 'session.ready');
      await fixture.flush();
      old.event(demo, 'capture.resume');
      await fixture.flush();
      old.incoming.addError(Exception('connection failed'));
      await fixture.flush();
      await demo.toggleVoice();
      replacement.event(demo, 'session.ready');
      await fixture.flush();
      replacement.event(demo, 'capture.resume');
      await fixture.flush();
      await old.incoming.close();
      await fixture.flush();
      expect(demo.voiceOn, true);
      expect(demo.gated, false);
      expect(demo.error, isEmpty);
      expect(replacement.sink.closed, false);
    },
  );
}
