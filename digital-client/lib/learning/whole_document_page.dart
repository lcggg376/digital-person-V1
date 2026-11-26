import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import '../conversations/models.dart';
import '../demo_controller.dart';
import '../library/controller.dart';
import '../library/source_answer.dart';
import 'api.dart';
import 'feedback_speech.dart';

const _questionTypes = ['概念', '业务运用', '取舍权衡', '成本风险'];
const _ratings = ['答对', '部分答对', '答错'];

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
  });

  final LibraryController library;
  final DemoController demo;
  final String recordId;
  final bool writable, startRequested, inlineSubtitle;
  final VoidCallback? onStartConsumed;

  @override
  State<WholeDocumentLearningPane> createState() =>
      _WholeDocumentLearningPaneState();
}

class _WholeDocumentLearningPaneState extends State<WholeDocumentLearningPane> {
  final answer = TextEditingController();
  final followUp = TextEditingController();
  Map<String, dynamic>? record, reply;
  String? error, activeOperation;
  bool busy = false;
  int epoch = 0;
  int? speechEpoch;
  String? speechContent;
  final spokenFeedback = <String>{};
  Timer? refreshTimer;

  LearningApi get api => LearningApi(widget.library);
  String get path => 'records/${widget.recordId}';
  Map<String, dynamic> get data => learningMap(record?['state']);
  Map<String, dynamic> get assessment => learningMap(data['assessment']);
  Map<String, dynamic> get question =>
      learningMap(assessment['current_question']);
  String get phase => data['phase'] as String? ?? 'summary';
  bool get available => record?['source_available'] != false;
  bool get canAct => widget.writable && !busy && available;

  @override
  void initState() {
    super.initState();
    unawaited(load());
    refreshTimer = Timer.periodic(const Duration(seconds: 12), (_) {
      if (mounted && !busy && record != null) unawaited(load(quiet: true));
    });
  }

  @override
  void didUpdateWidget(WholeDocumentLearningPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.writable && oldWidget.writable) cancelOperation();
    if (widget.startRequested && !oldWidget.startRequested && record != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(beginIfRequested());
      });
    }
  }

  @override
  void dispose() {
    refreshTimer?.cancel();
    cancelOperation();
    answer.dispose();
    followUp.dispose();
    super.dispose();
  }

  void cancelOperation() {
    unawaited(widget.demo.cancelAssessmentDictation());
    unawaited(stopPlayback());
    epoch++;
    final operation = activeOperation;
    activeOperation = null;
    busy = false;
    if (operation != null) {
      unawaited(
        api
            .request('POST', '$path/cancel', body: {'operation_id': operation})
            .catchError((Object _) => <String, dynamic>{}),
      );
    }
  }

  bool accept(Map<String, dynamic> next) {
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
    if (priorQuestion != question['id']) answer.clear();
    if (priorQuestion != question['id'] || priorPhase != phase || !available) {
      unawaited(stopPlayback());
    }
    if (priorQuestion != question['id'] ||
        phase != 'question' ||
        !available ||
        priorRevision != record?['revision']) {
      unawaited(widget.demo.cancelAssessmentDictation());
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
    speechEpoch = null;
    speechContent = null;
    if (shouldStop) await widget.demo.stop();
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

  void dictate() {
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
    unawaited(
      demo.dictateAssessment(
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
            answer.value = TextEditingValue(
              text: text,
              selection: TextSelection.collapsed(offset: text.length),
            );
          }
        },
      ),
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
      await run('document-plan');
    }
  }

  Future<void> run(
    String action, {
    Map<String, dynamic> inputs = const {},
    bool preparePlan = false,
    String? operationId,
  }) async {
    if (!canAct || record == null) return;
    final grading = action == 'document-answer' || action == 'document-retry';
    if (grading) widget.demo.prepareLearningPlayback();
    final current = ++epoch;
    final operation = operationId ?? const Uuid().v4();
    final journal = widget.demo.journal;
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
    });
    try {
      await widget.demo.cancelAssessmentDictation();
      await stopPlayback();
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
          ...inputs,
        },
      );
      if (!mounted || current != epoch) return;
      final message = learningMap(outcome['message']);
      var accepted = false;
      setState(() {
        accepted = accept(learningMap(outcome['record']));
        if (accepted && isFollowUp) {
          reply = message;
          followUp.clear();
        }
      });
      if (accepted && grading)
        playFeedback(outcome, operation, inputs['question_id']);
      if (accepted && isFollowUp && journal != null) {
        final proof = message['history_proof'];
        final text = message['assistant_text'];
        if (proof is String &&
            proof.isNotEmpty &&
            text is String &&
            text.isNotEmpty) {
          await journal.begin(
            operation,
            inputs['text'] as String,
            TurnSource.text,
            studyRecordId: widget.recordId,
          );
          await journal.finish(
            operation,
            GenerationStatus.completed,
            answer: text,
            historyProof: proof,
            answerStatus: AnswerStatus.fromWire(message['answer_status']),
          );
        }
      }
    } catch (failure) {
      if (!mounted || current != epoch) return;
      error = '$failure';
      // A failed response may already have saved an answer or the results phase.
      try {
        final refreshed = await api.request('GET', path);
        if (mounted && current == epoch) accept(refreshed);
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
        });
    }
    if (mounted &&
        current == epoch &&
        preparePlan &&
        error == null &&
        phase == 'plan') {
      await run('document-plan');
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
                      Text('${item['type']} · ${item['text']}'),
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

  List<Widget> _plan(Map<String, dynamic> state) {
    final summary = learningMap(state['summary']);
    final coverage = learningMap(summary['coverage']);
    final plan = learningMap(state['plan']);
    return [
      if (summary['text'] case final String text) Text(text),
      if (coverage['quality'] == 'partial')
        Text(
          '仅依据实际可读正文，已覆盖 ${coverage['block_count'] ?? '部分'} 个原文块。'
          '${(coverage['warnings'] as List? ?? []).join('、')}',
        ),
      for (final reading in learningItems(plan['readings'])) ...[
        const SizedBox(height: 8),
        Text('${reading['title']} · ${reading['goal']}'),
        Text('${reading['text']}'),
        Text('理解检查 · ${reading['check']}'),
      ],
    ];
  }

  List<Widget> _feedback(Map<String, dynamic> item) => [
    if (item['answer'] case final String submitted)
      SelectableText('我的作答 · $submitted'),
    if (item['rating'] case final String rating) Text(rating),
    if (item['reason'] case final String reason) Text('理由 · $reason'),
    if (item['reference_answer'] case final String reference)
      SelectableText('参考答案 · $reference'),
    if (learningItems(item['sources']).isNotEmpty)
      SourceReferences(
        library: widget.library,
        sources: learningItems(item['sources']),
        learning: true,
      ),
  ];

  Widget _speechControls(String text, {required bool feedback}) =>
      ListenableBuilder(
        listenable: widget.demo,
        builder: (context, _) {
          final currentSpeech = text == speechContent;
          final isPlaying = currentSpeech && speaking;
          return Column(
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
                Text(widget.demo.error),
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
                  ),
                ),
            ],
          );
        },
      );

  Widget _answerInput() => ListenableBuilder(
    listenable: widget.demo,
    builder: (context, _) {
      final demo = widget.demo;
      final dictating = demo.dictatingAssessment;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: answer,
            maxLength: 4000,
            minLines: 2,
            maxLines: 6,
            enabled: canAct && !dictating,
            decoration: const InputDecoration(labelText: '作答'),
          ),
          if (demo.audioAvailable)
            TextButton.icon(
              onPressed: dictating
                  ? demo.cancelAssessmentDictation
                  : canAct && !demo.busy
                  ? dictate
                  : null,
              icon: Icon(dictating ? Icons.stop : Icons.mic_outlined),
              label: Text(dictating ? '取消录音' : '语音填入作答'),
            ),
          if (dictating) Text('${demo.status} · 转写后请确认并提交'),
          if (demo.error.isNotEmpty) Text(demo.error),
          FilledButton(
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
            child: const Text('提交答案'),
          ),
        ],
      );
    },
  );

  List<Widget> _study() => [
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
        onPressed: canAct ? () => run('document-plan') : null,
        child: Text(error == null ? '生成学习规划' : '重试规划'),
      ),
    if (phase == 'study') ...[
      if (reply?['assistant_text'] case final String text) ...[
        if (AnswerStatus.fromWire(reply?['answer_status'])?.label
            case final String label)
          Text(label, style: Theme.of(context).textTheme.labelSmall),
        SelectableText(text),
        if (learningItems(reply?['citations']).isNotEmpty)
          SourceReferences(
            library: widget.library,
            sources: learningItems(reply?['citations']),
            learning: true,
          ),
      ],
      TextField(
        controller: followUp,
        maxLength: 4000,
        enabled: canAct,
        decoration: const InputDecoration(labelText: '向小七追问资料'),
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
      FilledButton(
        onPressed: canAct ? () => run('document-assessment') : null,
        child: const Text('学完了，开始考核'),
      ),
    ],
  ];

  List<Widget> _exam() {
    final counts = learningMap(assessment['type_counts']);
    final completed = assessment['completed'] ?? 0;
    final pendingAnswer = learningMap(assessment['pending_answer']);
    final item = learningMap(assessment['feedback']);
    return [
      Text('已评阅 $completed / 5'),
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
                      '$type $done / $total${total > 0 && done == total ? ' · 已完成' : ''}',
                    ),
                  );
                },
              ),
          ],
        ),
      if (question['text'] case final String text when phase != 'types') ...[
        const SizedBox(height: 8),
        Text('第 ${question['number']} / 5 题 · ${question['type']}'),
        SelectableText(text),
        if (phase == 'question' && canAct)
          _speechControls(text, feedback: false),
      ],
      if (phase == 'question') _answerInput(),
      if (phase == 'pending_review') ...[
        SelectableText('已提交 · ${pendingAnswer['answer'] ?? ''}'),
        FilledButton(
          onPressed: canAct ? () => retryAnswer(pendingAnswer) : null,
          child: const Text('重试评阅'),
        ),
      ],
      if (phase == 'feedback') ...[
        ..._feedback(item),
        if (savedFeedbackSpeech(item) case final String speech)
          _speechControls(speech, feedback: true),
        FilledButton(
          onPressed: canAct
              ? () => run(
                  completed == 5 ? 'document-results' : 'document-continue',
                )
              : null,
          child: Text(completed == 5 ? '查看结果' : '选择下一题'),
        ),
      ],
    ];
  }

  List<Widget> _results() {
    final review = learningMap(data['review']);
    final distribution = learningMap(assessment['distribution']);
    return [
      Text('已学完 · ${assessment['completed']} / 5'),
      Text(
        _ratings
            .map((rating) => '$rating ${distribution[rating] ?? 0}')
            .join(' · '),
      ),
      if (review['text'] case final String text) SelectableText(text),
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
    ];
  }

  @override
  Widget build(BuildContext context) {
    final title = switch (phase) {
      'types' || 'question' || 'pending_review' => '考核作答',
      'feedback' => '本题反馈',
      'results' => '复习结果',
      _ => '学习规划',
    };
    return Material(
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(title, style: Theme.of(context).textTheme.titleLarge),
          if (error != null)
            Text(
              error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          if (record == null)
            (error == null
                ? const LinearProgressIndicator()
                : TextButton(onPressed: load, child: const Text('重新读取学习记录')))
          else ...[
            Text('${record!['document_name']}'),
            if (!available) const Text('来源已失效 · 可回看已保存的记录'),
            TextButton(onPressed: history, child: const Text('查看学习记录')),
            if (busy) const LinearProgressIndicator(),
            ...switch (phase) {
              'types' ||
              'question' ||
              'pending_review' ||
              'feedback' => _exam(),
              'results' => _results(),
              _ => _study(),
            },
          ],
        ],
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
