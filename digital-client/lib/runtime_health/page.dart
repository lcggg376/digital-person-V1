import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import '../conversations/models.dart';
import '../conversations/repository.dart';
import 'diagnostics.dart';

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
  late final _diagnostics = RuntimeDiagnostics(widget.api, _client);
  bool _loading = true;
  bool _serverView = false;
  bool _servicesOpen = false;
  String? _serverMode, _outcome;
  TurnSource? _localSource;
  DateTime? _checkedAt;
  List<_ServiceCheck>? _services;
  List<ConversationTurnMetric>? _turns;
  DiagnosticWindow? _serverWindow;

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
    final (services, turns, server) = await (
      _readServices(),
      _readTurns(now),
      _diagnostics.read(
        mode: _serverMode,
        outcome: _serverView ? _outcome : null,
      ),
    ).wait;
    if (!mounted) return;
    setState(() {
      if (_checkedAt == null && (server?.number('turn_count') ?? 0) > 0) {
        _serverView = true;
      }
      _services = services;
      _turns = turns;
      _serverWindow = server;
      _checkedAt = DateTime.now();
      _loading = false;
    });
  }

  void _switchSource(bool server) {
    if (_loading || _serverView == server) return;
    setState(() {
      _serverView = server;
      _outcome = null;
    });
    if (server) _refresh();
  }

  void _filterOutcome(String? outcome) {
    setState(() => _outcome = outcome);
    if (_serverView) _refresh();
  }

  void _filterMode(String? mode) {
    setState(() => _serverMode = mode);
    _refresh();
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
    final turns = _turns
        ?.where(
          (turn) =>
              (_localSource == null || turn.source == _localSource) &&
              (_outcome == null || turn.status.name == _outcome),
        )
        .toList();
    final services = _services;
    final wide = MediaQuery.sizeOf(context).width >= 740;
    final section = _serverView ? _serverWindow?.turns.length : turns?.length;
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: '返回对话',
          onPressed: Navigator.canPop(context)
              ? () => Navigator.pop(context)
              : null,
        ),
        title: Row(
          children: [
            const Flexible(
              child: Text('运行体检', overflow: TextOverflow.ellipsis),
            ),
            const SizedBox(width: 12),
            _StatusMark('只读', colors.primary),
          ],
        ),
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
                      wide ? 24 : 16,
                      20,
                      wide ? 24 : 16,
                      36,
                    ),
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 1440),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            _SectionTitle(
                              '最近 7 天',
                              '更新于 ${_time(_checkedAt!)}',
                            ),
                            const SizedBox(height: 10),
                            SegmentedButton<bool>(
                              showSelectedIcon: false,
                              segments: const [
                                ButtonSegment(
                                  value: false,
                                  label: Text('本浏览器回合'),
                                ),
                                ButtonSegment(
                                  value: true,
                                  label: Text('服务端诊断'),
                                ),
                              ],
                              selected: {_serverView},
                              onSelectionChanged: _loading
                                  ? null
                                  : (value) => _switchSource(value.single),
                            ),
                            const SizedBox(height: 16),
                            if (_serverView)
                              _ServerOverview(_serverWindow)
                            else
                              _MetricGrid(turns),
                            const SizedBox(height: 8),
                            Text(
                              _serverView
                                  ? '统计资料问答、教学追问，以及读取资料生成摘要、计划和考题的回合'
                                  : '覆盖本浏览器已保存的会话回合',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                            const SizedBox(height: 16),
                            _HealthPanel(
                              child: ExpansionTile(
                                initiallyExpanded: _servicesOpen,
                                onExpansionChanged: (value) =>
                                    _servicesOpen = value,
                                title: Wrap(
                                  spacing: 12,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    Text(_serverView ? '服务端诊断' : '本浏览器记录'),
                                    Text(
                                      services?.every(
                                                (item) => item.status == 'ok',
                                              ) ==
                                              true
                                          ? '服务检查正常'
                                          : '服务有待检查项',
                                      style: theme.textTheme.bodySmall,
                                    ),
                                  ],
                                ),
                                children: [
                                  _ServiceList([
                                    ...?services,
                                    if (_turns != null)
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
                                ],
                              ),
                            ),
                            const SizedBox(height: 24),
                            _SectionTitle(
                              '回合明细',
                              section == null
                                  ? null
                                  : '最新 ${math.min(section, 50)} 条',
                            ),
                            const SizedBox(height: 10),
                            Wrap(
                              spacing: 10,
                              runSpacing: 8,
                              children: [
                                if (_serverView)
                                  _FilterChoice(
                                    label: '模式',
                                    value: _serverMode,
                                    choices: const {
                                      'material': '资料问答',
                                      'study': '资料学习',
                                    },
                                    onChanged: _loading ? null : _filterMode,
                                  )
                                else
                                  _FilterChoice(
                                    label: '输入',
                                    value: _localSource?.name,
                                    choices: const {
                                      'text': '文字',
                                      'voice': '语音',
                                    },
                                    onChanged: (source) => setState(() {
                                      _localSource = source == null
                                          ? null
                                          : TurnSource.values.byName(source);
                                    }),
                                  ),
                                _FilterChoice(
                                  label: '结果',
                                  value: _outcome,
                                  choices: const {
                                    'completed': '已完成',
                                    'failed': '失败',
                                    'cancelled': '已取消',
                                  },
                                  onChanged: _loading ? null : _filterOutcome,
                                ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            _HealthPanel(
                              child: _serverView
                                  ? _ServerTable(
                                      _serverWindow?.turns,
                                      onOpen: (turn) => _openDetail(
                                        id: turn.value('turn_id'),
                                        server: turn,
                                      ),
                                    )
                                  : _TurnList(
                                      turns?.take(50).toList(),
                                      onOpen: (turn) => _openDetail(
                                        id: turn.turnId,
                                        local: turn,
                                      ),
                                    ),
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

  Future<void> _openDetail({
    required String? id,
    ConversationTurnMetric? local,
    DiagnosticTurn? server,
  }) async {
    final detail = id == null ? null : _diagnostics.detail(id);
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('本轮详情'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 580),
          child: _TurnDetail(
            id: id,
            local: local,
            server: server,
            detail: detail,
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
    return Material(
      clipBehavior: Clip.antiAlias,
      color: highlighted
          ? Color.alphaBlend(
              colors.primary.withValues(alpha: 0.055),
              colors.surface,
            )
          : colors.surface,
      shape: RoundedRectangleBorder(
        side: BorderSide(color: colors.outlineVariant),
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
                            'voice_configuration' => Icons.mic_outlined,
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
  const _TurnList(this.turns, {required this.onOpen});

  final List<ConversationTurnMetric>? turns;
  final ValueChanged<ConversationTurnMetric> onOpen;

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
                    InkWell(
                      onTap: () => onOpen(turn),
                      child: Padding(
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
                    onSelectChanged: (_) => onOpen(turn),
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
              showCheckboxColumn: false,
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

class _FilterChoice extends StatelessWidget {
  const _FilterChoice({
    required this.label,
    required this.value,
    required this.choices,
    required this.onChanged,
  });

  final String label;
  final String? value;
  final Map<String, String> choices;
  final ValueChanged<String?>? onChanged;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 155,
    child: InputDecorator(
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
        contentPadding: const EdgeInsets.fromLTRB(12, 1, 10, 1),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: value ?? '',
          isExpanded: true,
          onChanged: onChanged == null
              ? null
              : (item) => onChanged!(item == '' ? null : item),
          items: [
            const DropdownMenuItem(value: '', child: Text('全部')),
            for (final item in choices.entries)
              DropdownMenuItem(value: item.key, child: Text(item.value)),
          ],
        ),
      ),
    ),
  );
}

class _ServerOverview extends StatelessWidget {
  const _ServerOverview(this.window);
  final DiagnosticWindow? window;

  @override
  Widget build(BuildContext context) {
    final report = window;
    if (report == null) {
      return const _HealthPanel(
        child: _EmptyState('服务端诊断暂不可用，可以刷新重试。', unavailable: true),
      );
    }
    final calls = report.number('tool_calls');
    final toolFailures = report.number('tool_failures') ?? 0;
    final toolFinished = report.number('tool_finished') ?? 0;
    final completed = report.number('completed_count') ?? 0;
    final failed = report.number('failed_count') ?? 0;
    final knownUsage = report.number('usage_calls') ?? 0;
    final modelCalls = report.number('model_calls') ?? 0;
    final measures = [
      (
        '回合数',
        _number(report.number('turn_count')),
        '生成失败 ${_rate(failed, completed + failed)} · $failed / ${completed + failed}',
      ),
      ('工具调用', _number(calls), '实际执行次数'),
      (
        '工具失败率',
        _rate(toolFailures, toolFinished),
        '失败 $toolFailures / 结束 $toolFinished',
      ),
      ('平均查证耗时', _timeValue(report.number('avg_ms')), '完成回合 · $completed 条'),
      ('P95 查证耗时', _timeValue(report.number('p95_ms')), '完成回合 · $completed 条'),
      (
        'Token 输入／输出',
        knownUsage == 0
            ? '未采集'
            : '${_number(report.number('input_tokens'))} / ${_number(report.number('output_tokens'))}',
        '已回传用量 $knownUsage / $modelCalls 次',
      ),
    ];
    return LayoutBuilder(
      builder: (context, space) {
        const gap = 12.0;
        final columns = space.maxWidth >= 1080
            ? 6
            : space.maxWidth >= 600
            ? 3
            : 2;
        final width = (space.maxWidth - (columns - 1) * gap) / columns;
        return Column(
          children: [
            for (var start = 0; start < measures.length; start += columns) ...[
              if (start > 0) const SizedBox(height: gap),
              IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (
                      var i = start;
                      i < math.min(start + columns, measures.length);
                      i++
                    ) ...[
                      if (i > start) const SizedBox(width: gap),
                      SizedBox(
                        width: width,
                        child: _HealthPanel(child: _Measure(measures[i])),
                      ),
                    ],
                  ],
                ),
              ),
            ],
            if (report.models.isNotEmpty)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  icon: const Icon(Icons.analytics_outlined, size: 18),
                  label: const Text('按模型查看 Token'),
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (context) => AlertDialog(
                      scrollable: true,
                      title: const Text('模型 Token 用量'),
                      content: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final model in report.models) ...[
                            Text(
                              model['model'] == '-'
                                  ? '模型名未采集'
                                  : '${model['model']}',
                            ),
                            Text(
                              model['usage_calls'] == 0
                                  ? 'Token 未采集'
                                  : '输入 ${model['input_tokens']} · 输出 ${model['output_tokens']}',
                            ),
                            Text(
                              '已回传用量 ${model['usage_calls']} / ${model['model_calls']} 次',
                            ),
                            const Divider(),
                          ],
                        ],
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('关闭'),
                        ),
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

class _ServerTable extends StatelessWidget {
  const _ServerTable(this.turns, {required this.onOpen});
  final List<DiagnosticTurn>? turns;
  final ValueChanged<DiagnosticTurn> onOpen;

  @override
  Widget build(BuildContext context) {
    final items = turns ?? [];
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return LayoutBuilder(
      builder: (context, space) {
        final wide = space.maxWidth >= 850;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (wide)
              ColoredBox(
                color: colors.primary.withValues(alpha: .06),
                child: _serverColumns(const [
                  '时间',
                  '模式',
                  '会话',
                  '状态',
                  '工具／失败',
                  '耗时',
                  'Token 入／出',
                  '错误码',
                ], style: theme.textTheme.labelLarge),
              ),
            if (items.isEmpty)
              _EmptyState(
                turns == null ? '无法读取服务端回合记录' : '最近 7 天暂无符合条件的回合',
                unavailable: turns == null,
              )
            else if (wide)
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 430),
                child: ListView.separated(
                  primary: false,
                  shrinkWrap: true,
                  padding: EdgeInsets.zero,
                  itemCount: items.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (_, index) {
                    final turn = items[index];
                    return InkWell(
                      onTap: () => onOpen(turn),
                      child: _serverColumns([
                        _serverTime(turn),
                        turn.mode,
                        _short(turn.value('conversation_id')),
                        turn.status,
                        '${_number(turn.number('tool_calls'))} / ${_number(turn.number('tool_failures'))}',
                        _timeValue(turn.number('elapsed_ms')),
                        _turnTokens(turn),
                        turn.value('outcome') == 'failed'
                            ? turn.value('status') ?? '—'
                            : '—',
                      ], style: theme.textTheme.bodySmall),
                    );
                  },
                ),
              )
            else
              for (final (index, turn) in items.indexed) ...[
                if (index > 0) const Divider(height: 1),
                ListTile(
                  onTap: () => onOpen(turn),
                  title: Text('${turn.mode} · ${turn.status}'),
                  subtitle: Text(
                    '${_serverTime(turn)} · ${_timeValue(turn.number('elapsed_ms'))}',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                ),
              ],
          ],
        );
      },
    );
  }

  Widget _serverColumns(List<String> fields, {required TextStyle? style}) =>
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
        child: Row(
          children: [
            for (final (index, field) in fields.indexed)
              Expanded(
                flex: index == 0 || index == 7 ? 3 : 2,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    field,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: {4, 5, 6}.contains(index)
                        ? TextAlign.right
                        : TextAlign.start,
                    style: style?.copyWith(
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
}

class _TurnDetail extends StatelessWidget {
  const _TurnDetail({required this.id, this.local, this.server, this.detail});
  final String? id;
  final ConversationTurnMetric? local;
  final DiagnosticTurn? server;
  final Future<DiagnosticTurn?>? detail;

  @override
  Widget build(BuildContext context) => FutureBuilder<DiagnosticTurn?>(
    future: detail,
    builder: (context, snapshot) {
      final observed = snapshot.data ?? server;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (id != null) SelectableText('回合 ID $id'),
          if (local case final turn?)
            Text(
              '本浏览器 · ${_source(turn)} · ${_status(turn)} · 生成 ${_elapsed(turn)}',
            ),
          const SizedBox(height: 8),
          if (observed case final turn?) ...[
            Text('服务端 · ${turn.mode} · ${turn.status}'),
            if (turn.status == '失败') Text('错误码 ${turn.value('status') ?? '—'}'),
            if (turn.value('operation_id') case final operation?)
              SelectableText('学习操作 ID $operation'),
            Text('查证总耗时 ${_timeValue(turn.number('elapsed_ms'))}'),
            Text(
              '工具调用 ${_number(turn.number('tool_calls'))} · 失败 ${_number(turn.number('tool_failures'))}',
            ),
            Text('Token 输入／输出 ${_turnTokens(turn)}'),
            if (turn.steps.isNotEmpty) const SizedBox(height: 8),
            for (final step in turn.steps) ...[
              const Divider(height: 14),
              Text(_stepLabel(step)),
              Text(
                _stepInfo(step),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ],
          if (snapshot.connectionState == ConnectionState.waiting)
            const LinearProgressIndicator()
          else if (snapshot.data == null)
            Text(server == null ? '本轮服务端诊断未采集或暂不可用。' : '步骤明细暂不可用。'),
        ],
      );
    },
  );
}

String _short(String? value) => value?.split('-').first ?? '—';
String _number(int? value) => value?.toString() ?? '—';
String _rate(int failure, int finished) =>
    finished == 0 ? '—' : '${(100 * failure / finished).toStringAsFixed(1)}%';
String _timeValue(int? value) => value == null ? '—' : _duration(value);
String _serverTime(DiagnosticTurn turn) {
  final value = DateTime.tryParse(turn.value('started_at') ?? '');
  return value == null ? '—' : _time(value.toLocal());
}

String _turnTokens(DiagnosticTurn turn) =>
    (turn.number('usage_calls') ?? 0) == 0
    ? '未采集'
    : '${_number(turn.number('input_tokens'))} / ${_number(turn.number('output_tokens'))}';

String _stepLabel(Map<String, dynamic> step) =>
    switch ((step['stage'], step['name'])) {
      ('work_order', _) => '准备本轮资料范围',
      ('tool', 'search_material') => '检索资料',
      ('tool', 'read_source') => '读取原文',
      ('tool', 'read_learning_material') => '读取学习资料',
      ('tool', _) => '工具请求',
      ('model', _) => '组织回答',
      ('verify', _) => '出处核验',
      _ => '记录步骤',
    };

String _stepInfo(Map<String, dynamic> step) {
  final status = switch ((step['disposition'], step['status'])) {
    ('cached', _) => '复用结果',
    ('rejected', _) => '请求被拒绝',
    ('limited' || 'retry_limited', _) => '已达到调用上限',
    (_, 'ok' || 'ready') => '完成',
    (_, 'empty') => '无命中',
    (_, 'cancelled') => '已取消',
    (_, final value) => '异常 ${value ?? '—'}',
  };
  final elapsed = step['elapsed_ms'];
  final name = step['name'];
  final input = step['input_tokens'];
  final output = step['output_tokens'];
  return [
    status,
    if (elapsed is int) _duration(elapsed),
    if (name is String && name != '-' && step['stage'] != 'tool') name,
    if (input is int && output is int) 'Token $input / $output',
  ].join(' · ');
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
