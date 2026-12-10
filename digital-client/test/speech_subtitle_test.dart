import 'dart:convert';
import 'dart:typed_data';

import 'package:digital_companion_demo/demo_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'demo_controller_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'subtitles reveal speech progressively and hold through actual silence',
    () async {
      final players = fixture.TestPlayers();
      final audio = fixture.sampleWav();
      // Speech at 100–300 ms and 600–800 ms, with silence around and between.
      audio.fillRange(44, 3244, 0);
      audio.fillRange(9644, 19244, 0);
      audio.fillRange(25644, audio.length, 0);
      final demo = DemoController(
        recorder: fixture.TestRecorder(),
        createPlayer: players.create,
        client: MockClient((request) async {
          final response = jsonDecode(fixture.speechResponse(request).body);
          response['audio_base64'] = base64Encode(audio);
          return http.Response(
            jsonEncode(response),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      addTearDown(demo.dispose);
      await demo.readAnswer('你好世界。');
      expect(demo.error, isEmpty);
      expect(demo.subtitle, isEmpty);
      for (final sample in [
        (100, '你'),
        (210, '你好'),
        (400, '你好'),
        (590, '你好'),
        (610, '你好世'),
        (750, '你好世界。'),
        (900, '你好世界。'),
      ]) {
        players.positions.add(Duration(milliseconds: sample.$1));
        await fixture.flush();
        expect(demo.subtitle, sample.$2, reason: 'position ${sample.$1} ms');
        if (sample.$1 == 210) {
          // A stalled player must also stall the subtitle.
          await Future<void>.delayed(const Duration(milliseconds: 250));
          expect(demo.subtitle, '你好');
        }
      }
      await demo.stop();
      expect(demo.subtitle, isEmpty);
      await demo.readAnswer('你好世界。');
      expect(demo.subtitle, isEmpty);
      players.positions.add(const Duration(milliseconds: 100));
      await fixture.flush();
      expect(demo.subtitle, '你');
      players.complete.add(null);
      await fixture.flush();
      expect(demo.subtitle, isEmpty);
    },
  );

  test('English words and combined emoji are revealed intact', () async {
    final players = fixture.TestPlayers();
    final demo = DemoController(
      recorder: fixture.TestRecorder(),
      createPlayer: players.create,
      client: MockClient((request) async => fixture.speechResponse(request)),
    );
    addTearDown(demo.dispose);
    await demo.readAnswer('Hello world.');
    expect(demo.subtitle.trim(), 'Hello');
    players.positions.add(const Duration(milliseconds: 600));
    await fixture.flush();
    expect(demo.subtitle, 'Hello world.');
    await demo.stop();
    await demo.readAnswer('你👩‍💻好。');
    expect(demo.subtitle, '你');
    players.positions.add(const Duration(milliseconds: 450));
    await fixture.flush();
    expect(demo.subtitle, '你👩‍💻');
    await demo.stop();
    await demo.readAnswer('“Don\'t stop.”');
    expect(demo.subtitle.trim(), '“Don\'t');
  });

  for (final silent in [false, true]) {
    test(
      silent
          ? 'silent audio never reveals unspoken text'
          : 'stereo PCM stays in bounds with rounded server timestamps',
      () async {
        final players = fixture.TestPlayers();
        final audio = fixture.sampleWav();
        final header = ByteData.sublistView(audio);
        header.setUint16(22, 2, Endian.little);
        header.setUint32(24, 96000, Endian.little);
        header.setUint32(28, 384000, Endian.little);
        header.setUint16(32, 4, Endian.little);
        if (silent) audio.fillRange(44, audio.length, 0);
        final demo = DemoController(
          recorder: fixture.TestRecorder(),
          createPlayer: players.create,
          client: MockClient((request) async {
            final response = jsonDecode(fixture.speechResponse(request).body);
            response['audio_base64'] = base64Encode(audio);
            // Real duration: 83.333 ms. The protocol permits 0.01 ms tolerance.
            response['cues'][0]['end_ms'] = 83.339;
            return http.Response(
              jsonEncode(response),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }),
        );
        addTearDown(demo.dispose);
        await demo.readAnswer('你好');
        expect(demo.error, isEmpty);
        expect(demo.playing, true);
        expect(demo.subtitle, silent ? '' : '你');
        players.positions.add(const Duration(milliseconds: 60));
        await fixture.flush();
        expect(demo.subtitle, silent ? '' : '你好');
      },
    );
  }

  test(
    'voice subtitles progress independently of the complete transcript',
    () async {
      final socket = fixture.TestSocket();
      final players = fixture.TestPlayers();
      final demo = DemoController(
        recorder: fixture.TestRecorder(),
        connect: (_) => socket,
        createPlayer: players.create,
      );
      addTearDown(demo.dispose);
      await demo.toggleVoice();
      socket.event(demo, 'session.ready');
      await fixture.flush();
      fixture.answer(socket, demo);
      await fixture.flush();
      expect(demo.messages.last['content'], '你好，小林');
      expect(demo.subtitle, '你');
      players.positions.add(const Duration(milliseconds: 550));
      await fixture.flush();
      expect(demo.subtitle, '你好，小');
      expect(demo.messages.last['content'], '你好，小林');
      await demo.stop();
      expect(demo.subtitle, isEmpty);
      expect(demo.messages.last['content'], '你好，小林');
    },
  );
}
