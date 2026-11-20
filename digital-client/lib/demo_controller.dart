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

enum InteractionPhase { idle, listening, processing, speaking, error }

class DemoController extends ChangeNotifier {
  DemoController({
    String? apiUrl,
    http.Client? client,
    AudioRecorder? recorder,
    AudioPlayer Function()? createPlayer,
    WebSocketChannel Function(Uri)? connect,
    this.requestTimeout = const Duration(seconds: 65),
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
  final Duration requestTimeout;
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
  Map<String, String>? _synthesis;
  Future<void>? _speechCancellation;
  List<_SpeechCue> _cues = [];
  dynamic _incomingCues;
  String _incomingSpeechText = '';
  String status = '安静待机', error = '', subtitle = '';
  bool textAutoSpeak = false, audioAvailable = true;
  bool voiceOn = false,
      gated = true,
      busy = false,
      playing = false,
      foreground = true;
  bool _closed = false, _waitingCompletion = false;
  bool _discardTurnAudio = false;
  bool _turnAudioStarted = false;
  bool _awaitCapture = false;
  Object? _openingVoice;
  int seq = 0, frameSeq = 0, audioSeq = 0, expectedBytes = 0, epoch = 0;
  int _serverSeq = 0;
  double mouth = 0;
  BytesBuilder pendingPcm = BytesBuilder(copy: false),
      outputAudio = BytesBuilder(copy: false);
  Uint8List? wav;
  int _sampleOffset = 0, _sampleRate = 16000, _channels = 1, _sampleLength = 0;

  List<Map<String, String>> get history {
    final result = <Map<String, String>>[];
    Map<String, String>? question;
    for (final message in messages) {
      if (message['role'] == 'user') {
        question = message['pending'] == 'true' ? null : message;
      } else if (message['role'] == 'assistant' && question != null) {
        result.addAll([
          {'role': 'user', 'content': question['content']!},
          {'role': 'assistant', 'content': message['content']!},
        ]);
        question = null;
      }
    }
    while (result.length > 20 ||
        result.fold<int>(0, (n, m) => n + m['content']!.length) > 16000) {
      result.removeRange(0, 2);
    }
    return result;
  }

  InteractionPhase get phase {
    if (playing) return InteractionPhase.speaking;
    if (error.isNotEmpty) return InteractionPhase.error;
    if (voiceOn && !gated) return InteractionPhase.listening;
    if (busy) return InteractionPhase.processing;
    return InteractionPhase.idle;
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
        .timeout(requestTimeout);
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
    final autoSpeak = textAutoSpeak && audioAvailable;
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
      'source': 'text',
    };
    messages.add(userMessage);
    final requestTurn = _uuid.v4();
    userMessage['turn_id'] = requestTurn;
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
      final answer =
          jsonDecode(utf8.decode(response.bodyBytes))['assistant_text']
              as String;
      userMessage.remove('pending');
      messages.add({
        'role': 'assistant',
        'content': answer,
        'turn_id': requestTurn,
      });
      _httpTurn = null;
      status = '安静待机';
      if (autoSpeak) await _render(answer, requestTurn, current);
    } catch (e) {
      if (current == epoch) {
        error = '$e';
        status = '可重试或继续提问';
      }
    } finally {
      if (current == epoch) {
        _httpTurn = null;
        if (!playing && _synthesis == null) busy = false;
        changed();
      }
    }
  }

  Future<void> readAnswer(String text) async {
    if (busy || !audioAvailable || !foreground || text.trim().isEmpty) return;
    final current = ++epoch;
    busy = true;
    await closeVoice();
    if (_closed || current != epoch) return;
    await _render(text, _uuid.v4(), current);
  }

  Future<void> _render(String text, String requestTurn, int current) async {
    if (!audioAvailable || !foreground || current != epoch || _closed) return;
    busy = true;
    status = '正在合成语音';
    error = '';
    final identity = {
      'conversation_id': conversation,
      'turn_id': requestTurn,
      'synthesis_id': _uuid.v4(),
    };
    _synthesis = identity;
    changed();
    try {
      final response = await _post('speech/render', {
        ...identity,
        'text': text.trim(),
      });
      if (current != epoch || _closed) return;
      final result = jsonDecode(utf8.decode(response.bodyBytes));
      if (result is! Map ||
          identity.entries.any((e) => result[e.key] != e.value) ||
          result['format'] != 'wav' ||
          result['audio_base64'] is! String ||
          (result['audio_base64'] as String).length > 22369624) {
        throw Exception('语音响应身份或格式无效');
      }
      final bytes = base64Decode(result['audio_base64'] as String);
      _prepareAudio(bytes, result['cues'], text.trim());
      _synthesis = null;
      await _play(bytes);
    } catch (e) {
      if (current != epoch || _closed) return;
      // A timed-out Future does not abort the server's synthesis request.
      if (identical(_synthesis, identity)) {
        await (_speechCancellation ??= _cancelSpeech(identity));
        if (current != epoch || _closed || _synthesis != null) return;
      }
      await fail('语音失败，可重试朗读：$e');
    }
  }

  Future<void> _cancelSpeech(Map<String, String> identity) async {
    busy = true;
    status = '正在取消';
    error = '';
    changed();
    try {
      final response = await _post('speech/cancel', identity);
      final acknowledgement = jsonDecode(utf8.decode(response.bodyBytes));
      if (acknowledgement is! Map ||
          identity.entries.any((e) => acknowledgement[e.key] != e.value) ||
          acknowledgement['cancelled'] != true) {
        throw Exception('取消确认与当前合成请求不匹配');
      }
      if (identical(_synthesis, identity)) {
        _synthesis = null;
        busy = false;
        status = '安静待机';
      }
    } catch (e) {
      if (identical(_synthesis, identity)) {
        busy = true;
        error = '取消未确认：$e';
        status = '请再次点击停止重试取消';
      }
    } finally {
      _speechCancellation = null;
      changed();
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
    if (busy || !foreground || !audioAvailable) return;
    final current = ++epoch;
    final opening = Object();
    _openingVoice = opening;
    bool isCurrent() =>
        !_closed &&
        current == epoch &&
        foreground &&
        identical(_openingVoice, opening);
    error = '';
    status = '连接中';
    busy = true;
    changed();
    WebSocketChannel? openingChannel;
    try {
      final permission = await recorder.hasPermission();
      if (!isCurrent()) return;
      if (!permission) throw Exception('麦克风权限未授予，可改用文字');
      if (socket == null) {
        final url = Uri.parse('$api/api/v1/realtime');
        final channel = connect(
          url.replace(scheme: url.scheme == 'https' ? 'wss' : 'ws'),
        );
        openingChannel = channel;
        await channel.ready.timeout(const Duration(seconds: 15));
        if (!isCurrent()) {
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
        command('session.init', {
          'capabilities': ['sentence_cues'],
        });
      } else {
        voiceOn = true;
        await _startTurn();
      }
    } catch (e) {
      if (!isCurrent()) {
        unawaited(openingChannel?.sink.close());
        return;
      }
      final failed = openingChannel ?? socket;
      socket = null;
      session = null;
      unawaited(failed?.sink.close());
      await fail('$e');
    } finally {
      if (identical(_openingVoice, opening)) _openingVoice = null;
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
    _turnAudioStarted = false;
    _incomingCues = null;
    _incomingSpeechText = '';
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
      if (_discardTurnAudio || _turnAudioStarted) return;
      final data = Uint8List.fromList(raw);
      if (data.length < 32 || turn == null) return;
      final header = ByteData.sublistView(data);
      if (ascii.decode(data.sublist(0, 4)) != 'DP01' ||
          !listEquals(data.sublist(4, 20), _uuidBytes(turn!)))
        return;
      if (header.getUint32(24) < audioSeq) return;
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
        data['seq'] <= 0 ||
        data['conversation_id'] != conversation ||
        session != null && data['session_id'] != session) {
      await fail('不支持的服务端协议');
      return;
    }
    if (data['seq'] <= _serverSeq) return;
    _serverSeq = data['seq'];
    final event = data['event'];
    final payload = data['payload'];
    if (event == 'session.ready') {
      if (payload['capabilities'] is! List ||
          !(payload['capabilities'] as List).contains('sentence_cues')) {
        final old = socket;
        socket = null;
        session = null;
        unawaited(old?.sink.close());
        await fail('请更新本机服务以支持逐句字幕，可继续文字交流');
        return;
      }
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
        if (messages.any((m) => m['role'] == 'user' && m['turn_id'] == turn))
          break;
        messages.add({
          'role': 'user',
          'content': payload['text'],
          'pending': 'true',
          'source': 'voice',
          'turn_id': turn!,
        });
        break;
      case 'llm.done':
        if (messages.any(
          (m) => m['role'] == 'assistant' && m['turn_id'] == turn,
        ))
          break;
        final question = messages
            .where((m) => m['role'] == 'user' && m['turn_id'] == turn)
            .lastOrNull;
        question?.remove('pending');
        messages.add({
          'role': 'assistant',
          'content': payload['text'],
          'turn_id': turn!,
        });
        break;
      case 'tts.segment_start':
        if (_incomingCues != null || _turnAudioStarted) break;
        expectedBytes = payload['bytes'];
        audioSeq = 0;
        _incomingSpeechText = payload['text'];
        _incomingCues = payload['cues'];
        if (expectedBytes <= 0 || expectedBytes > 16 * 1024 * 1024) {
          await fail('语音文件超过限制');
        }
        break;
      case 'tts.done':
        if (_turnAudioStarted) break;
        if (outputAudio.length != expectedBytes) {
          await fail('音频不完整');
          break;
        }
        try {
          final bytes = outputAudio.takeBytes();
          _prepareAudio(bytes, _incomingCues, _incomingSpeechText);
          _turnAudioStarted = true;
          await _play(bytes);
        } catch (e) {
          await fail('语音播放失败：$e');
        }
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
        subtitle = playing ? _subtitleAt(position.inMicroseconds / 1000) : '';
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
      subtitle = _subtitleAt(0);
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
    _cues = [];
    wav = null;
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
    final capturing =
        _openingVoice != null ||
        !gated ||
        _awaitCapture ||
        session == null && voiceOn;
    _openingVoice = null;
    // A transport awaiting session.ready belongs to the abandoned voice start.
    // Detach before awaiting cleanup so a late capability rejection cannot
    // cancel a subsequent HTTP question or read-aloud.
    if (session == null && socket != null) {
      final unconfirmed = socket;
      socket = null;
      unawaited(unconfirmed?.sink.close());
    }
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
    final synthesis = _synthesis;
    if (synthesis != null) {
      await (_speechCancellation ??= _cancelSpeech(synthesis));
      return;
    }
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
    if (_httpTurn == null && _synthesis == null) status = '监听已停止，请主动重新开启';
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

  void _prepareAudio(Uint8List bytes, dynamic rawCues, String text) {
    if (bytes.length > 16 * 1024 * 1024) throw Exception('语音文件超过限制');
    _parseWav(bytes);
    final duration = _sampleLength / (_channels * 2) / _sampleRate * 1000;
    if (rawCues is! List || rawCues.isEmpty || rawCues.length > 64) {
      throw Exception('语音缺少有效句界');
    }
    final cues = <_SpeechCue>[];
    double end = 0;
    for (var i = 0; i < rawCues.length; i++) {
      final cue = rawCues[i];
      if (cue is! Map ||
          cue['index'] != i ||
          cue['text'] is! String ||
          (cue['text'] as String).trim().isEmpty ||
          cue['start_ms'] is! num ||
          cue['end_ms'] is! num) {
        throw Exception('语音句界格式无效');
      }
      final start = (cue['start_ms'] as num).toDouble();
      final stop = (cue['end_ms'] as num).toDouble();
      if (!start.isFinite ||
          !stop.isFinite ||
          (start - end).abs() > 0.01 ||
          stop <= start ||
          stop > duration + 0.01)
        throw Exception('语音句界越界或顺序无效');
      cues.add(_SpeechCue(cue['text'] as String, start, stop));
      end = stop;
    }
    if ((end - duration).abs() > 0.01 ||
        cues.map((c) => c.text).join() != text) {
      throw Exception('语音句界与回答不匹配');
    }
    _cues = cues;
  }

  String _subtitleAt(double ms) {
    for (final cue in _cues) {
      if (ms >= cue.start && ms < cue.end) return cue.text;
    }
    return '';
  }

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
    if (!format ||
        !samples ||
        _sampleRate <= 0 ||
        ![1, 2].contains(_channels) ||
        _sampleLength <= 0 ||
        _sampleLength % (_channels * 2) != 0)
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
    final synthesis = _synthesis;
    final httpTurn = _httpTurn;
    unawaited(() async {
      try {
        // Best effort during widget teardown; the server also bounds each task.
        if (synthesis != null) {
          await (_speechCancellation ?? _post('speech/cancel', synthesis))
              .timeout(const Duration(seconds: 5));
        }
        if (httpTurn != null) {
          await (_httpCancellation ??
                  _post('chat/cancel', {
                    'conversation_id': conversation,
                    'turn_id': httpTurn,
                  }))
              .timeout(const Duration(seconds: 5));
        }
      } catch (_) {
        // Closing the transport below still releases any pending client work.
      } finally {
        client.close();
      }
    }());
    super.dispose();
  }
}

class _SpeechCue {
  const _SpeechCue(this.text, this.start, this.end);
  final String text;
  final double start, end;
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
