import 'dart:async';

import 'package:digital_companion_demo/demo_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'demo_controller_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'library cancels synthesis and rejects its late audio after returning',
    () async {
      final render = Completer<http.Response>();
      http.Request? pending;
      final paths = <String>[];
      final players = fixture.TestPlayers();
      final demo = DemoController(
        recorder: fixture.TestRecorder(),
        createPlayer: players.create,
        client: MockClient((request) async {
          paths.add(request.url.path);
          if (request.url.path.endsWith('/render')) {
            pending = request;
            return render.future;
          }
          return fixture.speechResponse(request);
        }),
      );
      final speaking = demo.readAnswer('已保存的回答');
      await fixture.flush();
      await demo.enterLibrary();
      demo.leaveLibrary();
      render.complete(fixture.speechResponse(pending!));
      await speaking;
      expect(paths, ['/api/v1/speech/render', '/api/v1/speech/cancel']);
      expect(players.plays, 0);
      expect(demo.libraryCleanupPending, false);
      demo.dispose();
    },
  );
  for (final delayed in [false, true]) {
    test(
      'library stops playback including delayed player start: $delayed',
      () async {
        final players = fixture.TestPlayers();
        if (delayed) players.startGate = Completer<void>();
        final demo = DemoController(
          recorder: fixture.TestRecorder(),
          createPlayer: players.create,
          client: MockClient(
            (request) async => fixture.speechResponse(request),
          ),
        );
        final speaking = demo.readAnswer('保留回答');
        await fixture.flush();
        final entering = demo.enterLibrary();
        if (delayed) {
          await fixture.flush();
          players.startGate!.complete();
        }
        await entering;
        await speaking;
        demo.leaveLibrary();
        expect(players.all.every((player) => !player.active), true);
        expect(demo.playing, false);
        expect(demo.voiceOn, false);
        expect(demo.libraryCleanupPending, false);
        expect(demo.mouth, 0);
        demo.dispose();
      },
    );
  }
  test(
    'late microphone permission does not start listening inside library',
    () async {
      final recorder = fixture.TestRecorder()
        ..permissionGate = Completer<bool>();
      final demo = DemoController(
        recorder: recorder,
        connect: (_) => fixture.TestSocket(),
      );
      final starting = demo.toggleVoice();
      await fixture.flush();
      final entering = demo.enterLibrary();
      recorder.permissionGate!.complete(true);
      await starting;
      await entering;
      expect(recorder.starts, 0);
      expect(demo.voiceOn, false);
      demo.dispose();
    },
  );
  test('opening library retains accepted text answer without starting automatic speech', () async {
    final gate = Completer<http.Response>();
    final paths = <String>[];
    final demo = DemoController(
      recorder: fixture.TestRecorder(),
      client: MockClient((request) async {
        paths.add(request.url.path);
        return gate.future;
      }),
    )..textAutoSpeak = true;
    final sending = demo.sendText('question');
    await fixture.flush();
    await demo.enterLibrary();
    demo.leaveLibrary();
    gate.complete(http.Response('{"assistant_text":"answer"}', 200));
    await sending;
    expect(demo.messages.last['content'], 'answer');
    expect(paths, ['/api/v1/chat/respond']);
    expect(demo.textAutoSpeak, true);
    expect(demo.voiceOn, false);
    demo.dispose();
  });
  for (final commitAlreadyReceived in [true, false]) {
    test(
      'library keeps accepted voice with commit received: $commitAlreadyReceived',
      () async {
        final socket = fixture.TestSocket();
        final players = fixture.TestPlayers();
        final demo = DemoController(
          recorder: fixture.TestRecorder(),
          connect: (_) => socket,
          createPlayer: players.create,
        );
        await demo.toggleVoice();
        socket.event(demo, 'session.ready');
        await fixture.flush();
        socket.event(demo, 'capture.resume');
        await fixture.flush();
        final turnId = socket.commands.last['turn_id'] as String;
        void receiveCommit() {
          socket.event(demo, 'turn.input_committed', {}, turnId);
          socket.event(demo, 'capture.pause', {}, turnId);
        }

        if (commitAlreadyReceived) {
          receiveCommit();
          await fixture.flush();
        }
        await demo.enterLibrary();
        expect(socket.commands.last['event'], 'voice.stop');
        if (!commitAlreadyReceived) receiveCommit();
        socket.event(demo, 'asr.final', {'text': '我叫小林'}, turnId);
        socket.event(demo, 'llm.done', {'text': '你好，小林'}, turnId);
        socket.event(demo, 'tts.done', {}, turnId);
        await fixture.flush();
        expect(
          demo.messages.map((message) => message['content']),
          contains('你好，小林'),
        );
        expect(players.plays, 0);
        expect(
          socket.commands.any((c) => c['event'] == 'playback.stopped'),
          true,
        );
        socket.event(demo, 'turn.completed', {}, turnId);
        await fixture.flush();
        demo.leaveLibrary();
        expect(demo.voiceOn, false);
        expect(
          socket.commands.where((c) => c['event'] == 'voice.start').length,
          1,
        );
        demo.dispose();
      },
    );
  }

  test('library waits for server to discard an unsubmitted capture', () async {
    final socket = fixture.TestSocket();
    final demo = DemoController(
      recorder: fixture.TestRecorder(),
      connect: (_) => socket,
    );
    addTearDown(demo.dispose);
    await demo.toggleVoice();
    socket.event(demo, 'session.ready');
    await fixture.flush();
    socket.event(demo, 'capture.resume');
    await fixture.flush();
    final turnId = socket.commands.last['turn_id'] as String;

    await demo.enterLibrary();
    expect(socket.commands.last['event'], 'voice.stop');
    expect(demo.busy, isTrue);
    socket.event(demo, 'turn.completed', {}, turnId);
    await fixture.flush();
    demo.leaveLibrary();

    expect(demo.messages, isEmpty);
    expect(demo.busy, isFalse);
    expect(demo.voiceOn, isFalse);
    expect(
      socket.commands.where((command) => command['event'] == 'voice.start'),
      hasLength(1),
    );
  });
}
