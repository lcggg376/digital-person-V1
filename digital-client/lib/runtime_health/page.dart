import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import '../conversations/models.dart';
import '../conversations/repository.dart';

class RuntimeHealthPage extends StatefulWidget {
  const RuntimeHealthPage({
    super.key,
    required this.api,
    required this.repository,
    this.client,
  });

  final String api;
  final ConversationRepository? repository;
  final http.Client? client;

  @override
  State<RuntimeHealthPage> createState() => _RuntimeHealthPageState();
}

class _RuntimeHealthPageState extends State<RuntimeHealthPage> {
  late final _client = widget.client ?? http.Client();
  bool _loading = true;
  DateTime? _checkedAt;
  List<_ServiceCheck>? _services;
  List<ConversationTurnMetric>? _turns;

  @override
  void initState() {
    super.initState();
    _read();
  }

  @override
  void dispose() {
    if (widget.client == null) _client.close();
    super.dispose();
  }

  Future<void> _read() async {
    final now = DateTime.now();
    final (services, turns) = await (_readServices(), _readTurns(now)).wait;
    if (!mounted) return;
    setState(() {
      _services = services;
      _turns = turns;
      _checkedAt = DateTime.now();
      _loading = false;
    });
  }

  Future<void> _refresh() async {
    if (_loading) return;
    setState(() => _loading = true);
    await _read();
  }

  Future<List<_ServiceCheck>> _readServices() async {
    try {
      final base = widget.api.replaceFirst(RegExp(r'/+$'), '');
      final response = await _client
          .get(Uri.parse('$base/api/v1/runtime-health'))
          .timeout(const Duration(seconds: 6));
      if (response.statusCode != 200) throw const FormatException();
      final body = jsonDecode(utf8.decode(response.bodyBytes)) as Map;
      final services = (body['services'] as List).cast<Map>();
      if (services.isEmpty) throw const FormatException();
      return [
        for (final service in services)
          _ServiceCheck(
            service['label'] as String,
            service['status'] as String,
            service['detail'] as String,
            id: service['id'] as String?,
          ),
      ];
    } catch (_) {
      return const [
        _ServiceCheck('后端 API', 'unavailable', '无法读取本机服务状态，可以刷新重试。', id: 'api'),
      ];
    }
  }

  Future<List<ConversationTurnMetric>?> _readTurns(DateTime now) async {
    final repository = widget.repository;
    if (repository is! DriftConversationRepository) return null;
    try {
      return await repository.turnMetrics(
        from: now.subtract(const Duration(days: 7)).millisecondsSinceEpoch,
        through: now.millisecondsSinceEpoch,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final turns = _turns;
    final services = _services;
    final wide = MediaQuery.sizeOf(context).width >= 740;
    return Scaffold(
      appBar: AppBar(
        title: const Text('运行体检'),
        titleTextStyle: theme.textTheme.titleLarge?.copyWith(
          fontWeight: FontWeight.w700,
        ),
        toolbarHeight: wide ? 64 : 56,
        backgroundColor: theme.scaffoldBackgroundColor,
        scrolledUnderElevation: 0,
        shape: Border(bottom: BorderSide(color: colors.outlineVariant)),
        actions: [
          if (wide)
            Tooltip(
              message: '刷新体检',
              child: TextButton.icon(
                onPressed: _loading ? null : _refresh,
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('刷新体检'),
              ),
            )
          else
            IconButton(
              tooltip: '刷新体检',
              onPressed: _loading ? null : _refresh,
              icon: const Icon(Icons.refresh),
            ),
          SizedBox(width: wide ? 22 : 8),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            SizedBox(
              height: 2,
              child: _loading ? const LinearProgressIndicator() : null,
            ),
            if (_checkedAt == null)
              const Expanded(child: Center(child: Text('正在读取运行状态…')))
            else
              Expanded(
                child: RefreshIndicator(
                  onRefresh: _refresh,
                  child: SingleChildScrollView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: EdgeInsets.fromLTRB(
                      wide ? 40 : 16,
                      wide ? 30 : 20,
                      wide ? 40 : 16,
                      36,
                    ),
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 1120),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            _SectionTitle('运行状态', _time(_checkedAt!)),
                            const SizedBox(height: 12),
                            _HealthPanel(
                              child: _ServiceList([
                                ...?services,
                                if (turns != null)
                                  const _ServiceCheck(
                                    '本地会话库',
                                    'ok',
                                    '已读取回合记录。',
                                    id: 'conversation_database',
                                  )
                                else
                                  const _ServiceCheck(
                                    '本地会话库',
                                    'unavailable',
                                    '暂时无法读取回合记录。',
                                    id: 'conversation_database',
                                  ),
                              ]),
                            ),
                            const SizedBox(height: 30),
                            const _SectionTitle('本地回合统计', '最近 7 天'),
                            const SizedBox(height: 12),
                            _MetricGrid(turns),
                            const SizedBox(height: 30),
                            _SectionTitle(
                              '回合记录',
                              turns == null
                                  ? null
                                  : '最新 ${math.min(turns.length, 50)} 条',
                            ),
                            const SizedBox(height: 12),
                            _HealthPanel(
                              child: _TurnList(turns?.take(50).toList()),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.title, this.detail);

  final String title;
  final String? detail;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 12,
      runSpacing: 4,
      children: [
        Text(
          title,
          style: theme.textTheme.titleLarge?.copyWith(
            fontSize: 20,
            fontWeight: FontWeight.w700,
          ),
        ),
        if (detail != null)
          Text(
            detail!,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
      ],
    );
  }
}

class _HealthPanel extends StatelessWidget {
  const _HealthPanel({required this.child, this.highlighted = false});

  final Widget child;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: highlighted
            ? Color.alphaBlend(
                colors.primary.withValues(alpha: 0.055),
                colors.surface,
              )
            : colors.surface,
        border: Border.all(color: colors.outlineVariant.withValues(alpha: 0.8)),
        borderRadius: BorderRadius.circular(14),
      ),
      child: child,
    );
  }
}

class _ServiceCheck {
  const _ServiceCheck(this.label, this.status, this.detail, {this.id});

  final String label, status, detail;
  final String? id;
}

class _ServiceList extends StatelessWidget {
  const _ServiceList(this.services);

  final List<_ServiceCheck> services;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, space) {
      const gap = 22.0;
      const inset = 18.0;
      final columns = math.min(
        services.length,
        space.maxWidth >= 900
            ? 4
            : space.maxWidth >= 520
            ? 2
            : 1,
      );
      final theme = Theme.of(context);
      final colors = theme.colorScheme;
      return Padding(
        padding: const EdgeInsets.all(inset),
        child: Wrap(
          spacing: gap,
          runSpacing: 16,
          children: [
            for (final service in services)
              SizedBox(
                width:
                    (space.maxWidth - inset * 2 - (columns - 1) * gap) /
                    columns,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Icon(
                          switch (service.id) {
                            'api' => Icons.monitor_heart_outlined,
                            'knowledge_database' => Icons.storage_outlined,
                            'model_configuration' => Icons.tune_outlined,
                            'conversation_database' => Icons.chat_outlined,
                            _ => Icons.checklist_outlined,
                          },
                          size: 18,
                          color: colors.primary,
                        ),
                        Text(
                          service.label,
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        _ServiceStatus(service.status),
                      ],
                    ),
                    const SizedBox(height: 7),
                    Text(
                      service.detail,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                        height: 1.45,
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      );
    },
  );
}

class _ServiceStatus extends StatelessWidget {
  const _ServiceStatus(this.status);

  final String status;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final (label, color) = switch (status) {
      'ok' => ('正常', colors.primary),
      'warning' => ('待检查', colors.tertiary),
      _ => ('不可用', colors.error),
    };
    return _StatusMark(label, color);
  }
}

class _StatusMark extends StatelessWidget {
  const _StatusMark(this.label, this.color);

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.095),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelSmall
              ?.copyWith(color: color, fontWeight: FontWeight.w700),
        ),
      ),
    );
  }
}

class _MetricGrid extends StatelessWidget {
  const _MetricGrid(this.turns);

  final List<ConversationTurnMetric>? turns;

  @override
  Widget build(BuildContext context) {
    final samples = turns ?? const [];
    final timings =
        samples.map((turn) => turn.generationMilliseconds).nonNulls.toList()
          ..sort();
    final finished = samples
        .where(
          (turn) => const {
            GenerationStatus.completed,
            GenerationStatus.failed,
          }.contains(turn.status),
        )
        .length;
    final failures = samples
        .where((turn) => turn.status == GenerationStatus.failed)
        .length;
    String count(int value) => turns == null ? '—' : '$value';
    final measures = [
      ('回合数', count(samples.length), '本地保存的对话回合'),
      (
        '生成失败率',
        finished == 0
            ? '—'
            : '${(100 * failures / finished).toStringAsFixed(1)}%',
        '失败 $failures / 已完成或失败 $finished',
      ),
      (
        '平均生成耗时',
        timings.isEmpty
            ? '—'
            : _duration(timings.reduce((a, b) => a + b) ~/ timings.length),
        '完成回合 · ${timings.length} 条',
      ),
      (
        'P95 生成耗时',
        timings.isEmpty
            ? '—'
            : _duration(timings[(timings.length * .95).ceil() - 1]),
        '完成回合 · ${timings.length} 条',
      ),
      (
        '输出字数',
        count(samples.fold(0, (sum, turn) => sum + turn.outputCharacters)),
        '已保存的回答',
      ),
      (
        '含引用回合',
        count(samples.where((turn) => turn.citations > 0).length),
        '回答带有资料引用',
      ),
    ];
    return LayoutBuilder(
      builder: (context, space) {
        const gap = 14.0;
        final columns = space.maxWidth >= 890 ? 3 : 1;
        final width = (space.maxWidth - (columns - 1) * gap) / columns;
        final theme = Theme.of(context);
        return Wrap(
          spacing: gap,
          runSpacing: 10,
          children: [
            for (var start = 0; start < measures.length; start += 2)
              SizedBox(
                width: width,
                child: _HealthPanel(
                  highlighted: start == 0,
                  child: IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(child: _Measure(measures[start])),
                        VerticalDivider(
                          width: 1,
                          color: theme.colorScheme.outlineVariant.withValues(
                            alpha: 0.7,
                          ),
                        ),
                        Expanded(child: _Measure(measures[start + 1])),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _Measure extends StatelessWidget {
  const _Measure(this.data);

  final (String, String, String) data;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (label, value, detail) = data;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              value,
              style: theme.textTheme.headlineMedium?.copyWith(
                fontSize: 30,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.8,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            detail,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState(this.message, {required this.unavailable});

  final String message;
  final bool unavailable;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SizedBox(
      width: double.infinity,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 25),
        child: Column(
          children: [
            Icon(
              unavailable ? Icons.info_outline : Icons.history,
              size: 22,
              color: theme.colorScheme.onSurfaceVariant,
            ),
            const SizedBox(height: 8),
            Text(
              message,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TurnList extends StatelessWidget {
  const _TurnList(this.turns);

  final List<ConversationTurnMetric>? turns;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final rows = turns ?? const [];
    final empty = switch (turns) {
      null => const _EmptyState('无法读取本地回合记录', unavailable: true),
      [] => const _EmptyState('最近 7 天暂无回合记录', unavailable: false),
      _ => null,
    };
    return LayoutBuilder(
      builder: (context, space) {
        if (space.maxWidth < 740) {
          return empty ??
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (index, turn) in rows.indexed) ...[
                    if (index > 0) const Divider(height: 1),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            alignment: WrapAlignment.spaceBetween,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: 12,
                            runSpacing: 6,
                            children: [
                              Text(
                                '${_time(_started(turn))} · ${_source(turn)}',
                                style: theme.textTheme.titleSmall,
                              ),
                              _TurnStatus(turn),
                            ],
                          ),
                          const SizedBox(height: 6),
                          DefaultTextStyle(
                            style: theme.textTheme.bodySmall!.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                            child: Wrap(
                              spacing: 10,
                              runSpacing: 4,
                              children: [
                                Text('会话 ${_session(turn)}'),
                                Text('生成 ${_elapsed(turn)}'),
                                Text('输出 ${turn.outputCharacters} 字'),
                                Text('引用 ${turn.citations}'),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DataTable(
              headingRowHeight: 41,
              dataRowMinHeight: 40,
              dataRowMaxHeight: double.infinity,
              horizontalMargin: 18,
              columnSpacing: 16,
              headingRowColor: WidgetStatePropertyAll(
                colors.primary.withValues(alpha: 0.055),
              ),
              headingTextStyle: theme.textTheme.labelLarge?.copyWith(
                color: colors.onSurfaceVariant,
                fontWeight: FontWeight.w700,
              ),
              dataTextStyle: theme.textTheme.bodySmall?.copyWith(
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
              columns: const [
                DataColumn(label: Text('时间')),
                DataColumn(label: Text('会话')),
                DataColumn(label: Text('输入')),
                DataColumn(label: Text('状态')),
                DataColumn(label: Text('生成耗时'), numeric: true),
                DataColumn(label: Text('输出字数'), numeric: true),
                DataColumn(label: Text('引用'), numeric: true),
              ],
              rows: [
                for (final turn in rows)
                  DataRow(
                    cells: [
                      DataCell(Text(_time(_started(turn)))),
                      DataCell(
                        Tooltip(
                          message: turn.conversationId,
                          child: Text(_session(turn)),
                        ),
                      ),
                      DataCell(Text(_source(turn))),
                      DataCell(_TurnStatus(turn)),
                      DataCell(Text(_elapsed(turn))),
                      DataCell(Text('${turn.outputCharacters}')),
                      DataCell(Text('${turn.citations}')),
                    ],
                  ),
              ],
            ),
            if (empty != null) empty,
          ],
        );
      },
    );
  }
}

class _TurnStatus extends StatelessWidget {
  const _TurnStatus(this.turn);

  final ConversationTurnMetric turn;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final color = switch (turn.status) {
      GenerationStatus.completed => colors.primary,
      GenerationStatus.failed => colors.error,
      GenerationStatus.pending => colors.tertiary,
      _ => colors.onSurfaceVariant,
    };
    return _StatusMark(_status(turn), color);
  }
}

DateTime _started(ConversationTurnMetric turn) =>
    DateTime.fromMillisecondsSinceEpoch(turn.startedAt);
String _session(ConversationTurnMetric turn) =>
    turn.conversationId.split('-').first;
String _source(ConversationTurnMetric turn) =>
    turn.source == TurnSource.voice ? '语音' : '文字';
String _status(ConversationTurnMetric turn) => switch (turn.status) {
  GenerationStatus.pending => '进行中',
  GenerationStatus.completed => '已完成',
  GenerationStatus.failed => '失败',
  GenerationStatus.cancelled => '已取消',
  GenerationStatus.interrupted => '已中断',
};
String _duration(int milliseconds) => milliseconds >= 1000
    ? '${(milliseconds / 1000).toStringAsFixed(1)} 秒'
    : '$milliseconds 毫秒';
String _elapsed(ConversationTurnMetric turn) =>
    switch (turn.generationMilliseconds) {
      final int elapsed => _duration(elapsed),
      null => '—',
    };
String _time(DateTime value) {
  String two(int part) => part.toString().padLeft(2, '0');
  return '${two(value.month)}-${two(value.day)} ${two(value.hour)}:${two(value.minute)}:${two(value.second)}';
}
