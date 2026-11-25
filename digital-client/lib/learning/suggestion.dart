import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../demo_controller.dart';
import '../library/controller.dart';
import '../library/source_answer.dart';
import 'api.dart';

class LearningSuggestionDialog extends StatefulWidget {
  const LearningSuggestionDialog({
    super.key,
    required this.library,
    required this.demo,
    required this.isCurrent,
  });

  final LibraryController library;
  final DemoController demo;
  final bool Function() isCurrent;

  @override
  State<LearningSuggestionDialog> createState() =>
      _LearningSuggestionDialogState();
}

class _LearningSuggestionDialogState extends State<LearningSuggestionDialog> {
  Map<String, dynamic> suggestion = {};
  String? notice;
  bool busy = true;

  LearningApi get api => LearningApi(widget.library);
  bool get active =>
      mounted &&
      widget.isCurrent() &&
      ModalRoute.of(context)?.isCurrent == true;

  @override
  void initState() {
    super.initState();
    unawaited(fetch());
  }

  Future<void> speak() async {
    final text = suggestion['speech_text'];
    if (text is! String || !active) return;
    if (widget.demo.busy) await widget.demo.stop();
    if (active && text == suggestion['speech_text']) {
      await widget.demo.readAnswer(text, allowMobilePlayback: true);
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
        notice = next['message'] as String?;
      });
      unawaited(speak());
    } catch (e) {
      if (mounted) setState(() => notice = '$e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> change() async {
    setState(() => busy = true);
    try {
      final result = await api.request('GET', 'recommendation/candidates');
      if (!active) return;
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
                  for (final candidate in learningItems(result['items']))
                    if (candidate['topic_id'] != suggestion['topic_id'])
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
        await widget.demo.stop();
        if (active) await fetch(choice);
      }
    } catch (e) {
      if (mounted) setState(() => notice = '$e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> confirm() async {
    setState(() => busy = true);
    try {
      await widget.demo.stop();
      if (!active) return;
      final response = await api.request(
        'POST',
        'recommendation/confirm',
        body: {'topic_id': suggestion['topic_id'], 'mode': suggestion['mode']},
      );
      if (active) Navigator.pop(context, response);
    } catch (e) {
      if (mounted) setState(() => notice = '$e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  String get caption => '${suggestion['speech_text'] ?? ''}';

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('今日学习建议'),
    content: SizedBox(
      width: 440,
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (busy) const LinearProgressIndicator(),
            if (suggestion.isNotEmpty) ...[
              Text(caption),
              Text(
                '${suggestion['document_name']} · ${suggestion['topic_name']}',
              ),
              if (suggestion['description'] case final String reason
                  when reason.isNotEmpty)
                Text(reason),
              AnimatedBuilder(
                animation: widget.demo,
                builder: (_, _) => widget.demo.error.isEmpty
                    ? const SizedBox.shrink()
                    : const Text('建议播报未完成，可主动重播。'),
              ),
            ],
            if (notice != null) Text(notice!),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('关闭'),
      ),
      if (!busy && notice != null)
        TextButton(
          onPressed: () {
            widget.demo.prepareLearningPlayback();
            setState(() => busy = true);
            unawaited(fetch());
          },
          child: const Text('刷新建议'),
        ),
      if (suggestion.isNotEmpty) ...[
        TextButton(
          onPressed: busy
              ? null
              : () {
                  widget.demo.prepareLearningPlayback();
                  unawaited(speak());
                },
          child: const Text('重播建议'),
        ),
        TextButton(onPressed: busy ? null : change, child: const Text('更换')),
        FilledButton(onPressed: busy ? null : confirm, child: const Text('确认')),
      ],
    ],
  );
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
          children: [
            Text('${widget.suggestion['document_name']}'),
            if (busy) const LinearProgressIndicator(),
            if (review['advice'] case final String advice) Text(advice),
            if (review['advice_error'] case final String adviceError)
              Text(adviceError),
            if (error != null) Text(error!),
            if (review['advice'] == null)
              TextButton(
                onPressed: busy ? null : refreshAdvice,
                child: const Text('重试复习建议'),
              ),
            for (final item in learningItems(review['feedback'])) ...[
              const Divider(),
              Text('${item['question']}'),
              if (item['answer'] case final String answer)
                SelectableText('我的作答 · $answer'),
              Text('${item['rating']} · ${item['reason']}'),
              if (item['reference_answer'] case final String answer)
                SelectableText('参考答案 · $answer'),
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
