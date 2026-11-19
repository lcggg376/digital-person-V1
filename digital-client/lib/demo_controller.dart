import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:record/record.dart';
import 'package:uuid/uuid.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

const _uuid = Uuid();

class DemoController extends ChangeNotifier {
  DemoController({
    String? apiUrl,
    http.Client? client,
    AudioRecorder? recorder,
    AudioPlayer Function()? createPlayer,
    WebSocketChannel Function(Uri)? connect,
  }) : api =
           apiUrl ??
           const String.fromEnvironment(
             'API_URL',
             defaultValue: 'http://127.0.0.1:8000',
           ),
       client = client ?? http.Client(),
       recorder = recorder ?? AudioRecorder(),
       createPlayer = createPlayer ?? AudioPlayer.new,
       connect = connect ?? WebSocketChannel.connect;

  final String api;
  final http.Client client;
  final AudioRecorder recorder;
  final AudioPlayer Function() createPlayer;
  _Playback? _playback;
  final WebSocketChannel Function(Uri) connect;
  final conversation = _uuid.v4();
  final List<Map<String, String>> messages = [];
  WebSocketChannel? socket;
  StreamSubscription<Uint8List>? capture;
  String? session, turn;
  String? _httpTurn;
  Future<void>? _httpCancellation;
  String status = '安静待机', error = '', subtitle = '';
  bool voiceOn = false,
      gated = true,
      busy = false,
      playing = false,
      foreground = true;
  bool _closed = false, _waitingCompletion = false;
  bool _discardTurnAudio = false;
  bool _awaitCapture = false;
  int seq = 0, frameSeq = 0, audioSeq = 0, expectedBytes = 0, epoch = 0;
  int _serverSeq = 0;
  double mouth = 0;
  BytesBuilder pendingPcm = BytesBuilder(copy: false),
      outputAudio = BytesBuilder(copy: false);
  Uint8List? wav;
  int _sampleOffset = 0, _sampleRate = 16000, _channels = 1, _sampleLength = 0;

  List<Map<String, String>> get history {
    final result = messages
        .where((m) => m['pending'] != 'true')
        .map((m) => {'role': m['role']!, 'content': m['content']!})
        .toList()
        .reversed
        .take(20)
        .toList()
        .reversed
        .toList();
    while (result.fold<int>(0, (n, m) => n + m['content']!.length) > 16000) {
      result.removeAt(0);
    }
    return result;
  }

  void changed() {
    if (!_closed) notifyListeners();
  }

  Future<http.Response> _post(String path, Map<String, dynamic> body) async {
    final response = await client
        .post(
          Uri.parse('$api/api/v1/$path'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 65));
    if (response.statusCode != 200) {
      throw Exception(
        jsonDecode(utf8.decode(response.bodyBytes))['error']['message'],
      );
    }
    return response;
  }

  Future<void> sendText(String text) async {
    if (busy || text.trim().isEmpty) return;
    if (text.trim().length > 4000) {
      error = '问题最多4000字';
      changed();
      return;
    }
    final current = ++epoch;
    busy = true;
    await closeVoice();
    if (_closed || current != epoch) return;
    busy = true;
    status = '正在思考';
    error = '';
    changed();
    final past = history;
    final userMessage = {
      'role': 'user',
      'content': text.trim(),
      'pending': 'true',
    };
    messages.add(userMessage);
    final requestTurn = _uuid.v4();
    _httpTurn = requestTurn;
    changed();
    try {
      final response = await _post('chat/respond', {
        'conversation_id': conversation,
        'turn_id': requestTurn,
        'user_text': text.trim(),
        'history': past,
      });
      if (current != epoch || _closed) return;
      userMessage.remove('pending');
      messages.add({
        'role': 'assistant',
        'content': jsonDecode(
          utf8.decode(response.bodyBytes),
        )['assistant_text'],
      });
      status = '安静待机';
    } catch (e) {
      if (current == epoch) {
        error = '$e';
        status = '可重试或继续提问';
      }
    } finally {
      if (current == epoch) {
        _httpTurn = null;
        busy = false;
        changed();
      }
    }
  }

  Future<void> readAnswer(String text) async {
    if (busy) return;
    final current = ++epoch;
    busy = true;
    await closeVoice();
    if (_closed || current != epoch) return;
    busy = true;
    status = '正在合成语音';
    error = '';
    changed();
    try {
      final response = await _post('speech/synthesize', {'text': text});
      if (current != epoch || _closed) return;
      subtitle = text;
      await _play(response.bodyBytes);
    } catch (e) {
      if (current == epoch) await fail('$e');
    }
  }

  void command(String event, [Map<String, dynamic> payload = const {}]) {
    socket?.sink.add(
      jsonEncode({
        'version': 1,
        'event': event,
        'session_id': session,
        'conversation_id': conversation,
        'turn_id': turn,
        'seq': ++seq,
        'command_id': _uuid.v4(),
        'payload': payload,
      }),
    );
  }

  Future<void> toggleVoice() async {
    if (voiceOn) {
      await closeVoice();
      return;
    }
    if (busy || !foreground) return;
    final current = ++epoch;
    error = '';
    status = '连接中';
    busy = true;
    changed();
    WebSocketChannel? openingChannel;
    try {
      final permission = await recorder.hasPermission();
      if (_closed || current != epoch || !foreground) return;
      if (!permission) throw Exception('麦克风权限未授予，可改用文字');
      if (socket == null) {
        final url = Uri.parse('$api/api/v1/realtime');
        final channel = connect(
          url.replace(scheme: url.scheme == 'https' ? 'wss' : 'ws'),
        );
        openingChannel = channel;
        await channel.ready.timeout(const Duration(seconds: 15));
        if (_closed || current != epoch || !foreground) {
          unawaited(channel.sink.close());
          return;
        }
        socket = channel;
        _serverSeq = 0;
        channel.stream
            .asyncMap((raw) async {
              if (identical(socket, channel)) await _event(raw);
            })
            .listen(
              (_) {},
              onError: (Object e) {
                _connectionClosed(channel, '实时连接失败：$e');
              },
              onDone: () {
                _connectionClosed(channel, '连接已关闭，请重新开启语音');
              },
            );
        voiceOn = true;
        command('session.init');
      } else {
        voiceOn = true;
        await _startTurn();
      }
    } catch (e) {
      if (_closed || current != epoch || !foreground) {
        unawaited(openingChannel?.sink.close());
        return;
      }
      final failed = openingChannel ?? socket;
      socket = null;
      session = null;
      unawaited(failed?.sink.close());
      await fail('$e');
    }
  }

  void _connectionClosed(WebSocketChannel channel, String message) {
    if (!identical(socket, channel) || _closed) return;
    socket = null;
    session = null;
    unawaited(channel.sink.close());
    // An idle voice connection is independent of text and explicit read-aloud.
    if (voiceOn || turn != null) unawaited(fail(message));
  }

  Future<void> _startTurn() async {
    if (!voiceOn || !foreground || _closed) return;
    turn = _uuid.v4();
    frameSeq = 0;
    gated = true;
    busy = true;
    _discardTurnAudio = false;
    _awaitCapture = true;
    outputAudio = BytesBuilder(copy: false);
    audioSeq = expectedBytes = 0;
    command('voice.start', {'history': history});
  }

  Future<void> _capture() async {
    if (!voiceOn || !foreground) return;
    final activeTurn = turn;
    bool isCurrent() => !_closed && voiceOn && foreground && activeTurn == turn;
    try {
      await recorder.setOnConfigChanged((config) {
        if (isCurrent() &&
            (config.sampleRate != 16000 ||
                config.numChannels != 1 ||
                config.encoder != AudioEncoder.pcm16bits)) {
          fail('设备未提供所需的16kHz单声道PCM，请改用文字');
        }
      });
      if (!isCurrent()) return;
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
      if (!isCurrent()) {
        await recorder.stop();
        return;
      }
      _awaitCapture = false;
      gated = false;
      status = '正在倾听';
      pendingPcm = BytesBuilder(copy: false);
      capture = stream.listen(
        (bytes) {
          if (gated || !voiceOn || activeTurn != turn) return;
          pendingPcm.add(bytes);
          var all = pendingPcm.takeBytes();
          int offset = 0;
          while (all.length - offset >= 1024) {
            final packet = Uint8List(1056);
            packet.setRange(0, 4, ascii.encode('DP01'));
            packet.setRange(4, 20, _uuidBytes(activeTurn!));
            final header = ByteData.sublistView(packet);
            header.setUint32(20, 0);
            header.setUint32(24, frameSeq++);
            header.setUint32(28, 1024);
            packet.setRange(32, 1056, all, offset);
            socket?.sink.add(packet);
            offset += 1024;
          }
          pendingPcm.add(all.sublist(offset));
        },
        onError: (Object e) {
          if (isCurrent()) fail('录音失败：$e');
        },
        onDone: () {
          if (!gated && isCurrent()) fail('录音已中断，请主动重新开启');
        },
      );
      changed();
    } catch (e) {
      if (isCurrent()) await fail('录音失败：$e');
    }
  }

  Future<void> _stopCapture() async {
    gated = true;
    await capture?.cancel();
    capture = null;
    await recorder.stop();
    pendingPcm.clear();
  }

  Future<void> _event(dynamic raw) async {
    if (_closed) return;
    if (raw is List<int>) {
      if (_discardTurnAudio) return;
      final data = Uint8List.fromList(raw);
      if (data.length < 32 || turn == null) return;
      final header = ByteData.sublistView(data);
      if (ascii.decode(data.sublist(0, 4)) != 'DP01' ||
          !listEquals(data.sublist(4, 20), _uuidBytes(turn!)))
        return;
      if (header.getUint32(20) != 1 ||
          header.getUint32(24) != audioSeq++ ||
          header.getUint32(28) != data.length - 32 ||
          outputAudio.length + data.length - 32 > expectedBytes) {
        await fail('音频帧顺序或长度无效');
        return;
      }
      outputAudio.add(data.sublist(32));
      return;
    }
    final data = jsonDecode(raw as String) as Map<String, dynamic>;
    if (data['version'] != 1 ||
        data['seq'] is! int ||
        data['seq'] <= _serverSeq ||
        data['conversation_id'] != conversation ||
        session != null && data['session_id'] != session) {
      await fail('不支持的服务端协议');
      return;
    }
    _serverSeq = data['seq'];
    final event = data['event'];
    final payload = data['payload'];
    if (event == 'session.ready') {
      session = data['session_id'];
      await _startTurn();
      return;
    }
    if (data['turn_id'] != turn) return;
    if (_discardTurnAudio && event != 'turn.completed' && event != 'turn.error')
      return;
    switch (event) {
      case 'capture.resume':
        await _capture();
        break;
      case 'vad.speech_start':
        status = '正在收音';
        break;
      case 'vad.speech_end':
        status = payload['valid'] == false ? '正在倾听' : '自动判停';
        break;
      case 'turn.input_committed':
        status = '正在处理';
        gated = true;
        break;
      case 'capture.pause':
        await _stopCapture();
        break;
      case 'asr.final':
        messages.add({
          'role': 'user',
          'content': payload['text'],
          'pending': 'true',
        });
        break;
      case 'llm.done':
        if (messages.isNotEmpty) messages.last.remove('pending');
        messages.add({'role': 'assistant', 'content': payload['text']});
        break;
      case 'tts.segment_start':
        expectedBytes = payload['bytes'];
        audioSeq = 0;
        subtitle = payload['text'];
        if (expectedBytes <= 0 || expectedBytes > 16 * 1024 * 1024) {
          await fail('语音文件超过限制');
        }
        break;
      case 'tts.done':
        if (outputAudio.length != expectedBytes) {
          await fail('音频不完整');
          break;
        }
        await _play(outputAudio.takeBytes());
        break;
      case 'turn.completed':
        if (_waitingCompletion || !gated) {
          _waitingCompletion = false;
          turn = null;
          status = voiceOn ? '准备聆听' : '安静待机';
          busy = false;
          final current = epoch;
          await Future<void>.delayed(const Duration(milliseconds: 300));
          if (current == epoch && voiceOn && foreground) await _startTurn();
        }
        break;
      case 'turn.error':
        await fail(payload['message'] ?? '话轮失败');
        break;
      case 'command.rejected':
        await fail('服务端话轮尚未结束，请重新开启语音');
        break;
    }
    changed();
  }

  Future<void> _play(Uint8List bytes) async {
    final current = epoch;
    _parseWav(bytes);
    wav = bytes;
    final playback = _Playback(createPlayer());
    _playback = playback;
    bool ownsPlayback() => !_closed && identical(_playback, playback);
    playback.subscriptions.addAll([
      playback.player.onPlayerComplete.listen((_) {
        if (ownsPlayback()) unawaited(_playbackEnded());
      }),
      playback.player.onPlayerStateChanged.listen((state) {
        if (ownsPlayback() &&
            playing &&
            (state == PlayerState.paused || state == PlayerState.stopped)) {
          unawaited(interrupt(background: false));
        }
      }),
      playback.player.onPositionChanged.listen((position) {
        if (!ownsPlayback()) return;
        mouth = playing ? _amplitude(position.inMilliseconds) : 0;
        changed();
      }),
      playback.player.eventStream.listen(
        (_) {},
        onError: (Object e) {
          if (ownsPlayback()) unawaited(fail('播放中断，请重试朗读：$e'));
        },
      ),
    ]);
    // Each startup owns its player. A timed-out/cancelled Future can finish
    // later, but its final cleanup never touches the replacement player.
    final starting = playback.player.play(
      BytesSource(bytes, mimeType: 'audio/wav'),
    );
    unawaited(
      starting.then<void>((_) async {
        if (!ownsPlayback()) await playback.stopLateStart();
      }, onError: (Object _, StackTrace __) {}),
    );
    try {
      await starting.timeout(
        const Duration(seconds: 15),
        onTimeout: () => throw Exception('播放未能启动，请点击朗读重试或检查浏览器音频权限'),
      );
      if (!ownsPlayback() || current != epoch) return;
      playing = true;
      status = '正在回答';
      changed();
    } catch (_) {
      if (ownsPlayback()) await _stopPlayback();
      if (current == epoch && !_closed) rethrow;
    }
  }

  Future<void> _stopPlayback() async {
    final playback = _playback;
    _playback = null;
    await playback?.dispose();
  }

  Future<void> _playbackEnded() async {
    if (_closed) return;
    final current = epoch;
    playing = false;
    mouth = 0;
    subtitle = '';
    await _stopPlayback();
    if (_closed || current != epoch) return;
    if (turn != null) {
      _waitingCompletion = true;
      command('playback.finished');
    } else {
      busy = false;
      status = '安静待机';
    }
    changed();
  }

  Future<void> closeVoice() async {
    final current = epoch;
    final capturing = !gated || _awaitCapture || session == null && voiceOn;
    voiceOn = false;
    await _stopCapture();
    if (_closed || current != epoch) return;
    if (turn != null) command('voice.stop');
    if (capturing) {
      turn = null;
      _awaitCapture = false;
      busy = false;
      status = '安静待机';
    }
    changed();
  }

  Future<void> stop() async {
    epoch++;
    _discardTurnAudio = true;
    await _stopCapture();
    final wasPlaying = playing;
    playing = false;
    mouth = 0;
    subtitle = '';
    await _stopPlayback();
    final httpTurn = _httpTurn;
    if (httpTurn != null) {
      await (_httpCancellation ??= _cancelText(httpTurn));
      return;
    }
    if (turn != null) {
      _waitingCompletion = true;
      command(wasPlaying ? 'playback.stopped' : 'turn.cancel');
    } else {
      busy = false;
      status = '安静待机';
    }
    changed();
  }

  Future<void> _cancelText(String requestTurn) async {
    busy = true;
    status = '正在取消';
    error = '';
    changed();
    try {
      final response = await _post('chat/cancel', {
        'conversation_id': conversation,
        'turn_id': requestTurn,
      });
      final acknowledgement = jsonDecode(utf8.decode(response.bodyBytes));
      if (acknowledgement['conversation_id'] != conversation ||
          acknowledgement['turn_id'] != requestTurn ||
          acknowledgement['cancelled'] != true) {
        throw Exception('取消确认与当前请求不匹配');
      }
      if (_httpTurn == requestTurn) {
        _httpTurn = null;
        busy = false;
        status = '安静待机';
      }
    } catch (e) {
      if (_httpTurn == requestTurn) {
        // Keep the stop button available, but never race an unconfirmed turn.
        busy = true;
        error = '取消未确认：$e';
        status = '请再次点击停止重试取消';
      }
    } finally {
      _httpCancellation = null;
      changed();
    }
  }

  Future<void> interrupt({bool background = true}) async {
    if (background) foreground = false;
    voiceOn = false;
    await stop();
    if (_httpTurn == null) status = '监听已停止，请主动重新开启';
    changed();
  }

  Future<void> fail(String message) async {
    if (_closed) return;
    epoch++;
    error = message;
    voiceOn = false;
    _awaitCapture = false;
    _waitingCompletion = false;
    _discardTurnAudio = true;
    await _stopCapture();
    playing = false;
    mouth = 0;
    subtitle = '';
    await _stopPlayback();
    if (turn != null) command('turn.cancel');
    turn = null;
    busy = false;
    status = '可重试或改用文字';
    changed();
  }

  Uint8List _uuidBytes(String id) => Uint8List.fromList(
    List.generate(
      16,
      (i) => int.parse(
        id.replaceAll('-', '').substring(i * 2, i * 2 + 2),
        radix: 16,
      ),
    ),
  );

  void _parseWav(Uint8List bytes) {
    if (bytes.length < 44 ||
        ascii.decode(bytes.sublist(0, 4)) != 'RIFF' ||
        ascii.decode(bytes.sublist(8, 12)) != 'WAVE')
      throw Exception('无效 WAV');
    final data = ByteData.sublistView(bytes);
    bool format = false, samples = false;
    for (int offset = 12; offset + 8 <= bytes.length;) {
      final id = ascii.decode(bytes.sublist(offset, offset + 4));
      final size = data.getUint32(offset + 4, Endian.little);
      final start = offset + 8;
      if (start + size > bytes.length) throw Exception('WAV 数据截断');
      if (id == 'fmt ' && size >= 16) {
        if (data.getUint16(start, Endian.little) != 1 ||
            data.getUint16(start + 14, Endian.little) != 16) {
          throw Exception('仅支持 PCM16 WAV');
        }
        _channels = data.getUint16(start + 2, Endian.little);
        _sampleRate = data.getUint32(start + 4, Endian.little);
        format = true;
      } else if (id == 'data') {
        _sampleOffset = start;
        _sampleLength = size;
        samples = true;
      }
      offset = start + size + size % 2;
    }
    if (!format || !samples || _sampleRate <= 0 || ![1, 2].contains(_channels))
      throw Exception('WAV 参数无效');
  }

  double _amplitude(int ms) {
    final audio = wav;
    if (audio == null) return 0;
    final position =
        _sampleOffset + (ms * _sampleRate / 1000).floor() * _channels * 2;
    final end = math.min(
      position + (_sampleRate / 50).floor() * _channels * 2,
      _sampleOffset + _sampleLength,
    );
    if (position >= end) return 0;
    final data = ByteData.sublistView(audio);
    double sum = 0;
    int count = 0;
    for (var i = position; i + 1 < end; i += 2) {
      final s = data.getInt16(i, Endian.little) / 32768;
      sum += s * s;
      count++;
    }
    return count == 0 ? 0 : (math.sqrt(sum / count) * 5).clamp(0, 1).toDouble();
  }

  @override
  void dispose() {
    _closed = true;
    epoch++;
    voiceOn = false;
    gated = true;
    capture?.cancel();
    socket?.sink.close();
    recorder.dispose();
    unawaited(_stopPlayback());
    client.close();
    super.dispose();
  }
}

class _Playback {
  _Playback(this.player);
  final AudioPlayer player;
  final subscriptions = <StreamSubscription<dynamic>>[];

  Future<void> stopLateStart() async {
    try {
      await player.stop();
    } catch (_) {
      /* Already disposed by cancellation. */
    }
  }

  Future<void> dispose() async {
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
    await stopLateStart();
    try {
      await player.dispose();
    } catch (_) {
      /* Cleanup must not lock the UI. */
    }
  }
}
