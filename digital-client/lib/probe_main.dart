// Separate local validation entry point; never substitutes for MiMo acceptance.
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
  late final DemoController demo;
  double maxMouth = 0;
  bool loaded = false, recording = false;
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
            'elapsedMs': watch.elapsedMilliseconds,
          });
        });
        return player;
      },
      client: MockClient((request) async {
        if (!request.url.path.endsWith('/speech/synthesize')) {
          throw StateError('The probe only permits local synthesis fixtures');
        }
        synthCalls++;
        return http.Response.bytes(knownWav(), 200);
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
    reportResult(
      jsonEncode({
        'playing': demo.playing,
        'busy': demo.busy,
        'mouth': demo.mouth,
        'maxMouth': maxMouth,
        'positionMs': positionMs,
        'subtitle': demo.subtitle,
        'error': demo.error,
        'events': events,
        ...evidence,
      }).toJS,
    );
    maxMouth = math.max(maxMouth, demo.mouth);
    if (loaded) unawaited(avatar.setParameter('ParamMouthOpenY', demo.mouth));
    if (mounted) setState(() {});
  }

  Future<void> play({bool stopAfterOneSecond = false}) async {
    if (demo.busy) return;
    maxMouth = 0;
    positionMs = 0;
    watch
      ..reset()
      ..start();
    events.add({
      'event': 'fixture_ready',
      'bytes': knownWav().length,
      'durationMs': 4000,
    });
    await demo.readAnswer('本地四秒 WAV 样例，不是 MiMo 回答');
    if (stopAfterOneSecond && demo.playing) {
      await Future<void>.delayed(const Duration(seconds: 1));
      events.add({'event': 'requested_stop', 'positionMs': positionMs});
      await demo.stop();
    }
    events.add({
      'event': 'play_returned',
      'elapsedMs': watch.elapsedMilliseconds,
      'playing': demo.playing,
      'error': demo.error,
    });
    if (mounted) setState(() {});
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
                      onPressed: demo.busy ? null : play,
                      child: const Text('播放四秒样例'),
                    ),
                    TextButton(
                      onPressed: demo.busy
                          ? null
                          : () => play(stopAfterOneSecond: true),
                      child: const Text('播放一秒后停止'),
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
