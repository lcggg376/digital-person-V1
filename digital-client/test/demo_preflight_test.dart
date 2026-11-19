import 'dart:async';

import 'package:digital_companion_demo/demo_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'demo_controller_test.dart' as fixture;

class SlowInitialStop extends fixture.TestRecorder {
  final entered = Completer<void>();
  final stopGate = Completer<void>();
  int stops = 0;

  @override
  Future<String?> stop() async {
    if (++stops == 1) {
      entered.complete();
      await stopGate.future;
    }
    return null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final operation in ['question', 'read-aloud']) {
    for (final interruption in ['stop', 'background']) {
      test(
        '$interruption before $operation preflight finishes prevents request',
        () async {
          final recorder = SlowInitialStop();
          final requests = <String>[];
          final demo = DemoController(
            recorder: recorder,
            createPlayer: fixture.TestPlayer.new,
            client: MockClient((request) async {
              requests.add(request.url.path);
              return http.Response('{"assistant_text":"new reply"}', 200);
            }),
          );
          addTearDown(() async {
            if (!recorder.stopGate.isCompleted) recorder.stopGate.complete();
            demo.dispose();
            await fixture.flush();
          });
          final pending = operation == 'question'
              ? demo.sendText('cancel before sending')
              : demo.readAnswer('cancel before synthesis');
          await recorder.entered.future;
          if (interruption == 'stop') {
            await demo.stop();
          } else {
            await demo.interrupt();
          }
          recorder.stopGate.complete();
          await pending;
          expect(requests, isEmpty);
          expect(demo.messages, isEmpty);
          expect(demo.busy, false);
          expect(demo.playing, false);

          // Returning to the foreground must still allow an explicit new input.
          demo.foreground = true;
          await demo.sendText('new question');
          expect(requests, ['/api/v1/chat/respond']);
          expect(demo.messages.last['content'], 'new reply');
        },
      );
    }
  }

  test('late voice shutdown cannot clear a newly started voice turn', () async {
    final recorder = SlowInitialStop();
    final socket = fixture.TestSocket();
    final demo = DemoController(
      recorder: recorder,
      createPlayer: fixture.TestPlayer.new,
      connect: (_) => socket,
    );
    addTearDown(() async {
      if (!recorder.stopGate.isCompleted) recorder.stopGate.complete();
      demo.dispose();
      await fixture.flush();
    });
    await demo.toggleVoice();
    socket.event(demo, 'session.ready');
    await fixture.flush();
    socket.event(demo, 'capture.resume');
    await fixture.flush();
    final closing = demo.closeVoice();
    await recorder.entered.future;
    await demo.stop();
    socket.event(demo, 'turn.completed');
    await Future<void>.delayed(const Duration(milliseconds: 350));
    await demo.toggleVoice();
    final newTurn = demo.turn;
    expect(newTurn, isNotNull);
    expect(demo.busy, true);
    recorder.stopGate.complete();
    await closing;
    expect(demo.turn, newTurn);
    expect(demo.voiceOn, true);
    expect(demo.busy, true);
    socket.event(demo, 'capture.resume');
    await fixture.flush();
    expect(demo.status, '正在倾听');
  });
}
