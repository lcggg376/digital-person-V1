import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import 'turn_activity.dart';

class TurnStatusSteps extends StatefulWidget {
  const TurnStatusSteps({
    super.key,
    required this.client,
    required this.api,
    required this.turnId,
    this.localSteps = const [],
    this.loadRemote = true,
  });

  final http.Client client;
  final String api, turnId;
  final List<TurnActivityStep> localSteps;
  final bool loadRemote;

  @override
  State<TurnStatusSteps> createState() => _TurnStatusStepsState();
}

class _TurnStatusStepsState extends State<TurnStatusSteps> {
  late Future<List<Map<String, dynamic>>>? steps = widget.loadRemote
      ? load()
      : null;

  Future<List<Map<String, dynamic>>> load() async {
    final id = widget.turnId;
    final api = widget.api;
    final client = widget.client;
    final uri = Uri.parse(
      '$api/api/v1/runtime-health/turns/${Uri.encodeComponent(id)}',
    );
    Future<http.Response> get() =>
        client.get(uri).timeout(const Duration(seconds: 6));
    var response = await get();
    if (response.statusCode == 404 && mounted) {
      await Future<void>.delayed(const Duration(milliseconds: 350));
      if (mounted &&
          widget.turnId == id &&
          widget.api == api &&
          widget.client == client &&
          widget.loadRemote) {
        response = await get();
      }
    }
    if (response.statusCode == 404) return const [];
    if (response.statusCode != 200) throw const FormatException('诊断暂不可用');
    final payload = jsonDecode(utf8.decode(response.bodyBytes));
    if (payload is! Map || payload['turn_id'] != id) return const [];
    final result = payload['steps'];
    return result is List
        ? result.whereType<Map<String, dynamic>>().toList()
        : const [];
  }

  @override
  void didUpdateWidget(TurnStatusSteps oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.turnId != widget.turnId ||
        oldWidget.api != widget.api ||
        oldWidget.client != widget.client ||
        oldWidget.loadRemote != widget.loadRemote) {
      steps = widget.loadRemote ? load() : null;
    }
  }

  String remoteName(Map<String, dynamic> step) => switch (step['stage']) {
    'work_order' => '准备任务',
    'model' => '组织回答',
    'tool' when step['name'] == 'search_material' => '检索材料',
    'tool' when step['name'] == 'read_source' => '读取原文',
    'tool' when step['name'] == 'read_learning_material' => '读取学习资料',
    'tool' => '调用工具',
    'verify' => '出处核验',
    _ => '${step['name'] ?? '处理'}',
  };

  String remoteStatus(Map<String, dynamic> step) =>
      switch ((step['disposition'], step['status'])) {
        ('cached', _) => '已复用',
        ('rejected', _) => '参数已拒绝',
        ('limited' || 'retry_limited', _) => '额度用尽',
        (_, 'ready' || 'completed' || 'ok' || 'success') => '已完成',
        (_, 'empty') => '无命中',
        (_, 'failed' || 'error') => '失败',
        (_, 'timeout' || 'TOOL_TIMEOUT') => '超时',
        (_, 'cancelled') => '已取消',
        (_, 'skipped') => '已跳过',
        (_, 'late_discarded') => '已丢弃迟到结果',
        (_, final String status) => status,
        _ => '状态未采集',
      };

  _TimelineRow localRow(TurnActivityStep step) => _TimelineRow(
    switch (step.stage) {
      TurnActivityStage.recognition => '识别语音',
      TurnActivityStage.response => '处理请求',
      TurnActivityStage.synthesis => '合成语音',
      TurnActivityStage.playback => '播放语音',
    },
    [
      switch (step.state) {
        TurnActivityState.running => '进行中',
        TurnActivityState.completed => '已完成',
        TurnActivityState.failed => '失败',
        TurnActivityState.cancelled =>
          step.stage == TurnActivityStage.playback ? '已停止' : '已取消',
        TurnActivityState.interrupted => '已中断',
      },
      if (step.elapsedMilliseconds case final int ms
          when step.state != TurnActivityState.running)
        '$ms 毫秒',
    ].join(' · '),
    step.state,
  );

  _TimelineRow remoteRow(String title, List<Map<String, dynamic>> steps) {
    final statuses = steps.map(remoteStatus).toSet();
    final elapsed = steps.map((step) => step['elapsed_ms']).whereType<num>();
    final hasError = statuses.any((status) => status == '失败' || status == '超时');
    final completed = const {'已完成', '无命中', '已复用'};
    return _TimelineRow(
      title,
      [
        if (steps.length > 1) '${steps.length} 次',
        statuses.join(' / '),
        if (elapsed.length == steps.length)
          '${steps.length > 1 ? '累计 ' : ''}${elapsed.fold<num>(0, (sum, value) => sum + value)} 毫秒',
      ].join(' · '),
      hasError
          ? TurnActivityState.failed
          : statuses.every(completed.contains)
          ? TurnActivityState.completed
          : TurnActivityState.cancelled,
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: steps,
    builder: (context, snapshot) {
      final remote = <String, List<Map<String, dynamic>>>{};
      final finishedReading = snapshot.connectionState == ConnectionState.done;
      if (finishedReading) {
        for (final entry in snapshot.data ?? const <Map<String, dynamic>>[]) {
          (remote[remoteName(entry)] ??= []).add(entry);
        }
      }
      final hasError = finishedReading && snapshot.hasError;
      final hasAnswerSteps = remote.keys.any((title) => title != '准备任务');
      final rows = [
        for (final step in widget.localSteps)
          if (step.stage == TurnActivityStage.recognition ||
              step.stage == TurnActivityStage.response &&
                  (!hasAnswerSteps ||
                      step.state != TurnActivityState.completed))
            localRow(step),
        for (final entry in remote.entries) remoteRow(entry.key, entry.value),
        for (final step in widget.localSteps)
          if (step.stage == TurnActivityStage.synthesis ||
              step.stage == TurnActivityStage.playback)
            localRow(step),
      ];
      final theme = Theme.of(context);
      final colors = theme.colorScheme;
      if (rows.isEmpty && !hasError) {
        return Text(
          snapshot.connectionState == ConnectionState.waiting
              ? '正在读取本轮步骤'
              : '暂无阶段记录',
          style: theme.textTheme.bodySmall,
        );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (index, row) in rows.indexed)
            Stack(
              children: [
                if (rows.length > 1)
                  Positioned(
                    left: 3.5,
                    width: 1,
                    top: index == 0 ? 9 : 0,
                    bottom: index == rows.length - 1 ? null : 0,
                    height: index == rows.length - 1 ? 9 : null,
                    child: ColoredBox(color: colors.outlineVariant),
                  ),
                Padding(
                  padding: EdgeInsets.only(
                    left: 21,
                    bottom: index == rows.length - 1 ? 0 : 11,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(row.title, style: theme.textTheme.labelLarge),
                      const SizedBox(height: 2),
                      Text(
                        row.detail,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                Positioned(
                  top: 5,
                  left: 0,
                  child: Icon(
                    Icons.circle,
                    size: 8,
                    color: switch (row.state) {
                      TurnActivityState.running => colors.primary,
                      TurnActivityState.completed => const Color(0xff207869),
                      TurnActivityState.failed => colors.error,
                      TurnActivityState.cancelled ||
                      TurnActivityState.interrupted => colors.outline,
                    },
                  ),
                ),
              ],
            ),
          if (hasError) Text('服务端步骤暂不可用', style: theme.textTheme.bodySmall),
        ],
      );
    },
  );
}

class _TimelineRow {
  const _TimelineRow(this.title, this.detail, this.state);

  final String title, detail;
  final TurnActivityState state;
}
