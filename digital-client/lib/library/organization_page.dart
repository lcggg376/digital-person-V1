import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import 'controller.dart';
import 'source_location.dart';

List<Map<String, dynamic>> _rows(Object? value) =>
    List<Map<String, dynamic>>.from(value as List? ?? const []);

const _classificationLabels = {'subject': '学科', 'course': '课程', 'topic': '主题'};
const _relationshipLabels = {
  'prerequisite': '前置于',
  'contains': '包含',
  'related': '相关',
};

const _suggestionKinds = {
  'classification': '分类建议',
  'chapter': '整理章节',
  'summary': '章节概要',
  'point': '知识点',
  'relation': '知识关系',
};

bool _inProgress(Map<String, dynamic> job) =>
    job['status'] == 'queued' || job['status'] == 'running';

Iterable<String> _chapterIds(Map<String, dynamic> item) {
  final ids = item['chapter_ids'];
  if (ids is List) return ids.whereType<String>();
  return [if (item['chapter_id'] case final String id) id];
}

String _sourceLabel(Map<String, dynamic> source) {
  final locator = source['locator'] as Map<String, dynamic>?;
  final label = locator == null ? '' : sourceLocation(locator);
  final start = source['start_offset'];
  final end = source['end_offset'];
  return [
    label.isEmpty ? '原文位置' : label,
    if (start is int && end is int && start >= 0 && end > start)
      '第 ${start + 1}–$end 字符',
  ].join(' · ');
}

class OrganizationPage extends StatefulWidget {
  const OrganizationPage({
    super.key,
    required this.library,
    this.documentId,
    this.embedded = false,
  });

  final LibraryController library;
  final String? documentId;
  final bool embedded;

  @override
  State<OrganizationPage> createState() => _OrganizationPageState();
}

class _OrganizationPageState extends State<OrganizationPage> {
  Map<String, dynamic> _data = {};
  String? _scope;
  String? _filter;
  String? _error;
  bool _loading = true;
  bool _saving = false;
  bool _stopping = false;
  bool _showAccepted = false;
  bool _scopeUnavailable = false;
  bool _detailNeedsRefresh = false;
  int _revision = 0;
  Timer? _poll;
  final _requestIds = <String?, String>{};

  String get _route => widget.documentId == null
      ? 'organization'
      : 'organization/${widget.documentId}';
  List<Map<String, dynamic>> get _jobs => _rows(_data['jobs']);

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  void _schedulePoll() {
    _poll?.cancel();
    if (_saving) return;
    if (_detailNeedsRefresh) {
      _poll = Timer(const Duration(seconds: 2), () => _load(quiet: true));
      return;
    }
    final job = _jobs.where(_inProgress).firstOrNull;
    if (job != null) {
      _poll = Timer(
        const Duration(seconds: 2),
        () => _pollJob(job['id'] as String),
      );
    }
  }

  void _updateJob(Map<String, dynamic> job) {
    setState(() {
      _error = null;
      _detailNeedsRefresh = !_inProgress(job);
      _data = {
        ..._data,
        'jobs': [job, ..._jobs.where((old) => old['id'] != job['id'])],
      };
    });
  }

  Future<void> _pollJob(String id) async {
    final revision = ++_revision;
    try {
      final job = await widget.library.request('GET', '$_route/jobs/$id');
      if (!mounted || revision != _revision) return;
      final previous = _jobs.firstWhere((entry) => entry['id'] == id);
      if (_error != null ||
          const [
            'status',
            'total_batches',
            'completed_batches',
            'incomplete_batches',
          ].any((field) => job[field] != previous[field])) {
        _updateJob(job);
      }
      if (!_inProgress(job)) {
        await _load(quiet: true);
        return;
      }
    } catch (error) {
      if (mounted && revision == _revision) setState(() => _error = '$error');
    }
    if (mounted && revision == _revision) _schedulePoll();
  }

  Future<void> _load({bool quiet = false}) async {
    _poll?.cancel();
    final revision = ++_revision;
    setState(() {
      _loading = !quiet && _data.isEmpty;
      if (!quiet) _error = null;
    });
    try {
      final data = await widget.library.request('GET', _route);
      if (mounted && revision == _revision) {
        setState(() {
          if (_data.isEmpty && data['document']?['deleted'] == true) {
            _showAccepted = true;
          }
          _data = data;
          _detailNeedsRefresh = false;
          _error = null;
          if (_scope != null &&
              !_rows(data['chapters']).any(
                (chapter) =>
                    chapter['id'] == _scope && chapter['available'] == true,
              )) {
            _scope = null;
            _scopeUnavailable = true;
          }
        });
      }
    } catch (error) {
      if (mounted && revision == _revision) setState(() => _error = '$error');
    } finally {
      if (mounted && revision == _revision) {
        setState(() => _loading = false);
        _schedulePoll();
      }
    }
  }

  Future<String?> _mutate(
    Future<void> Function() action, {
    bool reload = true,
    bool stopping = false,
  }) async {
    if (_saving || _detailNeedsRefresh) return '请等待当前操作完成';
    _poll?.cancel();
    _revision++;
    setState(() {
      _saving = true;
      _stopping = stopping;
      _error = null;
    });
    try {
      await action();
      if (mounted && reload) await _load(quiet: true);
      return null;
    } catch (error) {
      return '$error';
    } finally {
      if (mounted) {
        setState(() {
          _saving = false;
          _stopping = false;
        });
        _schedulePoll();
      }
    }
  }

  Future<void> _start() async {
    final chapter = _scope;
    final requestId = _requestIds.putIfAbsent(chapter, () => const Uuid().v4());
    final error = await _mutate(() async {
      final job = await widget.library.request(
        'POST',
        '$_route/jobs',
        body: {'chapter_id': chapter, 'request_id': requestId},
      );
      _requestIds.remove(chapter);
      await _syncJob(job);
    }, reload: false);
    if (mounted && error != null) setState(() => _error = error);
  }

  Future<void> _syncJob(Map<String, dynamic> job) async {
    if (!mounted) return;
    _updateJob(job);
    if (!_inProgress(job)) await _load(quiet: true);
  }

  Future<void> _stop(String id) async {
    final error = await _mutate(
      () async {
        final job = await widget.library.request(
          'POST',
          '$_route/jobs/$id/stop',
        );
        if (mounted && _scope != job['chapter_id']) {
          setState(() {
            _scope = job['chapter_id'] as String?;
            _scopeUnavailable = false;
          });
        }
        await _syncJob(job);
      },
      reload: false,
      stopping: true,
    );
    if (mounted && error != null) setState(() => _error = error);
  }

  Future<String?> _review(String id, Map<String, dynamic> change) =>
      _mutate(() async {
        await widget.library.request(
          'PATCH',
          '$_route/suggestions/$id',
          body: change,
        );
      });

  Future<void> _decide(String id, String action) async {
    final error = await _review(id, {'action': action});
    if (mounted && error != null) setState(() => _error = error);
  }

  void _edit(
    Map<String, dynamic> suggestion,
    Map<String, String> acceptedPoints,
  ) {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _EditSuggestion(
        suggestion: suggestion,
        document: _data['document'] as Map<String, dynamic>,
        acceptedPoints: acceptedPoints,
        onSave: (change) => _review(suggestion['id'] as String, change),
        onSource: _preview,
      ),
    );
  }

  Future<void> _openDocument(String id) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => InheritedTheme.captureAll(
          context,
          OrganizationPage(library: widget.library, documentId: id),
        ),
      ),
    );
    if (mounted) await _load();
  }

  Future<void> _preview(Map<String, dynamic> source) async {
    final id = source['block_id'];
    if (source['available'] != true || id is! String) return;
    final request = widget.library.request(
      'GET',
      'documents/${widget.documentId}/content',
      query: {'blockId': id, 'limit': 1},
    );
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('原文'),
        content: SizedBox(
          width: 540,
          child: FutureBuilder(
            future: request,
            builder: (context, snapshot) {
              if (snapshot.hasError) return Text('${snapshot.error}');
              if (!snapshot.hasData) return const LinearProgressIndicator();
              final block = _rows(snapshot.data?['items'])
                  .where((block) => block['id'] == id)
                  .firstOrNull;
              if (block == null) return const Text('来源已失效');
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _sourceLabel(source),
                    style: Theme.of(context).textTheme.labelLarge,
                  ),
                  const SizedBox(height: 12),
                  SelectableText(block['text'] as String),
                ],
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('返回审核'),
          ),
        ],
      ),
    );
  }

  Widget _chapterPicker(
    Map<String, String> choices,
    String? selected, {
    required String label,
    required String all,
    required ValueChanged<String?>? onChanged,
  }) => InputDecorator(
    decoration: InputDecoration(labelText: label),
    child: DropdownButtonHideUnderline(
      child: DropdownButton<String>(
        isExpanded: true,
        value: choices.containsKey(selected) ? selected : '',
        onChanged: onChanged == null
            ? null
            : (value) => onChanged(value == '' ? null : value),
        items: [
          DropdownMenuItem(value: '', child: Text(all)),
          for (final choice in choices.entries)
            DropdownMenuItem(
              value: choice.key,
              child: Text(choice.value, overflow: TextOverflow.ellipsis),
            ),
        ],
      ),
    ),
  );

  String _chapterLabel(
    List<Map<String, dynamic>> chapters,
    Map<String, dynamic> chapter,
  ) {
    final matches = chapters
        .where((other) => other['title'] == chapter['title'])
        .toList();
    final title = chapter['title'] as String;
    if (matches.length <= 1) return title;
    return '$title（第 ${matches.indexOf(chapter) + 1} 处）';
  }

  List<Widget> _batchReport(
    Map<String, dynamic> job, {
    required bool deleted,
    String? verification,
  }) {
    final total = job['total_batches'];
    final completed = job['completed_batches'];
    final incomplete = job['incomplete_batches'];
    final failures = _rows(job['batches'])
        .where((batch) => batch['status'] == 'incomplete');
    return [
      const SizedBox(height: 12),
      Text('本轮整份整理', style: Theme.of(context).textTheme.titleSmall),
      Text('全文 $total 批，完成 $completed 批，$incomplete 批未完成'),
      if (verification != null) Text(verification),
      if (failures.isNotEmpty) ...[
        const SizedBox(height: 8),
        Text('未完成批次', style: Theme.of(context).textTheme.titleSmall),
        for (final batch in failures)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    [
                      if (batch['chapter_title'] case final String title)
                        if (title.isNotEmpty) title,
                      if (batch['chapter_number'] case final int number)
                        '第 $number 批（全文第 ${batch['number']} 批）'
                      else
                        '全文第 ${batch['number']} 批',
                    ].join(' · '),
                  ),
                  Text('${batch['stage']} · ${batch['reason']}'),
                  for (final source in _rows(batch['sources']))
                    _sourceLink(
                      source,
                      availableLabel: '批次原文',
                      allowOpen: !deleted,
                    ),
                ],
              ),
            ),
          ),
      ],
    ];
  }

  List<Widget> _documentView(Map<String, dynamic> document) {
    final chapters = _rows(_data['chapters']);
    final suggestions = _rows(_data['suggestions']);
    final deleted = document['deleted'] == true;
    final canGenerate = !deleted && document['status'] == 'ready';
    final generating = _jobs.any(_inProgress);
    final activeJob = _jobs.where(_inProgress).firstOrNull;
    final selectedJob = _jobs
        .where((job) => job['chapter_id'] == _scope)
        .firstOrNull;
    final hasBatchReport =
        selectedJob != null &&
        _scope == null &&
        selectedJob['total_batches'] is int &&
        selectedJob['completed_batches'] is int &&
        selectedJob['incomplete_batches'] is int;
    final verifiedCount = selectedJob?['verified_count'];
    final candidateCount = selectedJob?['candidate_count'];
    final hasVerificationSummary =
        selectedJob?['status'] == 'succeeded' &&
        verifiedCount is int &&
        candidateCount is int &&
        verifiedCount >= 0 &&
        verifiedCount <= candidateCount;
    final chapterLabels = {
      for (final chapter in chapters)
        chapter['id'] as String: _chapterLabel(chapters, chapter),
      for (final suggestion in suggestions)
        if (suggestion['kind'] == 'chapter' &&
            suggestion['status'] == 'accepted')
          suggestion['id'] as String: suggestion['title'] as String,
    };
    final activeFilter = chapterLabels.containsKey(_filter) ? _filter : null;
    final visible = suggestions.where(
      (item) =>
          item['status'] == (_showAccepted ? 'accepted' : 'pending') &&
          (activeFilter == null ||
              _chapterIds(item).contains(activeFilter) ||
              (item['kind'] == 'chapter' && item['id'] == activeFilter)),
    );
    final acceptedPoints = {
      for (final item in suggestions)
        if (item['kind'] == 'point' && item['status'] == 'accepted')
          item['id'] as String: item['title'] as String,
    };
    return [
      Text(
        document['display_name'] as String,
        style: Theme.of(context).textTheme.titleLarge,
      ),
      if (deleted) const Text('资料已删除 · 已保存的整理成果'),
      if (chapters.isNotEmpty) ...[
        const SizedBox(height: 12),
        Text('原文目录', style: Theme.of(context).textTheme.titleSmall),
        Text(
          chapters.map((chapter) => chapterLabels[chapter['id']]).join(' · '),
        ),
        if (!deleted && chapters.any((chapter) => chapter['available'] != true))
          const Text('部分章节边界无法确认，可选择整理整份资料。'),
      ] else if (!deleted) ...[
        const SizedBox(height: 12),
        const Text('资料没有可识别的原文章节。整理整份资料时会生成主题章节建议。'),
      ],
      if (canGenerate) ...[
        const SizedBox(height: 12),
        _chapterPicker(
          {
            for (final chapter in chapters)
              if (chapter['available'] == true)
                chapter['id'] as String: chapterLabels[chapter['id']]!,
          },
          _scope,
          label: '整理范围',
          all: '整份资料',
          onChanged: _saving || generating
              ? null
              : (value) => setState(() {
                  _scope = value;
                  _scopeUnavailable = false;
                }),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          children: [
            FilledButton.icon(
              onPressed:
                  _saving ||
                      generating ||
                      _scopeUnavailable ||
                      _detailNeedsRefresh
                  ? null
                  : _start,
              icon: const Icon(Icons.auto_awesome_outlined),
              label: Text(selectedJob?['status'] == 'failed' ? '重试整理' : '开始整理'),
            ),
            if (activeJob != null)
              OutlinedButton.icon(
                onPressed: _saving || _detailNeedsRefresh
                    ? null
                    : () => _stop(activeJob['id'] as String),
                icon: const Icon(Icons.stop_circle_outlined),
                label: Text(_stopping ? '正在停止…' : '停止整理'),
              ),
          ],
        ),
        if (_scopeUnavailable) const Text('上次选择的章节已失效，请重新选择整理范围。'),
        if (selectedJob?['status'] == 'stopped') const Text('整理已停止'),
        if (_detailNeedsRefresh)
          const Text('正在同步整理结果…')
        else if (activeJob != null) ...[
          const SizedBox(height: 8),
          Text(activeJob['status'] == 'queued' ? '等待整理' : '正在整理，可以先查看已有成果。'),
        ] else if (selectedJob?['status'] == 'failed')
          Text(selectedJob?['message'] as String? ?? '整理失败，请重试。'),
        if (!hasBatchReport && hasVerificationSummary && candidateCount > 0)
          Text(
            '建议核对：已通过 $verifiedCount/$candidateCount，待核对 ${candidateCount - verifiedCount}',
          ),
      ] else if (!deleted)
        const Text('正文与索引准备完成后可以开始整理。'),
      if (hasBatchReport)
        ..._batchReport(
          selectedJob,
          deleted: deleted,
          verification: hasVerificationSummary
              ? _verificationSummary(verifiedCount, candidateCount)
              : null,
        ),
      const SizedBox(height: 16),
      Wrap(
        spacing: 8,
        children: [
          ChoiceChip(
            label: const Text('待审核'),
            selected: !_showAccepted,
            onSelected: (_) => setState(() => _showAccepted = false),
          ),
          ChoiceChip(
            label: const Text('已确认'),
            selected: _showAccepted,
            onSelected: (_) => setState(() => _showAccepted = true),
          ),
        ],
      ),
      if (chapterLabels.isNotEmpty) ...[
        const SizedBox(height: 12),
        _chapterPicker(
          chapterLabels,
          activeFilter,
          label: '按章节查看',
          all: '全部章节',
          onChanged: (value) => setState(() => _filter = value),
        ),
      ],
      const SizedBox(height: 8),
      if (visible.isEmpty && !_detailNeedsRefresh)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 16),
          child: Text(_showAccepted ? '暂无已确认的内容。' : '暂无待审核的建议。'),
        ),
      for (final suggestion in visible)
        _suggestionCard(suggestion, chapterLabels, acceptedPoints),
    ];
  }

  Widget _suggestionCard(
    Map<String, dynamic> item,
    Map<String, String> chapterLabels,
    Map<String, String> acceptedPoints,
  ) {
    final kind = item['kind'];
    final verification = item['verification_status'];
    // Missing status is a legacy response; unknown new statuses must not become
    // directly acceptable suggestions.
    final unverified =
        verification != null &&
        verification != 'legacy' &&
        verification != 'verified';
    final relation = item['relation'] as Map<String, dynamic>?;
    final classification = item['classification'] as Map<String, dynamic>?;
    final waitingForPoints =
        relation != null &&
        !(acceptedPoints.containsKey(relation['from']) &&
            acceptedPoints.containsKey(relation['to']));
    final chapters = _chapterIds(item)
        .map((id) => chapterLabels[id])
        .whereType<String>();
    return Card(
      key: ValueKey<String>(item['id'] as String),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              [_suggestionKinds[kind] ?? '整理建议', ...chapters].join(' · '),
              style: Theme.of(context).textTheme.labelMedium,
            ),
            const SizedBox(height: 4),
            if (unverified) ...[
              Text('待核对原文', style: Theme.of(context).textTheme.titleMedium),
              const Text('该建议尚未通过原文核对。请查看原文和出处，暂不能接受为已确认知识。'),
              if (kind == 'relation' &&
                  _rows(item['sources']).any(
                    (source) => source['context_type'] == 'relation_endpoint',
                  ))
                const Text('以下为关联知识点的原文，不代表已证实它们之间的关系。'),
            ] else
              Text(
                item['title'] as String,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            if (!unverified && relation != null)
              Text(
                [
                  if (relation['from_title'] != null) relation['from_title'],
                  _relationshipLabels[relation['type']] ?? '相关',
                  if (relation['to_title'] != null) relation['to_title'],
                ].join(' · '),
              ),
            if (!unverified && classification != null)
              for (final label in _classificationLabels.entries)
                if (classification.containsKey(label.key))
                  Text(
                    '${label.value}：${classification[label.key] == '' ? '清除分类' : classification[label.key]}',
                  ),
            if (unverified)
              ..._rows(item['sources'])
                  .map((source) => _sourceLink(source, unverified: true))
            else
              ..._bodyAndSources(item),
            if (!unverified &&
                (item['personal_note'] as String? ?? '').isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: SelectableText('个人补充\n${item['personal_note']}'),
              ),
            if (item['status'] == 'pending') ...[
              if (waitingForPoints) const Text('两端的知识点确认后才能确认这条关系。'),
              Wrap(
                spacing: 8,
                children: [
                  FilledButton(
                    onPressed:
                        _saving ||
                            _detailNeedsRefresh ||
                            waitingForPoints ||
                            unverified
                        ? null
                        : () => _decide(item['id'] as String, 'accept'),
                    child: const Text('接受'),
                  ),
                  OutlinedButton(
                    onPressed:
                        _saving ||
                            _detailNeedsRefresh ||
                            unverified ||
                            (relation != null && acceptedPoints.length < 2)
                        ? null
                        : () => _edit(item, acceptedPoints),
                    child: const Text('修改后确认'),
                  ),
                  TextButton(
                    onPressed: _saving || _detailNeedsRefresh
                        ? null
                        : () => _decide(item['id'] as String, 'reject'),
                    child: const Text('拒绝'),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  List<Widget> _bodyAndSources(Map<String, dynamic> item) {
    final body = item['body'] as String? ?? '';
    final claims = body.split('\n');
    final indexed = <int, List<Map<String, dynamic>>>{};
    final unindexed = <Map<String, dynamic>>[];
    for (final source in _rows(item['sources'])) {
      final indices = source['claim_indices'];
      final valid = indices is List && source['supports_content'] != false
          ? indices
                .whereType<int>()
                .where((index) => index >= 0 && index < claims.length)
                .toSet()
          : const <int>{};
      if (body.isEmpty || valid.isEmpty) {
        unindexed.add(source);
      } else {
        for (final index in valid) {
          indexed.putIfAbsent(index, () => []).add(source);
        }
      }
    }
    return [
      if (body.isNotEmpty) const SizedBox(height: 6),
      if (body.isNotEmpty && indexed.isEmpty) SelectableText(body),
      if (indexed.isNotEmpty)
        for (final (index, claim) in claims.indexed) ...[
          SelectableText(claim),
          if (indexed[index] case final sources?) ...sources.map(_sourceLink),
        ],
      ...unindexed.map(_sourceLink),
    ];
  }

  Widget _sourceLink(
    Map<String, dynamic> source, {
    bool unverified = false,
    String? availableLabel,
    bool allowOpen = true,
  }) {
    final available =
        allowOpen &&
        source['available'] == true &&
        source['block_id'] is String;
    final status = available
        ? (availableLabel ??
              (unverified
                  ? '待核对出处'
                  : source['supports_content'] == false
                  ? '原建议出处'
                  : '原文依据'))
        : '来源已失效';
    final label = '$status · ${_sourceLabel(source)}';
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: available
          ? TextButton(onPressed: () => _preview(source), child: Text(label))
          : Text(label),
    );
  }

  List<Widget> _index() {
    final documents = _rows(_data['items']);
    return [
      if (!_loading && _error == null && documents.isEmpty)
        const Text('暂无可整理的资料。'),
      for (final document in documents)
        Card(
          child: ListTile(
            title: Text(document['display_name'] as String),
            subtitle: document['deleted'] == true
                ? const Text('资料已删除 · 查看整理成果')
                : null,
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _openDocument(document['id'] as String),
          ),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final document = _data['document'] as Map<String, dynamic>?;
    return Scaffold(
      appBar: widget.embedded
          ? null
          : AppBar(
              title: const Text('知识整理'),
              actions: [
                IconButton(
                  tooltip: '刷新整理结果',
                  onPressed: _saving ? null : _load,
                  icon: const Icon(Icons.refresh),
                ),
              ],
            ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 900),
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (widget.embedded)
                  Align(
                    alignment: Alignment.centerRight,
                    child: IconButton(
                      tooltip: '刷新整理结果',
                      onPressed: _saving ? null : _load,
                      icon: const Icon(Icons.refresh, size: 19),
                    ),
                  ),
                if (_loading || _saving) const LinearProgressIndicator(),
                if (_error != null)
                  Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                if (document != null) ..._documentView(document),
                if (widget.documentId == null) ..._index(),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

String _verificationSummary(int verified, int candidates) {
  if (candidates == 0) return '共 0 条建议，无建议可核对';
  final decimal = (100 * verified / candidates).toStringAsFixed(1);
  final percentage = decimal.endsWith('.0')
      ? decimal.substring(0, decimal.length - 2)
      : decimal;
  return '共 $candidates 条建议，核对通过 $verified 条（$percentage%），待核对 ${candidates - verified} 条';
}

class _EditSuggestion extends StatefulWidget {
  const _EditSuggestion({
    required this.suggestion,
    required this.document,
    required this.acceptedPoints,
    required this.onSave,
    required this.onSource,
  });

  final Map<String, dynamic> suggestion;
  final Map<String, dynamic> document;
  final Map<String, String> acceptedPoints;
  final Future<String?> Function(Map<String, dynamic>) onSave;
  final ValueChanged<Map<String, dynamic>> onSource;

  @override
  State<_EditSuggestion> createState() => _EditSuggestionState();
}

class _EditSuggestionState extends State<_EditSuggestion> {
  late final Map<String, TextEditingController> _fields;
  late final Map<String, String> _initial;
  final _evidence = <String>{};
  String? _relationship;
  String? _from;
  String? _to;
  String? _error;
  bool _saving = false;
  bool _evidenceTouched = false;

  bool get _classification => widget.suggestion['kind'] == 'classification';
  bool get _relation => widget.suggestion['kind'] == 'relation';
  Map<String, dynamic> get _proposed =>
      widget.suggestion['classification'] as Map<String, dynamic>? ?? const {};
  Map<String, String?> get _selectedRelation => {
    'type': _relationship,
    'from': _from,
    'to': _to,
  };
  bool get _relationshipChanged {
    if (!_relation) return false;
    final original = widget.suggestion['relation'] as Map<String, dynamic>?;
    return _selectedRelation.entries.any(
      (field) => field.value != original?[field.key],
    );
  }

  @override
  void initState() {
    super.initState();
    final item = widget.suggestion;
    _initial = {
      if (_classification)
        for (final key in _classificationLabels.keys)
          key:
              (_proposed.containsKey(key)
                      ? _proposed[key]
                      : widget.document[key])
                  as String? ??
              ''
      else ...{
        'title': item['title'] as String? ?? '',
        'body': item['body'] as String? ?? '',
        'personal_note': item['personal_note'] as String? ?? '',
      },
    };
    _fields = _initial.map(
      (key, value) => MapEntry(key, TextEditingController(text: value)),
    );
    if (item['relation'] case final Map<String, dynamic> relation) {
      _relationship = relation['type'] as String?;
      if (widget.acceptedPoints.containsKey(relation['from'])) {
        _from = relation['from'] as String;
      }
      if (widget.acceptedPoints.containsKey(relation['to'])) {
        _to = relation['to'] as String;
      }
    }
  }

  @override
  void dispose() {
    for (final field in _fields.values) {
      field.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    final values = _fields.map(
      (key, controller) => MapEntry(
        key,
        controller.text == _initial[key]
            ? controller.text
            : controller.text.trim(),
      ),
    );
    final title = values['title'] ?? '';
    if (!_classification &&
        (title.trim().isEmpty || title.runes.length > 240)) {
      setState(() => _error = '标题须填写且不超过 240 字');
      return;
    }
    final bodyChanged = values['body'] != _initial['body'];
    final relationChanged = _relationshipChanged;
    if (relationChanged &&
        (_initial['body'] ?? '').trim().isNotEmpty &&
        !bodyChanged) {
      setState(() => _error = '请更新或清空旧说明，使它与修改后的关系一致。');
      return;
    }
    final titleChanged = values['title'] != _initial['title'];
    if (_relation &&
        (_relationship == null ||
            _from == null ||
            _to == null ||
            _from == _to)) {
      setState(() => _error = '请选择关系类型和两个不同的已确认知识点');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final error = await widget.onSave({
      'action': 'edit',
      if (_classification)
        'classification': {
          for (final entry in values.entries)
            if (_proposed.containsKey(entry.key) ||
                entry.value != _initial[entry.key])
              entry.key: entry.value,
        }
      else
        ...values,
      if (_evidenceTouched || titleChanged || bodyChanged || relationChanged)
        'evidence_ids': _evidence.toList(),
      if (relationChanged) 'relation': _selectedRelation,
    });
    if (!mounted) return;
    if (error == null) {
      Navigator.pop(context);
    } else {
      setState(() {
        _saving = false;
        _error = error;
      });
    }
  }

  Widget _relationshipField(
    Map<String, String> choices,
    String label,
    String? selected,
    ValueChanged<String?> onChanged,
  ) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: InputDecorator(
      decoration: InputDecoration(labelText: label),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          isExpanded: true,
          value: selected,
          hint: const Text('请选择'),
          onChanged: _saving
              ? null
              : (value) {
                  if (value != selected) onChanged(value);
                },
          items: [
            for (final choice in choices.entries)
              DropdownMenuItem(
                value: choice.key,
                child: Text(choice.value, overflow: TextOverflow.ellipsis),
              ),
          ],
        ),
      ),
    ),
  );

  void _changeRelation(VoidCallback applyChange) {
    setState(() {
      applyChange();
      _evidence.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final availableSources = _rows(widget.suggestion['sources']).where(
      (source) => source['available'] == true && source['block_id'] is String,
    );
    return PopScope(
      canPop: !_saving,
      child: AlertDialog(
        title: const Text('修改并确认建议'),
        scrollable: true,
        insetPadding: const EdgeInsets.all(12),
        content: SizedBox(
          width: 540,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_relation) ...[
                _relationshipField(
                  _relationshipLabels,
                  '关系类型',
                  _relationship,
                  (value) => _changeRelation(() => _relationship = value),
                ),
                _relationshipField(
                  widget.acceptedPoints,
                  '关系起点',
                  _from,
                  (value) => _changeRelation(() => _from = value),
                ),
                _relationshipField(
                  widget.acceptedPoints,
                  '关系终点',
                  _to,
                  (value) => _changeRelation(() => _to = value),
                ),
                TextButton.icon(
                  onPressed: _saving || _from == null || _to == null
                      ? null
                      : () => _changeRelation(() {
                          final previousFrom = _from;
                          _from = _to;
                          _to = previousFrom;
                        }),
                  icon: const Icon(Icons.swap_vert),
                  label: const Text('交换两端'),
                ),
                if (_relationshipChanged) const Text('请核对标题和说明，使它们与修改后的关系一致。'),
              ],
              for (final field in _fields.entries)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: TextField(
                    controller: field.value,
                    enabled: !_saving,
                    onChanged:
                        _classification ||
                            field.key == 'title' ||
                            field.key == 'body'
                        ? (_) {
                            if (_evidence.isNotEmpty) setState(_evidence.clear);
                          }
                        : null,
                    maxLines: field.key == 'body'
                        ? 5
                        : field.key == 'personal_note'
                        ? 3
                        : 1,
                    maxLength: _classification
                        ? 100
                        : field.key == 'title'
                        ? 240
                        : null,
                    decoration: InputDecoration(
                      labelText: const {
                        ..._classificationLabels,
                        'title': '标题',
                        'body': '内容',
                        'personal_note': '个人补充',
                      }[field.key],
                      helperText: _classification
                          ? (_proposed.containsKey(field.key) ? '建议变更' : '当前分类')
                          : null,
                    ),
                  ),
                ),
              if (availableSources.isNotEmpty)
                Text(
                  _classification ? '核对后，勾选仍支持所选分类的原文。' : '核对后，勾选仍然支持改写内容的原文。',
                ),
              for (final source in availableSources)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: _evidence.contains(source['block_id']),
                  onChanged: _saving
                      ? null
                      : (checked) => setState(() {
                          _evidenceTouched = true;
                          final id = source['block_id'] as String;
                          if (checked == true) {
                            _evidence.add(id);
                          } else {
                            _evidence.remove(id);
                          }
                        }),
                  title: Text(_sourceLabel(source)),
                  secondary: TextButton(
                    onPressed: () => widget.onSource(source),
                    child: const Text('查看原文'),
                  ),
                ),
              if (_error != null)
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _saving ? null : () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: _saving ? null : _save,
            child: Text(_saving ? '正在确认…' : '确认修改'),
          ),
        ],
      ),
    );
  }
}
