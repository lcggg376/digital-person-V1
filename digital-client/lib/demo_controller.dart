import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:http/http.dart' as http;
import 'package:record/record.dart';
import 'package:uuid/uuid.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'conversation_intent.dart';
import 'conversations/journal.dart';
import 'conversations/models.dart';
import 'runtime_health/turn_activity.dart';
import 'speech_playback.dart';
import 'speech_playback_stub.dart'
    if (dart.library.js_interop) 'speech_playback_web.dart';
import 'speech_subtitle.dart';

const _uuid = Uuid();

enum InteractionPhase { idle, listening, processing, speaking, error }

class _AssessmentDictation {
  _AssessmentDictation(this.scope, this.binding, this.onTranscript);

  final Map<String, dynamic> scope, binding;
  final ValueChanged<String> onTranscript;
  String? transcript;
}

class DemoController extends ChangeNotifier {
  static const _configuredApi = String.fromEnvironment(
    'API_URL',
    defaultValue: 'http://127.0.0.1:8000',
  );

  DemoController({
    String? conversationId,
    this.journal,
    String? apiUrl,
    http.Client? client,
    AudioRecorder? recorder,
    AudioPlayer Function()? createPlayer,
    WebSocketChannel Function(Uri)? connect,
    this.requestTimeout = const Duration(seconds: 65),
  }) : api =
           apiUrl ??
           (_configuredApi == 'same-origin' ? Uri.base.origin : _configuredApi),
       client = client ?? http.Client(),
       recorder = recorder ?? AudioRecorder(),
       createPlayer = createPlayer ?? AudioPlayer.new,
       connect = connect ?? WebSocketChannel.connect,
       conversation = conversationId ?? journal?.conversationId ?? _uuid.v4() {
    if (journal != null && journal!.conversationId != conversation) {
      throw ArgumentError('会话与保存记录不匹配');
    }
    if (journal != null) messages.addAll(journal!.messages);
  }

  final String api;
  final http.Client client;
  final Duration requestTimeout;
  final AudioRecorder recorder;
  final AudioPlayer Function() createPlayer;
  _Playback? _playback;
  final _retiringPlaybacks = <_Playback>[];
  final WebSocketChannel Function(Uri) connect;
  final String conversation;
  final ConversationJournal? journal;
  Map<String, dynamic>? Function()? learningVoiceContext;
  void Function(Map<String, dynamic>)? onLearningVoiceRecord;
  void Function(Map<String, dynamic>)? onLearningVoiceMessage;
  VoidCallback? onLearningRequested;
  VoidCallback? onLearningExitRequested;
  void Function(String, ConversationIntent)? onIntentResult;
  String? Function()? learningIntentPhase;
  bool Function()? hasPendingIntentChoice;
  String? Function()? pausedLearningRecord;
  VoidCallback? onAuthoredReply;
  bool writable = true;
  bool audioBlocked = false;
  bool inLibrary = false, libraryCleanupPending = false;
  int? _silencedEpoch;
  String? _libraryTurn;
  Future<void>? _captureStarting;
  final _voiceStarting = <Future<void>>{};
  String cleanupError = '';
  final List<Map<String, String>> messages = [];
  final _confirmedRecalls = <String>{};
  WebSocketChannel? socket;
  StreamSubscription<Uint8List>? capture;
  String? session, turn;
  String? _httpTurn;
  Future<void>? _httpCancellation;
  Map<String, String>? _synthesis;
  TurnActivity? _synthesisActivity;
  Future<void>? _speechCancellation;
  TurnActivity? _turnActivity;
  List<SpeechSubtitle> _cues = [];
  final List<String> _remainingReadSegments = [];
  int? _learningPlaybackEpoch;
  int? _libraryFeedbackEpoch;
  dynamic _incomingCues;
  String _incomingSpeechText = '';
  String status = '安静待机', error = '', subtitle = '';
  bool textAutoSpeak = false, audioAvailable = true;
  String _retrievalMode = 'hybrid';
  bool _retrievalModeExplicit = false;
  String get retrievalMode => _retrievalMode;
  set retrievalMode(String mode) {
    _retrievalMode = mode;
    _retrievalModeExplicit = true;
  }

  bool voiceOn = false,
      gated = true,
      busy = false,
      playing = false,
      foreground = true;
  bool _closed = false, _waitingCompletion = false;
  bool _discardTurnAudio = false;
  bool _turnAudioStarted = false;
  bool _awaitCapture = false;
  bool _supportsDocumentQa = false;
  bool _supportsGuidedLearning = false;
  bool _supportsAssessmentDictation = false;
  bool _supportsIntentRouting = false;
  (String, ConversationIntent)? _voiceIntentResult;
  bool _waitingIntentCompletion = false;
  _AssessmentDictation? _dictation;
  bool _learningVoiceTurn = false;
  String? _learningVoiceUtterance;
  Object? _openingVoice;
  int seq = 0, frameSeq = 0, audioSeq = 0, expectedBytes = 0, epoch = 0;
  int _serverSeq = 0;
  double mouth = 0;
  BytesBuilder pendingPcm = BytesBuilder(copy: false),
      outputAudio = BytesBuilder(copy: false);
  Uint8List? wav;
  int _sampleOffset = 0, _sampleRate = 16000, _channels = 1, _sampleLength = 0;

  List<Map<String, String>> get history {
    if (journal != null) {
      return validContext(
        journal!.records,
        conversation,
        scopeEpoch: journal!.scopeEpoch,
      );
    }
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

  TurnActivity? get turnActivity =>
      _turnActivity?.scopeEpoch == journal?.scopeEpoch ? _turnActivity : null;

  String? get playingTurnId => playing ? _playback?.activity?.turnId : null;
  String? get synthesizingTurnId => _synthesisActivity?.turnId;

  TurnActivity? _activityFor(String? id) =>
      turnActivity?.turnId == id ? turnActivity : null;

  TurnActivity _observeTurn(String id) =>
      _activityFor(id) ??
      (_turnActivity = TurnActivity(id, journal?.scopeEpoch));

  void _settleAnswer(String? id, TurnActivityState state) {
    final activity = _activityFor(id);
    activity?.finishActive(TurnActivityStage.recognition, state);
    activity?.finishActive(TurnActivityStage.response, state);
  }

  List<Map<String, String>> scopedHarnessHistory() => journal == null
      ? const []
      : harnessContext(journal!.records, conversation, journal!.scopeEpoch);

  void changed() {
    if (!_closed) notifyListeners();
  }

  Future<http.Response> _post(
    String path,
    Map<String, dynamic> body, {
    Duration? timeout,
  }) async {
    final response = await client
        .post(
          Uri.parse('$api/api/v1/$path'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode(body),
        )
        .timeout(timeout ?? requestTimeout);
    if (response.statusCode != 200) {
      throw Exception(
        jsonDecode(utf8.decode(response.bodyBytes))['error']['message'],
      );
    }
    return response;
  }

  Future<void> _finishTurn(
    String? id,
    GenerationStatus status, {
    String? answer,
    String? reason,
    List<Map<String, dynamic>>? citations,
    List<Map<String, dynamic>>? segments,
    String? speechText,
    AnswerStatus? answerStatus,
    String? historyProof,
    Object? recallReceipt,
  }) async {
    if (id == null) return;
    final question = messages
        .where(
          (message) => message['role'] == 'user' && message['turn_id'] == id,
        )
        .lastOrNull;
    if (question == null || question['pending'] != 'true') return;
    final previous = question['generation_status'];
    if (previous != null && previous != GenerationStatus.pending.name) return;

    question['generation_status'] = status.name;
    if (reason != null) question['generation_error'] = reason;
    if (status == GenerationStatus.completed) {
      question.remove('pending');
      messages.add({
        'role': 'assistant',
        'content': answer!,
        'turn_id': id,
        if (answerStatus != null) 'answer_status': answerStatus.wireValue,
      });
      if (recallReceipt is String) {
        final acceptedEpoch = epoch;
        changed();
        confirmDisplayedRecall(
          recallReceipt,
          isVisible: () => acceptedEpoch == epoch,
        );
      }
    }
    await journal?.finish(
      id,
      status,
      answer: answer,
      reason: reason,
      citations: citations,
      segments: segments,
      speechText: speechText,
      answerStatus: answerStatus,
      historyProof: historyProof,
    );
  }

  void confirmDisplayedRecall(
    Object? receipt, {
    required bool Function() isVisible,
  }) {
    if (receipt is! String || receipt.isEmpty) return;
    unawaited(_confirmRecallAfterFrame(receipt, isVisible));
  }

  Future<void> _confirmRecallAfterFrame(
    String receipt,
    bool Function() isVisible,
  ) async {
    await SchedulerBinding.instance.endOfFrame;
    if (_closed ||
        !foreground ||
        inLibrary ||
        !isVisible() ||
        !_confirmedRecalls.add(receipt)) {
      return;
    }
    try {
      final response = await client
          .post(Uri.parse(
            '$api/api/v1/memory/recalls/${Uri.encodeComponent(receipt)}/confirm',
          ))
          .timeout(const Duration(seconds: 5));
      if (response.statusCode != 204) _confirmedRecalls.remove(receipt);
      if (_confirmedRecalls.length > 128) {
        _confirmedRecalls.remove(_confirmedRecalls.first);
      }
    } catch (_) {
      _confirmedRecalls.remove(receipt);
    }
  }

  Future<ConversationIntent?> requestIntent(
    String text, {
    String? learningPhase,
    bool pendingChoice = false,
  }) async {
    final learning = learningVoiceContext?.call();
    final scope = learning?['scope'] ?? journal?.scope;
    final paused = learning == null ? pausedLearningRecord?.call() : null;
    final response = await client
        .post(
          Uri.parse('$api/api/v1/chat/intent'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'user_text': text.trim(),
            if (scope != null) 'scope': scope,
            if (learning != null)
              'learning': {
                'record_id': learning['record_id'],
                'revision': learning['revision'],
              },
            if (learningPhase != null) 'learning_phase': learningPhase,
            if (pendingChoice) 'pending_choice': true,
            if (paused != null) 'paused_record_id': paused,
          }),
        )
        .timeout(const Duration(milliseconds: 1500));
    if (response.statusCode == 404 || response.statusCode == 405) return null;
    if (response.statusCode != 200) throw StateError('暂时无法判断这句话');
    return ConversationIntent.fromWire(
      jsonDecode(utf8.decode(response.bodyBytes)),
    );
  }

  Future<bool> _checkScope(int current) async {
    final scope = journal?.scope;
    if (scope == null) return true;
    final scopeEpoch = journal!.scopeEpoch;
    try {
      final response = await _post('knowledge/scopes/validate', scope);
      final value = jsonDecode(utf8.decode(response.bodyBytes));
      if (value is! Map || value['valid'] != true) throw Exception('资料状态暂不可确认');
      return !_closed && current == epoch && journal!.scopeEpoch == scopeEpoch;
    } catch (e) {
      if (!_closed && current == epoch) {
        error = '资料范围不可用，请重选或稍后重试：$e';
        status = '资料状态需要确认';
        changed();
      }
      return false;
    }
  }

  Future<void> sendText(
    String text, {
    VoidCallback? onAccepted,
    VoidCallback? onCompleted,
    String? sourceMode,
    String? replyText,
  }) async {
    if (!writable || inLibrary || busy || text.trim().isEmpty) return;
    if (text.trim().length > 4000) {
      error = '问题最多4000字';
      changed();
      return;
    }
    final current = ++epoch;
    final autoSpeak = textAutoSpeak && audioAvailable;
    busy = true;
    final scoped = sourceMode != 'general_only' && journal?.scope != null;
    if (scoped) status = '正在确认资料范围';
    error = '';
    changed();
    if (scoped && !await _checkScope(current)) {
      if (current == epoch && !_closed) {
        busy = false;
        changed();
      }
      return;
    }
    await closeVoice();
    if (_closed || current != epoch) return;
    onAccepted?.call();
    busy = true;
    status = scoped ? '正在检索资料并生成回答' : '正在思考';
    error = '';
    changed();
    final temporarilyUnscoped =
        sourceMode == 'general_only' &&
        (journal?.scope != null || learningVoiceContext?.call() != null);
    final past = temporarilyUnscoped ? const <Map<String, String>>[] : history;
    final harnessHistory = scoped ? scopedHarnessHistory() : const [];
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
    final activity = _observeTurn(requestTurn)
      ..start(TurnActivityStage.response);
    changed();
    try {
      await journal?.begin(requestTurn, text.trim(), TurnSource.text);
      if (journal?.conflicted == true) {
        activity.finish(TurnActivityStage.response, TurnActivityState.failed);
        writable = false;
        busy = false;
        _httpTurn = null;
        error = journal!.error;
        status = '会话已不可写，请重新打开或新建';
        return;
      }
      if (current != epoch || _closed) return;
      final response = await _post('chat/respond', {
        'conversation_id': conversation,
        'turn_id': requestTurn,
        'user_text': replyText ?? text.trim(),
        'history': past,
        if (scoped) 'scope': journal!.scope,
        if (scoped) 'retrieval_mode': retrievalMode,
        if (scoped) 'retrieval_mode_explicit': _retrievalModeExplicit,
        if (scoped && sourceMode == 'material_only') 'source_mode': sourceMode,
        if (harnessHistory.isNotEmpty) 'harness_history': harnessHistory,
      }, timeout: scoped ? const Duration(seconds: 180) : null);
      if (current != epoch || _closed) return;
      final result = jsonDecode(utf8.decode(response.bodyBytes));
      final answer = result['assistant_text'] as String;
      if (scoped &&
          (result['citations'] is! List || result['speech_text'] is! String)) {
        throw Exception('请更新本机服务以支持资料问答');
      }
      final citations = result['citations'] is List
          ? List<Map<String, dynamic>>.from(result['citations'])
          : <Map<String, dynamic>>[];
      activity.finish(TurnActivityStage.response, TurnActivityState.completed);
      _httpTurn = null;
      await _finishTurn(
        requestTurn,
        GenerationStatus.completed,
        answer: answer,
        citations: citations,
        segments: result['segments'] is List
            ? List<Map<String, dynamic>>.from(result['segments'])
            : null,
        speechText: result['speech_text'] as String?,
        answerStatus: scoped
            ? AnswerStatus.fromWire(result['answer_status'])
            : null,
        historyProof:
            scoped &&
                (replyText == null || replyText == text.trim()) &&
                result['history_proof'] is String
            ? result['history_proof'] as String
            : null,
        recallReceipt: result['recall_receipt'],
      );
      if (current != epoch || _closed) return;
      onAuthoredReply?.call();
      onCompleted?.call();
      status = '安静待机';
      if (autoSpeak) {
        await _render(
          result['speech_text'] as String? ?? answer,
          requestTurn,
          current,
          activity: activity,
        );
      }
    } catch (e) {
      if (current == epoch) {
        activity.finishActive(
          TurnActivityStage.response,
          TurnActivityState.failed,
        );
        await _finishTurn(requestTurn, GenerationStatus.failed, reason: '$e');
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

  void prepareLearningPlayback() => activateLearningAudio();

  Future<void> readAnswer(
    String text, {
    bool allowMobilePlayback = false,
    String? turnId,
  }) => _readAnswer(
    text,
    useLearningPlayback: allowMobilePlayback,
    turnId: turnId,
  );

  Future<void> readSavedFeedbackInLibrary(String text) async {
    if (!inLibrary) return;
    prepareLearningPlayback();
    await _readAnswer(text, useLearningPlayback: true, libraryFeedback: true);
  }

  Future<void> _readAnswer(
    String text, {
    required bool useLearningPlayback,
    bool libraryFeedback = false,
    String? turnId,
  }) async {
    if (inLibrary != libraryFeedback ||
        libraryCleanupPending ||
        audioBlocked ||
        busy ||
        !(audioAvailable || useLearningPlayback) ||
        !foreground ||
        text.trim().isEmpty)
      return;
    final current = ++epoch;
    if (useLearningPlayback) _learningPlaybackEpoch = current;
    if (libraryFeedback) _libraryFeedbackEpoch = current;
    busy = true;
    await closeVoice();
    if (_closed || current != epoch) return;
    final latestTurnId = journal == null
        ? messages
              .where((message) => message['role'] == 'user')
              .map((message) => message['turn_id'])
              .lastOrNull
        : journal!.records
              .where((record) => record.scopeEpoch == journal!.scopeEpoch)
              .lastOrNull
              ?.id;
    final activity = turnId != null && turnId == latestTurnId
        ? (_observeTurn(turnId)..resetAudio())
        : null;
    final characters = text.trim().runes.toList();
    _remainingReadSegments.clear();
    var start = 0;
    var punctuation = 0;
    for (var index = 0; index < characters.length; index++) {
      if ('。！？!?.'.runes.contains(characters[index])) punctuation++;
      if (index - start + 1 == 3800 || punctuation == 50) {
        final part = String.fromCharCodes(characters.sublist(start, index + 1));
        if (part.trim().isNotEmpty) _remainingReadSegments.add(part);
        start = index + 1;
        punctuation = 0;
      }
    }
    if (start < characters.length) {
      final part = String.fromCharCodes(characters.sublist(start));
      if (part.trim().isNotEmpty) _remainingReadSegments.add(part);
    }
    await _render(
      _remainingReadSegments.removeAt(0),
      _uuid.v4(),
      current,
      activity: activity,
    );
  }

  bool _speechIsSilenced(int current) =>
      libraryCleanupPending ||
      _silencedEpoch == current ||
      inLibrary != (_libraryFeedbackEpoch == current);

  Future<void> _render(
    String text,
    String requestTurn,
    int current, {
    TurnActivity? activity,
  }) async {
    final learningPlayback = _learningPlaybackEpoch == current;
    if (!(audioAvailable || learningPlayback) ||
        !foreground ||
        current != epoch ||
        _closed)
      return;
    if (_speechIsSilenced(current)) {
      busy = false;
      status = '安静待机';
      changed();
      return;
    }
    busy = true;
    status = '正在合成语音';
    error = '';
    final identity = {
      'conversation_id': conversation,
      'turn_id': requestTurn,
      'synthesis_id': _uuid.v4(),
    };
    _synthesis = identity;
    _synthesisActivity = activity;
    activity?.start(TurnActivityStage.synthesis);
    changed();
    try {
      final response = await _post('speech/render', {
        ...identity,
        'text': text.trim(),
      });
      if (current != epoch || _closed) return;
      if (_speechIsSilenced(current)) return;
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
      activity?.finish(
        TurnActivityStage.synthesis,
        TurnActivityState.completed,
      );
      _synthesis = null;
      _synthesisActivity = null;
      await _play(
        bytes,
        learningPlayback: learningPlayback,
        activity: activity,
      );
    } catch (e) {
      if (current != epoch || _closed) return;
      // A timed-out Future does not abort the server's synthesis request.
      if (identical(_synthesis, identity)) {
        activity?.finishActive(
          TurnActivityStage.synthesis,
          TurnActivityState.failed,
        );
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
        _synthesisActivity?.finishActive(
          TurnActivityStage.synthesis,
          TurnActivityState.cancelled,
        );
        _synthesis = null;
        _synthesisActivity = null;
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

  Future<void> toggleVoice() {
    late Future<void> operation;
    operation = _toggleVoice().whenComplete(
      () => _voiceStarting.remove(operation),
    );
    _voiceStarting.add(operation);
    return operation;
  }

  bool get dictatingAssessment => _dictation != null;

  Future<void> dictateAssessment({
    required Map<String, dynamic> scope,
    required Map<String, dynamic> binding,
    required ValueChanged<String> onTranscript,
  }) async {
    if (busy || voiceOn || _dictation != null) return;
    final dictation = _AssessmentDictation(scope, binding, onTranscript);
    _dictation = dictation;
    try {
      await toggleVoice();
    } finally {
      if (!voiceOn && identical(dictation, _dictation)) {
        _dictation = null;
        changed();
      }
    }
  }

  Future<void> cancelAssessmentDictation() async {
    if (_dictation != null) await stop();
  }

  Future<void> _toggleVoice() async {
    if (voiceOn) {
      await closeVoice();
      return;
    }
    if (!writable ||
        inLibrary ||
        libraryCleanupPending ||
        audioBlocked ||
        busy ||
        !foreground ||
        !audioAvailable)
      return;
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
      if (!await _checkScope(current)) {
        if (isCurrent()) {
          busy = false;
          changed();
        }
        return;
      }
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
          'capabilities': [
            'sentence_cues',
            'document_qa',
            'guided_learning',
            'assessment_dictation',
            'intent_routing',
          ],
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
    final dictation = _dictation;
    final learning = dictation == null ? learningVoiceContext?.call() : null;
    final learningScope = learning?['scope'];
    final scope =
        dictation?.scope ??
        (learningScope is Map<String, dynamic>
            ? learningScope
            : journal?.scope);
    if (scope != null && !_supportsDocumentQa) {
      await fail('请更新本机服务以支持资料语音问答');
      return;
    }
    if (dictation != null && !_supportsAssessmentDictation) {
      await fail('请更新本机服务以支持题卡转写，可继续文字作答');
      return;
    }
    if (learning != null && !_supportsGuidedLearning) {
      await fail('请更新本机服务以支持教学语音');
      return;
    }
    _learningVoiceTurn = learning != null;
    _learningVoiceUtterance = null;
    _voiceIntentResult = null;
    _waitingIntentCompletion = false;
    turn = _uuid.v4();
    _libraryTurn = null;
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
    final harnessHistory = switch (learning?['harness_history']) {
      final List history => history,
      _ when scope != null && learning == null && dictation == null =>
        scopedHarnessHistory(),
      _ => const [],
    };
    final learningPhase = _supportsIntentRouting
        ? learningIntentPhase?.call()
        : null;
    final paused =
        _supportsIntentRouting && learning == null && dictation == null
        ? pausedLearningRecord?.call()
        : null;
    command('voice.start', {
      if (dictation == null) 'history': history,
      if (scope != null) 'scope': scope,
      if (scope != null && dictation == null) 'retrieval_mode': retrievalMode,
      if (scope != null && dictation == null)
        'retrieval_mode_explicit': _retrievalModeExplicit,
      if (harnessHistory.isNotEmpty) 'harness_history': harnessHistory,
      if (learning != null)
        'learning': {
          'record_id': learning['record_id'],
          'revision': learning['revision'],
        },
      if (learningPhase != null) 'learning_phase': learningPhase,
      if (_supportsIntentRouting && hasPendingIntentChoice?.call() == true)
        'pending_choice': true,
      if (paused != null) 'paused_record_id': paused,
      if (dictation != null) 'dictation': dictation.binding,
    });
  }

  Future<void> _capture() => _captureStarting ??= _captureImpl().whenComplete(
    () => _captureStarting = null,
  );

  Future<void> _captureImpl() async {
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
      if (_discardTurnAudio || _turnAudioStarted || _dictation != null) return;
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
      _supportsDocumentQa = (payload['capabilities'] as List).contains(
        'document_qa',
      );
      _supportsGuidedLearning = (payload['capabilities'] as List).contains(
        'guided_learning',
      );
      _supportsAssessmentDictation = (payload['capabilities'] as List).contains(
        'assessment_dictation',
      );
      _supportsIntentRouting = (payload['capabilities'] as List).contains(
        'intent_routing',
      );
      if (journal?.scope != null && !_supportsDocumentQa) {
        await fail('请更新本机服务以支持资料语音问答');
        return;
      }
      session = data['session_id'];
      await _startTurn();
      return;
    }
    if (data['turn_id'] != turn) return;
    if (_discardTurnAudio &&
        event != 'turn.completed' &&
        event != 'turn.error' &&
        !(_libraryTurn != null &&
            _libraryTurn == turn &&
            (event == 'asr.final' || event == 'llm.done')))
      return;
    switch (event) {
      case 'intent.result':
        if (!_supportsIntentRouting ||
            _dictation != null ||
            _waitingIntentCompletion) {
          break;
        }
        _waitingIntentCompletion = true;
        try {
          final decision = ConversationIntent.fromWire(payload);
          if (payload['text'] case final String text
              when text.trim().isNotEmpty) {
            _voiceIntentResult = (text, decision);
          }
        } on FormatException {
          // Wait for the server's terminal event before enabling a retry.
        }
        break;
      case 'learning.requested':
        _activityFor(turn)?.finishActive(
          TurnActivityStage.recognition,
          TurnActivityState.completed,
        );
        if (!_learningVoiceTurn) onLearningRequested?.call();
        break;
      case 'learning.exit_requested':
        _activityFor(turn)?.finishActive(
          TurnActivityStage.recognition,
          TurnActivityState.completed,
        );
        if (_learningVoiceTurn) onLearningExitRequested?.call();
        break;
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
        if (_dictation == null && turn != null) {
          _observeTurn(turn!).start(TurnActivityStage.recognition);
        }
        break;
      case 'capture.pause':
        await _stopCapture();
        break;
      case 'asr.final':
        if ((payload['text'] as String).trim().isEmpty) break;
        if (_dictation case final dictation?) {
          dictation.transcript = payload['text'];
          break;
        }
        final activity = _observeTurn(turn!);
        activity.finish(
          TurnActivityStage.recognition,
          TurnActivityState.completed,
        );
        activity.start(TurnActivityStage.response);
        if (journal?.scope != null) status = '正在检索资料并生成回答';
        if (_learningVoiceTurn) {
          _learningVoiceUtterance = payload['text'];
        } else {
          _recordVoiceQuestion(turn!, payload['text']);
        }
        break;
      case 'llm.done':
        if (_dictation != null) {
          await fail('题卡转写返回了无效答复，可重试录音或改用文字');
          return;
        }
        final generalOnly = payload['source_mode'] == 'general_only';
        if (_learningVoiceTurn && generalOnly) {
          if (_learningVoiceUtterance case final String text) {
            _recordVoiceQuestion(turn!, text);
          }
          onLearningVoiceMessage?.call({'text': payload['text']});
        } else if (_learningVoiceTurn) {
          if (payload['learning_record'] is! Map) {
            await fail('本机服务未返回教学进度');
            return;
          }
          onLearningVoiceRecord?.call(
            Map<String, dynamic>.from(payload['learning_record'] as Map),
          );
          onLearningVoiceMessage?.call(
            Map<String, dynamic>.from(payload as Map),
          );
        }
        final scoped = journal?.scope != null && !generalOnly;
        if (scoped && payload['citations'] is! List) {
          await fail('本机服务未返回资料出处');
          return;
        }
        _activityFor(turn)
            ?.finish(TurnActivityStage.response, TurnActivityState.completed);
        if (!_learningVoiceTurn || generalOnly) {
          unawaited(
            _finishTurn(
              turn,
              GenerationStatus.completed,
              answer: payload['text'],
              citations: payload['citations'] is List
                  ? List<Map<String, dynamic>>.from(payload['citations'])
                  : null,
              segments: payload['segments'] is List
                  ? List<Map<String, dynamic>>.from(payload['segments'])
                  : null,
              speechText: payload['speech_text'] as String?,
              answerStatus: scoped
                  ? AnswerStatus.fromWire(payload['answer_status'])
                  : null,
              historyProof: scoped && payload['history_proof'] is String
                  ? payload['history_proof'] as String
                  : null,
              recallReceipt: payload['recall_receipt'],
            ),
          );
        }
        onAuthoredReply?.call();
        _stopLibraryPlayback();
        break;
      case 'tts.segment_start':
        if (_dictation != null) break;
        if (_incomingCues != null || _turnAudioStarted) break;
        expectedBytes = payload['bytes'];
        audioSeq = 0;
        _incomingSpeechText = payload['text'];
        _incomingCues = payload['cues'];
        if (expectedBytes <= 0 || expectedBytes > 16 * 1024 * 1024) {
          await fail('语音文件超过限制');
        } else {
          _activityFor(
            turn,
          )?.finish(TurnActivityStage.synthesis, TurnActivityState.completed);
        }
        break;
      case 'tts.done':
        if (_dictation != null) break;
        if (_turnAudioStarted) break;
        if (outputAudio.length != expectedBytes) {
          await fail('音频不完整');
          break;
        }
        try {
          final bytes = outputAudio.takeBytes();
          _prepareAudio(bytes, _incomingCues, _incomingSpeechText);
          _turnAudioStarted = true;
          await _play(bytes, activity: _activityFor(turn));
        } catch (e) {
          await fail('语音播放失败：$e');
        }
        break;
      case 'turn.completed':
        if (_waitingIntentCompletion) {
          _waitingIntentCompletion = false;
          final result = _voiceIntentResult;
          _voiceIntentResult = null;
          if (!_discardTurnAudio) {
            _activityFor(turn)?.finishActive(
              TurnActivityStage.recognition,
              result == null
                  ? TurnActivityState.failed
                  : TurnActivityState.completed,
            );
            voiceOn = false;
            _waitingCompletion = false;
            _awaitCapture = false;
            _libraryTurn = null;
            turn = null;
            busy = false;
            gated = true;
            status = result == null ? '可重试或改用文字' : '安静待机';
            if (result == null) error = '无法识别本轮指令，可重试或使用按钮';
            final current = epoch;
            await _stopCapture();
            if (result != null && !_closed && epoch == current) {
              onIntentResult?.call(result.$1, result.$2);
            }
            break;
          }
        }
        if (_dictation case final dictation?) {
          final current = epoch;
          _dictation = null;
          voiceOn = false;
          turn = null;
          _awaitCapture = false;
          await _stopCapture();
          if (current == epoch && !_closed) {
            busy = false;
            status = '安静待机';
            if (dictation.transcript case final String transcript) {
              dictation.onTranscript(transcript);
            }
          }
          break;
        }
        _settleAnswer(turn, TurnActivityState.interrupted);
        if (_waitingCompletion || !gated || _libraryTurn != null) {
          _waitingCompletion = false;
          _awaitCapture = false;
          turn = null;
          _libraryTurn = null;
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

  void _recordVoiceQuestion(String id, String text) {
    if (messages.any((m) => m['role'] == 'user' && m['turn_id'] == id)) return;
    messages.add({
      'role': 'user',
      'content': text,
      'pending': 'true',
      'source': 'voice',
      'turn_id': id,
    });
    // The journal serializes writes without holding the WS queue.
    unawaited(journal?.begin(id, text, TurnSource.voice));
  }

  Future<void> _play(
    Uint8List bytes, {
    bool learningPlayback = false,
    TurnActivity? activity,
  }) async {
    final current = epoch;
    _parseWav(bytes);
    wav = bytes;
    final playback = _Playback(
      (learningPlayback ? activatedSpeechPlayback() : null) ??
          SpeechPlayback.fromPlayer(createPlayer()),
      activity,
    );
    _playback = playback;
    bool ownsPlayback() => !_closed && identical(_playback, playback);
    playback.subscriptions.addAll([
      playback.player.completed.listen((_) {
        if (ownsPlayback()) unawaited(_playbackEnded());
      }),
      playback.player.interrupted.listen((_) {
        if (ownsPlayback() && playing) {
          unawaited(interrupt(background: false));
        }
      }),
      playback.player.positions.listen((position) {
        if (!ownsPlayback()) return;
        mouth = playing ? _amplitude(position.inMilliseconds) : 0;
        subtitle = playing ? _subtitleAt(position.inMicroseconds / 1000) : '';
        changed();
      }),
      playback.player.events.listen(
        (_) {},
        onError: (Object e) {
          if (ownsPlayback()) unawaited(fail('播放中断，请重试朗读：$e'));
        },
      ),
    ]);
    // Each startup owns its player. A timed-out/cancelled Future can finish
    // later, but its final cleanup never touches the replacement player.
    final starting = playback.player.play(bytes);
    playback.starting = starting;
    unawaited(
      starting.then<void>(
        (_) async {
          playback.startFinished = true;
          if (!ownsPlayback() && await playback.dispose())
            _retiringPlaybacks.remove(playback);
        },
        onError: (Object _, StackTrace __) {
          playback.startFinished = true;
        },
      ),
    );
    try {
      await starting.timeout(
        const Duration(seconds: 15),
        onTimeout: () => throw Exception('播放未能启动，请点击朗读重试或检查浏览器音频权限'),
      );
      if (!ownsPlayback() || current != epoch) return;
      activity?.start(TurnActivityStage.playback);
      playing = true;
      subtitle = _subtitleAt(0);
      status = '正在回答';
      changed();
    } catch (_) {
      if (ownsPlayback()) {
        activity?.finish(TurnActivityStage.playback, TurnActivityState.failed);
        await _stopPlayback();
      }
      if (current == epoch && !_closed) rethrow;
    }
  }

  Future<void> _stopPlayback({
    TurnActivityState state = TurnActivityState.cancelled,
  }) async {
    final playback = _playback;
    _playback = null;
    _cues = [];
    wav = null;
    if (playback != null) {
      if (state == TurnActivityState.completed ||
          state == TurnActivityState.failed) {
        playback.activity?.finish(TurnActivityStage.playback, state);
      } else {
        playback.activity?.finishActive(TurnActivityStage.playback, state);
      }
      _retiringPlaybacks.add(playback);
      if (await playback.dispose() && playback.startFinished)
        _retiringPlaybacks.remove(playback);
    }
  }

  Future<void> _playbackEnded() async {
    if (_closed) return;
    final current = epoch;
    final activity = _playback?.activity;
    playing = false;
    mouth = 0;
    subtitle = '';
    await _stopPlayback(state: TurnActivityState.completed);
    if (_closed || current != epoch) return;
    if (_remainingReadSegments.isNotEmpty) {
      await _render(
        _remainingReadSegments.removeAt(0),
        _uuid.v4(),
        current,
        activity: activity,
      );
      return;
    }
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
    if (_dictation != null) {
      await cancelAssessmentDictation();
      return;
    }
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
    if (capturing && (_libraryTurn == null || _libraryTurn != turn)) {
      turn = null;
      _awaitCapture = false;
      busy = false;
      status = '安静待机';
    }
    changed();
  }

  /// Browsing documents stops audio but preserves the accepted answer in this runtime.
  Future<void> enterLibrary() async {
    if (_dictation != null) await cancelAssessmentDictation();
    _remainingReadSegments.clear();
    inLibrary = true;
    _silencedEpoch = epoch;
    // voice.stop discards a capture, but the server may already have accepted
    // it before the client sees turn.input_committed. Keep its ID until the
    // server confirms completion or returns the answer.
    _libraryTurn = turn;
    _discardTurnAudio = true;
    try {
      await closeVoice().timeout(const Duration(seconds: 6));
      playing = false;
      mouth = 0;
      subtitle = '';
      await _stopPlayback().timeout(const Duration(seconds: 6));
      await Future.wait(_voiceStarting.toList())
          .timeout(const Duration(seconds: 6));
      await _captureStarting?.timeout(const Duration(seconds: 6));
      for (final playback in _retiringPlaybacks.toList()) {
        try {
          await playback.starting?.timeout(const Duration(seconds: 6));
        } on TimeoutException {
          rethrow;
        } catch (_) {
          /* A failed start still requires cleanup. */
        }
        if (!await playback.dispose().timeout(const Duration(seconds: 6))) {
          throw StateError('播放器尚未释放');
        }
        _retiringPlaybacks.remove(playback);
      }
      final synthesis = _synthesis;
      if (synthesis != null) {
        await (_speechCancellation ??= _cancelSpeech(
          synthesis,
        )).timeout(const Duration(seconds: 6));
        if (_synthesis != null) throw StateError('语音合成取消未确认');
      }
      if (_libraryTurn != null &&
          messages.any(
            (m) => m['role'] == 'assistant' && m['turn_id'] == _libraryTurn,
          )) {
        _stopLibraryPlayback();
      }
      libraryCleanupPending = false;
      if (error.startsWith('资料页停止音频未确认')) error = '';
      if (_httpTurn == null && turn == null && _synthesis == null) {
        busy = false;
        status = '安静待机';
      }
    } catch (e) {
      libraryCleanupPending = true;
      error = '资料页停止音频未确认，请重试停止：$e';
    }
    changed();
  }

  void _stopLibraryPlayback() {
    if (_libraryTurn == null || _libraryTurn != turn || _waitingCompletion)
      return;
    _waitingCompletion = true;
    command('playback.stopped');
  }

  void leaveLibrary() {
    if (_libraryFeedbackEpoch == epoch && busy) unawaited(stop());
    inLibrary = false;
    changed();
  }

  Future<void> stop() async {
    if (_dictation != null) {
      _dictation = null;
      voiceOn = false;
    }
    _remainingReadSegments.clear();
    _settleAnswer(_httpTurn ?? turn, TurnActivityState.cancelled);
    epoch++;
    unawaited(
      _finishTurn(_httpTurn ?? turn, GenerationStatus.cancelled, reason: '已取消'),
    );
    _libraryTurn = null;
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
    _settleAnswer(_httpTurn ?? turn, TurnActivityState.interrupted);
    _playback?.activity?.finishActive(
      TurnActivityStage.playback,
      TurnActivityState.interrupted,
    );
    unawaited(
      _finishTurn(
        _httpTurn ?? turn,
        GenerationStatus.interrupted,
        reason: '会话活动已中断',
      ),
    );
    voiceOn = false;
    await stop();
    if (_httpTurn == null && _synthesis == null) status = '监听已停止，请主动重新开启';
    changed();
  }

  /// Retires this immutable conversation runtime; failures retain cancellation identities.
  Future<bool> retire() async {
    writable = false;
    foreground = false;
    voiceOn = false;
    _openingVoice = null;
    epoch++;
    _discardTurnAudio = true;
    try {
      await stop().timeout(const Duration(seconds: 6));
      if (_httpTurn != null || _synthesis != null) {
        throw StateError(error.isEmpty ? '生成取消尚未确认' : error);
      }
      await Future.wait(_voiceStarting.toList())
          .timeout(const Duration(seconds: 6));
      await _captureStarting?.timeout(const Duration(seconds: 6));
      for (final playback in _retiringPlaybacks.toList()) {
        try {
          await playback.starting?.timeout(const Duration(seconds: 6));
        } on TimeoutException {
          rethrow;
        } catch (_) {
          /* A failed start still requires explicit resource cleanup. */
        }
        if (!await playback.dispose().timeout(const Duration(seconds: 6))) {
          throw StateError('旧播放器未释放，请重试清理');
        }
        _retiringPlaybacks.remove(playback);
      }
      final oldSocket = socket;
      // Detach before close so late events can never modify a retired runtime.
      socket = null;
      session = null;
      turn = null;
      await oldSocket?.sink.close().timeout(const Duration(seconds: 6));
      await journal?.retry();
      cleanupError = '';
      busy = false;
      return true;
    } catch (e) {
      cleanupError = '旧会话清理未确认：$e';
      return false;
    } finally {
      changed();
    }
  }

  Future<void> fail(String message) async {
    if (_closed) return;
    _settleAnswer(_httpTurn ?? turn, TurnActivityState.failed);
    _remainingReadSegments.clear();
    _dictation = null;
    unawaited(
      _finishTurn(_httpTurn ?? turn, GenerationStatus.failed, reason: message),
    );
    epoch++;
    error = message;
    voiceOn = false;
    _awaitCapture = false;
    _waitingCompletion = false;
    _libraryTurn = null;
    _discardTurnAudio = true;
    await _stopCapture();
    playing = false;
    mouth = 0;
    subtitle = '';
    await _stopPlayback(state: TurnActivityState.failed);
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
    final cues = <SpeechSubtitle>[];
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
      cues.add(
        SpeechSubtitle(
          text: cue['text'] as String,
          start: start,
          end: stop,
          pcm: ByteData.sublistView(bytes),
          sampleOffset: _sampleOffset,
          sampleLength: _sampleLength,
          sampleRate: _sampleRate,
          channels: _channels,
        ),
      );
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
      if (ms >= cue.start && ms < cue.end) return cue.textAt(ms);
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

class _Playback {
  _Playback(this.player, this.activity);
  final SpeechPlayback player;
  final TurnActivity? activity;
  final subscriptions = <StreamSubscription<dynamic>>[];
  Future<void>? starting;
  bool startFinished = false;
  bool _disposed = false;

  Future<void> stopLateStart() async {
    try {
      await player.stop();
    } catch (_) {
      /* Already disposed by cancellation. */
    }
  }

  Future<bool> dispose() async {
    if (_disposed) return true;
    try {
      for (final subscription in subscriptions) {
        await subscription.cancel();
      }
      subscriptions.clear();
      await player.stop();
      if (!startFinished) return false;
      await player.dispose();
      _disposed = true;
      return true;
    } catch (_) {
      return false;
    }
  }
}
