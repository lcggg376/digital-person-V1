import 'dart:async';
import 'dart:convert';

import 'package:digital_companion_demo/demo_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'demo_controller_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('late unsupported session acknowledgement cannot cancel a new text question', () async {
    final socket = fixture.TestSocket();
    final response = Completer<http.Response>();
    final demo = DemoController(
      recorder: fixture.TestRecorder(),
      connect: (_) => socket,
      client: MockClient((_) => response.future),
    );
    addTearDown(demo.dispose);
    await demo.toggleVoice();
    expect(socket.commands.single['event'], 'session.init');
    await demo.closeVoice();
    final answering = demo.sendText('new text');
    await fixture.flush();
    socket.event(demo, 'session.ready', {'capabilities': []});
    await fixture.flush();
    expect(demo.busy, true);
    expect(demo.error, isEmpty);
    response.complete(http.Response('{"assistant_text":"kept"}', 200));
    await answering;
    expect(demo.messages.last['content'], 'kept');
    expect(demo.voiceOn, false);
    expect(socket.sink.closed, true);
  });

  for (final stage in ['permission', 'connection']) {
    test('switching to text cancels a pending voice $stage request', () async {
      final recorder = fixture.TestRecorder();
      final socket = fixture.TestSocket();
      if (stage == 'permission') recorder.permissionGate = Completer<bool>();
      if (stage == 'connection') socket.readyGate = Completer<void>();
      final demo = DemoController(
        recorder: recorder,
        connect: (_) => socket,
        client: MockClient(
          (_) async => http.Response('{"assistant_text":"text kept"}', 200),
        ),
      );
      addTearDown(demo.dispose);
      final opening = demo.toggleVoice();
      await fixture.flush();
      await demo.closeVoice();
      expect(demo.busy, false);
      await demo.sendText('use text');
      recorder.permissionGate?.complete(true);
      socket.readyGate?.complete();
      await opening;
      expect(socket.commands, isEmpty);
      expect(demo.voiceOn, false);
      expect(recorder.starts, 0);
      expect(demo.messages.last['content'], 'text kept');
    });
  }

  test(
    'history trims complete question-answer pairs at the character limit',
    () async {
      final requests = <Map<String, dynamic>>[];
      final demo = DemoController(
        recorder: fixture.TestRecorder(),
        client: MockClient((request) async {
          requests.add(jsonDecode(request.body));
          return http.Response(
            jsonEncode({'assistant_text': '答' * 2000}),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      addTearDown(demo.dispose);
      for (var i = 0; i < 3; i++) {
        await demo.sendText('$i${'问' * 3999}');
      }
      await demo.sendText('继续');
      final past = requests.last['history'] as List;
      expect(past, hasLength(4));
      expect(past.first['role'], 'user');
      expect(past.first['content'], startsWith('1'));
    },
  );

  test('text auto speech snapshots preference and subtitles follow actual positions', () async {
    final answer = Completer<http.Response>();
    final players = fixture.TestPlayers();
    players.startGate = Completer<void>();
    final demo = DemoController(
      recorder: fixture.TestRecorder(),
      createPlayer: players.create,
      client: MockClient((request) async {
        if (request.url.path.endsWith('chat/respond')) return answer.future;
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            ...body,
            'format': 'wav',
            'audio_base64': base64Encode(fixture.sampleWav()),
            'cues': [
              {'index': 0, 'text': '第一句。', 'start_ms': 0, 'end_ms': 400},
              {'index': 1, 'text': '第二句。', 'start_ms': 400, 'end_ms': 1000},
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    )..textAutoSpeak = true;
    addTearDown(demo.dispose);
    final pending = demo.sendText('讲两句');
    await fixture.flush();
    demo.textAutoSpeak = false;
    answer.complete(
      http.Response(
        jsonEncode({'assistant_text': '第一句。第二句。'}),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      ),
    );
    await fixture.flush();
    expect(players.plays, 1);
    expect(demo.subtitle, isEmpty);
    expect(demo.messages.last['content'], '第一句。第二句。');
    expect(demo.mouth, 0);
    expect(demo.phase, InteractionPhase.processing);
    players.startGate!.complete();
    await pending;
    expect(demo.busy, true);
    expect(demo.subtitle, '第');
    expect(demo.phase, InteractionPhase.speaking);
    players.positions.add(const Duration(milliseconds: 280));
    await fixture.flush();
    expect(demo.subtitle, '第一句。');
    players.positions.add(const Duration(milliseconds: 500));
    await fixture.flush();
    expect(demo.subtitle, '第');
    players.positions.add(const Duration(milliseconds: 850));
    await fixture.flush();
    expect(demo.subtitle, '第二句。');
    expect(demo.mouth, greaterThan(0));
    players.complete.add(null);
    await fixture.flush();
    expect(demo.subtitle, isEmpty);
    expect(demo.busy, false);
    expect(demo.history, hasLength(2));
    expect(demo.phase, InteractionPhase.idle);
  });

  test(
    'duplicate voice audio completion does not interrupt active playback',
    () async {
      final socket = fixture.TestSocket();
      final players = fixture.TestPlayers();
      final demo = DemoController(
        recorder: fixture.TestRecorder(),
        createPlayer: players.create,
        connect: (_) => socket,
      );
      addTearDown(demo.dispose);
      await demo.toggleVoice();
      socket.event(demo, 'session.ready');
      await fixture.flush();
      socket.event(demo, 'capture.resume');
      await fixture.flush();
      fixture.answer(socket, demo);
      await fixture.flush();
      socket.event(demo, 'tts.done');
      socket.incoming.add(
        jsonEncode({
          'version': 1,
          'seq': socket.seq,
          'event': 'tts.done',
          'session_id': 'session',
          'conversation_id': demo.conversation,
          'turn_id': demo.turn,
          'payload': {},
        }),
      );
      await fixture.flush();
      expect(demo.playing, true);
      expect(demo.error, isEmpty);
      expect(players.plays, 1);
    },
  );

  test(
    'disposing pending synthesis explicitly cancels its server task',
    () async {
      final pending = Completer<http.Response>();
      final paths = <String>[];
      final demo = DemoController(
        recorder: fixture.TestRecorder(),
        client: MockClient((request) async {
          paths.add(request.url.path);
          if (request.url.path.endsWith('/render')) return pending.future;
          return fixture.speechResponse(request);
        }),
      );
      final reading = demo.readAnswer('等待中的回答');
      await fixture.flush();
      demo.dispose();
      await fixture.flush();
      expect(paths, ['/api/v1/speech/render', '/api/v1/speech/cancel']);
      pending.complete(http.Response('{}', 200));
      await reading;
    },
  );

  test(
    'five completed rounds remain isolated from another conversation',
    () async {
      final requests = <Map<String, dynamic>>[];
      http.Client client() => MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        requests.add(body);
        return http.Response(
          jsonEncode({'assistant_text': 'answer to ${body['user_text']}'}),
          200,
        );
      });
      final one = DemoController(
        recorder: fixture.TestRecorder(),
        client: client(),
      );
      final two = DemoController(
        recorder: fixture.TestRecorder(),
        client: client(),
      );
      addTearDown(one.dispose);
      addTearDown(two.dispose);
      for (var i = 0; i < 5; i++) {
        await one.sendText('question $i');
      }
      await one.sendText('recall all five');
      expect(requests.last['history'], hasLength(10));
      expect(requests.last['history'][0]['content'], 'question 0');
      expect(requests.last['history'][9]['content'], 'answer to question 4');
      await two.sendText('new conversation');
      expect(requests.last['history'], isEmpty);
      expect(one.conversation, isNot(two.conversation));
    },
  );

  test('mobile audio unavailable preserves preference but does not synthesize or record', () async {
    final paths = <String>[];
    final recorder = fixture.TestRecorder();
    final demo =
        DemoController(
            recorder: recorder,
            client: MockClient((request) async {
              paths.add(request.url.path);
              return http.Response('{"assistant_text":"readable"}', 200);
            }),
          )
          ..textAutoSpeak = true
          ..audioAvailable = false;
    addTearDown(demo.dispose);
    await demo.sendText('question');
    await demo.readAnswer('readable');
    await demo.toggleVoice();
    expect(paths, ['/api/v1/chat/respond']);
    expect(demo.textAutoSpeak, true);
    expect(recorder.starts, 0);
    expect(demo.messages.last['content'], 'readable');
  });

  test('synthesis cancellation waits for matching acknowledgement and rejects late audio', () async {
    final response = Completer<http.Response>();
    final cancelled = Completer<http.Response>();
    final players = fixture.TestPlayers();
    final requests = <http.Request>[];
    final demo = DemoController(
      recorder: fixture.TestRecorder(),
      createPlayer: players.create,
      client: MockClient((request) async {
        requests.add(request);
        if (request.url.path.endsWith('/cancel')) return cancelled.future;
        if (requests.length == 1) return response.future;
        return fixture.speechResponse(request);
      }),
    );
    addTearDown(demo.dispose);
    final first = demo.readAnswer('old');
    await fixture.flush();
    final stopping = demo.stop();
    await fixture.flush();
    await demo.readAnswer('blocked');
    expect(demo.busy, true);
    expect(requests.length, 2);
    cancelled.complete(fixture.speechResponse(requests[1]));
    await stopping;
    await demo.readAnswer('new');
    response.complete(fixture.speechResponse(requests.first));
    await first;
    expect(players.plays, 1);
    expect(demo.subtitle, 'new');
    expect(demo.playing, true);
  });

  test(
    'synthesis timeout explicitly cancels before allowing a new request',
    () async {
      final response = Completer<http.Response>();
      final paths = <String>[];
      final demo = DemoController(
        recorder: fixture.TestRecorder(),
        requestTimeout: const Duration(milliseconds: 20),
        client: MockClient((request) async {
          paths.add(request.url.path);
          if (request.url.path.endsWith('/render')) return response.future;
          return fixture.speechResponse(request);
        }),
      );
      addTearDown(demo.dispose);
      await demo.readAnswer('timeout');
      expect(paths, ['/api/v1/speech/render', '/api/v1/speech/cancel']);
      expect(demo.busy, false);
      expect(demo.phase, InteractionPhase.error);
      response.complete(http.Response('{}', 200));
      await fixture.flush();
      expect(demo.playing, false);
    },
  );

  test('failed speech cancellation stays retryable without starting a competing task', () async {
    final response = Completer<http.Response>();
    final paths = <String>[];
    var attempts = 0;
    final demo = DemoController(
      recorder: fixture.TestRecorder(),
      client: MockClient((request) async {
        paths.add(request.url.path);
        if (request.url.path.endsWith('/render')) return response.future;
        attempts++;
        if (attempts == 1) return http.Response('{"cancelled":true}', 200);
        return fixture.speechResponse(request);
      }),
    );
    addTearDown(demo.dispose);
    final reading = demo.readAnswer('pending');
    await fixture.flush();
    await demo.stop();
    expect(demo.busy, true);
    expect(demo.error, contains('取消未确认'));
    await demo.sendText('blocked');
    expect(paths.length, 2);
    await demo.stop();
    expect(demo.busy, false);
    response.complete(http.Response('{}', 200));
    await reading;
    expect(demo.playing, false);
  });

  test(
    'invalid cue bounds are rejected while a completed answer remains readable',
    () async {
      final players = fixture.TestPlayers();
      final demo = DemoController(
        recorder: fixture.TestRecorder(),
        createPlayer: players.create,
        client: MockClient((request) async {
          if (request.url.path.endsWith('chat/respond'))
            return http.Response('{"assistant_text":"kept"}', 200);
          if (request.url.path.endsWith('/cancel'))
            return fixture.speechResponse(request);
          final result = jsonDecode(
            fixture.speechResponse(request).body,
          ) as Map<String, dynamic>;
          result['cues'][0]['end_ms'] = 2000;
          return http.Response(jsonEncode(result), 200);
        }),
      )..textAutoSpeak = true;
      addTearDown(demo.dispose);
      await demo.sendText('question');
      expect(players.plays, 0);
      expect(demo.messages.last['content'], 'kept');
      expect(demo.history, hasLength(2));
      expect(demo.error, contains('句界'));
    },
  );

  test(
    'voice waits for sentence capability and refuses an older server',
    () async {
      final socket = fixture.TestSocket();
      final recorder = fixture.TestRecorder();
      final demo = DemoController(recorder: recorder, connect: (_) => socket);
      addTearDown(demo.dispose);
      await demo.toggleVoice();
      expect(socket.commands.single['payload']['capabilities'], [
        'sentence_cues',
        'document_qa',
        'guided_learning',
        'assessment_dictation',
        'intent_routing',
      ]);
      socket.event(demo, 'session.ready', {'capabilities': []});
      await fixture.flush();
      expect(
        socket.commands.where((c) => c['event'] == 'voice.start'),
        isEmpty,
      );
      expect(demo.voiceOn, false);
      expect(demo.busy, false);
      expect(recorder.starts, 0);
      expect(demo.error, contains('更新本机服务'));
    },
  );

  test(
    'enabling auto speech after text submission does not read the old answer',
    () async {
      final response = Completer<http.Response>();
      final paths = <String>[];
      final demo = DemoController(
        recorder: fixture.TestRecorder(),
        client: MockClient((request) {
          paths.add(request.url.path);
          return response.future;
        }),
      );
      addTearDown(demo.dispose);
      final pending = demo.sendText('silent submission');
      await fixture.flush();
      demo.textAutoSpeak = true;
      response.complete(
        http.Response('{"assistant_text":"silent answer"}', 200),
      );
      await pending;
      expect(paths, ['/api/v1/chat/respond']);
      expect(demo.playing, false);
      expect(demo.busy, false);
    },
  );

  test('leading silence keeps both the mouth and subtitle idle', () async {
    final players = fixture.TestPlayers();
    final audio = fixture.sampleWav();
    audio.fillRange(44, 16044, 0); // First half second is silence.
    final demo = DemoController(
      recorder: fixture.TestRecorder(),
      createPlayer: players.create,
      client: MockClient((request) async {
        final result = jsonDecode(
          fixture.speechResponse(request).body,
        ) as Map<String, dynamic>;
        result['audio_base64'] = base64Encode(audio);
        return http.Response(jsonEncode(result), 200);
      }),
    );
    addTearDown(demo.dispose);
    await demo.readAnswer('one sentence');
    players.positions.add(const Duration(milliseconds: 100));
    await fixture.flush();
    expect(demo.mouth, 0);
    expect(demo.subtitle, isEmpty);
    players.positions.add(const Duration(milliseconds: 700));
    await fixture.flush();
    expect(demo.mouth, greaterThan(0));
    expect(demo.subtitle, 'one sentence');
    await demo.stop();
    expect(demo.mouth, 0);
    expect(demo.subtitle, isEmpty);
  });

  test('background cancellation leaves a late automatic voice answer silent on return', () async {
    final pendingRender = Completer<http.Response>();
    final players = fixture.TestPlayers();
    http.Request? renderRequest;
    final demo = DemoController(
      recorder: fixture.TestRecorder(),
      createPlayer: players.create,
      client: MockClient((request) async {
        if (request.url.path.endsWith('chat/respond'))
          return http.Response('{"assistant_text":"kept"}', 200);
        if (request.url.path.endsWith('/render')) {
          renderRequest = request;
          return pendingRender.future;
        }
        return fixture.speechResponse(request);
      }),
    )..textAutoSpeak = true;
    addTearDown(demo.dispose);
    final answering = demo.sendText('question');
    await fixture.flush();
    await demo.interrupt();
    demo.foreground = true;
    pendingRender.complete(fixture.speechResponse(renderRequest!));
    await answering;
    expect(demo.messages.last['content'], 'kept');
    expect(demo.voiceOn, false);
    expect(demo.busy, false);
    expect(players.plays, 0);
  });
}
