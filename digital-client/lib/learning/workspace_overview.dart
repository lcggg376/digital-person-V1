import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'api.dart';

/// Current learning and its plan beside the workspace.
class LearningWorkspaceOverview extends StatelessWidget {
  const LearningWorkspaceOverview({
    super.key,
    this.record,
    bool? active,
    this.onStart,
    this.onResume,
    this.onExit,
    this.onOpenConversations,
    this.conversationActions = const [],
  }) : active = active ?? (record != null);

  final bool active;
  final Map<String, dynamic>? record;
  final VoidCallback? onStart, onResume, onExit, onOpenConversations;
  final List<Widget> conversationActions;

  static const _questionCount = 5;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final record = active ? this.record : null;
    final state = learningMap(record?['state']);
    final assessment = learningMap(state['assessment']);
    final plan = learningMap(state['plan']);
    final readings = [
      for (final item in learningItems(plan['readings']))
        if (item['title'] case final String title when title.trim().isNotEmpty)
          (title: title.trim(), goal: _nonEmpty(item['goal'])),
    ];
    final phase = state['phase'];
    final count = assessment['completed'];
    final graded = count is int && count >= 0 && count <= _questionCount
        ? count
        : null;
    final title = _nonEmpty(record?['document_name']);
    final question = learningMap(assessment['current_question']);
    final topic = _nonEmpty(question['topic']);
    final time = record?['updated_at'];
    final lastStudied = time is String
        ? DateTime.tryParse(time)?.toLocal()
        : null;
    final sourceAvailable = record?['source_available'] != false;
    final waitingForReview =
        graded == _questionCount &&
        state['review'] == null &&
        (phase == 'feedback' || phase == 'results');
    final stage = switch (phase) {
      _ when !sourceAvailable => '资料已失效',
      'summary' => '资料摘要',
      'plan' => '学习规划',
      'study' => '学习中',
      'types' => '待选题',
      'question' => '作答中',
      'pending_review' => '待评阅',
      'feedback' when !waitingForReview => '本题反馈',
      'feedback' || 'results' when waitingForReview => '待生成复习建议',
      'results' => '学习结果',
      'assessment' => '考核中',
      'completed' => '已评阅',
      _ => null,
    };
    final metrics = [
      if (graded != null && graded < _questionCount)
        _LearningMetric(label: '待评阅', value: '${_questionCount - graded} 题'),
      if (lastStudied != null)
        _LearningMetric(
          label: '最近学习',
          value: '${lastStudied.month}月${lastStudied.day}日',
          detail: _formatLearningTime(lastStudied),
        ),
    ];
    final secondary = theme.textTheme.bodySmall?.copyWith(
      color: colors.onSurfaceVariant,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        _LearningPanel(
          title: '今日学习',
          trailing: stage != null
              ? DecoratedBox(
                  decoration: BoxDecoration(
                    color: colors.primaryContainer,
                    borderRadius: BorderRadius.circular(7),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    child: Text(
                      stage,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: colors.onPrimaryContainer,
                      ),
                    ),
                  ),
                )
              : null,
          children: [
            if (active) ...[
              if (title != null)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  spacing: 12,
                  children: [
                    if (graded != null) _GradedRing(graded: graded),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 3,
                        children: [
                          Text(
                            title,
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontSize: 17,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          if (graded != null || topic != null)
                            Text(
                              [if (graded != null) '已评阅', ?topic].join(' · '),
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: colors.onSurfaceVariant,
                                fontSize: 12,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                )
              else
                Text('正在读取本轮学习。', style: secondary),
              if (metrics.isNotEmpty)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 8,
                  children: [
                    for (final metric in metrics) Expanded(child: metric),
                  ],
                ),
              if (onExit != null)
                _LearningLink(label: '退出学习', onPressed: onExit!),
            ] else ...[
              Text('当前没有进行中的学习。', style: secondary),
              if (onStart != null)
                FilledButton.tonal(
                  onPressed: onStart,
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(44, 44),
                    backgroundColor: colors.primaryContainer,
                    foregroundColor: colors.onPrimaryContainer,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(9),
                    ),
                  ),
                  child: const Text('开始学习'),
                ),
              if (onResume != null)
                _LearningLink(label: '继续学习', onPressed: onResume!),
            ],
          ],
        ),
        _LearningPanel(
          title: '学习计划',
          trailing: readings.isNotEmpty
              ? Text('${readings.length} 项', style: theme.textTheme.labelMedium)
              : null,
          children: [
            if (readings.isEmpty)
              Text(active ? '本轮学习计划将在这里显示。' : '暂无当前学习计划。', style: secondary)
            else
              Column(
                children: [
                  for (final (index, reading) in readings.indexed)
                    _PlanLine(
                      number: index + 1,
                      title: reading.title,
                      subtitle: reading.goal,
                    ),
                ],
              ),
            if (onOpenConversations != null)
              _LearningLink(
                key: const ValueKey('open-conversation-list'),
                label: '会话列表',
                onPressed: onOpenConversations!,
              ),
          ],
        ),
        if (conversationActions.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: conversationActions,
            ),
          ),
      ],
    );
  }
}

String? _nonEmpty(Object? value) =>
    value is String && value.trim().isNotEmpty ? value.trim() : null;

String _formatLearningTime(DateTime date) {
  final hour = date.hour.toString().padLeft(2, '0');
  final minute = date.minute.toString().padLeft(2, '0');
  return '${date.year}年${date.month}月${date.day}日 $hour:$minute';
}

class _LearningPanel extends StatelessWidget {
  const _LearningPanel({
    required this.title,
    this.trailing,
    required this.children,
  });

  final String title;
  final Widget? trailing;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Material(
      color: colors.surface,
      shape: RoundedRectangleBorder(
        side: BorderSide(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 4,
              children: [
                Text(
                  title,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (trailing != null) trailing!,
              ],
            ),
            ...children,
          ],
        ),
      ),
    );
  }
}

class _LearningMetric extends StatelessWidget {
  const _LearningMetric({
    required this.label,
    required this.value,
    this.detail,
  });

  final String label, value;
  final String? detail;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final tile = Container(
      constraints: const BoxConstraints(minHeight: 62),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        border: Border.all(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        spacing: 2,
        children: [
          Text(
            value,
            style: theme.textTheme.titleMedium?.copyWith(
              fontSize: 16,
              fontWeight: FontWeight.w700,
            ),
          ),
          Text(
            label,
            style: theme.textTheme.bodySmall?.copyWith(
              color: colors.onSurfaceVariant,
              fontSize: 12,
            ),
          ),
        ],
      ),
    );
    return detail == null ? tile : Tooltip(message: detail!, child: tile);
  }
}

class _LearningLink extends StatelessWidget {
  const _LearningLink({
    super.key,
    required this.label,
    required this.onPressed,
  });

  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => TextButton.icon(
    onPressed: onPressed,
    style: TextButton.styleFrom(
      alignment: Alignment.centerLeft,
      minimumSize: const Size(44, 36),
      padding: const EdgeInsets.only(right: 8),
      textStyle: const TextStyle(fontWeight: FontWeight.w700),
    ),
    icon: const Icon(Icons.chevron_right, size: 16),
    iconAlignment: IconAlignment.end,
    label: Text(label),
  );
}

class _PlanLine extends StatelessWidget {
  const _PlanLine({required this.number, required this.title, this.subtitle});

  final int number;
  final String title;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Column(
      children: [
        Divider(height: 1, color: colors.outlineVariant),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8,
            children: [
              Container(
                padding: const EdgeInsets.all(3),
                constraints: const BoxConstraints(minWidth: 21, minHeight: 21),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: colors.outlineVariant),
                ),
                child: Text(
                  '$number',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 3,
                  children: [
                    Text(
                      title,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (subtitle != null)
                      Text(
                        subtitle!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                          fontSize: 12,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _GradedRing extends StatelessWidget {
  const _GradedRing({required this.graded});
  final int graded;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Semantics(
      label: '已评阅 $graded / ${LearningWorkspaceOverview._questionCount} 题',
      excludeSemantics: true,
      child: SizedBox.square(
        dimension: 60,
        child: CustomPaint(
          painter: _GradedSegments(
            graded: graded,
            completed: colors.primary,
            remaining: colors.outlineVariant,
          ),
          child: Padding(
            padding: const EdgeInsets.all(9),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                '$graded/${LearningWorkspaceOverview._questionCount}',
                style: theme.textTheme.titleMedium,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _GradedSegments extends CustomPainter {
  const _GradedSegments({
    required this.graded,
    required this.completed,
    required this.remaining,
  });

  final int graded;
  final Color completed, remaining;

  @override
  void paint(Canvas canvas, Size size) {
    const segment = 2 * math.pi / LearningWorkspaceOverview._questionCount;
    const gap = 0.14;
    const stroke = 5.0;
    final bounds = (Offset.zero & size).deflate(stroke / 2 + 1);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round;
    for (
      var index = 0;
      index < LearningWorkspaceOverview._questionCount;
      index++
    ) {
      canvas.drawArc(
        bounds,
        -math.pi / 2 + index * segment + gap / 2,
        segment - gap,
        false,
        paint..color = index < graded ? completed : remaining,
      );
    }
  }

  @override
  bool shouldRepaint(_GradedSegments oldDelegate) =>
      graded != oldDelegate.graded ||
      completed != oldDelegate.completed ||
      remaining != oldDelegate.remaining;
}
