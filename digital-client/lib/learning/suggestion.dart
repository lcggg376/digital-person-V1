import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../demo_controller.dart';
import '../library/controller.dart';
import '../library/source_answer.dart';
import '../reading_text.dart';
import 'api.dart';

const studyCurrentMaterialChoice = {'study_current_material': true};

class LearningSuggestionDialog extends StatefulWidget {
  const LearningSuggestionDialog({
    super.key,
    required this.library,
    required this.demo,
    required this.isCurrent,
    this.onConfirmed,
    this.onDismiss,
    this.initialTopicId,
    this.onTopicChanged,
    this.canStudyCurrentMaterial = false,
  }) : assert(onConfirmed == null || onDismiss != null);

  final LibraryController library;
  final DemoController demo;
  final bool Function() isCurrent;
  final ValueChanged<Map<String, dynamic>>? onConfirmed;
  final VoidCallback? onDismiss;
  final String? initialTopicId;
  final ValueChanged<String>? onTopicChanged;
  final bool canStudyCurrentMaterial;

  @override
  State<LearningSuggestionDialog> createState() =>
      _LearningSuggestionDialogState();
}

class _LearningSuggestionDialogState extends State<LearningSuggestionDialog> {
  Map<String, dynamic> suggestion = {};
  String? notice;
  String? pending = '正在读取建议';
  bool noSuggestedTopic = false;
  int? speechEpoch;
  bool get busy => pending != null;
  bool get inline => widget.onConfirmed != null;
  bool get offerCurrentMaterial =>
      noSuggestedTopic && widget.canStudyCurrentMaterial;

  LearningApi get api => LearningApi(widget.library);
  bool get active =>
      mounted &&
      widget.isCurrent() &&
      (ModalRoute.of(context)?.isCurrent ?? inline);

  @override
  void initState() {
    super.initState();
    unawaited(fetch(widget.initialTopicId));
  }

  Future<void> speak() async {
    final text = suggestion['speech_text'];
    if (text is! String || !active) return;
    if (widget.demo.busy) await widget.demo.stop();
    if (active && text == suggestion['speech_text']) {
      final before = widget.demo.epoch;
      final playback = widget.demo.readAnswer(text, allowMobilePlayback: true);
      if (before != widget.demo.epoch) {
        setState(() => speechEpoch = widget.demo.epoch);
      }
      await playback;
    }
  }

  Future<void> fetch([String? topicId]) async {
    try {
      final next = await api.request(
        'GET',
        'recommendation',
        query: topicId == null ? null : {'topic_id': topicId},
      );
      if (!active) return;
      setState(() {
        suggestion = learningMap(next['suggestion']);
        noSuggestedTopic =
            next.containsKey('suggestion') && next['suggestion'] == null;
        notice = next['message'] as String?;
      });
      if (suggestion['topic_id'] case final String topic) {
        widget.onTopicChanged?.call(topic);
      }
      unawaited(speak());
    } catch (e) {
      if (mounted) {
        setState(() {
          noSuggestedTopic = false;
          notice = '$e';
        });
      }
    } finally {
      if (mounted) setState(() => pending = null);
    }
  }

  Future<void> change() async {
    setState(() {
      pending = '正在读取其他主题';
      notice = null;
    });
    try {
      final result = await api.request('GET', 'recommendation/candidates');
      if (!active) return;
      final alternatives = learningItems(result['items'])
          .where((item) => item['topic_id'] != suggestion['topic_id'])
          .toList();
      final choice = await showDialog<String>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('更换主题'),
          content: SizedBox(
            width: 440,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (alternatives.isEmpty) const Text('暂无其他可选主题'),
                  for (final candidate in alternatives)
                    ListTile(
                      title: Text('${candidate['topic_name']}'),
                      subtitle: Text('${candidate['document_name']}'),
                      onTap: () {
                        widget.demo.prepareLearningPlayback();
                        Navigator.pop(dialog, candidate['topic_id']);
                      },
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('返回'),
            ),
          ],
        ),
      );
      if (choice != null && active) {
        setState(() => pending = '正在读取建议');
        await widget.demo.stop();
        if (active) await fetch(choice);
      }
    } catch (e) {
      if (mounted) setState(() => notice = '$e');
    } finally {
      if (mounted) setState(() => pending = null);
    }
  }

  Future<void> confirm() async {
    setState(() {
      pending = '正在打开学习内容';
      notice = null;
    });
    try {
      await widget.demo.stop();
      if (!active) return;
      final response = await api.request(
        'POST',
        'recommendation/confirm',
        body: {'topic_id': suggestion['topic_id'], 'mode': suggestion['mode']},
      );
      if (!active) return;
      resolve(response);
    } catch (e) {
      if (mounted) setState(() => notice = '$e');
    } finally {
      if (mounted) setState(() => pending = null);
    }
  }

  void resolve(Map<String, dynamic> choice) {
    if (widget.onConfirmed case final confirmed?) {
      confirmed(choice);
    } else {
      Navigator.pop(context, choice);
    }
  }

  String get caption => '${suggestion['speech_text'] ?? ''}';

  Widget _content() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    spacing: 10,
    children: [
      if (pending case final String status)
        Semantics(liveRegion: true, child: Text(status)),
      if (suggestion.isNotEmpty) ...[
        ReadingText(
          caption,
          style: inline
              ? Theme.of(context).textTheme.titleSmall
              : Theme.of(context).textTheme.titleMedium,
          formatted: false,
        ),
        Text(
          '${suggestion['document_name']}',
          style: Theme.of(context).textTheme.labelLarge,
        ),
        if (suggestion['description'] case final String reason
            when reason.isNotEmpty)
          ReadingText(reason),
        if (!busy)
          ListenableBuilder(
            listenable: widget.demo,
            builder: (_, _) {
              final demo = widget.demo;
              final session = speechEpoch;
              // Speech failure advances the controller epoch once.
              final playbackFailed =
                  session != null &&
                  (demo.epoch == session || demo.epoch == session + 1) &&
                  demo.error.isNotEmpty;
              final status = playbackFailed
                  ? '建议播报未完成，可主动重播。'
                  : session == demo.epoch && demo.busy
                  ? (demo.playing ? '正在播报' : '正在准备语音')
                  : null;
              return status == null
                  ? const SizedBox.shrink()
                  : Semantics(liveRegion: true, child: Text(status));
            },
          ),
      ],
      if (offerCurrentMaterial)
        Semantics(
          liveRegion: true,
          child: const Text('暂无可推荐的主题。可以先学习当前资料，考核前请到资料详情登记主题。'),
        )
      else if (notice case final String message)
        Semantics(liveRegion: true, child: Text(message)),
    ],
  );

  List<Widget> _actions() => [
    if (!busy && offerCurrentMaterial)
      FilledButton(
        onPressed: () => resolve(studyCurrentMaterialChoice),
        child: const Text('学习当前资料'),
      ),
    TextButton(
      onPressed: widget.onDismiss ?? () => Navigator.pop(context),
      child: const Text('关闭'),
    ),
    if (!busy && notice != null)
      TextButton(
        onPressed: () {
          widget.demo.prepareLearningPlayback();
          setState(() {
            pending = '正在读取建议';
            notice = null;
            noSuggestedTopic = false;
          });
          unawaited(fetch());
        },
        child: const Text('刷新建议'),
      ),
    if (suggestion.isNotEmpty) ...[
      ListenableBuilder(
        listenable: widget.demo,
        builder: (_, _) {
          final speaking = speechEpoch == widget.demo.epoch && widget.demo.busy;
          return TextButton(
            onPressed: busy
                ? null
                : speaking
                ? () {
                    setState(() => speechEpoch = null);
                    unawaited(widget.demo.stop());
                  }
                : () {
                    widget.demo.prepareLearningPlayback();
                    unawaited(speak());
                  },
            child: Text(speaking ? '停止播报' : '重播建议'),
          );
        },
      ),
      TextButton(onPressed: busy ? null : change, child: const Text('更换')),
      FilledButton(onPressed: busy ? null : confirm, child: const Text('确认')),
    ],
  ];

  @override
  Widget build(BuildContext context) {
    if (inline) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          _content(),
          Wrap(spacing: 4, children: _actions()),
        ],
      );
    }
    return AlertDialog(
      title: const Text('今日学习建议'),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(child: _content()),
      ),
      actions: _actions(),
    );
  }
}

class LearningTopicReview extends StatefulWidget {
  const LearningTopicReview({
    super.key,
    required this.library,
    required this.suggestion,
    required this.review,
  });

  final LibraryController library;
  final Map<String, dynamic> suggestion, review;

  @override
  State<LearningTopicReview> createState() => _LearningTopicReviewState();
}

class _LearningTopicReviewState extends State<LearningTopicReview> {
  late var review = widget.review;
  bool busy = false;
  String? error;

  Future<void> refreshAdvice() async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final result = await LearningApi(widget.library).request(
        'POST',
        'recommendation/confirm',
        body: {'topic_id': widget.suggestion['topic_id'], 'mode': 'review'},
      );
      final next = learningMap(result['review']);
      if (next.isEmpty) throw const FormatException('未返回主题复习内容');
      if (mounted) setState(() => review = next);
    } catch (failure) {
      if (mounted) setState(() => error = '$failure');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('复习 · ${widget.suggestion['topic_name']}'),
    content: SizedBox(
      width: 520,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8,
          children: [
            Text('${widget.suggestion['document_name']}'),
            if (busy)
              Semantics(liveRegion: true, child: const Text('正在生成复习建议')),
            if (review['advice'] case final String advice) ReadingText(advice),
            if (review['advice_error'] case final String adviceError)
              Semantics(liveRegion: true, child: Text(adviceError)),
            if (error case final String failure)
              Semantics(liveRegion: true, child: Text(failure)),
            if (review['advice'] == null)
              TextButton(
                onPressed: busy ? null : refreshAdvice,
                child: const Text('重试复习建议'),
              ),
            for (final item in learningItems(review['feedback'])) ...[
              const Divider(),
              ReadingText('${item['question']}'),
              if (item['answer'] case final String answer)
                ReadingText('我的作答 · $answer', formatted: false),
              ReadingText('${item['rating']} · ${item['reason']}'),
              if (item['reference_answer'] case final String answer)
                ReadingText('参考答案 · $answer'),
              if (learningItems(item['sources']).isNotEmpty)
                SourceReferences(
                  library: widget.library,
                  sources: learningItems(item['sources']),
                  learning: true,
                ),
            ],
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('返回'),
      ),
      if (review['resume_record_id'] case final String id)
        FilledButton(
          onPressed: () => Navigator.pop(context, id),
          child: const Text('继续原考核'),
        ),
    ],
  );
}
