import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../demo_controller.dart';
import 'controller.dart';
import 'debug_search.dart';
import 'document_columns.dart';
import 'learning_progress.dart';
import 'learning_topics.dart';
import 'metadata.dart';
import 'organization_page.dart';
import 'reindex.dart';
import 'scope_dialog.dart';
import 'source_answer.dart';
import 'source_location.dart';
import 'status_badge.dart';
import 'upload_target.dart';
import '../learning/page.dart';

class LibraryPane extends StatefulWidget {
  const LibraryPane({
    super.key,
    required this.controller,
    required this.onClose,
    this.audioCleanupPending = false,
    this.onRetryAudio,
    this.onResumeWholeDocument,
    this.onAskAboutScope,
    this.onStartWholeDocument,
    this.showProgress = false,
    this.feedbackAudio,
  });
  final LibraryController controller;
  final VoidCallback onClose;
  final bool audioCleanupPending;
  final VoidCallback? onRetryAudio;
  final ResumeWholeDocument? onResumeWholeDocument;
  final Future<void> Function(Map<String, dynamic> scope)? onAskAboutScope;
  final Future<void> Function(String documentId, String parseVersion)?
  onStartWholeDocument;
  final bool showProgress;
  final DemoController? feedbackAudio;
  @override
  State<LibraryPane> createState() => _LibraryPaneState();
}

class _LibraryPaneState extends State<LibraryPane> {
  static const _desktopBreakpoint = 900.0;
  static const _workspaceMaxWidth = 1920.0;
  static const _desktopGutter = 24.0;

  LibraryController get c => widget.controller;
  double get _workspaceGutter =>
      MediaQuery.sizeOf(context).width >= _desktopBreakpoint
      ? _desktopGutter
      : 16;
  bool showCleanup = false;
  bool _openingConversation = false;
  bool _showSearch = false;
  bool _showDebug = false;
  late List<double> _documentColumnShares;
  final _query = TextEditingController();
  Map<String, dynamic>? _searchScope;
  List<Map<String, dynamic>>? _hits;
  int _searchRevision = 0;
  bool _searching = false;
  String? _searchError;

  @override
  void initState() {
    super.initState();
    _documentColumnShares = LibraryDocumentColumns.restoreShares();
    if (widget.showProgress) _openInitialProgress();
  }

  @override
  void didUpdateWidget(LibraryPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.showProgress && !oldWidget.showProgress) _openInitialProgress();
  }

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _selectSearchScope() async {
    final scope = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => ScopeDialog(library: c, documentsOnly: true),
    );
    if (!mounted || scope == null) return;
    setState(() {
      _searchRevision++;
      _searchScope = scope;
      _hits = null;
      _searchError = null;
      _searching = false;
    });
  }

  Future<void> _search() async {
    final scope = _searchScope;
    final query = _query.text.trim();
    if (scope == null || query.isEmpty || _searching) return;
    final revision = ++_searchRevision;
    setState(() {
      _searching = true;
      _hits = null;
      _searchError = null;
    });
    try {
      final result = await c.request(
        'POST',
        'search',
        body: {'query': query, 'scope': scope},
      );
      if (!mounted || revision != _searchRevision) return;
      setState(() => _hits = List<Map<String, dynamic>>.from(result['items']));
    } on LibraryException catch (error) {
      if (!mounted || revision != _searchRevision) return;
      setState(() {
        if (error.status == 404 || error.status == 409) {
          _searchScope = null;
          _searchError = '资料范围已失效，请重新选择';
        } else {
          _searchError = error.message;
        }
      });
    } catch (_) {
      if (!mounted || revision != _searchRevision) return;
      setState(() => _searchError = '暂时无法检索原文，请重试');
    } finally {
      if (mounted && revision == _searchRevision) {
        setState(() => _searching = false);
      }
    }
  }

  Future<void> _continueSearch() async {
    final scope = _searchScope;
    final ask = widget.onAskAboutScope;
    if (scope == null || ask == null || _openingConversation) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('用当前范围继续提问？'),
        content: ScopeSummary(library: c, scope: scope),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认范围'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    await _openConversation(() async {
      try {
        await c.request('POST', 'scopes/validate', body: scope);
      } on LibraryException catch (error) {
        if (mounted && (error.status == 404 || error.status == 409)) {
          setState(() {
            _searchRevision++;
            _searchScope = null;
            _searching = false;
            _hits = null;
            _searchError = '资料范围已失效，请重新选择';
          });
          return;
        }
        rethrow;
      }
      if (mounted) await ask(scope);
    });
  }

  void _openInitialProgress() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.showProgress) unawaited(openLearningRecords());
    });
  }

  Future<void> askAboutDocuments([Map<String, dynamic>? document]) async {
    final ask = widget.onAskAboutScope;
    if (ask == null || _openingConversation) return;
    final scope = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => ScopeDialog(library: c, document: document),
    );
    if (!mounted || scope == null) return;
    await _openConversation(() => ask(scope));
  }

  Future<void> startWholeDocument(Map<String, dynamic> document) async {
    final start = widget.onStartWholeDocument;
    if (start == null || _openingConversation) return;
    final documentId = document['id'] as String;
    final version = document['active_parse_version'] as String;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('开始整份资料学习？'),
        content: Text('《${document['display_name']}》'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认学习'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    await _openConversation(() => start(documentId, version));
  }

  Future<void> _openConversation(Future<void> Function() open) async {
    setState(() => _openingConversation = true);
    try {
      await open();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text('无法打开会话：$error')));
      }
    } finally {
      if (mounted) setState(() => _openingConversation = false);
    }
  }

  String stateName(dynamic value) =>
      const {
        'queued': '待处理',
        'running': '处理中',
        'ready': '就绪',
        'failed': '失败',
      }[value] ??
      '$value';
  String classification(dynamic value) =>
      (value == null || value == '') ? '未分类' : '$value';
  String courseLabel() {
    if (!c.filters.containsKey('course')) return '全部课程';
    final name = classification(c.filters['course']);
    return '课程：${name.length > 12 ? '${name.substring(0, 12)}…' : name}';
  }

  String timeLabel(dynamic value) {
    final date = DateTime.tryParse('$value');
    return date == null ? '' : '${date.toLocal()}'.split('.').first;
  }

  String shortId(dynamic id) {
    final s = '$id';
    return s.length > 8 ? s.substring(0, 8) : s;
  }

  Future<void> openOrganization([String? documentId]) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => OrganizationPage(library: c, documentId: documentId),
      ),
    );
    if (mounted) await c.refresh();
  }

  Future<void> openLearningRecords([
    String? documentId,
    String? chapterId,
  ]) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (routeContext) {
          if (chapterId != null) {
            return LearningPage(
              library: c,
              recordsOnly: true,
              documentId: documentId,
              chapterId: chapterId,
            );
          }
          final resume = widget.onResumeWholeDocument;
          return LearningProgressPage(
            library: c,
            documentId: documentId,
            feedbackAudio: widget.feedbackAudio,
            onResume: resume == null
                ? null
                : (document, record) async {
                    Navigator.of(routeContext).pop();
                    await resume(document, record);
                  },
          );
        },
      ),
    );
    if (mounted && c.documents.any((row) => row['status'] == 'ready')) {
      unawaited(c.refreshLearningSummaries());
    }
  }

  Future<void> openLearningTopics(Map<String, dynamic> document) =>
      Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => LearningTopicsPage(
            library: c,
            documentId: document['id'] as String,
            documentName: document['display_name'] as String,
          ),
        ),
      );

  Future<void> chooseChapterRecords(String documentId) async {
    try {
      final result = await c.request('GET', 'documents/$documentId/chapters');
      if (!mounted) return;
      final chapters = (result['items'] as List? ?? [])
          .whereType<Map>()
          .toList();
      final id = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('选择章节'),
          content: SizedBox(
            width: 380,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (chapters.isEmpty) const Text('这份资料没有可识别的章节'),
                  for (final chapter in chapters)
                    ListTile(
                      title: Text(
                        '${chapter['title'] ?? chapter['text'] ?? '章节'}',
                      ),
                      onTap: () => Navigator.pop(context, '${chapter['id']}'),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('返回'),
            ),
          ],
        ),
      );
      if (id != null && mounted) await openLearningRecords(documentId, id);
    } catch (e) {
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('章节加载失败：$e')));
    }
  }

  Future<void> editMetadata() async {
    final fields = {
      for (final key in ['display_name', 'subject', 'course', 'topic'])
        key: TextEditingController(text: c.selected?[key] ?? ''),
    };
    final tags = TextEditingController(
      text: readTags(c.selected?['tags']).join('，'),
    );
    var learningStatus =
        c.selected?['learning_status'] as String? ?? 'not_started';
    var saving = false;
    var failure = '';
    try {
      await showDialog<void>(
        context: context,
        builder: (dialog) => StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            insetPadding: const EdgeInsets.all(12),
            scrollable: true,
            title: const Text('编辑资料元数据'),
            content: SizedBox(
              width: 380,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final key in fields.keys)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: TextField(
                        controller: fields[key],
                        maxLength: key == 'display_name' ? 255 : 100,
                        decoration: InputDecoration(
                          labelText: const {
                            'display_name': '资料名称',
                            'subject': '学科',
                            'course': '课程',
                            'topic': '主题',
                          }[key],
                        ),
                      ),
                    ),
                  LibraryMetadataFields(
                    tags: tags,
                    status: learningStatus,
                    onStatus: (value) => learningStatus = value,
                    enabled: !saving,
                  ),
                  if (failure.isNotEmpty)
                    Text(
                      failure,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: saving ? null : () => Navigator.pop(dialog),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: saving
                    ? null
                    : () async {
                        final values = parseTags(tags.text);
                        if (tagProblem(values) case final problem?) {
                          setDialogState(() => failure = problem);
                          return;
                        }
                        setDialogState(() => saving = true);
                        await c.saveMetadata({
                          for (final entry in fields.entries)
                            entry.key: entry.value.text,
                          'tags': values,
                          'learning_status': learningStatus,
                        });
                        if (!dialog.mounted) return;
                        if (c.error.isEmpty) {
                          Navigator.pop(dialog);
                          return;
                        }
                        setDialogState(() {
                          saving = false;
                          failure = c.error;
                        });
                      },
                child: Text(saving ? '保存中…' : '保存'),
              ),
            ],
          ),
        ),
      );
    } finally {
      for (final field in fields.values) field.dispose();
      tags.dispose();
    }
  }

  Future<void> filters() async {
    final fields = {
      for (final key in ['subject', 'course', 'topic'])
        key: TextEditingController(text: c.filters[key] ?? ''),
    };
    final empty = {
      for (final key in fields.keys)
        key: c.filters.containsKey(key) && c.filters[key] == '',
    };
    try {
      final apply = await showDialog<bool>(
        context: context,
        builder: (dialog) => StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            insetPadding: const EdgeInsets.all(12),
            scrollable: true,
            title: const Text('筛选资料'),
            content: SizedBox(
              width: 380,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('留空表示全部；勾选“未分类”查找尚未填写该项的资料。'),
                  for (final key in fields.keys)
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: fields[key],
                            enabled: !empty[key]!,
                            decoration: InputDecoration(
                              labelText: const {
                                'subject': '学科',
                                'course': '课程',
                                'topic': '主题',
                              }[key],
                            ),
                          ),
                        ),
                        Checkbox(
                          value: empty[key],
                          onChanged: (value) =>
                              setDialogState(() => empty[key] = value!),
                        ),
                        const Text('未分类'),
                      ],
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialog, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialog, true),
                child: const Text('应用筛选'),
              ),
            ],
          ),
        ),
      );
      if (apply == true)
        await c.applyFilters({
          for (final key in fields.keys)
            if (empty[key]! || fields[key]!.text.trim().isNotEmpty)
              key: empty[key]! ? '' : fields[key]!.text.trim(),
        });
    } finally {
      for (final field in fields.values) field.dispose();
    }
  }

  Future<void> filterCourse() async {
    final field = TextEditingController(text: c.filters['course'] ?? '');
    try {
      final value = await showDialog<String>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('按课程筛选'),
          content: TextField(
            controller: field,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: '课程名称',
              helperText: '输入完整课程名称，留空显示全部课程',
            ),
            onSubmitted: (value) => Navigator.pop(dialog, value),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, field.text),
              child: const Text('应用'),
            ),
          ],
        ),
      );
      if (value != null) {
        final next = Map<String, dynamic>.from(c.filters)..remove('course');
        if (value.trim().isNotEmpty) next['course'] = value.trim();
        await c.applyFilters(next);
      }
    } finally {
      field.dispose();
    }
  }

  Future<void> confirmDelete(Map<String, dynamic> document) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        insetPadding: const EdgeInsets.all(12),
        scrollable: true,
        title: const Text('删除资料？'),
        content: Text(
          '“${document['display_name']}”将移出知识库，并清理文件和解析内容。正在处理的任务也会停止。'
          '已确认或修改过的内容仍可在知识整理中查看。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (confirmed == true) await c.deleteDocument(document['id']);
  }

  List<Widget> notices() => [
    if (widget.audioCleanupPending)
      Card(
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              const Text('停止音频尚未确认，语音暂不可用'),
              TextButton(
                onPressed: widget.onRetryAudio,
                child: const Text('重试停止'),
              ),
            ],
          ),
        ),
      ),
    if (c.busy && !c.uploading || c.loading) const LinearProgressIndicator(),
    if (c.pendingUpload != null && !c.uploading)
      Card(
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('上次上传结果尚未确认。查询只检查已有结果，不会重新上传。'),
              Wrap(
                children: [
                  TextButton(
                    onPressed: c.busy ? null : c.queryUpload,
                    child: const Text('查询上传结果'),
                  ),
                  TextButton(
                    onPressed: c.busy
                        ? null
                        : () => c.chooseAndUpload(resume: true),
                    child: const Text('重新提交同次上传'),
                  ),
                  TextButton(
                    onPressed: c.busy ? null : c.endUploadQuery,
                    child: const Text('结束此项查询'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    for (final id in c.pendingDeletions)
      ListTile(
        title: Text('删除结果未确认 · ${shortId(id)}'),
        subtitle: const Text('确认结果前不视为删除成功'),
        trailing: TextButton(
          onPressed: c.busy ? null : () => c.queryDeletion(id),
          child: const Text('查询结果'),
        ),
      ),
  ];

  String byteLimitLabel(int bytes) {
    const mib = 1024 * 1024;
    return bytes % mib == 0 ? '${bytes ~/ mib} MiB' : '$bytes 字节';
  }

  Future<void> showImportLimits(
    Map<String, dynamic> limits,
  ) => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('导入限制'),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final (key, label, unit) in const [
            ('file_bytes', '单文件大小', 'bytes'),
            ('pdf_pages', 'PDF 页数', '页'),
            ('pdf_stream_bytes', 'PDF 单页解压数据', 'bytes'),
            ('unpacked_bytes', 'DOCX 总解包量', 'bytes'),
            ('zip_entries', 'DOCX 内部条目', '项'),
            ('compression_ratio', 'DOCX 单项压缩比', '倍'),
            ('characters', '正文长度', '字符'),
            ('blocks', '解析正文块', '块'),
            ('staging_bytes', '解析暂存量', 'bytes'),
            ('chunks', '向量索引分块', '块'),
            ('parse_seconds', '解析耗时', '秒'),
            ('embedding_seconds', '向量化耗时', '秒'),
            ('parse_memory_bytes', '单个处理进程内存', 'bytes'),
          ])
            if (limits[key] case final int value)
              Text(
                '$label：${unit == 'bytes' ? byteLimitLabel(value) : '$value $unit'}',
              ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    ),
  );

  Widget panel(Widget child) {
    final colors = Theme.of(context).colorScheme;
    return Card(
      semanticContainer: false,
      margin: EdgeInsets.zero,
      elevation: 0,
      color: colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: colors.outlineVariant.withValues(alpha: .7)),
      ),
      child: Padding(padding: const EdgeInsets.all(16), child: child),
    );
  }

  Widget documentHeader() => DecoratedBox(
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(8),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
      child: DefaultTextStyle(
        style: Theme.of(context).textTheme.labelMedium!,
        child: LibraryDocumentColumns(
          shares: _documentColumnShares,
          cells: [
            for (final name in LibraryDocumentColumns.headings) Text(name),
          ],
          onResize: (shares) => setState(() => _documentColumnShares = shares),
          onResizeEnd: () =>
              LibraryDocumentColumns.saveShares(_documentColumnShares),
          onReset: () {
            setState(
              () =>
                  _documentColumnShares = LibraryDocumentColumns.defaultShares,
            );
            LibraryDocumentColumns.saveShares(_documentColumnShares);
          },
        ),
      ),
    ),
  );

  Widget documentStatus(dynamic value) {
    final (tone, icon) = switch (value) {
      'ready' => (LibraryStatusTone.success, Icons.check_circle_outline),
      'running' => (LibraryStatusTone.working, Icons.sync),
      'failed' => (LibraryStatusTone.error, Icons.error_outline),
      _ => (LibraryStatusTone.neutral, Icons.schedule),
    };
    return LibraryStatusBadge(label: stateName(value), tone: tone, icon: icon);
  }

  Object? indexStatus(Map<String, dynamic> document) =>
      switch (document['reindex_status']) {
        'queued' || 'running' => 'running',
        'failed' => 'failed',
        _ => document['status'],
      };

  String tagLabel(Map<String, dynamic> document) {
    final tags = readTags(document['tags']);
    return tags.isEmpty ? '无标签' : tags.join('、');
  }

  Widget documentRow(Map<String, dynamic> document, {required bool tabular}) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final name = document['display_name'] as String;
    final originalName = document['original_name'] as String?;
    final format = (document['format'] as String? ?? '—').toUpperCase();
    final classifications = ['subject', 'course', 'topic']
        .map((key) => document[key])
        .whereType<String>()
        .where((text) => text.isNotEmpty);
    final metadata = classifications.isEmpty
        ? '未分类'
        : classifications.join(' / ');
    final timestamp = timeLabel(
      document['updated_at'] ?? document['created_at'],
    );
    final indexSummary = '${document['chunk_count'] ?? 0} 个片段';
    final studyLabel = learningStatusLabel(document['learning_status']);
    final updateLabel = '更新 ${timestamp.isEmpty ? '—' : timestamp}';
    final title = Text(
      name,
      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
    );
    final caption = theme.textTheme.bodySmall?.copyWith(
      color: colors.onSurfaceVariant,
    );
    final id = document['id'] as String;
    final progress = document['status'] == 'ready'
        ? c.learningSummaries[id]
        : null;
    final graded = progress?['graded_count'];
    final phase = switch (progress?['phase']) {
      'not_started' => '未开始',
      'study' => '学习中',
      'assessment' || 'completed' when graded is int => '已评阅 $graded / 5',
      _ => '—',
    };
    final mark = progress?['mark'] as String?;
    final failed = document['status'] == 'failed';
    final failure = failed ? document['error'] as String? : null;
    final actions = PopupMenuButton<String>(
      tooltip: '资料操作',
      icon: const Icon(Icons.more_horiz, size: 20),
      onSelected: (action) async {
        switch (action) {
          case 'open':
            await c.select(document);
          case 'edit':
            await c.select(document);
            if (mounted && c.selected?['id'] == id) await editMetadata();
          case 'study':
            await openLearningRecords(id);
          case 'organize':
            await openOrganization(id);
          case 'retry':
            await c.select(document);
            if (mounted && c.selected?['id'] == id) await c.retryDocument();
          case 'delete':
            await confirmDelete(document);
        }
      },
      itemBuilder: (_) => [
        const PopupMenuItem(value: 'open', child: Text('查看资料')),
        const PopupMenuItem(value: 'edit', child: Text('编辑元数据')),
        if (document['status'] == 'ready') ...[
          const PopupMenuItem(value: 'study', child: Text('查看学习进度')),
          const PopupMenuItem(value: 'organize', child: Text('知识整理')),
        ],
        if (failed) const PopupMenuItem(value: 'retry', child: Text('重试处理')),
        const PopupMenuItem(value: 'delete', child: Text('删除资料')),
      ],
    );
    return ListTile(
      key: ValueKey(document['id']),
      dense: true,
      minTileHeight: tabular ? 54 : 70,
      contentPadding: const EdgeInsets.symmetric(horizontal: 8),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      selectedTileColor: colors.primaryContainer.withValues(alpha: 0.45),
      selected: c.selected?['id'] == document['id'],
      onTap: () => c.select(document),
      title: tabular
          ? LibraryDocumentColumns(
              shares: _documentColumnShares,
              cells: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    title,
                    if (originalName != null && originalName != name)
                      Text(originalName, style: caption),
                    Text(tagLabel(document), style: caption),
                  ],
                ),
                Text(format, style: caption),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      documentStatus(indexStatus(document)),
                      Text(indexSummary, style: caption),
                      if (failure != null) Text(failure, style: caption),
                    ],
                  ),
                ),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(studyLabel, style: caption),
                    if (progress != null) Text(mark ?? phase, style: caption),
                    Text(updateLabel, style: caption),
                  ],
                ),
                Align(alignment: Alignment.centerLeft, child: actions),
              ],
            )
          : title,
      subtitle: tabular
          ? null
          : Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                runSpacing: 3,
                children: [
                  documentStatus(indexStatus(document)),
                  Text('$format · $metadata', style: caption),
                  Text(indexSummary, style: caption),
                  Text(studyLabel, style: caption),
                  Text(tagLabel(document), style: caption),
                  if (originalName != null && originalName != name)
                    Text(originalName, style: caption),
                  Text(updateLabel, style: caption),
                  if (failure != null) Text(failure, style: caption),
                  if (progress != null) Text(mark ?? phase, style: caption),
                ],
              ),
            ),
      trailing: tabular ? null : actions,
    );
  }

  Future<void> _pickUpload() async {
    final file = await c.chooseDocument();
    if (mounted && file != null) await _configureUpload(file);
  }

  Future<void> _configureUpload(SelectedDocument file) async {
    if (c.busy || c.pendingUpload != null) return;
    final tags = TextEditingController();
    var status = 'not_started';
    String? failure;
    try {
      final values = await showDialog<List<String>>(
        context: context,
        builder: (dialog) => StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            title: const Text('上传资料'),
            scrollable: true,
            content: SizedBox(
              width: 360,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 12,
                children: [
                  Text(file.name),
                  LibraryMetadataFields(
                    tags: tags,
                    status: status,
                    onStatus: (value) => status = value,
                  ),
                  if (failure case final message?)
                    Text(
                      message,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialog),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () {
                  final values = parseTags(tags.text);
                  if (tagProblem(values) case final problem?) {
                    setDialogState(() => failure = problem);
                    return;
                  }
                  Navigator.pop(dialog, values);
                },
                child: const Text('开始上传'),
              ),
            ],
          ),
        ),
      );
      if (mounted && values != null) {
        await c.upload(file, tags: values, learningStatus: status);
      }
    } finally {
      tags.dispose();
    }
  }

  Widget importPanel() {
    final theme = Theme.of(context);
    final hint = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final canUpload =
        !c.busy &&
        c.pendingUpload == null &&
        c.healthError == null &&
        c.capabilities['status']?['database'] != false;
    final formats =
        (c.capabilities['formats'] as List?)?.whereType<String>().toList() ??
        const ['pdf', 'docx', 'markdown', 'html'];
    final formatNames = formats
        .map((name) => name == 'markdown' ? 'Markdown' : name.toUpperCase())
        .join('、');
    return panel(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          Text('上传资料', style: theme.textTheme.titleMedium),
          LibraryUploadTarget(
            library: c,
            enabled: canUpload,
            onPick: _pickUpload,
            onSelected: _configureUpload,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.center,
                spacing: 6,
                children: [
                  Icon(
                    Icons.cloud_upload_outlined,
                    color: theme.colorScheme.primary,
                  ),
                  Text(
                    c.uploadName ??
                        (libraryDesktopDrop ? '点击选择或拖放文件' : '选择本地文件'),
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall,
                  ),
                  Text(
                    '$formatNames · 单文件最多 ${byteLimitLabel(c.maximumBytes)}',
                    textAlign: TextAlign.center,
                    style: hint,
                  ),
                  FilledButton.tonalIcon(
                    onPressed: canUpload ? _pickUpload : null,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(44, 44),
                    ),
                    icon: const Icon(Icons.upload_file_outlined, size: 18),
                    label: const Text('导入资料'),
                  ),
                ],
              ),
            ),
          ),
          if (c.uploading) ...[
            const LinearProgressIndicator(semanticsLabel: '上传进度'),
            Semantics(liveRegion: true, child: const Text('正在上传')),
          ],
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 6,
            children: [
              Text('扫描件需要先转成可读取的文本。', style: hint),
              if (c.capabilities['limits']
                  case final Map<String, dynamic> limits)
                TextButton(
                  onPressed: () => showImportLimits({
                    ...limits,
                    'file_bytes': c.maximumBytes,
                  }),
                  child: const Text('查看导入限制'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget toolsPanel() => panel(
    Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('资料工具', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 6),
        for (final (icon, title, action) in <(IconData, String, VoidCallback)>[
          (Icons.auto_awesome_outlined, '知识整理', openOrganization),
          (Icons.history_edu_outlined, '学习记录', () => openLearningRecords()),
          (
            Icons.delete_sweep_outlined,
            '待清理 (${c.cleanupTotal})',
            () => setState(() => showCleanup = true),
          ),
        ])
          ListTile(
            dense: true,
            minTileHeight: 42,
            visualDensity: VisualDensity.compact,
            contentPadding: EdgeInsets.zero,
            leading: Icon(icon, size: 19),
            title: Text(title),
            trailing: const Icon(Icons.chevron_right, size: 16),
            onTap: action,
          ),
      ],
    ),
  );

  List<Widget> listView({bool includeTools = false}) => [
    importPanel(),
    const SizedBox(height: 16),
    panel(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '资料',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              Text(
                '共 ${c.total} 份',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              OutlinedButton.icon(
                onPressed: c.busy ? null : filterCourse,
                icon: const Icon(Icons.school_outlined),
                label: Text(courseLabel()),
              ),
              OutlinedButton(
                onPressed: c.busy ? null : filters,
                child: const Text('更多筛选'),
              ),
              if (c.filters.isNotEmpty)
                TextButton(
                  onPressed: () => c.applyFilters({}),
                  child: const Text('清除筛选'),
                ),
            ],
          ),
          if (c.filters.isNotEmpty)
            Text(
              '当前筛选：${c.filters.entries.map((e) => '${const {'subject': '学科', 'course': '课程', 'topic': '主题'}[e.key]}=${classification(e.value)}').join('，')}',
            ),
          if (c.documents.isEmpty && !c.loading)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Text('暂无符合条件的资料。'),
            ),
          if (c.documents.isNotEmpty)
            LayoutBuilder(
              builder: (context, constraints) {
                final tabular =
                    constraints.maxWidth >=
                    LibraryDocumentColumns.minimumTableWidth;
                return Column(
                  children: [
                    if (tabular) documentHeader(),
                    for (final document in c.documents) ...[
                      documentRow(document, tabular: tabular),
                      if (document != c.documents.last)
                        const Divider(height: 1),
                    ],
                  ],
                );
              },
            ),
          if (c.total > 20)
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                TextButton(
                  onPressed: c.offset > 0
                      ? () => c.page((c.offset - 20).clamp(0, c.total))
                      : null,
                  child: const Text('上一页'),
                ),
                TextButton(
                  onPressed: c.offset + 20 < c.total
                      ? () => c.page(c.offset + 20)
                      : null,
                  child: const Text('下一页'),
                ),
              ],
            ),
        ],
      ),
    ),
    if (includeTools) ...[const SizedBox(height: 16), toolsPanel()],
  ];

  Widget _originalSearchPanel() {
    final theme = Theme.of(context);
    if (_showDebug) {
      return panel(
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('检索调试', style: theme.textTheme.titleMedium),
                TextButton(
                  onPressed: () => setState(() => _showDebug = false),
                  child: const Text('返回原文检索'),
                ),
              ],
            ),
            LibraryDebugSearch(library: c),
          ],
        ),
      );
    }
    final scope = _searchScope;
    final hits = _hits;
    return panel(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('检索原文', style: theme.textTheme.titleMedium),
              TextButton(
                onPressed: () => setState(() => _showDebug = true),
                child: const Text('检索调试'),
              ),
            ],
          ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: TextField(
                  controller: _query,
                  maxLength: 512,
                  textInputAction: TextInputAction.search,
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => _search(),
                  decoration: const InputDecoration(
                    hintText: '输入关键词或问题',
                    counterText: '',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed:
                    scope == null || _searching || _query.text.trim().isEmpty
                    ? null
                    : _search,
                style: FilledButton.styleFrom(minimumSize: const Size(48, 44)),
                child: const Text('检索'),
              ),
            ],
          ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: TextButton.icon(
                  onPressed: _selectSearchScope,
                  style: TextButton.styleFrom(
                    minimumSize: const Size(44, 44),
                    alignment: Alignment.centerLeft,
                  ),
                  icon: const Icon(Icons.filter_list),
                  label: scope == null
                      ? const Text('选择资料范围')
                      : ScopeSummary(library: c, scope: scope),
                ),
              ),
              if (scope != null)
                IconButton(
                  tooltip: '更换资料范围',
                  onPressed: _selectSearchScope,
                  icon: const Icon(Icons.edit_outlined),
                ),
            ],
          ),
          if (_searching)
            Semantics(liveRegion: true, child: const Text('正在检索原文'))
          else if (_searchError case final message?)
            Semantics(
              liveRegion: true,
              child: Text(
                message,
                style: TextStyle(color: theme.colorScheme.error),
              ),
            )
          else if (hits == null)
            Text(
              scope == null ? '先选资料，再输入关键词或问题。' : '输入关键词或问题，查找原文片段。',
              style: theme.textTheme.bodySmall,
            )
          else if (hits.isEmpty)
            Semantics(liveRegion: true, child: const Text('没有找到匹配的原文'))
          else ...[
            Text('${hits.length} 条命中', style: theme.textTheme.bodySmall),
            for (final (index, hit) in hits.indexed)
              Container(
                key: ValueKey((hit['block_id'], hit['parse_version'])),
                decoration: BoxDecoration(
                  border: index == 0
                      ? null
                      : Border(
                          top: BorderSide(
                            color: theme.colorScheme.outlineVariant,
                          ),
                        ),
                ),
                padding: const EdgeInsets.only(top: 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      hit['display_name'] as String,
                      style: theme.textTheme.titleSmall,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      hit['quote'] as String,
                      maxLines: 5,
                      overflow: TextOverflow.ellipsis,
                    ),
                    SourceReferences(
                      library: c,
                      sources: [hit],
                      actionLabel: '查看原文',
                    ),
                  ],
                ),
              ),
          ],
          if (widget.onAskAboutScope != null)
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.tonalIcon(
                onPressed: _openingConversation
                    ? null
                    : scope == null
                    ? () => askAboutDocuments()
                    : _continueSearch,
                icon: const Icon(Icons.chat_bubble_outline, size: 18),
                label: const Text('到会话中问资料'),
              ),
            ),
        ],
      ),
    );
  }

  List<Widget> details() {
    final document = c.selected!, body = c.content;
    final ready =
        document['status'] == 'ready' &&
        document['active_parse_version'] is String;
    return [
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          onPressed: c.back,
          icon: const Icon(Icons.arrow_back),
          label: const Text('返回资料列表'),
        ),
      ),
      Text(
        document['display_name'],
        style: Theme.of(context).textTheme.titleLarge,
      ),
      const SizedBox(height: 6),
      Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 4,
        children: [
          documentStatus(indexStatus(document)),
          Text(learningStatusLabel(document['learning_status'])),
          Text(tagLabel(document)),
          Text(
            '${classification(document['subject'])} / ${classification(document['course'])} / ${classification(document['topic'])}',
          ),
        ],
      ),
      if (document['status'] == 'running')
        Text(
          '当前阶段：${const {'parsing': '解析正文', 'embedding': '生成本机向量', 'publishing': '保存索引'}[document['stage']] ?? '处理中'}',
        ),
      if (document['error'] != null)
        Text(
          document['error'],
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      if (ready &&
          (widget.onAskAboutScope != null ||
              widget.onStartWholeDocument != null)) ...[
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            if (widget.onAskAboutScope != null)
              FilledButton.tonalIcon(
                onPressed: _openingConversation
                    ? null
                    : () => askAboutDocuments(document),
                icon: const Icon(Icons.chat_bubble_outline, size: 19),
                label: const Text('到会话中问资料'),
              ),
            if (widget.onStartWholeDocument != null)
              OutlinedButton.icon(
                onPressed: _openingConversation
                    ? null
                    : () => startWholeDocument(document),
                icon: const Icon(Icons.school_outlined, size: 19),
                label: const Text('带我学习'),
              ),
          ],
        ),
      ],
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        children: [
          OutlinedButton.icon(
            onPressed: () => openOrganization(document['id'] as String),
            icon: const Icon(Icons.auto_awesome_outlined),
            label: const Text('知识整理'),
          ),
          OutlinedButton.icon(
            onPressed: () => openLearningRecords(document['id'] as String),
            icon: const Icon(Icons.history_edu_outlined),
            label: const Text('学习记录'),
          ),
          TextButton(
            onPressed: () => openLearningTopics(document),
            child: const Text('资料主题'),
          ),
          TextButton(
            onPressed: () => chooseChapterRecords(document['id'] as String),
            child: const Text('按章节查看学习记录'),
          ),
          TextButton(
            onPressed: c.busy ? null : editMetadata,
            child: const Text('编辑元数据'),
          ),
          if (document['status'] == 'failed')
            TextButton(
              onPressed: c.busy ? null : c.retryDocument,
              child: const Text('重试处理'),
            ),
          TextButton(
            onPressed: c.busy ? null : () => confirmDelete(document),
            child: const Text('删除资料'),
          ),
        ],
      ),
      if (ready)
        ReindexControl(
          key: ValueKey(document['id']),
          library: c,
          documentId: document['id'] as String,
          reindexStatus: document['reindex_status'] as String?,
        ),
      if (body != null) ...[
        const Divider(height: 28),
        Text('原文', style: Theme.of(context).textTheme.titleMedium),
        if (body['quality'] == 'partial') const Text('部分解析 · 请核对以下限制'),
        for (final warning in body['warnings'] ?? [])
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('• $warning'),
          ),
        if ((body['headings'] as List? ?? []).isNotEmpty)
          PopupMenuButton<String>(
            tooltip: '查看目录',
            onSelected: (id) => c.contentPage(0, blockId: id),
            itemBuilder: (_) => [
              for (final heading in body['headings'])
                PopupMenuItem(
                  value: heading['id'],
                  child: Text(
                    heading['text'],
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            child: const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [Icon(Icons.toc), Text('目录与章节')],
              ),
            ),
          ),
        for (final block in body['items'])
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    sourceLocation(Map<String, dynamic>.from(block['locator'])),
                    style: Theme.of(context).textTheme.labelSmall,
                  ),
                  const SizedBox(height: 8),
                  SelectableText(
                    block['text'],
                    style: block['kind'] == 'heading'
                        ? Theme.of(context).textTheme.titleMedium
                        : block['kind'] == 'code'
                        ? const TextStyle(fontFamily: 'monospace')
                        : null,
                  ),
                ],
              ),
            ),
          ),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            TextButton(
              onPressed: body['offset'] > 0
                  ? () => c.contentPage(
                      (body['offset'] - 20).clamp(0, body['total']),
                    )
                  : null,
              child: const Text('上一段'),
            ),
            Text(
              '第 ${body['offset'] + 1}–${(body['offset'] + body['items'].length)} / ${body['total']} 块',
            ),
            TextButton(
              onPressed: body['offset'] + body['items'].length < body['total']
                  ? () => c.contentPage(body['offset'] + body['items'].length)
                  : null,
              child: const Text('下一段'),
            ),
          ],
        ),
      ] else if (document['status'] != 'failed')
        const Padding(
          padding: EdgeInsets.all(16),
          child: Text('正文和索引准备完成后可预览；你可以返回聊天，处理会在后台继续。'),
        ),
    ];
  }

  Widget header() {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.surface,
      child: Center(
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _workspaceMaxWidth),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: _workspaceGutter,
              vertical: 12,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        showCleanup ? '待清理资料' : '知识库',
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (!showCleanup && c.selected == null)
                        Text(
                          '${c.total} 份资料',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '刷新资料',
                  onPressed: c.loading ? null : c.refresh,
                  icon: const Icon(Icons.refresh, size: 20),
                ),
                Tooltip(
                  message: '返回聊天',
                  child: TextButton.icon(
                    onPressed: widget.onClose,
                    icon: const Icon(Icons.arrow_back, size: 16),
                    label: const Text('返回对话'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget healthBanner() {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final status = c.capabilities['status'];
    final failed = c.healthError != null || status?['database'] == false;
    final (icon, summary) = switch ((
      failed,
      status?['database'],
      status?['worker'],
    )) {
      (true, _, _) => (Icons.error_outline, '知识库服务不可用'),
      (_, true, false) => (Icons.schedule, '数据库正常 · 文档处理服务未就绪，新资料将排队'),
      (_, true, true) => (Icons.check_circle_outline, '数据库与文档处理服务正常'),
      _ => (Icons.hourglass_empty, '正在检查知识库服务'),
    };
    final errors = [
      if (c.healthError ?? status?['message'] case final String message)
        message,
      if (c.refreshError case final message?) '资料读取失败：$message',
      if (c.error.isNotEmpty) c.error,
      if (c.storageError.isNotEmpty) c.storageError,
    ];
    final hasError = failed || errors.isNotEmpty;
    final foreground = hasError
        ? colors.onErrorContainer
        : colors.onSurfaceVariant;
    return ColoredBox(
      color: hasError ? colors.errorContainer : colors.surfaceContainerLow,
      child: Center(
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _workspaceMaxWidth),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: _workspaceGutter,
              vertical: 8,
            ),
            child: Row(
              spacing: 8,
              children: [
                Icon(icon, color: foreground, size: 18),
                Expanded(
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      ['健康检查 · $summary', ...errors.toSet()].join('\n'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: foreground,
                      ),
                    ),
                  ),
                ),
                if (failed ||
                    c.refreshError != null ||
                    status?['worker'] == false)
                  TextButton(
                    onPressed: c.loading ? null : c.refresh,
                    child: const Text('重试检查'),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget wideOverview() => Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: _workspaceMaxWidth),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          _desktopGutter,
          20,
          _desktopGutter,
          16,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              flex: 2,
              child: ListView(
                key: const PageStorageKey('library-list'),
                children: [...notices(), ...listView(includeTools: true)],
              ),
            ),
            const SizedBox(width: 20),
            Expanded(
              child: ListView(
                key: const PageStorageKey('library-search'),
                children: [_originalSearchPanel()],
              ),
            ),
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: c,
    builder: (context, _) => Material(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: Column(
        children: [
          header(),
          const Divider(height: 1),
          healthBanner(),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                if (constraints.maxWidth >= _desktopBreakpoint &&
                    c.selected == null &&
                    !showCleanup) {
                  return wideOverview();
                }
                if (c.selected == null && !showCleanup) {
                  return Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                        child: SegmentedButton<bool>(
                          expandedInsets: EdgeInsets.zero,
                          style: SegmentedButton.styleFrom(
                            minimumSize: const Size(0, 44),
                          ),
                          segments: const [
                            ButtonSegment(value: false, label: Text('资料')),
                            ButtonSegment(
                              value: true,
                              label: Text('检索原文', maxLines: 1),
                            ),
                          ],
                          showSelectedIcon: false,
                          selected: {_showSearch},
                          onSelectionChanged: (values) =>
                              setState(() => _showSearch = values.single),
                        ),
                      ),
                      Expanded(
                        child: ListView(
                          key: PageStorageKey(
                            _showSearch ? 'library-search' : 'library-list',
                          ),
                          padding: const EdgeInsets.all(16),
                          children: _showSearch
                              ? [_originalSearchPanel()]
                              : [...notices(), ...listView(includeTools: true)],
                        ),
                      ),
                    ],
                  );
                }
                final split =
                    constraints.maxWidth >= _desktopBreakpoint &&
                    c.selected != null &&
                    !showCleanup;
                if (split) {
                  final width = constraints.maxWidth.clamp(
                    0.0,
                    _workspaceMaxWidth,
                  );
                  return Align(
                    alignment: Alignment.topCenter,
                    child: SizedBox(
                      width: width,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: _desktopGutter,
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            SizedBox(
                              width: ((width - 2 * _desktopGutter) * .30).clamp(
                                320.0,
                                520.0,
                              ),
                              child: ListView(
                                key: const PageStorageKey('library-list'),
                                padding: const EdgeInsets.symmetric(
                                  vertical: 12,
                                ),
                                children: [...notices(), ...listView()],
                              ),
                            ),
                            const SizedBox(width: 20),
                            const VerticalDivider(width: 1),
                            Expanded(
                              child: ListView(
                                key: ValueKey(
                                  'detail_${c.selected?['id']}_${c.content?['offset']}',
                                ),
                                padding: const EdgeInsets.fromLTRB(
                                  20,
                                  20,
                                  0,
                                  20,
                                ),
                                children: details(),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                }
                return ListView(
                  key: showCleanup
                      ? const PageStorageKey('library-cleanup')
                      : c.selected != null
                      ? ValueKey(
                          'detail_${c.selected?['id']}_${c.content?['offset']}',
                        )
                      : const PageStorageKey('library-list'),
                  padding: const EdgeInsets.all(16),
                  children: [
                    ...notices(),
                    if (showCleanup) ...[
                      TextButton(
                        onPressed: () => setState(() => showCleanup = false),
                        child: const Text('返回知识库'),
                      ),
                      const Text('这些资料已移出知识库，无法预览或检索。'),
                      if (c.deletions.isEmpty) const Text('没有待清理资料。'),
                      Wrap(
                        children: [
                          TextButton(
                            onPressed: c.cleanupOffset > 0
                                ? () => c.cleanupPage(c.cleanupOffset - 20)
                                : null,
                            child: const Text('上一页'),
                          ),
                          TextButton(
                            onPressed: c.cleanupOffset + 20 < c.cleanupTotal
                                ? () => c.cleanupPage(c.cleanupOffset + 20)
                                : null,
                            child: const Text('下一页'),
                          ),
                        ],
                      ),
                      for (final row in c.deletions)
                        Card(
                          child: ListTile(
                            title: Text(row['display_name']),
                            subtitle: Text(row['cleanup_error'] ?? '等待清理'),
                            trailing: TextButton(
                              onPressed: c.busy
                                  ? null
                                  : () => c.cleanup(row['id']),
                              child: const Text('重试清理'),
                            ),
                          ),
                        ),
                    ] else if (c.selected != null)
                      ...details(),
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
