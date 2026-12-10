import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../demo_controller.dart';
import '../learning/feedback_speech.dart';
import '../learning/page.dart';
import 'controller.dart';
import 'source_answer.dart';
import 'status_badge.dart';

typedef ResumeWholeDocument = Future<void> Function(
  String documentId,
  String recordId,
);

const _phases = {
  'not_started': '未开始',
  'study': '学习中',
  'assessment': '考核中',
  'completed': '已学完',
};
const _mastery = {
  '已掌握': (LibraryStatusTone.success, Icons.check_circle_outline),
  '部分掌握': (LibraryStatusTone.warning, Icons.info_outline),
  '未掌握': (LibraryStatusTone.error, Icons.error_outline),
};

Widget _masteryBadge(String? mark) {
  final (tone, icon) =
      _mastery[mark] ?? (LibraryStatusTone.neutral, Icons.edit_outlined);
  return LibraryStatusBadge(label: mark ?? '待标记', tone: tone, icon: icon);
}

List<Map<String, dynamic>> _items(Object? value) =>
    (value as List? ?? const []).whereType<Map<String, dynamic>>().toList();

class LearningProgressPage extends StatefulWidget {
  const LearningProgressPage({
    super.key,
    required this.library,
    this.documentId,
    this.onResume,
    this.feedbackAudio,
    this.embedded = false,
  });

  final LibraryController library;
  final bool embedded;
  final String? documentId;
  final ResumeWholeDocument? onResume;
  final DemoController? feedbackAudio;

  @override
  State<LearningProgressPage> createState() => _LearningProgressPageState();
}

class _LearningProgressPageState extends State<LearningProgressPage> {
  static const int _pageSize = 20;
  bool _history = false;
  int _offset = 0;
  late Future<Map<String, dynamic>> _list;
  String? _savingDocument;

  @override
  void initState() {
    super.initState();
    _list = _load();
  }

  Future<Map<String, dynamic>> _load() => widget.library.learningRequest(
    'GET',
    _history ? 'records' : 'progress',
    query: {
      if (widget.documentId case final documentId?) 'document_id': documentId,
      if (_history) 'workflow': 'whole_document',
      'offset': _offset,
      'limit': _pageSize,
    },
  );

  void _reload({bool? history, int? offset}) => setState(() {
    if (history != null) _history = history;
    if (offset != null) _offset = offset;
    _list = _load();
  });

  Future<void> _mark(String document, String record, String mark) async {
    if (_savingDocument != null) return;
    setState(() => _savingDocument = document);
    try {
      await widget.library.learningRequest(
        'PATCH',
        'progress/$document/mastery',
        body: {'mark': mark, 'record_id': record},
      );
      await widget.library.refreshLearningSummaries();
      if (mounted) _reload();
    } catch (e) {
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
    } finally {
      if (mounted) setState(() => _savingDocument = null);
    }
  }

  Future<void> _record(String recordId) async {
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => InheritedTheme.captureAll(
          context,
          LearningRoundHistory(
            library: widget.library,
            recordId: recordId,
            feedbackAudio: widget.feedbackAudio,
          ),
        ),
      ),
    );
    if (changed == true) {
      await widget.library.refreshLearningSummaries();
      if (mounted) _reload();
    }
  }

  void _legacy() => Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => InheritedTheme.captureAll(
        context,
        LearningPage(
          library: widget.library,
          recordsOnly: true,
          documentId: widget.documentId,
        ),
      ),
    ),
  );

  Widget _progressCard(Map<String, dynamic> item) {
    final document = item['document_id'] as String;
    final record = item['record_id'] as String?;
    final mark = item['mark'] as String?;
    final completed = item['phase'] == 'completed';
    final distribution = item['distribution'] as Map? ?? const {};
    final last = DateTime.tryParse('${item['last_learning_at']}');
    final resume = widget.onResume;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${item['document_name']}',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            Text(
              '${_phases[item['phase']] ?? '未开始'} · 已评阅 ${item['graded_count'] ?? 0} / 5',
            ),
            if (last != null)
              Text('最近学习 ${last.toLocal().toString().split('.').first}'),
            if (completed)
              Text(
                '答对 ${distribution['答对'] ?? 0} · 部分答对 ${distribution['部分答对'] ?? 0} · 答错 ${distribution['答错'] ?? 0}',
              ),
            if (mark != null || completed)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: _masteryBadge(mark),
              ),
            Wrap(
              spacing: 8,
              children: [
                if (item['can_resume'] == true &&
                    record != null &&
                    resume != null)
                  FilledButton(
                    onPressed: () => resume(document, record),
                    child: Text(completed ? '继续复习' : '继续学习'),
                  ),
                if (record != null)
                  TextButton(
                    onPressed: () => _record(record),
                    child: const Text('查看本轮'),
                  ),
                if (completed && record != null)
                  PopupMenuButton<String>(
                    enabled: _savingDocument == null,
                    onSelected: (value) => _mark(document, record, value),
                    itemBuilder: (_) => [
                      for (final mark in _mastery.keys)
                        PopupMenuItem(value: mark, child: _masteryBadge(mark)),
                    ],
                    child: const Padding(
                      padding: EdgeInsets.all(12),
                      child: Text('标记掌握程度'),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _historyRow(Map<String, dynamic> item) {
    final record = item['id'] as String;
    final state = item['state'] as Map? ?? const {};
    final resume = widget.onResume;
    final available =
        item['rules_version'] == '2.8' && item['source_available'] == true;
    final pendingReview =
        item['status'] == 'finished' &&
        {'feedback', 'results'}.contains(state['phase']) &&
        !state.containsKey('review');
    final startedAt = DateTime.tryParse('${item['created_at']}')?.toLocal();
    return ListTile(
      title: Text('${item['document_name'] ?? '资料'}'),
      subtitle: Text(
        [
          item['source_available'] == false ? '来源已失效' : '整份资料学习',
          if (startedAt != null) startedAt.toString().split('.').first,
        ].join(' · '),
      ),
      trailing:
          available &&
              (item['status'] == 'active' || pendingReview) &&
              resume != null
          ? TextButton(
              onPressed: () => resume(item['document_id'] as String, record),
              child: Text(pendingReview ? '继续复习' : '继续学习'),
            )
          : const Icon(Icons.chevron_right),
      onTap: () => _record(record),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: widget.embedded ? null : AppBar(title: const Text('学习记录')),
    body: SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Wrap(
              spacing: 8,
              children: [
                ChoiceChip(
                  label: const Text('学习进度'),
                  selected: !_history,
                  onSelected: (_) => _reload(history: false, offset: 0),
                ),
                ChoiceChip(
                  label: const Text('整份资料历史'),
                  selected: _history,
                  onSelected: (_) => _reload(history: true, offset: 0),
                ),
                TextButton(onPressed: _legacy, child: const Text('旧章节与阶段记录')),
              ],
            ),
          ),
          Expanded(
            child: FutureBuilder<Map<String, dynamic>>(
              future: _list,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (snapshot.hasError) {
                  return Center(
                    child: TextButton(
                      onPressed: _reload,
                      child: Text('${snapshot.error} · 重试'),
                    ),
                  );
                }
                final rows = _items(snapshot.data?['items']);
                final total = snapshot.data?['total'] as int? ?? 0;
                return ListView(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                  children: [
                    if (rows.isEmpty)
                      Text(_history ? '还没有整份资料学习记录' : '还没有可用的学习资料'),
                    for (final row in rows)
                      _history ? _historyRow(row) : _progressCard(row),
                    if (total > _pageSize)
                      Wrap(
                        children: [
                          TextButton(
                            onPressed: _offset > 0
                                ? () => _reload(offset: _offset - _pageSize)
                                : null,
                            child: const Text('上一页'),
                          ),
                          TextButton(
                            onPressed: _offset + _pageSize < total
                                ? () => _reload(offset: _offset + _pageSize)
                                : null,
                            child: const Text('下一页'),
                          ),
                        ],
                      ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    ),
  );
}

class LearningRoundHistory extends StatefulWidget {
  const LearningRoundHistory({
    super.key,
    required this.library,
    required this.recordId,
    this.feedbackAudio,
  });

  final LibraryController library;
  final String recordId;
  final DemoController? feedbackAudio;

  @override
  State<LearningRoundHistory> createState() => _LearningRoundHistoryState();
}

class _LearningRoundHistoryState extends State<LearningRoundHistory> {
  late Future<Map<String, dynamic>> _record;
  bool _working = false;
  int? _playbackEpoch;
  Object? _spokenQuestion;

  @override
  void initState() {
    super.initState();
    _record = _load();
  }

  Future<Map<String, dynamic>> _load() => widget.library.learningRequest(
    'GET',
    'records/${widget.recordId}',
    query: {'history': true},
  );

  @override
  void dispose() {
    unawaited(_stopSpeech());
    super.dispose();
  }

  Future<void> _stopSpeech() async {
    final audio = widget.feedbackAudio;
    final owned = audio != null && audio.epoch == _playbackEpoch;
    _playbackEpoch = null;
    if (owned && audio.busy) await audio.stop();
  }

  Future<void> _delete() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除本次学习记录？'),
        content: const Text('本轮题目、作答和反馈将移除，其他学习记录继续保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _working = true);
    try {
      await _stopSpeech();
      await widget.library.learningRequest(
        'DELETE',
        'records/${widget.recordId}',
      );
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope<bool>(
    onPopInvokedWithResult: (didPop, _) {
      if (didPop) unawaited(_stopSpeech());
    },
    child: Scaffold(
      appBar: AppBar(title: const Text('本轮学习记录')),
      body: FutureBuilder<Map<String, dynamic>>(
        future: _record,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return Center(
              child: TextButton(
                onPressed: () => setState(() => _record = _load()),
                child: Text('${snapshot.error} · 重试'),
              ),
            );
          }
          final record = snapshot.data;
          if (record == null)
            return const Center(child: CircularProgressIndicator());
          final state = record['state'] as Map? ?? const {};
          final assessment = state['assessment'] as Map? ?? const {};
          final results = assessment['results'] as Map? ?? const {};
          final review = state['review'];
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Text(
                '${record['document_name'] ?? '资料'}',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              if (record['source_available'] == false) const Text('来源已失效'),
              if (state['summary'] case {'text': final String summary})
                SelectableText(summary),
              for (final item in _items((state['plan'] as Map?)?['readings']))
                ListTile(
                  title: Text('${item['title'] ?? ''}'),
                  subtitle: Text('${item['text'] ?? item['goal'] ?? ''}'),
                ),
              for (final question in _items(assessment['questions']))
                _historyQuestion(question, results[question['id']] as Map?),
              if (review is String) SelectableText(review),
              if (review is Map) ...[
                if ((review['text'] ?? review['advice'])
                    case final String advice)
                  SelectableText(advice),
                SourceReferences(
                  library: widget.library,
                  sources: _items(review['sources']),
                  learning: true,
                ),
              ],
              TextButton(
                onPressed: _working ? null : _delete,
                child: const Text('删除本次学习记录'),
              ),
            ],
          );
        },
      ),
    ),
  );

  Widget _historyQuestion(Map<String, dynamic> question, Map? result) => Card(
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${question['number'] ?? ''} ${question['type'] ?? ''} ${question['topic'] ?? ''}'
                .trim(),
          ),
          SelectableText('${question['text'] ?? result?['question'] ?? ''}'),
          if (result case final result?) ...[
            if (result['answer'] case final String answer)
              SelectableText('作答：$answer'),
            if (result['rating'] case final String rating) Text(rating),
            if ((result['reason'] ?? result['feedback'])
                case final String reason)
              SelectableText(reason),
            if (result['reference_answer'] case final String reference)
              SelectableText('参考答案：$reference'),
            if (widget.feedbackAudio case final DemoController audio)
              if (savedFeedbackSpeech(result) case final String speech)
                _replay(audio, question['id'], speech),
            SourceReferences(
              library: widget.library,
              sources: _items(result['sources']),
              learning: true,
            ),
          ],
        ],
      ),
    ),
  );

  Widget _replay(DemoController audio, Object? questionId, String speech) =>
      ListenableBuilder(
        listenable: audio,
        builder: (_, _) {
          final current = _spokenQuestion == questionId;
          final playing =
              current && audio.busy && audio.epoch == _playbackEpoch;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextButton.icon(
                onPressed: playing
                    ? _stopSpeech
                    : audio.busy || audio.libraryCleanupPending || _working
                    ? null
                    : () {
                        final before = audio.epoch;
                        unawaited(audio.readSavedFeedbackInLibrary(speech));
                        if (audio.epoch != before) {
                          setState(() {
                            _playbackEpoch = audio.epoch;
                            _spokenQuestion = questionId;
                          });
                        }
                      },
                icon: Icon(playing ? Icons.stop : Icons.volume_up),
                label: Text(playing ? '停止朗读' : '朗读反馈'),
              ),
              if (current && audio.error.isNotEmpty) Text(audio.error),
              if (playing && audio.subtitle.isNotEmpty)
                Semantics(liveRegion: true, child: Text(audio.subtitle)),
            ],
          );
        },
      );
}
