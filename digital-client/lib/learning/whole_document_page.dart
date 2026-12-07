import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import '../conversations/models.dart';
import '../conversations/repository.dart';
import '../demo_controller.dart';
import '../library/controller.dart';
import '../library/source_answer.dart';
import '../reading_text.dart';
import 'api.dart';
import 'feedback_speech.dart';

const _questionTypes = ['概念', '业务运用', '取舍权衡', '成本风险'];
const _ratings = ['答对', '部分答对', '答错'];
const _masteryMarks = ['已掌握', '部分掌握', '未掌握'];

class WholeDocumentLearningPane extends StatefulWidget {
  const WholeDocumentLearningPane({
    super.key,
    required this.library,
    required this.demo,
    required this.recordId,
    required this.writable,
    this.startRequested = false,
    this.onStartConsumed,
    this.inlineSubtitle = false,
    this.onSourcesChanged,
    this.onRecordChanged,
    this.onOpenProgress,
    this.stageMode = false,
    this.denseDesktopStage = false,
    this.onStateChanged,
    this.onTranscriptChanged,
  });

  final LibraryController library;
  final DemoController demo;
  final String recordId;
  final bool writable, startRequested, inlineSubtitle;
  final VoidCallback? onStartConsumed;
  final ValueChanged<List<Map<String, dynamic>>>? onSourcesChanged;
  final ValueChanged<Map<String, dynamic>?>? onRecordChanged;
  final VoidCallback? onOpenProgress;
  final bool stageMode, denseDesktopStage;
  final VoidCallback? onStateChanged;
  final ValueChanged<List<Map<String, String>>>? onTranscriptChanged;

  @override
  WholeDocumentLearningPaneState createState() =>
      WholeDocumentLearningPaneState();
}

class WholeDocumentLearningPaneState extends State<WholeDocumentLearningPane> {
  final answer = TextEditingController();
  final answerFieldKey = GlobalKey();
  final followUp = TextEditingController();
  final openingScroll = ScrollController();
  Map<String, dynamic>? record, reply;
  Map<String, dynamic> pastAssessments = {};
  String? error, activeOperation, activeAction, failedAction;
  bool busy = false;
  bool askingDuringQuestion = false;
  int epoch = 0;
  int? speechEpoch;
  String? speechContent, pendingNarration;
  String? displayedOpeningId;
  List<String> openingLines = const [];
  bool confirmingOpening = false;
  String? mastery, masteryError;
  bool loadingMastery = false, savingMastery = false;
  int requestedHistory = 0;
  final spokenFeedback = <String>{};
  Timer? refreshTimer;
  String? reportedSources;
  String? reportedRecord;
  String? reportedTranscript;
  Object? transcriptSnapshot;
  (bool, bool)? reportedComposer;

  LearningApi get api => LearningApi(widget.library);
  String get path => 'records/${widget.recordId}';
  Map<String, dynamic> get data => learningMap(record?['state']);
  Map<String, dynamic> get assessment => learningMap(data['assessment']);
  Map<String, dynamic> get question =>
      learningMap(assessment['current_question']);
  String get phase => data['phase'] as String? ?? 'summary';
  bool get available => record?['source_available'] != false;
  bool get canAct => widget.writable && !busy && available;
  bool get acceptsComposerText => record != null && canAct;
  bool get answering => phase == 'question' && !askingDuringQuestion;
  bool get openingAssessment =>
      activeAction == 'document-assessment' || activeAction == 'cancel';
  bool get _denseStage => widget.stageMode && widget.denseDesktopStage;
  bool get openingPending => record?['opening_pending'] == true;
  String? get displayedReplyText {
    if (record == null ||
        (!widget.stageMode && (phase != 'study' || openingAssessment))) {
      return null;
    }
    final spoken = reply?['text'];
    final text = reply?['assistant_text'] ?? (widget.stageMode ? spoken : null);
    return text is String && text.isNotEmpty ? text : null;
  }

  WholeDocumentOpeningStorage? get openingStorage {
    final repository = widget.demo.journal?.repository;
    return repository is WholeDocumentOpeningStorage
        ? repository as WholeDocumentOpeningStorage
        : null;
  }

  TextStyle? get _readingStyle =>
      _denseStage ? const TextStyle(fontSize: 14, height: 1.4) : null;

  void reportRecord() {
    if (widget.onRecordChanged == null) return;
    final snapshot = record;
    final fingerprint = jsonEncode([
      snapshot?['id'],
      snapshot?['revision'],
      snapshot?['source_available'],
      snapshot?['updated_at'],
    ]);
    if (reportedRecord == fingerprint) return;
    reportedRecord = fingerprint;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && reportedRecord == fingerprint) {
        widget.onRecordChanged?.call(snapshot);
      }
    });
  }

  void reportVisibleSources() {
    if (widget.onSourcesChanged == null) return;
    final sources = !available || openingAssessment
        ? const <Map<String, dynamic>>[]
        : learningItems(switch (phase) {
            _ when reply?['assistant_text'] is String => reply?['citations'],
            'feedback' => learningMap(assessment['feedback'])['sources'],
            'results' => learningMap(data['review'])['sources'],
            _ => null,
          });
    final fingerprint = jsonEncode(sources);
    if (reportedSources == fingerprint) return;
    reportedSources = fingerprint;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && reportedSources == fingerprint) {
        widget.onSourcesChanged?.call(sources);
      }
    });
  }

  void reportComposer() {
    if (widget.onStateChanged == null) return;
    final current = (acceptsComposerText, answering);
    if (current == reportedComposer) return;
    reportedComposer = current;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && reportedComposer == current) widget.onStateChanged?.call();
    });
  }

  @override
  void initState() {
    super.initState();
    if (widget.stageMode) bindStageVoice(widget.demo);
    unawaited(load());
    refreshTimer = Timer.periodic(const Duration(seconds: 12), (_) {
      if (mounted && !busy && record != null) unawaited(load(quiet: true));
    });
  }

  @override
  void didUpdateWidget(WholeDocumentLearningPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.demo != widget.demo ||
        oldWidget.stageMode != widget.stageMode) {
      if (oldWidget.stageMode) unbindStageVoice(oldWidget.demo);
      if (widget.stageMode) bindStageVoice(widget.demo);
    }
    if (!widget.writable && oldWidget.writable) unawaited(cancelOperation());
    if (widget.startRequested && !oldWidget.startRequested && record != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(beginIfRequested());
      });
    }
  }

  @override
  void dispose() {
    refreshTimer?.cancel();
    if (widget.stageMode) unbindStageVoice(widget.demo);
    unawaited(cancelOperation());
    final notifySources = widget.onSourcesChanged;
    if (notifySources != null &&
        reportedSources != null &&
        reportedSources != '[]') {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => notifySources(const []),
      );
    }
    answer.dispose();
    followUp.dispose();
    openingScroll.dispose();
    super.dispose();
  }

  Future<void> cancelOperation({bool requested = false}) async {
    if (requested && activeAction != 'document-assessment') return;
    final current = ++epoch;
    final operation = activeOperation;
    activeOperation = null;
    if (requested) {
      setState(() {
        busy = true;
        activeAction = 'cancel';
      });
    } else {
      busy = false;
      activeAction = null;
    }
    await widget.demo.cancelAssessmentDictation();
    await stopPlayback();
    String? failure;
    if (operation != null) {
      try {
        await api
            .request('POST', '$path/cancel', body: {'operation_id': operation})
            .timeout(const Duration(seconds: 10));
      } catch (_) {
        failure = '未能确认停止，请重新读取学习记录。';
      }
    }
    if (!requested || !mounted || current != epoch) return;
    setState(() {
      busy = false;
      activeAction = null;
      error = failure;
    });
    await load(quiet: failure != null);
  }

  bool accept(Map<String, dynamic> next, {bool preservePlayback = false}) {
    if (next['id'] != widget.recordId) throw const FormatException('学习记录不匹配');
    if (next['revision'] case final int revision) {
      if (record?['revision'] case final int current when revision < current) {
        return false;
      }
    }
    final priorQuestion = question['id'];
    final priorPhase = phase;
    final priorRevision = record?['revision'];
    record = next;
    if (priorPhase != phase || !available) reply = null;
    if (priorQuestion != question['id']) {
      answer.clear();
      askingDuringQuestion = false;
    }
    if (!preservePlayback &&
        (priorQuestion != question['id'] ||
            priorPhase != phase ||
            !available)) {
      unawaited(stopPlayback());
    }
    if (priorQuestion != question['id'] ||
        phase != 'question' ||
        !available ||
        priorRevision != record?['revision']) {
      unawaited(widget.demo.cancelAssessmentDictation());
    }
    if (assessment['completed'] case final int completed
        when widget.onTranscriptChanged != null &&
            completed > requestedHistory) {
      requestedHistory = completed;
      unawaited(loadPastAssessments(completed));
    }
    if (widget.stageMode && priorPhase != 'results' && phase == 'results') {
      unawaited(loadMastery());
    }
    return true;
  }

  bool get speaking => speechEpoch == widget.demo.epoch && widget.demo.busy;

  void speak(String text) {
    final demo = widget.demo;
    final prior = demo.epoch;
    unawaited(demo.readAnswer(text, allowMobilePlayback: true));
    if (demo.epoch != prior && mounted) {
      setState(() {
        speechEpoch = demo.epoch;
        speechContent = text;
      });
    }
  }

  Future<void> stopPlayback() async {
    final shouldStop = speaking;
    pendingNarration = null;
    speechEpoch = null;
    speechContent = null;
    if (shouldStop) await widget.demo.stop();
  }

  void announce(String? text) {
    if (text == null || text.trim().isEmpty) return;
    widget.demo.prepareLearningPlayback();
    speak(text);
  }

  void watchNarration() {
    if (pendingNarration == null) return;
    if (speechEpoch != widget.demo.epoch || widget.demo.error.isNotEmpty) {
      pendingNarration = null;
    } else if (!widget.demo.busy) {
      final text = pendingNarration;
      pendingNarration = null;
      if (mounted && phase == 'study') announce(text);
    }
  }

  void bindStageVoice(DemoController demo) {
    demo.learningVoiceContext = voiceContext;
    demo.onLearningVoiceRecord = acceptVoiceRecord;
    demo.onLearningVoiceMessage = acceptVoiceMessage;
    demo.addListener(watchNarration);
  }

  void unbindStageVoice(DemoController demo) {
    if (demo.learningVoiceContext == voiceContext)
      demo.learningVoiceContext = null;
    if (demo.onLearningVoiceRecord == acceptVoiceRecord)
      demo.onLearningVoiceRecord = null;
    if (demo.onLearningVoiceMessage == acceptVoiceMessage)
      demo.onLearningVoiceMessage = null;
    demo.removeListener(watchNarration);
  }

  Map<String, dynamic>? voiceContext() {
    final revision = record?['revision'];
    if (revision is! int || !available) return null;
    final document = record?['document_id'];
    final version = record?['parse_version'];
    final journal = widget.demo.journal;
    final history = journal == null
        ? const []
        : harnessContext(
            journal.records,
            widget.demo.conversation,
            journal.scopeEpoch,
            studyRecordId: widget.recordId,
          );
    return {
      'record_id': widget.recordId,
      'revision': revision,
      if (document is String && version is String)
        'scope': {
          'documents': [
            {'document_id': document, 'parse_version': version},
          ],
        },
      if (history.isNotEmpty) 'harness_history': history,
    };
  }

  void acceptVoiceRecord(Map<String, dynamic> next) {
    if (!mounted || !acceptsComposerText || next['id'] != widget.recordId)
      return;
    setState(() => accept(next, preservePlayback: true));
  }

  void acceptVoiceMessage(Map<String, dynamic> message) {
    if (!mounted ||
        !acceptsComposerText ||
        widget.demo.learningVoiceContext != voiceContext)
      return;
    setState(() => reply = message);
    confirmRecall(message);
    if (message['turn_id'] case final String id) {
      if (message['user_text'] case final String text) {
        unawaited(saveExchange(id, text, message, TurnSource.voice));
      }
    }
  }

  void confirmRecall(Map<String, dynamic> message) {
    widget.demo.confirmDisplayedRecall(
      message['recall_receipt'],
      isVisible: () =>
          mounted && identical(reply, message) && displayedReplyText != null,
    );
  }

  Future<void> prepareToLeave() async {
    await cancelOperation();
    await widget.demo.closeVoice();
  }

  Future<void> startVoice({
    required ValueChanged<String> onAnswerTranscript,
  }) async {
    if (widget.demo.voiceOn) {
      await widget.demo.closeVoice();
      return;
    }
    if (!acceptsComposerText) return;
    if (answering) {
      await dictate(onAnswerTranscript);
    } else {
      await widget.demo.toggleVoice();
    }
  }

  Future<void> submitFromComposer(
    String text, {
    VoidCallback? onAccepted,
    bool followUpQuestion = false,
  }) async {
    final value = text.trim();
    if (value.isEmpty ||
        !acceptsComposerText ||
        widget.demo.dictatingAssessment)
      return;
    if (answering && !followUpQuestion) {
      if (saveAnswerDraft(value)) onAccepted?.call();
      return;
    }
    await run(
      'document-ask',
      inputs: {'text': value},
      onSavedInput: onAccepted,
    );
  }

  bool saveAnswerDraft(String text, {bool append = false}) {
    if (!acceptsComposerText ||
        !answering ||
        question['id'] is! String ||
        text.trim().isEmpty)
      return false;
    final previous = answer.text.trim();
    final value = append && previous.isNotEmpty ? '$previous\n$text' : text;
    if (value.length > 4000) return false;
    answer.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
    return true;
  }

  Future<void> startAssessment() async {
    if (phase != 'study') return;
    await run('document-assessment');
  }

  void showGeneralReply(String text) {
    if (mounted) setState(() => reply = {'assistant_text': text});
  }

  void playFeedback(
    Map<String, dynamic> outcome,
    String operation,
    Object? questionId,
  ) {
    final receipt = learningMap(outcome['assessment_receipt']);
    final item = learningMap(assessment['feedback']);
    final identity = receipt['feedback_id'];
    if (phase != 'feedback' ||
        receipt['status'] != 'saved' ||
        receipt['auto_play'] != true ||
        receipt['operation_id'] != operation ||
        receipt['question_id'] != questionId ||
        item['question_id'] != questionId ||
        identity is! String ||
        item['feedback_id'] != identity) {
      return;
    }
    final speech = savedFeedbackSpeech(item);
    if (speech != null && spokenFeedback.add(identity)) speak(speech);
  }

  Future<void> dictate([ValueChanged<String>? onTranscript]) async {
    final document = record?['document_id'];
    final version = record?['parse_version'];
    final revision = record?['revision'];
    final currentQuestion = question['id'];
    if (document is! String ||
        version is! String ||
        revision is! int ||
        currentQuestion is! String)
      return;
    final currentEpoch = epoch;
    final demo = widget.demo;
    await demo.dictateAssessment(
      scope: {
        'documents': [
          {'document_id': document, 'parse_version': version},
        ],
      },
      binding: {
        'record_id': widget.recordId,
        'revision': revision,
        'question_id': currentQuestion,
      },
      onTranscript: (text) {
        if (mounted &&
            epoch == currentEpoch &&
            widget.demo == demo &&
            phase == 'question' &&
            widget.writable &&
            available &&
            question['id'] == currentQuestion &&
            record?['revision'] == revision) {
          if (onTranscript != null) {
            if (answering) onTranscript(text);
          } else {
            answer.value = TextEditingValue(
              text: text,
              selection: TextSelection.collapsed(offset: text.length),
            );
          }
        }
      },
    );
  }

  Future<void> retryAnswer(Map<String, dynamic> pending) {
    final operation = pending['operation_id'];
    final submitted = pending['answer'];
    final questionId = pending['question_id'];
    if (operation is! String || submitted is! String || questionId is! String) {
      return run('document-retry', inputs: {'question_id': question['id']});
    }
    return run(
      'document-answer',
      operationId: operation,
      inputs: {
        'question_id': questionId,
        'text': submitted,
        'retry_pending': true,
      },
    );
  }

  Future<void> load({bool quiet = false}) async {
    if (busy) return;
    final current = epoch;
    try {
      final next = await api.request('GET', path);
      if (!mounted || current != epoch || busy) return;
      setState(() {
        accept(next);
        if (!quiet) error = null;
      });
      if (openingPending) {
        final recordId = widget.recordId;
        final id = displayedOpeningId ?? await readDisplayedOpening(recordId);
        if (!mounted || current != epoch || recordId != widget.recordId) {
          return;
        }
        if (id != null && openingPending) {
          displayedOpeningId = id;
          unawaited(confirmOpening(id));
        }
      }
      if (!quiet) await beginIfRequested();
    } catch (failure) {
      if (!mounted || current != epoch || busy) return;
      if (!quiet ||
          failure is LearningRequestException && failure.status == 404) {
        setState(() {
          error = '$failure';
          if (failure is LearningRequestException && failure.status == 404)
            record = null;
        });
      }
    }
  }

  Future<void> beginIfRequested() async {
    if (!widget.startRequested || !canAct) return;
    widget.onStartConsumed?.call();
    if (phase == 'summary') {
      await run('document-summary', preparePlan: true);
    } else if (phase == 'plan') {
      await continueOpening();
    }
  }

  Future<void> continueOpening() async {
    if (!canAct) return;
    if (!openingPending) {
      await run('document-plan');
      return;
    }
    final current = ++epoch;
    setState(() {
      busy = true;
      activeAction = 'document-opening';
      error = null;
    });
    try {
      final response = await api.request('POST', '$path/opening/resume');
      if (!mounted || current != epoch) return;
      await presentOpening(learningMap(response['opening']));
    } catch (failure) {
      if (mounted && current == epoch) error = '$failure';
    } finally {
      if (mounted && current == epoch) {
        setState(() {
          busy = false;
          activeAction = null;
        });
      }
    }
    if (mounted && current == epoch && error == null) {
      await run('document-plan', preservePlayback: widget.stageMode);
    }
  }

  Future<void> presentOpening(Map<String, dynamic> opening) async {
    final id = opening['id'];
    if (id is! String) return;
    final storage = openingStorage;
    final saved = await readDisplayedOpening(widget.recordId);
    if (!mounted) return;
    if (displayedOpeningId == id || saved == id) {
      displayedOpeningId = id;
      unawaited(confirmOpening(id));
      return;
    }
    final lines = [
      opening['daily_material'],
      opening['personalization'],
    ].whereType<String>().where((line) => line.isNotEmpty).toList();
    setState(() => openingLines = lines);
    if (openingScroll.hasClients && lines.isNotEmpty) openingScroll.jumpTo(0);
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    displayedOpeningId = id;
    try {
      await storage?.saveDisplayedOpening(widget.recordId, id);
    } catch (_) {
      // The in-memory receipt can still be delivered while the pane is open.
    }
    if (!mounted) return;
    if (widget.stageMode) {
      final summary = learningMap(data['summary'])['text'];
      announce([...lines, if (summary is String) summary].join('\n'));
    }
    unawaited(confirmOpening(id));
  }

  Future<String?> readDisplayedOpening(String recordId) async {
    try {
      return await openingStorage?.displayedOpening(recordId);
    } catch (_) {
      return null;
    }
  }

  Future<void> confirmOpening(String id) async {
    if (confirmingOpening) return;
    confirmingOpening = true;
    try {
      await api.request('POST', '$path/opening/$id/confirm');
      if (!mounted) return;
      setState(() => record?.remove('opening_pending'));
      await openingStorage?.clearDisplayedOpening(widget.recordId, id);
    } catch (_) {
      // A later refresh can retry a receipt without re-presenting the opening.
    } finally {
      confirmingOpening = false;
    }
  }

  Future<void> run(
    String action, {
    Map<String, dynamic> inputs = const {},
    bool preparePlan = false,
    bool preservePlayback = false,
    String? operationId,
    VoidCallback? onSavedInput,
  }) async {
    if (!canAct || record == null) return;
    final grading = action == 'document-answer' || action == 'document-retry';
    if (grading) widget.demo.prepareLearningPlayback();
    final current = ++epoch;
    final operation = operationId ?? const Uuid().v4();
    final journal = widget.demo.journal;
    final openingTopic = journal?.learningTopic?.trim();
    final isFollowUp = action == 'document-ask';
    final history = isFollowUp && journal != null
        ? harnessContext(
            journal.records,
            widget.demo.conversation,
            journal.scopeEpoch,
            studyRecordId: widget.recordId,
          )
        : const [];
    setState(() {
      busy = true;
      error = null;
      failedAction = null;
      activeAction = action;
    });
    try {
      await widget.demo.cancelAssessmentDictation();
      if (widget.stageMode && widget.demo.voiceOn)
        await widget.demo.closeVoice();
      if (!preservePlayback) await stopPlayback();
      if (!mounted || current != epoch) return;
      activeOperation = operation;
      final outcome = await api.request(
        'POST',
        '$path/actions',
        body: {
          'revision': record!['revision'],
          'operation_id': operation,
          'action': action,
          if (isFollowUp) 'conversation_id': widget.demo.conversation,
          if (history.isNotEmpty) 'harness_history': history,
          if (action == 'document-summary' &&
              openingTopic != null &&
              openingTopic.isNotEmpty)
            'text': openingTopic,
          ...inputs,
        },
      );
      if (!mounted || current != epoch) return;
      final message = learningMap(outcome['message']);
      var accepted = false;
      setState(() {
        accepted = accept(
          learningMap(outcome['record']),
          preservePlayback: preservePlayback,
        );
        if (accepted && isFollowUp) {
          reply = message;
          followUp.clear();
        }
      });
      if (accepted &&
          (grading || isFollowUp && message['assistant_text'] is String)) {
        onSavedInput?.call();
      }
      if (accepted && grading)
        playFeedback(outcome, operation, inputs['question_id']);
      final opening = learningMap(outcome['opening']);
      if (accepted && opening.isNotEmpty) await presentOpening(opening);
      if (!mounted || current != epoch) return;
      if (accepted && isFollowUp) {
        if (message['assistant_text'] is String) {
          widget.demo.onAuthoredReply?.call();
        }
        confirmRecall(message);
        if (widget.stageMode && widget.demo.textAutoSpeak) {
          announce(
            (message['speech_text'] ?? message['assistant_text']) as String?,
          );
        }
        await saveExchange(
          operation,
          inputs['text'] as String,
          message,
          TurnSource.text,
        );
      }
      if (accepted && widget.stageMode) {
        switch (action) {
          case 'document-summary':
            if (opening.isEmpty) {
              announce(learningMap(data['summary'])['text'] as String?);
            }
          case 'document-plan':
            final titles = learningItems(learningMap(data['plan'])['readings'])
                .map((entry) => entry['title'])
                .whereType<String>()
                .toList();
            if (titles.isNotEmpty) {
              final narration = '学习计划共 ${titles.length} 项。${titles.join('。')}。';
              if (speaking) {
                pendingNarration = narration;
              } else {
                announce(narration);
              }
            }
          case 'document-select':
            announce(question['text'] as String?);
        }
      }
    } catch (failure) {
      if (!mounted || current != epoch) return;
      error = '$failure';
      failedAction = action;
      // A failed response may already have saved an answer or the results phase.
      try {
        final refreshed = await api.request('GET', path);
        if (mounted && current == epoch && accept(refreshed) && grading) {
          final pending = learningMap(assessment['pending_answer']);
          final feedback = learningMap(assessment['feedback']);
          if (inputs['text'] is String &&
              [pending, feedback].any(
                (entry) =>
                    entry['question_id'] == inputs['question_id'] &&
                    entry['answer'] == inputs['text'],
              )) {
            onSavedInput?.call();
          }
        }
      } on LearningRequestException catch (reloadError) {
        if (mounted && current == epoch && reloadError.status == 404)
          record = null;
      } catch (_) {
        // Keep the last authoritative snapshot and the original error.
      }
    } finally {
      if (mounted && current == epoch)
        setState(() {
          busy = false;
          activeOperation = null;
          activeAction = null;
        });
    }
    if (mounted &&
        current == epoch &&
        preparePlan &&
        error == null &&
        phase == 'plan') {
      await run('document-plan', preservePlayback: widget.stageMode);
    }
  }

  Future<void> saveExchange(
    String operation,
    String input,
    Map<String, dynamic> message,
    TurnSource source,
  ) async {
    final journal = widget.demo.journal;
    final text = message['assistant_text'] ?? message['text'];
    if (journal == null || text is! String || text.isEmpty) return;
    await journal.begin(
      operation,
      input,
      source,
      studyRecordId: widget.recordId,
    );
    await journal.finish(
      operation,
      GenerationStatus.completed,
      answer: text,
      citations: learningItems(message['citations']),
      segments: learningItems(message['segments']),
      speechText: message['speech_text'] as String?,
      historyProof: message['history_proof'] as String?,
      answerStatus: AnswerStatus.fromWire(message['answer_status']),
    );
    if (mounted) setState(() {});
  }

  Future<void> loadPastAssessments(int completed) async {
    try {
      final full = await api.request('GET', path, query: {'history': 'true'});
      if (!mounted ||
          requestedHistory != completed ||
          full['id'] != widget.recordId)
        return;
      setState(
        () => pastAssessments = learningMap(
          learningMap(full['state'])['assessment'],
        ),
      );
    } catch (_) {
      if (mounted && requestedHistory == completed) requestedHistory = 0;
    }
  }

  void reportTranscript() {
    if (widget.onTranscriptChanged == null) return;
    final turns = widget.demo.journal?.records ?? const <TurnRecord>[];
    final snapshot = (record, pastAssessments, turns.length, turns.lastOrNull);
    if (transcriptSnapshot == snapshot) return;
    transcriptSnapshot = snapshot;
    final messages = <Map<String, String>>[];
    void add(String role, String text) =>
        messages.add({'role': role, 'content': text});
    if (learningMap(data['summary'])['text'] case final String text) {
      add('assistant', '**资料摘要**\n\n$text');
    }
    final items = learningItems(learningMap(data['plan'])['readings']);
    if (items.isNotEmpty) {
      add(
        'assistant',
        [
          '**学习计划**',
          for (final (index, item) in items.indexed)
            [
              '${index + 1}. **${item['title']}**',
              for (final key in ['goal', 'text'])
                if (item[key] case final String text when text.isNotEmpty) text,
              if (item['check'] case final String check when check.isNotEmpty)
                '理解检查 · $check',
            ].join('\n'),
        ].join('\n\n'),
      );
    }
    final examResults = learningMap(pastAssessments['results']);
    final currentFeedback = learningMap(assessment['feedback']);
    final feedbacks = {
      ...examResults,
      if (currentFeedback['question_id'] case final String id)
        id: currentFeedback,
    };
    final examQuestions = {
      for (final item in [
        ...learningItems(pastAssessments['questions']),
        question,
      ])
        if (item['id'] case final String id) id: item,
    };
    final events = <({int at, List<Map<String, String>> messages})>[];
    for (final turn in turns) {
      if (turn.studyRecordId != widget.recordId) continue;
      events.add((
        at: turn.createdAt,
        messages: [
          {'role': 'user', 'content': turn.userText, 'turn_id': turn.id},
          if (turn.assistantText case final String text)
            {'role': 'assistant', 'content': text, 'turn_id': turn.id},
        ],
      ));
    }
    for (final entry in examQuestions.entries) {
      final item = entry.value;
      final feedback = learningMap(feedbacks[entry.key]);
      final timestamp = feedback['graded_at'];
      final at = timestamp is String
          ? DateTime.tryParse(timestamp)?.millisecondsSinceEpoch
          : null;
      final pending = learningMap(assessment['pending_answer']);
      final answer =
          feedback['answer'] ??
          (pending['question_id'] == entry.key ? pending['answer'] : null);
      if (item['text'] case final String text) {
        events.add((
          at:
              at ??
              (feedback.isEmpty ? 1 << 52 : (item['number'] as int? ?? 0)),
          messages: [
            {
              'role': 'assistant',
              'content':
                  '**第 ${item['number']} / 5 题 · ${item['type']}**\n\n$text',
            },
            if (answer is String) {'role': 'user', 'content': answer},
            if (feedback.isNotEmpty)
              {
                'role': 'assistant',
                'content': [
                  if (feedback['rating'] case final String rating)
                    '**评阅结果 · $rating**',
                  if (feedback['reason'] case final String reason)
                    '理由 · $reason',
                  if (feedback['reference_answer'] case final String reference)
                    '参考答案 · $reference',
                  if (feedback['material_explanation'] case final String value
                      when value.trim().isNotEmpty)
                    '知识点解释 · $value',
                  if (feedback['review_advice'] case final String advice)
                    '复习建议 · $advice',
                ].join('\n\n'),
              },
          ],
        ));
      }
    }
    events.sort((a, b) => a.at.compareTo(b.at));
    messages.addAll(events.expand((event) => event.messages));
    if (learningMap(data['review'])['text'] case final String review) {
      add('assistant', '**复习建议**\n\n$review');
    }
    final fingerprint = jsonEncode(messages);
    if (reportedTranscript == fingerprint) return;
    reportedTranscript = fingerprint;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && reportedTranscript == fingerprint)
        widget.onTranscriptChanged?.call(messages);
    });
  }

  Future<void> loadMastery() async {
    final id = record?['document_id'];
    if (id is! String) return;
    loadingMastery = true;
    try {
      final result = await api.request(
        'GET',
        'progress',
        query: {'document_id': id},
      );
      if (!mounted || record?['document_id'] != id || savingMastery) return;
      final value = learningItems(result['items']).firstOrNull?['mark'];
      if (_masteryMarks.contains(value)) mastery = value as String;
    } catch (_) {
      // A saved mark can still be set while its previous value is unavailable.
    } finally {
      if (mounted) setState(() => loadingMastery = false);
    }
  }

  Future<void> markMastery(String mark) async {
    final id = record?['document_id'];
    if (id is! String || !canAct || savingMastery || loadingMastery) return;
    setState(() {
      savingMastery = true;
      masteryError = null;
    });
    try {
      await api.request(
        'PATCH',
        'progress/$id/mastery',
        body: {'mark': mark, 'record_id': widget.recordId},
      );
      if (mounted && record?['document_id'] == id) mastery = mark;
    } catch (failure) {
      if (mounted && record?['document_id'] == id) masteryError = '$failure';
    } finally {
      if (mounted) setState(() => savingMastery = false);
    }
  }

  Future<void> original() async {
    final document = record?['document_id'];
    final version = record?['parse_version'];
    if (!available || document is! String || version is! String) return;
    await showDialog<void>(
      context: context,
      builder: (_) => _OriginalDocument(widget.library, document, version),
    );
  }

  Future<void> history() async {
    await widget.demo.cancelAssessmentDictation();
    await stopPlayback();
    if (!mounted) return;
    final result = api.request('GET', path, query: {'history': 'true'});
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('学习记录'),
        content: SizedBox(
          width: 500,
          child: FutureBuilder(
            future: result,
            builder: (context, snapshot) {
              if (snapshot.hasError) return Text('${snapshot.error}');
              final state = learningMap(snapshot.data?['state']);
              if (!snapshot.hasData) return const LinearProgressIndicator();
              final exam = learningMap(state['assessment']);
              final results = learningMap(exam['results']);
              return SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ..._plan(state),
                    for (final item in learningItems(exam['questions'])) ...[
                      const Divider(),
                      ReadingText('${item['type']} · ${item['text']}'),
                      if (results[item['id']] is Map) ...[
                        ..._feedback(learningMap(results[item['id']])),
                        if (savedFeedbackSpeech(
                              learningMap(results[item['id']]),
                            )
                            case final String speech)
                          _speechControls(speech, feedback: true),
                      ],
                    ],
                  ],
                ),
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
    if (mounted) await stopPlayback();
  }

  List<Widget> _plan(Map<String, dynamic> state, {bool includeSummary = true}) {
    final summary = learningMap(state['summary']);
    final coverage = learningMap(summary['coverage']);
    final plan = learningMap(state['plan']);
    final readings = learningItems(plan['readings']);
    return [
      if (summary['text'] case final String text when includeSummary)
        _card([
          _heading('资料摘要'),
          ReadingText(text, style: _readingStyle),
          if (coverage['excerpted'] == true)
            Text(
              '摘要根据长文中的代表性内容概括。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          if (coverage['quality'] == 'partial')
            Text(
              '部分正文无法提取。'
              '${(coverage['warnings'] as List? ?? []).join('、')}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
        ]),
      if (readings.isNotEmpty)
        _card([
          for (final (index, reading) in readings.indexed) ...[
            if (index > 0) Divider(height: _denseStage ? 10 : null),
            _heading('${reading['title']}'),
            if (reading['goal'] case final String goal when goal.isNotEmpty)
              ReadingText(
                goal,
                style: _readingStyle ?? Theme.of(context).textTheme.bodySmall,
              ),
            ReadingText('${reading['text']}', style: _readingStyle),
            if (reading['check'] case final String check when check.isNotEmpty)
              ReadingText('**理解检查** · $check', style: _readingStyle),
          ],
        ]),
    ];
  }

  List<Widget> _feedback(Map<String, dynamic> item) => [
    if (item['rating'] case final String rating) _rating(rating),
    if (item['answer'] case final String submitted)
      ReadingText('我的作答 · $submitted', formatted: false, style: _readingStyle),
    if (item['reason'] case final String reason)
      ReadingText('理由 · $reason', style: _readingStyle),
    if (item['reference_answer'] case final String reference)
      ReadingText('参考答案 · $reference', style: _readingStyle),
    if (item['material_explanation'] case final String explanation
        when explanation.trim().isNotEmpty)
      ReadingText('知识点解释 · $explanation', style: _readingStyle),
    if (item['review_advice'] case final String advice)
      ReadingText('复习建议 · $advice', style: _readingStyle),
    if (learningItems(item['sources']).isNotEmpty)
      SourceReferences(
        library: widget.library,
        sources: learningItems(item['sources']),
        learning: true,
      ),
  ];

  Widget _heading(String text) {
    final style = Theme.of(context).textTheme.titleMedium;
    return Semantics(
      header: true,
      child: Text(
        text,
        style: _denseStage ? style?.copyWith(fontSize: 16) : style,
      ),
    );
  }

  Widget _card(List<Widget> children) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      margin: EdgeInsets.only(bottom: _denseStage ? 4 : 8),
      padding: _denseStage
          ? const EdgeInsets.symmetric(horizontal: 10, vertical: 8)
          : const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: _denseStage
            ? colors.surfaceContainerLowest.withValues(alpha: .18)
            : colors.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(
        spacing: _denseStage ? 5 : 8,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }

  Widget _rating(String rating, {int? count}) {
    final colors = Theme.of(context).colorScheme;
    final dark = colors.brightness == Brightness.dark;
    final (icon, color) = switch (rating) {
      '答对' => (
        Icons.check_circle_outline,
        dark ? const Color(0xFF8FD4B3) : const Color(0xFF246044),
      ),
      '部分答对' => (
        Icons.info_outline,
        dark ? const Color(0xFFF1C071) : const Color(0xFF805310),
      ),
      '答错' => (Icons.cancel_outlined, colors.error),
      _ => (Icons.help_outline, colors.onSurfaceVariant),
    };
    return Align(
      alignment: Alignment.centerLeft,
      widthFactor: 1,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: color.withValues(alpha: .10),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 6,
            children: [
              Icon(icon, size: 16, color: color),
              Flexible(
                child: Text(
                  count == null ? rating : '$rating $count',
                  style: Theme.of(context).textTheme.labelLarge
                      ?.copyWith(color: color),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _speechControls(String text, {required bool feedback}) =>
      ListenableBuilder(
        listenable: widget.demo,
        builder: (context, _) {
          final currentSpeech = text == speechContent;
          final isPlaying = currentSpeech && speaking;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextButton.icon(
                onPressed: isPlaying
                    ? stopPlayback
                    : widget.demo.busy
                    ? null
                    : () {
                        widget.demo.prepareLearningPlayback();
                        speak(text);
                      },
                icon: Icon(isPlaying ? Icons.stop : Icons.volume_up),
                label: Text(
                  isPlaying
                      ? '停止朗读'
                      : feedback
                      ? '朗读反馈'
                      : '朗读题目',
                ),
              ),
              if (currentSpeech && widget.demo.error.isNotEmpty)
                Semantics(liveRegion: true, child: Text(widget.demo.error)),
              if (isPlaying)
                Semantics(
                  liveRegion: true,
                  child: Text(widget.demo.playing ? '正在播报' : '正在准备语音'),
                ),
              if (widget.inlineSubtitle &&
                  isPlaying &&
                  widget.demo.subtitle.isNotEmpty)
                Semantics(
                  liveRegion: true,
                  child: Text(
                    widget.demo.subtitle,
                    key: ValueKey(
                      feedback
                          ? 'learning-feedback-subtitle'
                          : 'learning-question-subtitle',
                    ),
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
          );
        },
      );

  Widget _answerInput({required bool compact}) => ListenableBuilder(
    listenable: widget.demo,
    builder: (context, _) {
      final demo = widget.demo;
      final dictating = demo.dictatingAssessment;
      final field = TextField(
        key: answerFieldKey,
        controller: answer,
        maxLength: 4000,
        minLines: 2,
        maxLines: compact ? 2 : 6,
        enabled: canAct && !dictating,
        decoration: const InputDecoration(labelText: '作答', counterText: ''),
      );
      final submit = FilledButton(
        style: compact
            ? FilledButton.styleFrom(
                minimumSize: const Size(44, 44),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
              )
            : null,
        onPressed: canAct && !dictating
            ? () {
                final value = answer.text.trim();
                if (value.isEmpty) {
                  setState(() => error = '请先填写作答');
                  return;
                }
                unawaited(
                  run(
                    'document-answer',
                    inputs: {'question_id': question['id'], 'text': value},
                  ),
                );
              }
            : null,
        child: const Text('提交答案', textAlign: TextAlign.center),
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (compact)
            Row(
              spacing: 8,
              children: [
                Expanded(child: field),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 136),
                  child: submit,
                ),
              ],
            )
          else
            field,
          if (!widget.stageMode && demo.audioAvailable)
            TextButton.icon(
              onPressed: dictating
                  ? demo.cancelAssessmentDictation
                  : canAct && !demo.busy
                  ? dictate
                  : null,
              icon: Icon(dictating ? Icons.stop : Icons.mic_outlined),
              label: Text(dictating ? '取消录音' : '语音填入作答'),
            ),
          if (dictating)
            Semantics(
              liveRegion: true,
              child: Text(demo.status == '正在处理' ? '正在听写' : demo.status),
            ),
          if (speechContent == null && demo.error.isNotEmpty)
            Semantics(liveRegion: true, child: Text(demo.error)),
          if (!compact) submit,
        ],
      );
    },
  );

  List<Widget> _study() => [
    if (!widget.stageMode) ..._opening(),
    ..._plan(data),
    TextButton(
      onPressed: available ? original : null,
      child: const Text('查看原文'),
    ),
    if (phase == 'summary')
      FilledButton(
        onPressed: canAct
            ? () => run('document-summary', preparePlan: true)
            : null,
        child: Text(error == null ? '生成摘要' : '重试摘要'),
      ),
    if (phase == 'plan')
      FilledButton(
        onPressed: canAct ? continueOpening : null,
        child: Text(
          openingPending
              ? '继续首次开场'
              : error == null
              ? '生成学习规划'
              : '重试规划',
        ),
      ),
    if (phase == 'study') ...[
      if (displayedReplyText case final String text) _studyReply(text),
      TextField(
        controller: followUp,
        maxLength: 4000,
        enabled: canAct,
        decoration: const InputDecoration(
          labelText: '向小七追问资料',
          counterText: '',
        ),
      ),
      TextButton(
        onPressed: canAct
            ? () {
                final text = followUp.text.trim();
                if (text.isNotEmpty)
                  unawaited(run('document-ask', inputs: {'text': text}));
              }
            : null,
        child: const Text('提问'),
      ),
      _startAssessment(),
    ],
  ];

  List<Widget> _opening() => [
    if (phase == 'plan' || phase == 'study')
      for (final line in openingLines) ReadingText(line, style: _readingStyle),
  ];

  Widget _studyReply(String text) => _card([
    if (AnswerStatus.fromWire(reply?['answer_status'])?.label
        case final String label)
      _heading(label),
    ReadingText(text, style: _readingStyle),
    if (learningItems(reply?['citations']).isNotEmpty)
      SourceReferences(
        library: widget.library,
        sources: learningItems(reply?['citations']),
        learning: true,
      ),
  ]);

  Widget _startAssessment() => FilledButton(
    onPressed: canAct ? () => run('document-assessment') : null,
    child: Text(failedAction == 'document-assessment' ? '重试出题' : '学完了，开始考核'),
  );

  Widget _questionModeAction() => TextButton(
    onPressed: canAct
        ? () async {
            await widget.demo.closeVoice();
            if (mounted && canAct && phase == 'question') {
              setState(() => askingDuringQuestion = !askingDuringQuestion);
            }
          }
        : null,
    child: Text(askingDuringQuestion ? '返回作答' : '追问资料'),
  );

  List<Widget> _exam({required bool compactAnswer}) {
    final counts = learningMap(assessment['type_counts']);
    final completed = assessment['completed'] as int? ?? 0;
    final pendingAnswer = learningMap(assessment['pending_answer']);
    final item = learningMap(assessment['feedback']);
    return [
      _card([
        Text(
          '已评阅 $completed / 5',
          style: Theme.of(context).textTheme.labelLarge,
        ),
        ExcludeSemantics(
          child: LinearProgressIndicator(value: completed.clamp(0, 5) / 5),
        ),
        if (phase == 'types')
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final type in _questionTypes)
                Builder(
                  builder: (_) {
                    final count = learningMap(counts[type]);
                    final total = count['total'] as int? ?? 0;
                    final done = count['completed'] as int? ?? 0;
                    return OutlinedButton(
                      onPressed: canAct && done < total
                          ? () => run(
                              'document-select',
                              inputs: {'question_type': type},
                            )
                          : null,
                      child: Text(
                        total == 0
                            ? '$type · 本轮无题'
                            : '$type $done / $total${done == total ? ' · 已完成' : ''}',
                      ),
                    );
                  },
                ),
            ],
          ),
        if (question['text'] case final String text when phase != 'types') ...[
          _heading('第 ${question['number']} / 5 题 · ${question['type']}'),
          ReadingText(text, style: _readingStyle),
          if (phase == 'question' && canAct)
            _speechControls(text, feedback: false),
        ],
        if (busy) _operationNotice(),
        if (answering) _answerInput(compact: compactAnswer || widget.stageMode),
        if (phase == 'pending_review') ...[
          ReadingText(
            '已提交 · ${pendingAnswer['answer'] ?? ''}',
            formatted: false,
            style: _readingStyle,
          ),
          FilledButton(
            onPressed: canAct ? () => retryAnswer(pendingAnswer) : null,
            child: const Text('重试反馈'),
          ),
        ],
        if (phase == 'feedback') ...[
          ..._feedback(item),
          if (savedFeedbackSpeech(item) case final String speech)
            _speechControls(speech, feedback: true),
          if (!widget.stageMode) _nextExamAction(completed),
        ],
      ]),
    ];
  }

  Widget _nextExamAction(int completed) => FilledButton(
    onPressed: canAct
        ? () => run(completed == 5 ? 'document-results' : 'document-continue')
        : null,
    child: Text(completed == 5 ? '查看结果' : '选择下一题'),
  );

  List<Widget> _results() {
    final review = learningMap(data['review']);
    final distribution = learningMap(assessment['distribution']);
    return [
      _card([
        _heading('已学完 · ${assessment['completed']} / 5'),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final rating in _ratings)
              _rating(rating, count: distribution[rating] as int? ?? 0),
          ],
        ),
        if (review['text'] case final String text)
          ReadingText(text, style: _readingStyle),
        if (learningItems(review['sources']).isNotEmpty)
          SourceReferences(
            library: widget.library,
            sources: learningItems(review['sources']),
            learning: true,
          ),
        if (review['text'] == null)
          TextButton(
            onPressed: canAct ? () => run('document-results') : null,
            child: const Text('重试复习建议'),
          ),
        if (widget.onOpenProgress case final VoidCallback openProgress)
          if (!widget.stageMode)
            OutlinedButton.icon(
              onPressed: openProgress,
              icon: const Icon(Icons.show_chart),
              label: const Text('查看知识库进度'),
            ),
        if (widget.stageMode && available && assessment['completed'] == 5) ...[
          _heading('标记资料掌握程度'),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              for (final mark in _masteryMarks)
                ChoiceChip(
                  label: Text(mark),
                  selected: mark == mastery,
                  onSelected: !canAct || loadingMastery || savingMastery
                      ? null
                      : (_) => unawaited(markMastery(mark)),
                ),
            ],
          ),
          if (masteryError case final String failure)
            Semantics(liveRegion: true, child: Text(failure)),
        ],
      ]),
    ];
  }

  Widget _operationNotice() {
    final label = switch (activeAction) {
      'cancel' => '正在停止',
      'document-summary' => '正在生成摘要',
      'document-opening' => '正在继续开场',
      'document-plan' => '正在生成学习规划',
      'document-ask' => '正在回答',
      'document-assessment' => '正在根据《${record?['document_name']}》出题',
      'document-answer' || 'document-retry' => '正在评阅本题',
      'document-results' => '正在生成复习建议',
      _ => '正在处理',
    };
    return Wrap(
      spacing: 12,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Semantics(liveRegion: true, child: Text(label)),
        if (activeAction == 'document-assessment')
          TextButton(
            onPressed: () => cancelOperation(requested: true),
            child: const Text('停止出题'),
          ),
      ],
    );
  }

  Widget _stagePane(String title, {required bool isExam}) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final action = record == null || openingAssessment
        ? null
        : switch (phase) {
            'study' => _startAssessment(),
            'question' => _questionModeAction(),
            'feedback' => _nextExamAction(assessment['completed'] as int? ?? 0),
            _ => null,
          };
    final pane = Material(
      key: const ValueKey('learning-stage-pane'),
      color: _denseStage
          ? colors.surface.withValues(alpha: .88)
          : colors.surface,
      shape: RoundedRectangleBorder(
        side: BorderSide(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(14),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          Expanded(
            child: ListView(
              key: ValueKey((phase, question['id'], reply)),
              controller: openingScroll,
              padding: _denseStage
                  ? const EdgeInsets.fromLTRB(10, 6, 10, 3)
                  : const EdgeInsets.fromLTRB(12, 8, 12, 4),
              children: [
                if (error case final String problem)
                  Semantics(
                    liveRegion: true,
                    child: Text(problem, style: TextStyle(color: colors.error)),
                  ),
                if (record == null)
                  if (error == null)
                    const Text('正在读取学习记录…')
                  else
                    TextButton(onPressed: load, child: const Text('重新读取学习记录'))
                else ...[
                  if (!available) const Text('来源已失效 · 可回看已保存的记录'),
                  ..._opening(),
                  if (displayedReplyText case final String text)
                    _studyReply(text),
                  if (openingAssessment)
                    _operationNotice()
                  else if (isExam)
                    ..._exam(compactAnswer: false)
                  else if (phase == 'results')
                    ..._results()
                  else if (phase == 'study') ...[
                    if (busy) _operationNotice(),
                    if (learningItems(learningMap(data['plan'])['readings'])
                        .isNotEmpty)
                      ExpansionTile(
                        tilePadding: EdgeInsets.zero,
                        minTileHeight: _denseStage ? 38 : null,
                        title: const Text('学习计划'),
                        initiallyExpanded: true,
                        children: _plan(data, includeSummary: false),
                      ),
                    if (learningMap(data['summary'])['text']
                        case final String text)
                      ExpansionTile(
                        tilePadding: EdgeInsets.zero,
                        minTileHeight: _denseStage ? 38 : null,
                        title: const Text('资料摘要'),
                        subtitle: Text(
                          text,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        expandedCrossAxisAlignment: CrossAxisAlignment.start,
                        children: [ReadingText(text, style: _readingStyle)],
                      ),
                    TextButton(
                      onPressed: available ? original : null,
                      child: const Text('查看原文'),
                    ),
                  ] else ...[
                    _heading(phase == 'summary' ? '资料摘要' : title),
                    if (busy) _operationNotice(),
                    ..._study(),
                  ],
                ],
              ],
            ),
          ),
          if (action != null)
            Padding(
              padding: _denseStage
                  ? const EdgeInsets.fromLTRB(10, 0, 10, 3)
                  : const EdgeInsets.fromLTRB(12, 0, 12, 4),
              child: Align(alignment: Alignment.centerRight, child: action),
            ),
        ],
      ),
    );
    if (!_denseStage) return pane;
    final text = theme.textTheme;
    return Theme(
      data: theme.copyWith(
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.compact,
        textTheme: text.copyWith(
          bodyLarge: text.bodyLarge?.copyWith(fontSize: 14, height: 1.4),
          bodyMedium: text.bodyMedium?.copyWith(fontSize: 14, height: 1.4),
          bodySmall: text.bodySmall?.copyWith(fontSize: 12, height: 1.35),
          labelLarge: text.labelLarge?.copyWith(fontSize: 13, height: 1.3),
        ),
      ),
      child: pane,
    );
  }

  @override
  Widget build(BuildContext context) {
    reportRecord();
    reportVisibleSources();
    reportComposer();
    reportTranscript();
    final isExam = const {
      'types',
      'question',
      'pending_review',
      'feedback',
    }.contains(phase);
    final title = switch (phase) {
      'types' || 'question' || 'pending_review' => '考核作答',
      'feedback' => '本题反馈',
      'results' => '复习结果',
      _ => '学习规划',
    };
    if (widget.stageMode) return _stagePane(title, isExam: isExam);
    return Material(
      child: LayoutBuilder(
        builder: (context, constraints) => ListView(
          controller: openingScroll,
          padding: const EdgeInsets.all(16),
          children: [
            Semantics(
              header: true,
              child: Text(title, style: Theme.of(context).textTheme.titleLarge),
            ),
            if (error != null)
              Semantics(
                liveRegion: true,
                child: Text(
                  error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            if (record == null)
              (error == null
                  ? const LinearProgressIndicator(semanticsLabel: '正在读取学习记录')
                  : TextButton(onPressed: load, child: const Text('重新读取学习记录')))
            else ...[
              Text(
                '${record!['document_name']}',
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              if (!available)
                Semantics(
                  liveRegion: true,
                  child: const Text('来源已失效 · 可回看已保存的记录'),
                ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: history,
                  icon: const Icon(Icons.history),
                  label: const Text('查看学习记录'),
                ),
              ),
              if (openingAssessment)
                _card([_operationNotice()])
              else if (isExam)
                ..._exam(compactAnswer: constraints.maxHeight <= 360)
              else ...[
                if (busy) _operationNotice(),
                if (phase == 'results') ..._results() else ..._study(),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _OriginalDocument extends StatefulWidget {
  const _OriginalDocument(this.library, this.document, this.version);
  final LibraryController library;
  final String document, version;

  @override
  State<_OriginalDocument> createState() => _OriginalDocumentState();
}

class _OriginalDocumentState extends State<_OriginalDocument> {
  static const _limit = 16;
  int offset = 0;
  late Future<Map<String, dynamic>> page = read();

  Future<Map<String, dynamic>> read() => widget.library.request(
    'GET',
    'documents/${widget.document}/content',
    query: {'parseVersion': widget.version, 'offset': offset, 'limit': _limit},
  );

  void move(int next) => setState(() {
    offset = next;
    page = read();
  });

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('资料原文'),
    content: SizedBox(
      width: 520,
      child: FutureBuilder(
        future: page,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done)
            return const LinearProgressIndicator();
          if (snapshot.hasError) return Text('${snapshot.error}');
          final items = learningItems(snapshot.data?['items']);
          final total = snapshot.data?['total'] as int? ?? 0;
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: SingleChildScrollView(
                  child: SelectableText(
                    items.map((item) => item['text']).join('\n\n'),
                  ),
                ),
              ),
              Wrap(
                children: [
                  TextButton(
                    onPressed: offset >= _limit
                        ? () => move(offset - _limit)
                        : null,
                    child: const Text('上一批'),
                  ),
                  TextButton(
                    onPressed: offset + _limit < total
                        ? () => move(offset + _limit)
                        : null,
                    child: const Text('下一批'),
                  ),
                ],
              ),
            ],
          );
        },
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('关闭'),
      ),
    ],
  );
}
