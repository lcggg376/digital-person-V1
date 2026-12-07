import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:digital_companion_demo/demo_controller.dart';
import 'package:digital_companion_demo/runtime_health/turn_activity.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:record/record.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class TestRecorder implements AudioRecorder {
  final frames = StreamController<Uint8List>.broadcast();
  bool permission = true;
  Completer<bool>? permissionGate;
  bool failStart = false;
  int starts = 0;
  @override
  Future<bool> hasPermission({bool request = true}) async =>
      permissionGate == null ? permission : await permissionGate!.future;
  @override
  Future<Stream<Uint8List>> startStream(RecordConfig config) async {
    expect(config.sampleRate, 16000);
    expect(config.encoder, AudioEncoder.pcm16bits);
    starts++;
    if (failStart) throw Exception('麦克风权限已失效');
    return frames.stream;
  }

  @override
  Future<String?> stop() async => null;
  @override
  Future<void> setOnConfigChanged(
    void Function(RecordConfig)? callback,
  ) async {}
  @override
  Future<void> dispose() async {
    await frames.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class TestPlayer implements AudioPlayer {
  final complete = StreamController<void>.broadcast();
  final positions = StreamController<Duration>.broadcast();
  final states = StreamController<PlayerState>.broadcast();
  int plays = 0;
  int stops = 0;
  bool active = false;
  Completer<void>? startGate;
  @override
  Stream<void> get onPlayerComplete => complete.stream;
  @override
  Stream<Duration> get onPositionChanged => positions.stream;
  @override
  Stream<PlayerState> get onPlayerStateChanged => states.stream;
  @override
  Stream<AudioEvent> get eventStream => const Stream.empty();
  @override
  Future<void> play(
    Source source, {
    double? volume,
    double? balance,
    AudioContext? ctx,
    Duration? position,
    PlayerMode? mode,
  }) async {
    plays++;
    await startGate?.future;
    active = true;
  }

  @override
  Future<void> stop() async {
    stops++;
    active = false;
  }

  @override
  Future<void> dispose() async {
    await complete.close();
    await positions.close();
    await states.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class TestPlayers {
  final all = <TestPlayer>[TestPlayer()];
  bool _used = false;
  TestPlayer create() {
    if (_used) all.add(TestPlayer());
    _used = true;
    return all.last;
  }

  TestPlayer get current => all.last;
  int get plays => all.fold(0, (count, player) => count + player.plays);
  StreamController<void> get complete => current.complete;
  StreamController<Duration> get positions => current.positions;
  StreamController<PlayerState> get states => current.states;
  Completer<void>? get startGate => current.startGate;
  set startGate(Completer<void>? value) => current.startGate = value;
}

class TestSink implements WebSocketSink {
  final sent = <dynamic>[];
  bool closed = false;
  @override
  void add(dynamic data) => sent.add(data);
  @override
  Future<void> close([int? code, String? reason]) async => closed = true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class TestSocket implements WebSocketChannel {
  int seq = 0;
  Completer<void>? readyGate;
  final incoming = StreamController<dynamic>();
  @override
  final TestSink sink = TestSink();
  @override
  Stream<dynamic> get stream => incoming.stream;
  @override
  Future<void> get ready async => await readyGate?.future;
  List<Map<String, dynamic>> get commands => sink.sent
      .whereType<String>()
      .map((s) => jsonDecode(s) as Map<String, dynamic>)
      .toList();
  void event(
    DemoController demo,
    String event, [
    Map<String, dynamic> payload = const {},
    String? turnId,
  ]) {
    incoming.add(
      jsonEncode({
        'version': 1,
        'seq': ++seq,
        'event': event,
        'session_id': 'session',
        'conversation_id': demo.conversation,
        'turn_id': turnId ?? demo.turn,
        'payload': {
          if (event == 'session.ready') 'capabilities': ['sentence_cues'],
          ...payload,
        },
      }),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> flush() => Future<void>.delayed(const Duration(milliseconds: 15));

Uint8List sampleWav() {
  final wav = Uint8List(32044);
  final data = ByteData.sublistView(wav);
  wav.setRange(0, 4, ascii.encode('RIFF'));
  data.setUint32(4, wav.length - 8, Endian.little);
  wav.setRange(8, 16, ascii.encode('WAVEfmt '));
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, 16000, Endian.little);
  data.setUint32(28, 32000, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  wav.setRange(36, 40, ascii.encode('data'));
  data.setUint32(40, 32000, Endian.little);
  for (var i = 44; i < wav.length; i += 2) {
    data.setInt16(i, 8000, Endian.little);
  }
  return wav;
}

http.Response speechResponse(http.Request request) {
  final body = jsonDecode(request.body) as Map<String, dynamic>;
  return http.Response(
    jsonEncode({
      ...body,
      if (request.url.path.endsWith('/cancel')) 'cancelled': true,
      if (!request.url.path.endsWith('/cancel')) ...{
        'format': 'wav',
        'audio_base64': base64Encode(sampleWav()),
        'cues': [
          {'index': 0, 'text': body['text'], 'start_ms': 0, 'end_ms': 1000},
        ],
      },
    }),
    200,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );
}

void answer(TestSocket socket, DemoController demo) {
  socket.event(demo, 'turn.input_committed');
  socket.event(demo, 'capture.pause');
  socket.event(demo, 'asr.final', {'text': '我叫小林'});
  socket.event(demo, 'llm.done', {'text': '你好，小林'});
  final wav = sampleWav();
  socket.event(demo, 'tts.segment_start', {
    'bytes': wav.length,
    'text': '你好，小林',
    'cues': [
      {'index': 0, 'text': '你好，小林', 'start_ms': 0, 'end_ms': 1000},
    ],
  });
  final packet = Uint8List(32 + wav.length);
  packet.setRange(0, 4, ascii.encode('DP01'));
  final id = demo.turn!.replaceAll('-', '');
  packet.setRange(
    4,
    20,
    List.generate(
      16,
      (i) => int.parse(id.substring(i * 2, i * 2 + 2), radix: 16),
    ),
  );
  ByteData.sublistView(packet).setUint32(20, 1);
  ByteData.sublistView(packet).setUint32(28, wav.length);
  packet.setRange(32, packet.length, wav);
  socket.incoming.add(packet);
  socket.event(demo, 'tts.done');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late TestRecorder recorder;
  late TestPlayers player;
  late TestSocket socket;
  late DemoController demo;
  setUp(() {
    recorder = TestRecorder();
    player = TestPlayers();
    socket = TestSocket();
  });
  tearDown(() async {
    demo.dispose();
    await flush();
  });

  test('negotiated voice intent stays out of reply history', () async {
    final candidates = <String>[];
    demo = DemoController(recorder: recorder, connect: (_) => socket);
    demo.onIntentResult = (text, intent) {
      expect(text, '按产品设计总结回答');
      candidates.addAll(intent.options.map((option) => option.label));
    };
    await demo.toggleVoice();
    expect(
      socket.commands.first['payload']['capabilities'],
      contains('intent_routing'),
    );
    socket.event(demo, 'session.ready', {
      'capabilities': ['sentence_cues', 'intent_routing'],
    });
    await flush();
    final turn = demo.turn!;
    socket.event(demo, 'turn.input_committed');
    socket.event(demo, 'intent.result', {
      'text': '按产品设计总结回答',
      'route': 'chat',
      'action': 'chat.ask_material',
      'decision': 'show_candidates',
      'options': [
        {'id': 'product', 'label': '产品设计总结'},
      ],
    });
    await flush();
    expect(candidates, isEmpty);
    socket.event(demo, 'turn.completed');
    socket.event(demo, 'turn.completed', {}, turn);
    await flush();
    expect(candidates, ['产品设计总结']);
    expect(demo.messages, isEmpty);
    expect(demo.busy, false);
    expect(
      socket.commands.where((command) => command['event'] == 'voice.start'),
      hasLength(1),
    );
    await socket.incoming.close();
  });

  test('malformed voice intent finishes and allows a new turn', () async {
    demo = DemoController(recorder: recorder, connect: (_) => socket);
    demo.onIntentResult = (_, _) => fail('invalid intent was surfaced');
    await demo.toggleVoice();
    socket.event(demo, 'session.ready', {
      'capabilities': ['sentence_cues', 'intent_routing'],
    });
    await flush();
    final original = demo.turn!;
    socket.event(demo, 'turn.input_committed');
    socket.event(demo, 'intent.result', {'action': 5});
    socket.event(demo, 'turn.completed');
    await flush();
    expect(demo.turn, isNull);
    expect(demo.busy, false);
    expect(demo.voiceOn, false);
    expect(demo.error, contains('可重试'));
    await demo.toggleVoice();
    expect(demo.turn, isNot(original));
    expect(demo.turn, isNotNull);
    await socket.incoming.close();
  });

  test(
    'text preserves ordered context, excludes failed messages, remains silent',
    () async {
      final requests = <Map<String, dynamic>>[];
      demo = DemoController(
        recorder: recorder,
        createPlayer: player.create,
        client: MockClient((request) async {
          requests.add(jsonDecode(request.body));
          if (requests.length == 2) {
            return http.Response(
              '{"error":{"message":"请手动重试"}}',
              429,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response(
            '{"assistant_text":"你好"}',
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      await demo.sendText('  ');
      expect(requests, isEmpty);
      await demo.sendText('第一问');
      await demo.sendText('失败问题');
      expect(demo.error, contains('请手动重试'));
      expect(demo.busy, isFalse);
      await demo.sendText('追问');
      expect(requests.last['history'], [
        {'role': 'user', 'content': '第一问'},
        {'role': 'assistant', 'content': '你好'},
      ]);
      expect(player.plays, 0);
      expect(demo.messages, hasLength(5));
      expect(
        requests.first['conversation_id'],
        requests.last['conversation_id'],
      );
    },
  );

  test(
    'turn activity separates text processing, synthesis and confirmed playback',
    () async {
      final response = Completer<http.Response>();
      final synthesis = Completer<void>();
      player.startGate = Completer<void>();
      demo = DemoController(
        recorder: recorder,
        createPlayer: player.create,
        client: MockClient((request) async {
          if (request.url.path.endsWith('/chat/respond'))
            return response.future;
          await synthesis.future;
          return speechResponse(request);
        }),
      )..textAutoSpeak = true;
      final pending = demo.sendText('问题');
      await flush();
      final activity = demo.turnActivity!;
      expect(activity.turnId, demo.messages.single['turn_id']);
      expect(activity.steps.single.stage, TurnActivityStage.response);
      expect(activity.steps.single.state, TurnActivityState.running);
      response.complete(http.Response('{"assistant_text":"Answer"}', 200));
      await flush();
      expect(activity.steps.last.stage, TurnActivityStage.synthesis);
      expect(activity.steps.last.state, TurnActivityState.running);
      synthesis.complete();
      await flush();
      expect(activity.steps.last.state, TurnActivityState.completed);
      expect(activity.steps.last.elapsedMilliseconds, isNotNull);
      expect(activity.steps, hasLength(2));
      expect(demo.playing, isFalse);
      player.startGate!.complete();
      await pending;
      expect(activity.steps.last.stage, TurnActivityStage.playback);
      expect(activity.steps.last.state, TurnActivityState.running);
      player.complete.add(null);
      await flush();
      expect(activity.steps.last.state, TurnActivityState.completed);
      expect(activity.steps.last.elapsedMilliseconds, isNotNull);
    },
  );

  test(
    'busy sends one request and cancel suppresses a late HTTP answer',
    () async {
      final response = Completer<http.Response>();
      var calls = 0;
      demo = DemoController(
        recorder: recorder,
        createPlayer: player.create,
        client: MockClient((request) {
          if (request.url.path.endsWith('/chat/cancel')) {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            return Future.value(
              http.Response(jsonEncode({...body, 'cancelled': true}), 200),
            );
          }
          calls++;
          return response.future;
        }),
      );
      final pending = demo.sendText('问题');
      await flush();
      await demo.sendText('重复');
      expect(calls, 1);
      await demo.stop();
      response.complete(http.Response('{"assistant_text":"late"}', 200));
      await pending;
      expect(demo.messages, hasLength(1));
      expect(
        demo.turnActivity!.steps.single.state,
        TurnActivityState.cancelled,
      );
      expect(demo.busy, isFalse);
    },
  );

  test(
    'background interruption discards a late microphone permission grant',
    () async {
      recorder.permissionGate = Completer<bool>();
      demo = DemoController(
        recorder: recorder,
        createPlayer: player.create,
        connect: (_) => socket,
      );
      final pending = demo.toggleVoice();
      await flush();
      await demo.interrupt();
      demo.foreground = true;
      recorder.permissionGate!.complete(true);
      await pending;
      expect(demo.voiceOn, isFalse);
      expect(demo.busy, isFalse);
      expect(recorder.starts, 0);
      expect(socket.commands, isEmpty);
      await demo.toggleVoice();
      expect(socket.commands.single['event'], 'session.init');
    },
  );

  test('cancelled connection cannot replace an explicit retry when it connects late', () async {
    socket.readyGate = Completer<void>();
    final retrySocket = TestSocket();
    var connections = 0;
    demo = DemoController(
      recorder: recorder,
      createPlayer: player.create,
      connect: (_) => connections++ == 0 ? socket : retrySocket,
    );
    final pending = demo.toggleVoice();
    await flush();
    await demo.stop();
    await demo.toggleVoice();
    socket.readyGate!.complete();
    await pending;
    expect(connections, 2);
    expect(socket.commands, isEmpty);
    expect(socket.sink.closed, isTrue);
    expect(retrySocket.commands.single['event'], 'session.init');
    retrySocket.event(demo, 'session.ready');
    await flush();
    retrySocket.event(demo, 'capture.resume');
    await flush();
    expect(demo.voiceOn, isTrue);
    expect(demo.gated, isFalse);
    expect(recorder.starts, 1);
  });

  test(
    'cancelled connection failure cannot stop a newer listening session',
    () async {
      socket.readyGate = Completer<void>();
      final retrySocket = TestSocket();
      var connections = 0;
      demo = DemoController(
        recorder: recorder,
        createPlayer: player.create,
        connect: (_) => connections++ == 0 ? socket : retrySocket,
      );
      final pending = demo.toggleVoice();
      await flush();
      await demo.interrupt();
      demo.foreground = true;
      await demo.toggleVoice();
      retrySocket.event(demo, 'session.ready');
      await flush();
      retrySocket.event(demo, 'capture.resume');
      await flush();
      socket.readyGate!.completeError(Exception('old connection failed'));
      await pending;
      expect(demo.voiceOn, isTrue);
      expect(demo.gated, isFalse);
      expect(demo.error, isEmpty);
      expect(retrySocket.sink.closed, isFalse);
      expect(socket.sink.closed, isTrue);
      expect(recorder.starts, 1);
    },
  );

  test(
    'discarded short noise returns to listening without submitting a turn',
    () async {
      demo = DemoController(
        recorder: recorder,
        createPlayer: player.create,
        connect: (_) => socket,
      );
      await demo.toggleVoice();
      socket.event(demo, 'session.ready');
      await flush();
      socket.event(demo, 'capture.resume');
      await flush();
      socket.event(demo, 'vad.speech_start');
      await flush();
      expect(demo.status, '正在收音');
      socket.event(demo, 'vad.speech_end', {'valid': false});
      await flush();
      expect(demo.status, '正在倾听');
      expect(demo.voiceOn, isTrue);
      expect(demo.gated, isFalse);
      expect(demo.messages, isEmpty);
      expect(player.plays, 0);
      expect(recorder.starts, 1);
      socket.event(demo, 'vad.speech_start');
      await flush();
      expect(demo.status, '正在收音');
      socket.event(demo, 'vad.speech_end', {'valid': true});
      await flush();
      expect(demo.status, '自动判停');
    },
  );

  test(
    'three voice turns wait for actual player completion plus protection',
    () async {
      demo = DemoController(
        recorder: recorder,
        createPlayer: player.create,
        connect: (_) => socket,
      );
      await demo.toggleVoice();
      socket.event(demo, 'session.ready');
      await flush();
      for (var round = 0; round < 3; round++) {
        socket.event(demo, 'capture.resume');
        await flush();
        expect(recorder.starts, round + 1);
        expect(demo.gated, isFalse);
        recorder.frames.add(Uint8List(2050));
        await flush();
        final frames = socket.sink.sent.whereType<Uint8List>().toList();
        expect(frames.last.length, 1056);
        final turnId = demo.turn;
        answer(socket, demo);
        await flush();
        expect(demo.playing, isTrue);
        final activity = demo.turnActivity!;
        expect(activity.turnId, turnId);
        expect(
          activity.steps.map((step) => step.stage),
          TurnActivityStage.values,
        );
        expect(
          activity.steps
              .singleWhere((step) => step.stage == TurnActivityStage.synthesis)
              .elapsedMilliseconds,
          isNull,
        );
        expect(demo.gated, isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 330));
        expect(recorder.starts, round + 1);
        player.positions.add(const Duration(milliseconds: 100));
        await flush();
        expect(demo.mouth, greaterThan(0));
        player.complete.add(null);
        await flush();
        expect(demo.mouth, 0);
        expect(activity.steps.last.state, TurnActivityState.completed);
        expect(socket.commands.last['event'], 'playback.finished');
        socket.event(demo, 'turn.completed');
        await flush();
        expect(recorder.starts, round + 1);
        await Future<void>.delayed(const Duration(milliseconds: 330));
        expect(socket.commands.last['event'], 'voice.start');
      }
      expect(demo.history, hasLength(6));
    },
  );

  test('closing voice keeps submitted answer; stop waits for confirmation and rejects late audio', () async {
    demo = DemoController(
      recorder: recorder,
      createPlayer: player.create,
      connect: (_) => socket,
    );
    await demo.toggleVoice();
    socket.event(demo, 'session.ready');
    await flush();
    socket.event(demo, 'capture.resume');
    await flush();
    socket.event(demo, 'turn.input_committed');
    socket.event(demo, 'capture.pause');
    await flush();
    await demo.closeVoice();
    expect(demo.busy, isTrue);
    answer(socket, demo);
    await flush();
    expect(demo.playing, isTrue);
    await demo.stop();
    expect(demo.busy, isTrue);
    expect(demo.mouth, 0);
    socket.event(demo, 'tts.done');
    await flush();
    expect(player.plays, 1);
    socket.event(demo, 'turn.completed');
    await Future<void>.delayed(const Duration(milliseconds: 350));
    expect(demo.busy, isFalse);
    expect(demo.voiceOn, isFalse);
    expect(recorder.starts, 1);
    expect(demo.messages.last['content'], '你好，小林');
  });

  test('permission denial leaves text available and foreground return needs explicit start', () async {
    recorder.permission = false;
    demo = DemoController(
      recorder: recorder,
      createPlayer: player.create,
      connect: (_) => socket,
    );
    await demo.toggleVoice();
    expect(demo.error, contains('权限'));
    expect(demo.busy, isFalse);
    expect(socket.commands, isEmpty);
    recorder.permission = true;
    await demo.toggleVoice();
    socket.event(demo, 'session.ready');
    await flush();
    socket.event(demo, 'capture.resume');
    await flush();
    await demo.interrupt();
    socket.event(demo, 'turn.completed');
    demo.foreground = true;
    await Future<void>.delayed(const Duration(milliseconds: 350));
    expect(demo.voiceOn, isFalse);
    expect(recorder.starts, 1);
    expect(demo.gated, isTrue);
  });

  test(
    'retiring a temporary conversation preserves a previous generation failure',
    () async {
      demo = DemoController(
        recorder: recorder,
        client: MockClient(
          (_) async => http.Response('{"error":{"message":"服务暂不可用"}}', 503),
        ),
      );
      await demo.sendText('失败的问题');

      expect(await demo.retire(), isTrue);

      final question = demo.messages.single;
      expect(question['generation_status'], 'failed');
      expect(question['generation_error'], contains('服务暂不可用'));
    },
  );

  test(
    'stop preserves voice intent but waits for cleanup and permission recheck',
    () async {
      demo = DemoController(
        recorder: recorder,
        createPlayer: player.create,
        connect: (_) => socket,
      );
      await demo.toggleVoice();
      socket.event(demo, 'session.ready');
      await flush();
      socket.event(demo, 'capture.resume');
      await flush();
      answer(socket, demo);
      await flush();
      await demo.stop();
      expect(demo.voiceOn, isTrue);
      expect(demo.gated, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 330));
      expect(recorder.starts, 1);
      socket.event(demo, 'turn.completed');
      await flush();
      expect(socket.commands.last['event'], 'playback.stopped');
      await Future<void>.delayed(const Duration(milliseconds: 330));
      expect(socket.commands.last['event'], 'voice.start');
      recorder.failStart = true;
      socket.event(demo, 'capture.resume');
      await flush();
      expect(demo.voiceOn, isFalse);
      expect(demo.busy, isFalse);
      expect(demo.error, contains('权限已失效'));
    },
  );

  test('TTS failure retains text and explicit read uses only render', () async {
    final paths = <String>[];
    demo = DemoController(
      recorder: recorder,
      createPlayer: player.create,
      connect: (_) => socket,
      client: MockClient((request) async {
        paths.add(request.url.path);
        return speechResponse(request);
      }),
    );
    await demo.toggleVoice();
    socket.event(demo, 'session.ready');
    await flush();
    socket.event(demo, 'capture.resume');
    await flush();
    socket.event(demo, 'turn.input_committed');
    socket.event(demo, 'capture.pause');
    socket.event(demo, 'asr.final', {'text': '问题'});
    socket.event(demo, 'llm.done', {'text': '保留的回答'});
    socket.event(demo, 'turn.error', {'message': '合成失败'});
    await flush();
    expect(demo.messages.last['content'], '保留的回答');
    expect(demo.voiceOn, isFalse);
    await demo.readAnswer(demo.messages.last['content']!);
    expect(paths, ['/api/v1/speech/render']);
    expect(player.plays, 1);
    expect(demo.playing, isTrue);
    player.complete.add(null);
    await flush();
    expect(demo.busy, isFalse);
  });

  test(
    'a blocked browser player times out and leaves text and retry available',
    () async {
      player.startGate = Completer<void>();
      final oldPlayer = player.current;
      demo = DemoController(
        recorder: recorder,
        createPlayer: player.create,
        client: MockClient((request) async => speechResponse(request)),
      );
      await demo.readAnswer('保留文字').timeout(const Duration(seconds: 18));
      expect(demo.busy, isFalse);
      expect(demo.playing, isFalse);
      expect(demo.mouth, 0);
      expect(demo.subtitle, isEmpty);
      expect(demo.error, contains('播放未能启动'));
      await demo.readAnswer('重试后的回答');
      expect(player.current.active, true);
      oldPlayer.startGate!.complete();
      await flush();
      expect(oldPlayer.active, false);
      expect(player.current.active, true);
      expect(demo.subtitle, '重试后的回答');
    },
  );

  test(
    'audio focus loss closes voice but allows an explicit foreground restart',
    () async {
      demo = DemoController(
        recorder: recorder,
        createPlayer: player.create,
        connect: (_) => socket,
      );
      await demo.toggleVoice();
      socket.event(demo, 'session.ready');
      await flush();
      socket.event(demo, 'capture.resume');
      await flush();
      answer(socket, demo);
      await flush();
      player.states.add(PlayerState.paused);
      await flush();
      expect(demo.voiceOn, isFalse);
      expect(demo.foreground, isTrue);
      expect(demo.mouth, 0);
      socket.event(demo, 'turn.completed');
      await Future<void>.delayed(const Duration(milliseconds: 350));
      await demo.toggleVoice();
      expect(socket.commands.last['event'], 'voice.start');
    },
  );
}
