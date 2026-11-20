// Separate local validation entry point. Saved MiMo playback is not a listening
// assessment or a new model-service request.
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:live2d_flutter/live2d_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:record/record.dart';

import 'demo_controller.dart';

@JS('demoProbe.install')
external JSPromise<JSNumber> installAudioInput();
@JS('demoProbe.start')
external void startAudioInput();
@JS('demoProbe.cleanup')
external JSPromise<JSAny?> cleanupAudioInput();
@JS('demoProbe.report')
external void reportResult(JSString value);

void main() => runApp(const MaterialApp(home: ProbePage()));

Uint8List knownWav() {
  const rate = 22050, channels = 2, seconds = 4;
  final bytes = Uint8List(44 + rate * channels * seconds * 2);
  final data = ByteData.sublistView(bytes);
  bytes.setRange(0, 4, ascii.encode('RIFF'));
  data.setUint32(4, bytes.length - 8, Endian.little);
  bytes.setRange(8, 16, ascii.encode('WAVEfmt '));
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, channels, Endian.little);
  data.setUint32(24, rate, Endian.little);
  data.setUint32(28, rate * channels * 2, Endian.little);
  data.setUint16(32, channels * 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  bytes.setRange(36, 40, ascii.encode('data'));
  data.setUint32(40, bytes.length - 44, Endian.little);
  for (var i = 0; i < rate * seconds; i++) {
    final value = (i / (rate / 4)).floor().isEven
        ? (8000 * math.sin(2 * math.pi * 440 * i / rate)).round()
        : 0;
    for (var c = 0; c < channels; c++) {
      data.setInt16(44 + (i * channels + c) * 2, value, Endian.little);
    }
  }
  return bytes;
}

class _PlaybackFixture {
  const _PlaybackFixture({
    required this.sample,
    required this.text,
    required this.audio,
    required this.cues,
    required this.durationMs,
  });

  final String sample;
  final String text;
  final Uint8List audio;
  final List<dynamic> cues;
  final num durationMs;

  factory _PlaybackFixture.fixed() => _PlaybackFixture(
    sample: 'fixed',
    text: '本地四秒 WAV 样例。这是第二句，不是 MiMo 回答。',
    audio: knownWav(),
    durationMs: 4000,
    cues: const [
      {'index': 0, 'text': '本地四秒 WAV 样例。', 'start_ms': 0, 'end_ms': 2000},
      {
        'index': 1,
        'text': '这是第二句，不是 MiMo 回答。',
        'start_ms': 2000,
        'end_ms': 4000,
      },
    ],
  );
}

class ProbePage extends StatefulWidget {
  const ProbePage({super.key});
  @override
  State<ProbePage> createState() => _ProbePageState();
}

class _ProbePageState extends State<ProbePage> with WidgetsBindingObserver {
  final avatar = Live2DViewController();
  final watch = Stopwatch();
  final events = <Map<String, Object?>>[];
  final evidence = <String, Object?>{};
  _PlaybackFixture activeFixture = _PlaybackFixture.fixed();
  late final DemoController demo;
  double maxMouth = 0;
  double lastMouth = 0;
  String lastSubtitle = '';
  bool wasPlaying = false;
  bool loaded = false, recording = false;
  bool fixtureLoading = false;
  int runId = 0;
  int positionMs = 0, synthCalls = 0;
  Timer? refresh;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    demo = DemoController(
      createPlayer: () {
        final player = AudioPlayer();
        player.onPositionChanged.listen((p) => positionMs = p.inMilliseconds);
        player.onPlayerComplete.listen((_) {
          events.add({
            'event': 'actual_complete',
            'sample': activeFixture.sample,
            'runId': runId,
            'elapsedMs': watch.elapsedMilliseconds,
          });
        });
        return player;
      },
      client: MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        if (request.url.path.endsWith('/speech/cancel')) {
          return http.Response(jsonEncode({...body, 'cancelled': true}), 200);
        }
        if (!request.url.path.endsWith('/speech/render')) {
          throw StateError('The probe only permits local synthesis fixtures');
        }
        synthCalls++;
        return http.Response(
          jsonEncode({
            ...body,
            'format': 'wav',
            'audio_base64': base64Encode(activeFixture.audio),
            'cues': activeFixture.cues,
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    demo.addListener(changed);
    unawaited(load());
    refresh = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (mounted) setState(() {});
    });
    if (Uri.base.queryParameters['autoplay'] == '1') {
      Future<void>.delayed(const Duration(seconds: 2), play);
    }
  }

  Future<void> load() async {
    await avatar.whenAttached;
    loaded = await avatar.loadModel(
      modelDir: 'assets/avatar/',
      modelFileName: 'avatar.model3.json',
    );
    await avatar.setParameter('ParamMouthOpenY', 0);
    if (mounted) setState(() {});
  }

  void changed() {
    maxMouth = math.max(maxMouth, demo.mouth);
    if (demo.playing && !wasPlaying) {
      events.add({
        'event': 'actual_started',
        'sample': activeFixture.sample,
        'runId': runId,
        'elapsedMs': watch.elapsedMilliseconds,
        'positionMs': positionMs,
      });
    }
    if (demo.subtitle != lastSubtitle) {
      events.add({
        'event': 'subtitle_changed',
        'sample': activeFixture.sample,
        'runId': runId,
        'text': demo.subtitle,
        'positionMs': positionMs,
        'elapsedMs': watch.elapsedMilliseconds,
        'mouth': demo.mouth,
        'playing': demo.playing,
      });
    }
    if (demo.playing && demo.mouth == 0 && lastMouth > 0) {
      events.add({
        'event': 'mouth_silent',
        'sample': activeFixture.sample,
        'runId': runId,
        'positionMs': positionMs,
        'elapsedMs': watch.elapsedMilliseconds,
      });
    }
    wasPlaying = demo.playing;
    lastSubtitle = demo.subtitle;
    lastMouth = demo.mouth;
    reportResult(
      jsonEncode({
        'playing': demo.playing,
        'busy': demo.busy,
        'mouth': demo.mouth,
        'maxMouth': maxMouth,
        'positionMs': positionMs,
        'subtitle': demo.subtitle,
        'error': demo.error,
        'sample': activeFixture.sample,
        'runId': runId,
        'events': events,
        ...evidence,
      }).toJS,
    );
    if (loaded) unawaited(avatar.setParameter('ParamMouthOpenY', demo.mouth));
    if (mounted) setState(() {});
  }

  Future<void> play({
    bool stopAfterOneSecond = false,
    _PlaybackFixture? fixture,
  }) async {
    if (demo.busy) return;
    activeFixture = fixture ?? _PlaybackFixture.fixed();
    runId++;
    maxMouth = 0;
    positionMs = 0;
    watch
      ..reset()
      ..start();
    events.add({
      'event': 'fixture_ready',
      'sample': activeFixture.sample,
      'runId': runId,
      'bytes': activeFixture.audio.length,
      'durationMs': activeFixture.durationMs,
      'timingOrigin': 'ready local audio; excludes fixture fetch and MiMo TTS',
    });
    await demo.readAnswer(activeFixture.text);
    if (stopAfterOneSecond && demo.playing) {
      await Future<void>.delayed(const Duration(seconds: 1));
      events.add({'event': 'requested_stop', 'positionMs': positionMs});
      await demo.stop();
    }
    events.add({
      'event': 'play_returned',
      'sample': activeFixture.sample,
      'runId': runId,
      'elapsedMs': watch.elapsedMilliseconds,
      'playing': demo.playing,
      'error': demo.error,
    });
    changed();
  }

  Future<void> playSaved(String sample) async {
    if (demo.busy || fixtureLoading) return;
    if (!const ['short', 'medium', 'multi'].contains(sample)) return;
    setState(() => fixtureLoading = true);
    evidence.remove('fixtureError');
    try {
      final manifestResponse = await http.get(
        Uri.base.resolve('validation/mimo-speech.json'),
      );
      if (manifestResponse.statusCode != 200) {
        throw StateError('Saved MiMo manifest is unavailable');
      }
      final manifest = jsonDecode(
        utf8.decode(manifestResponse.bodyBytes),
      ) as Map<String, dynamic>;
      final entry = (manifest['results'] as List<dynamic>)
          .cast<Map<String, dynamic>>()
          .singleWhere((item) => item['sample'] == sample);
      final filename = 'mimo-$sample.wav';
      if (entry['file'] != filename || entry['status'] != 200) {
        throw StateError('Saved MiMo fixture metadata does not match');
      }
      final wavResponse = await http.get(
        Uri.base.resolve('validation/$filename'),
      );
      if (wavResponse.statusCode != 200 ||
          wavResponse.bodyBytes.length != entry['bytes']) {
        throw StateError('Saved MiMo WAV is unavailable or incomplete');
      }
      if (!mounted) return;
      evidence['savedMiMo'] = {
        'sample': sample,
        'file': filename,
        'generatedAt': manifest['date'],
        'source': 'saved MiMo WAV; same-origin static HTTP GET only',
        'recordedTtsSeconds': entry['seconds'],
        'subjectiveListening': 'not assessed',
      };
      fixtureLoading = false;
      await play(
        fixture: _PlaybackFixture(
          sample: sample,
          text: entry['text'] as String,
          audio: wavResponse.bodyBytes,
          cues: entry['cues'] as List<dynamic>,
          durationMs: (entry['duration'] as num) * 1000,
        ),
      );
    } catch (error) {
      evidence['fixtureError'] = '$error';
    } finally {
      fixtureLoading = false;
      if (mounted) changed();
    }
  }

  Future<void> captureKnownInput() async {
    if (recording) return;
    recording = true;
    final recorder = AudioRecorder();
    final output = BytesBuilder(copy: false);
    StreamSubscription<Uint8List>? capture;
    try {
      final inputRate = (await installAudioInput().toDart).toDartInt;
      final stream = await recorder.startStream(
        const RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: 16000,
          numChannels: 1,
          echoCancel: false,
          noiseSuppress: false,
          autoGain: false,
        ),
      );
      capture = stream.listen(output.add);
      startAudioInput();
      await Future<void>.delayed(const Duration(milliseconds: 4600));
      await recorder.stop();
      await capture.cancel();
      capture = null;
      final bytes = output.takeBytes();
      final data = ByteData.sublistView(bytes);
      final samples = List<int>.generate(
        bytes.length ~/ 2,
        (i) => data.getInt16(i * 2, Endian.little),
      );
      final first = samples.indexWhere((s) => s.abs() > 500);
      final last = samples.lastIndexWhere((s) => s.abs() > 500);
      int crossings = 0;
      if (first >= 0 && first + 17600 < samples.length) {
        for (var i = first + 1601; i <= first + 17600; i++) {
          if (samples[i - 1] <= 0 && samples[i] > 0) crossings++;
        }
      }
      evidence['capture'] = {
        'source': 'WebAudio virtual input; no physical microphone',
        'inputRate': inputRate,
        'outputRate': 16000,
        'totalSamples': samples.length,
        'signalSeconds': (last - first + 1) / 16000,
        'frequencyHz': crossings,
        'frames512': bytes.length ~/ 1024,
        'remainingBytes': bytes.length % 1024,
        'firstSignalSample': first,
        'passed':
            inputRate == 48000 &&
            crossings >= 790 &&
            crossings <= 810 &&
            (last - first + 1) / 16000 > 3.95 &&
            (last - first + 1) / 16000 < 4.05,
      };
    } catch (e) {
      evidence['captureError'] = '$e';
    } finally {
      await capture?.cancel();
      await recorder.dispose();
      await cleanupAudioInput().toDart;
      recording = false;
      if (mounted) setState(() {});
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    events.add({'event': 'lifecycle', 'state': state.name});
    if (state != AppLifecycleState.resumed) {
      unawaited(demo.interrupt());
    } else {
      demo.foreground = true;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    refresh?.cancel();
    demo.removeListener(changed);
    demo.dispose();
    avatar.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('本地验证面板 · 无 MiMo 调用')),
    body: Row(
      children: [
        Expanded(
          child: IgnorePointer(child: Live2DView(controller: avatar)),
        ),
        Expanded(
          child: SingleChildScrollView(
            child: Column(
              children: [
                const Text('4秒 / PCM16 / 22050Hz / 双声道；真实播放器与控制器'),
                const Text('已保存 MiMo 样例：仅播放本地文件，不调用模型服务，不作主观听检'),
                Wrap(
                  children: [
                    for (final value in [0.0, 0.5, 1.0])
                      TextButton(
                        onPressed: loaded
                            ? () =>
                                  avatar.setParameter('ParamMouthOpenY', value)
                            : null,
                        child: Text('嘴部 $value'),
                      ),
                    TextButton(
                      onPressed: demo.busy || fixtureLoading ? null : play,
                      child: const Text('播放四秒样例'),
                    ),
                    TextButton(
                      onPressed: demo.busy || fixtureLoading
                          ? null
                          : () => play(stopAfterOneSecond: true),
                      child: const Text('播放一秒后停止'),
                    ),
                    for (final sample in const {
                      'short': '短回答',
                      'medium': '中等回答',
                      'multi': '多句回答',
                    }.entries)
                      TextButton(
                        onPressed: demo.busy || fixtureLoading
                            ? null
                            : () => playSaved(sample.key),
                        child: Text('播放已保存${sample.value}'),
                      ),
                    TextButton(
                      onPressed: demo.busy ? demo.stop : null,
                      child: const Text('停止样例'),
                    ),
                    TextButton(
                      onPressed: recording ? null : captureKnownInput,
                      child: const Text('验证48k→16k采集'),
                    ),
                  ],
                ),
                SelectableText(
                  const JsonEncoder.withIndent('  ').convert({
                    'loaded': loaded,
                    'playing': demo.playing,
                    'busy': demo.busy,
                    'mouth': demo.mouth,
                    'maxMouth': maxMouth,
                    'positionMs': positionMs,
                    'subtitle': demo.subtitle,
                    'status': demo.status,
                    'error': demo.error,
                    'sample': activeFixture.sample,
                    'runId': runId,
                    'fixtureLoading': fixtureLoading,
                    'synthFixtureCalls': synthCalls,
                    ...evidence,
                    'events': events,
                  }),
                ),
              ],
            ),
          ),
        ),
      ],
    ),
  );
}
