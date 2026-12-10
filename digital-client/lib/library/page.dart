import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../demo_controller.dart';
import 'controller.dart';
import 'document_text.dart';
import 'debug_search.dart';
import 'workspace_split.dart';
import 'learning_progress.dart';
import 'learning_topics.dart';
import 'metadata.dart';
import 'organization_page.dart';
import 'original_document_page.dart';
import 'reindex.dart';
import 'scope_dialog.dart';
import 'source_answer.dart';
import 'status_badge.dart';
import 'upload_target.dart';
import '../learning/page.dart';

class LibraryPane extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final base = Theme.of(context);
    final colors =
        ColorScheme.fromSeed(
          seedColor: const Color(0xFF2958B8),
          brightness: Brightness.light,
        ).copyWith(
          primary: const Color(0xFF2958B8),
          onPrimary: Colors.white,
          primaryContainer: const Color(0xFFDFEAFC),
          onPrimaryContainer: const Color(0xFF173E89),
          secondaryContainer: const Color(0xFFDFEAFC),
          onSecondaryContainer: const Color(0xFF173E89),
          surface: const Color(0xFFFCFDFF),
          onSurface: const Color(0xFF172D4D),
          onSurfaceVariant: const Color(0xFF536984),
          surfaceContainerLow: const Color(0xFFF1F6FD),
          outlineVariant: const Color(0xFFD7E3F2),
          outline: const Color(0xFF8CA4C4),
        );
    return Theme(
      data: base.copyWith(
        colorScheme: colors,
        brightness: Brightness.light,
        textTheme: base.textTheme.apply(
          bodyColor: colors.onSurface,
          displayColor: colors.onSurface,
        ),
        scaffoldBackgroundColor: colors.surface,
        appBarTheme: AppBarTheme(
          backgroundColor: colors.surface,
          foregroundColor: colors.onSurface,
          elevation: 0,
        ),
      ),
      child: _LibraryContent(
        controller: controller,
        onClose: onClose,
        audioCleanupPending: audioCleanupPending,
        onRetryAudio: onRetryAudio,
        onResumeWholeDocument: onResumeWholeDocument,
        onAskAboutScope: onAskAboutScope,
        onStartWholeDocument: onStartWholeDocument,
        showProgress: showProgress,
        feedbackAudio: feedbackAudio,
      ),
    );
  }
}

class _LibraryContent extends StatefulWidget {
  const _LibraryContent({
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
  State<_LibraryContent> createState() => _LibraryPaneState();
}

class _LibraryPaneState extends State<_LibraryContent> {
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
  final _overlay = ValueNotifier<int>(0);
  final _nameQuery = TextEditingController();
  int _detailTab = 0;
  String _studyFilter = 'all';
  Timer? _nameDebounce;
  BuildContext? _sheetContext;
  void _dismissSheet() {
    final sheet = _sheetContext;
    if (sheet != null &&
        sheet.mounted &&
        ModalRoute.of(sheet)?.isCurrent == true)
      Navigator.of(sheet).pop();
  }

  Future<void> _applyListFilters() async {
    _nameDebounce?.cancel();
    final next = Map<String, dynamic>.from(c.filters)
      ..remove('q')
      ..remove('learning_status');
    if (_nameQuery.text.trim().isNotEmpty) next['q'] = _nameQuery.text.trim();
    if (_studyFilter != 'all') next['learning_status'] = _studyFilter;
    await c.applyFilters(next);
  }

  void _update(VoidCallback action) {
    setState(action);
    _overlay.value++;
  }

  final _query = TextEditingController();
  Map<String, dynamic>? _searchScope;
  List<Map<String, dynamic>>? _hits;
  String? _unavailableDefaultVersion;
  String? _highlightedBlockId;
  bool _showSearchResults = false;
  String _submittedQuery = '';
  int _searchRevision = 0;
  bool _searching = false;
  String? _searchError;

  Map<String, dynamic>? get _effectiveSearchScope {
    if (_searchScope != null) return _searchScope;
    final document = c.selected;
    final version = document?['active_parse_version'];
    if (document == null ||
        document['status'] != 'ready' ||
        version == null ||
        version == _unavailableDefaultVersion)
      return null;
    return {
      'documents': [
        {'document_id': document['id'], 'parse_version': version},
      ],
    };
  }

  void _resetSearchResults() {
    _searchRevision++;
    _showSearchResults = false;
    _searching = false;
    _hits = null;
    _searchError = null;
  }

  void _followCurrentDocument() {
    _update(() {
      _searchScope = null;
      _unavailableDefaultVersion = null;
      _resetSearchResults();
    });
  }

  @override
  void initState() {
    super.initState();
    _nameQuery.text = c.filters['q'] as String? ?? '';
    _studyFilter = c.filters['learning_status'] as String? ?? 'all';
    if (widget.showProgress) _openInitialProgress();
  }

  @override
  void didUpdateWidget(_LibraryContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.showProgress && !oldWidget.showProgress) _openInitialProgress();
  }

  @override
  void dispose() {
    _query.dispose();
    _nameDebounce?.cancel();
    _nameQuery.dispose();
    _overlay.dispose();
    super.dispose();
  }

  Future<void> _selectSearchScope() async {
    final scope = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => ScopeDialog(library: c, documentsOnly: true),
    );
    if (!mounted || scope == null) return;
    _update(() {
      _searchScope = scope;
      _unavailableDefaultVersion = null;
      _resetSearchResults();
    });
  }

  Future<void> _search() async {
    final scope = _effectiveSearchScope;
    final query = _query.text.trim();
    if (scope == null || query.isEmpty || _searching) return;
    final revision = ++_searchRevision;
    _dismissSheet();
    _update(() {
      _showSearchResults = true;
      _submittedQuery = query;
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
      _update(() => _hits = List<Map<String, dynamic>>.from(result['items']));
    } on LibraryException catch (error) {
      if (!mounted || revision != _searchRevision) return;
      _update(() {
        if (error.status == 404 || error.status == 409) {
          _unavailableDefaultVersion = c.selected?['active_parse_version'];
          _searchScope = null;
          _searchError = '资料范围已失效，请重新选择';
        } else {
          _searchError = error.message;
        }
      });
    } catch (_) {
      if (!mounted || revision != _searchRevision) return;
      _update(() => _searchError = '暂时无法检索原文，请重试');
    } finally {
      if (mounted && revision == _searchRevision) {
        _update(() => _searching = false);
      }
    }
  }

  Future<void> _continueSearch() async {
    final scope = _effectiveSearchScope;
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
          _dismissSheet();
          _update(() {
            _searchRevision++;
            _unavailableDefaultVersion = c.selected?['active_parse_version'];
            _searchScope = null;
            _searching = false;
            _hits = null;
            _showSearchResults = true;
            _submittedQuery = _query.text.trim();
            _searchError = '资料范围已失效，请重新选择';
          });
          return;
        }
        rethrow;
      }
      if (mounted) {
        _dismissSheet();
        await ask(scope);
      }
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
    await _openConversation(() async {
      _dismissSheet();
      await ask(scope);
    });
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
    _update(() => _openingConversation = true);
    try {
      await open();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text('无法打开会话：$error')));
      }
    } finally {
      if (mounted) _update(() => _openingConversation = false);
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
        builder: (_) => InheritedTheme.captureAll(
          context,
          OrganizationPage(library: c, documentId: documentId),
        ),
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
            return InheritedTheme.captureAll(
              context,
              LearningPage(
                library: c,
                recordsOnly: true,
                documentId: documentId,
                chapterId: chapterId,
              ),
            );
          }
          final resume = widget.onResumeWholeDocument;
          return InheritedTheme.captureAll(
            context,
            LearningProgressPage(
              library: c,
              documentId: documentId,
              feedbackAudio: widget.feedbackAudio,
              onResume: resume == null
                  ? null
                  : (document, record) async {
                      Navigator.of(routeContext).pop();
                      await resume(document, record);
                    },
            ),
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
          builder: (_) => InheritedTheme.captureAll(
            context,
            LearningTopicsPage(
              library: c,
              documentId: document['id'] as String,
              documentName: document['display_name'] as String,
            ),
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
          for (final key in ['q', 'learning_status'])
            if (c.filters.containsKey(key)) key: c.filters[key],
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
    if (c.busy || c.loading) const LinearProgressIndicator(),
    if (c.uploading)
      Padding(
        padding: const EdgeInsets.all(12),
        child: Text('正在上传 ${c.uploadName ?? ''}'),
      ),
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
          const Text('扫描件需要先转成可读取的文本。'),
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
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: child,
      ),
    );
  }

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

  Future<void> _selectDocument(Map<String, dynamic> document) async {
    _update(() {
      _detailTab = 0;
      _highlightedBlockId = null;
      _resetSearchResults();
    });
    await c.select(document);
  }

  Future<void> _locateSearchHit(Map<String, dynamic> hit) async {
    if (c.busy) return;
    final revision = _searchRevision;
    final blockId = hit['block_id'] as String;
    final located = await c.locateSource(
      documentId: hit['document_id'] as String,
      parseVersion: hit['parse_version'] as String,
      blockId: blockId,
    );
    if (!mounted || revision != _searchRevision || !_showSearchResults) return;
    if (located) {
      _update(() {
        _highlightedBlockId = blockId;
        _detailTab = 1;
        _showSearchResults = false;
      });
    }
  }

  Widget _searchResultsPane() {
    final hits = _hits ?? const <Map<String, dynamic>>[];
    final hasSelection = c.selected != null;
    final colors = Theme.of(context).colorScheme;
    return _surface(
      ListView(
        key: const ValueKey('library-search-results'),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TextButton.icon(
                icon: const Icon(Icons.arrow_back, size: 16),
                label: Text(hasSelection ? '返回已解析正文' : '返回资料列表'),
                onPressed: () => _update(() {
                  _resetSearchResults();
                  if (hasSelection) _detailTab = 1;
                }),
              ),
              if (MediaQuery.sizeOf(context).width < _desktopBreakpoint)
                _mobileToolActions(),
            ],
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              _submittedQuery.isEmpty ? '检索原文' : '检索结果 · $_submittedQuery',
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
            ),
          ),
          Semantics(
            liveRegion: true,
            child: Text(
              _searching
                  ? '正在检索原文'
                  : _searchError ??
                        (hits.isEmpty ? '没有找到匹配的原文' : '${hits.length} 条命中'),
              style: TextStyle(
                color: _searchError == null
                    ? colors.onSurfaceVariant
                    : colors.error,
                fontSize: 13,
              ),
            ),
          ),
          for (final hit in hits)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Divider(height: 12, color: colors.outlineVariant),
                  SelectableText(
                    hit['quote'] as String,
                    style: const TextStyle(fontSize: 16, height: 1.55),
                  ),
                  SourceReferences(
                    library: c,
                    sources: [hit],
                    actionLabel: '定位正文',
                    onOpenSource: _locateSearchHit,
                  ),
                ],
              ),
            ),
          if (widget.onAskAboutScope != null && _effectiveSearchScope != null)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: _openingConversation ? null : _continueSearch,
                icon: const Icon(Icons.chat_bubble_outline, size: 16),
                label: const Text('到会话中问资料'),
              ),
            ),
        ],
      ),
    );
  }

  String progressLabel(Map<String, dynamic> document) {
    final progress = c.learningSummaries[document['id']];
    final graded = progress?['graded_count'];
    return progress?['mark'] as String? ??
        switch (progress?['phase']) {
          'study' => '学习中',
          'assessment' || 'completed' when graded is int => '已评阅 $graded / 5',
          _ => learningStatusLabel(document['learning_status']),
        };
  }

  Widget documentRow(Map<String, dynamic> document) {
    final colors = Theme.of(context).colorScheme;
    final selected = c.selected?['id'] == document['id'];
    final name = document['display_name'] as String;
    final format = (document['format'] as String? ?? '').toUpperCase();
    final date = timeLabel(document['updated_at'] ?? document['created_at']);
    final tags = tagLabel(document);
    final secondary = [
      tags == '无标签' ? format : tags,
      if (date.isNotEmpty) '更新 ${date.split(' ').first}',
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
      child: Material(
        color: selected ? const Color(0xFFE3EDFC) : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(
            color: selected ? const Color(0xFFA9C3F5) : Colors.transparent,
          ),
        ),
        child: InkWell(
          key: ValueKey(document['id']),
          borderRadius: BorderRadius.circular(10),
          onTap: c.busy ? null : () => _selectDocument(document),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 17),
            child: Row(
              children: [
                Container(
                  width: 34,
                  height: 38,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: colors.surface,
                    borderRadius: BorderRadius.circular(7),
                    border: Border.all(color: colors.outlineVariant),
                  ),
                  child: Text(
                    format == 'MARKDOWN' ? 'MD' : format,
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: colors.primary,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Tooltip(
                        message: name,
                        child: Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: MediaQuery.sizeOf(context).width >= 1500
                                ? 16
                                : 15,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      const SizedBox(height: 5),
                      Text(
                        secondary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      '• ${stateName(indexStatus(document))}',
                      style: TextStyle(
                        fontSize: 12,
                        color: indexStatus(document) == 'ready'
                            ? const Color(0xFF166354)
                            : colors.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      progressLabel(document),
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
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

  bool get _canUpload =>
      !c.busy &&
      c.pendingUpload == null &&
      c.healthError == null &&
      c.capabilities['status']?['database'] != false;

  ButtonStyle get _toolLinkStyle => TextButton.styleFrom(
    minimumSize: const Size(0, 32),
    padding: const EdgeInsets.symmetric(horizontal: 6),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    textStyle: const TextStyle(fontSize: 12),
  );

  Widget _toolHeading(IconData icon, String title, Widget? action) => Row(
    children: [
      Icon(icon, size: 18, color: Theme.of(context).colorScheme.primary),
      const SizedBox(width: 8),
      Expanded(
        child: Text(
          title,
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
      ),
      if (action != null) action,
    ],
  );

  Widget importPanel() {
    final formats =
        (c.capabilities['formats'] as List?)?.whereType<String>() ??
        const ['pdf', 'docx', 'markdown', 'html'];
    final formatNames = formats
        .map((name) => name == 'markdown' ? 'Markdown' : name.toUpperCase())
        .join('、');
    final limits = c.capabilities['limits'];
    final fileLimit = byteLimitLabel(c.maximumBytes).replaceAll(' ', '\u00a0');
    return panel(
      Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _toolHeading(
            Icons.cloud_upload_outlined,
            '上传资料',
            TextButton(
              style: _toolLinkStyle,
              onPressed: () => showImportLimits({
                if (limits is Map<String, dynamic>) ...limits,
                'file_bytes': c.maximumBytes,
              }),
              child: const Text('查看导入限制'),
            ),
          ),
          const SizedBox(height: 5),
          LibraryUploadTarget(
            library: c,
            enabled: _canUpload,
            onPick: _pickUpload,
            onSelected: _configureUpload,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          c.uploadName ??
                              (libraryDesktopDrop ? '选择或拖放文件' : '选择本地文件'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          '$formatNames · ≤ $fileLimit',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xFF536984),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _canUpload ? _pickUpload : null,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 36),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('选择文件'),
                  ),
                ],
              ),
            ),
          ),
          if (c.uploading)
            const LinearProgressIndicator(semanticsLabel: '上传进度'),
        ],
      ),
    );
  }

  Future<void> _openSearchDebug() => showDialog<void>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: const Text('检索调试'),
      scrollable: true,
      content: SizedBox(width: 660, child: LibraryDebugSearch(library: c)),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialog),
          child: const Text('关闭'),
        ),
      ],
    ),
  );

  Widget _originalSearchPanel({bool inDialog = false}) {
    final scope = _effectiveSearchScope;
    final chosen = _searchScope;
    final searchForm = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!inDialog)
          _toolHeading(
            Icons.search,
            '检索原文',
            TextButton(
              onPressed: _openSearchDebug,
              style: _toolLinkStyle,
              child: const Text('检索调试'),
            ),
          ),
        const SizedBox(height: 3),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 780),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('library-original-query'),
                  controller: _query,
                  maxLength: 512,
                  autofocus: inDialog,
                  textInputAction: TextInputAction.search,
                  onChanged: (_) => _update(() {}),
                  onSubmitted: (_) => _search(),
                  style: const TextStyle(fontSize: 14),
                  decoration: InputDecoration(
                    hintText: '输入关键词或问题',
                    counterText: '',
                    isDense: true,
                    prefixIcon: const Icon(Icons.search, size: 17),
                    prefixIconConstraints: const BoxConstraints(minWidth: 36),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 9,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed:
                    scope == null || _searching || _query.text.trim().isEmpty
                    ? null
                    : _search,
                style: FilledButton.styleFrom(
                  minimumSize: const Size(60, 36),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: const Text('检索'),
              ),
            ],
          ),
        ),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 780),
          child: Row(
            children: [
              TextButton(
                style: _toolLinkStyle,
                onPressed: _selectSearchScope,
                child: Text(scope == null ? '选择资料范围' : '更换资料范围'),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: DefaultTextStyle(
                  style: const TextStyle(
                    fontSize: 12,
                    color: Color(0xFF536984),
                  ),
                  child: chosen != null
                      ? ScopeSummary(library: c, scope: chosen)
                      : Text(
                          scope == null
                              ? ''
                              : '当前资料 · ${c.selected?['display_name'] ?? ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                ),
              ),
              if (chosen != null && c.selected?['active_parse_version'] != null)
                TextButton(
                  style: _toolLinkStyle,
                  onPressed: _followCurrentDocument,
                  child: const Text('用当前资料'),
                ),
              if (widget.onAskAboutScope != null && !_showSearchResults)
                TextButton(
                  onPressed: _openingConversation
                      ? null
                      : (scope == null
                            ? () => askAboutDocuments()
                            : _continueSearch),
                  style: _toolLinkStyle,
                  child: const Text('到会话中问资料'),
                ),
            ],
          ),
        ),
      ],
    );
    return inDialog ? searchForm : panel(searchForm);
  }

  Widget _mobileToolActions() => Wrap(
    spacing: 4,
    children: [
      TextButton.icon(
        onPressed: _canUpload ? _pickUpload : null,
        style: _toolLinkStyle,
        icon: const Icon(Icons.cloud_upload_outlined, size: 16),
        label: const Text('上传'),
      ),
      Tooltip(
        message: '检索原文',
        child: TextButton.icon(
          onPressed: () => _openSheet(
            '检索原文',
            () => _originalSearchPanel(inDialog: true),
            trailing: TextButton(
              onPressed: _openSearchDebug,
              child: const Text('检索调试'),
            ),
          ),
          style: _toolLinkStyle,
          icon: const Icon(Icons.search, size: 16),
          label: const Text('检索'),
        ),
      ),
    ],
  );
  Future<void> _openSheet(
    String title,
    Widget Function() content, {
    Widget? trailing,
  }) => showDialog<void>(
    context: context,
    builder: (dialog) {
      _sheetContext = dialog;
      return Dialog(
        insetPadding: const EdgeInsets.all(16),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760, maxHeight: 760),
          child: AnimatedBuilder(
            animation: Listenable.merge([c, _overlay]),
            builder: (_, _) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 8, 8, 0),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          title,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ),
                      if (trailing != null) trailing,
                      IconButton(
                        tooltip: '关闭',
                        onPressed: () => Navigator.pop(dialog),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                ),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(12),
                    child: content(),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  ).whenComplete(() => _sheetContext = null);

  Widget _surface(Widget child) => Container(
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      color: const Color(0xFFFCFDFF).withValues(alpha: .98),
      borderRadius: BorderRadius.circular(16),
      boxShadow: const [
        BoxShadow(
          color: Color(0x140F2545),
          blurRadius: 22,
          offset: Offset(0, 7),
        ),
      ],
    ),
    child: child,
  );

  Widget _listPane({bool inScrollingPage = false}) {
    final rows = c.documents;
    final items = <Widget>[
      ...notices(),
      if (rows.isEmpty && !c.loading)
        const Padding(padding: EdgeInsets.all(24), child: Text('暂无符合条件的资料。')),
      ...rows.map(documentRow),
    ];
    return _surface(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 15, 12, 10),
            child: Row(
              children: [
                const Text(
                  '我的资料',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                ),
                const SizedBox(width: 8),
                Text('${c.total} 份', style: const TextStyle(fontSize: 12)),
                const Spacer(),
                IconButton(
                  tooltip: '刷新资料',
                  onPressed: c.loading ? null : c.refresh,
                  icon: const Icon(Icons.refresh, size: 18),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: TextField(
              controller: _nameQuery,
              maxLength: 255,
              onChanged: (_) {
                _nameDebounce?.cancel();
                _nameDebounce = Timer(
                  const Duration(milliseconds: 350),
                  _applyListFilters,
                );
              },
              onSubmitted: (_) => _applyListFilters(),
              style: const TextStyle(fontSize: 13),
              decoration: InputDecoration(
                isDense: true,
                hintText: '搜索资料名称',
                counterText: '',
                prefixIcon: const Icon(Icons.search, size: 17),
                filled: true,
                fillColor: const Color(0xFFF6F9FE),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 12,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: const BorderSide(color: Color(0xFFD7E3F2)),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: const BorderSide(color: Color(0xFFD7E3F2)),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 12, 8),
            child: Row(
              children: [
                for (final (value, label) in [
                  ('all', '全部'),
                  ('in_progress', '在学'),
                  ('not_started', '未开始'),
                ])
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: TextButton(
                      onPressed: () {
                        _update(() => _studyFilter = value);
                        _applyListFilters();
                      },
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 32),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        backgroundColor: _studyFilter == value
                            ? const Color(0xFFDFEAFC)
                            : null,
                        foregroundColor: _studyFilter == value
                            ? const Color(0xFF173E89)
                            : const Color(0xFF536984),
                        textStyle: const TextStyle(fontSize: 12),
                      ),
                      child: Text(label),
                    ),
                  ),
                const Spacer(),
                PopupMenuButton<String>(
                  tooltip: '更多筛选',
                  icon: const Icon(Icons.filter_list, size: 18),
                  onSelected: (v) {
                    if (v == 'course') {
                      filterCourse();
                    } else if (v == 'clear') {
                      _nameDebounce?.cancel();
                      _nameQuery.clear();
                      _update(() => _studyFilter = 'all');
                      c.applyFilters({});
                    } else {
                      filters();
                    }
                  },
                  itemBuilder: (_) => [
                    PopupMenuItem(value: 'course', child: Text(courseLabel())),
                    const PopupMenuItem(value: 'more', child: Text('更多筛选')),
                    if (c.filters.isNotEmpty)
                      const PopupMenuItem(value: 'clear', child: Text('清除筛选')),
                  ],
                ),
              ],
            ),
          ),
          if (c.filters.keys.any(
            (k) => ['subject', 'course', 'topic'].contains(k),
          ))
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Text(
                '当前筛选：${c.filters.entries.where((entry) => ['subject', 'course', 'topic'].contains(entry.key)).map((entry) => classification(entry.value)).join(' / ')}',
                style: const TextStyle(fontSize: 12),
              ),
            ),
          if (inScrollingPage)
            ...items
          else
            Expanded(
              child: ListView(
                key: const PageStorageKey('library-list'),
                children: items,
              ),
            ),
          if (c.total > 20)
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  tooltip: '上一页资料',
                  onPressed: c.offset > 0
                      ? () => c.page((c.offset - 20).clamp(0, c.total))
                      : null,
                  icon: const Icon(Icons.chevron_left),
                ),
                Text(
                  '${c.offset ~/ 20 + 1} / ${(c.total / 20).ceil()}',
                  style: const TextStyle(fontSize: 12),
                ),
                IconButton(
                  tooltip: '下一页资料',
                  onPressed: c.offset + 20 < c.total
                      ? () => c.page(c.offset + 20)
                      : null,
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
            child: Row(
              children: [
                TextButton(
                  onPressed: () => openOrganization(),
                  child: const Text('知识整理', style: TextStyle(fontSize: 12)),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => _update(() => showCleanup = true),
                  child: Text(
                    '待清理 ${c.cleanupTotal}',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  void _openOriginal(Map<String, dynamic> document) {
    final theme = Theme.of(context);
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => Theme(
          data: theme,
          child: OriginalDocumentPage(
            title: document['display_name'] as String,
            uri: c.uri('documents/${document['id']}/reader'),
          ),
        ),
      ),
    );
  }

  Future<void> _documentAction(
    String action,
    Map<String, dynamic> document,
  ) async {
    switch (action) {
      case 'edit':
        await editMetadata();
      case 'topics':
        await openLearningTopics(document);
      case 'chapters':
        await chooseChapterRecords(document['id'] as String);
      case 'retry':
        await c.retryDocument();
      case 'delete':
        await confirmDelete(document);
      case 'reindex':
        await _openSheet(
          '重新索引',
          () => ReindexControl(
            library: c,
            documentId: document['id'] as String,
            reindexStatus: document['reindex_status'] as String?,
          ),
        );
    }
  }

  Widget _detailHeader(Map<String, dynamic> document) {
    final ready =
        document['status'] == 'ready' &&
        document['active_parse_version'] is String;
    final small = MediaQuery.sizeOf(context).width < _desktopBreakpoint;
    final actionStyle = small
        ? FilledButton.styleFrom(
            minimumSize: const Size(0, 36),
            padding: const EdgeInsets.symmetric(horizontal: 10),
            textStyle: const TextStyle(fontSize: 12),
          )
        : null;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        small ? 14 : 22,
        small ? 8 : 14,
        small ? 14 : 22,
        12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (small)
            OverflowBar(
              alignment: MainAxisAlignment.spaceBetween,
              spacing: 8,
              children: [
                TextButton.icon(
                  onPressed: c.back,
                  icon: const Icon(Icons.arrow_back, size: 16),
                  label: const Text('返回资料列表'),
                ),
                _mobileToolActions(),
              ],
            ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  document['display_name'],
                  style: TextStyle(
                    fontSize: small ? 19 : 21,
                    fontWeight: FontWeight.w700,
                    height: 1.4,
                  ),
                ),
              ),
              IconButton(
                tooltip: '打开完整原文',
                onPressed: () => _openOriginal(document),
                icon: const Icon(Icons.open_in_new, size: 18),
              ),
            ],
          ),
          const SizedBox(height: 7),
          DefaultTextStyle(
            style: const TextStyle(
              fontSize: 13,
              color: Color(0xFF536984),
              fontFamily: 'Microsoft YaHei UI',
            ),
            child: Wrap(
              spacing: 8,
              runSpacing: 5,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                documentStatus(indexStatus(document)),
                Text(progressLabel(document)),
                Text(tagLabel(document)),
                if (timeLabel(document['updated_at']).isNotEmpty)
                  Text(
                    '更新 ${timeLabel(document['updated_at']).split(' ').first}',
                  ),
              ],
            ),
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
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      style: actionStyle,
                      onPressed: () => _openOriginal(document),
                      icon: Icon(
                        Icons.menu_book_outlined,
                        size: small ? 16 : 18,
                      ),
                      label: const Text('阅读原文'),
                    ),
                    if (widget.onStartWholeDocument != null)
                      FilledButton.tonalIcon(
                        style: actionStyle,
                        onPressed: !ready || _openingConversation
                            ? null
                            : () => startWholeDocument(document),
                        icon: Icon(
                          Icons.play_arrow_outlined,
                          size: small ? 16 : 19,
                        ),
                        label: const Text('带我学习'),
                      ),
                    if (widget.onAskAboutScope != null)
                      FilledButton.tonalIcon(
                        style: actionStyle,
                        onPressed: !ready || _openingConversation
                            ? null
                            : () => askAboutDocuments(document),
                        icon: Icon(
                          Icons.chat_bubble_outline,
                          size: small ? 16 : 18,
                        ),
                        label: const Text('问小七'),
                      ),
                  ],
                ),
              ),
              PopupMenuButton<String>(
                tooltip: '资料操作',
                enabled: !c.busy,
                onSelected: (v) => _documentAction(v, document),
                icon: const Icon(Icons.more_horiz, size: 20),
                itemBuilder: (_) => [
                  const PopupMenuItem(
                    value: 'edit',
                    child: ListTile(
                      dense: true,
                      leading: Icon(Icons.edit_outlined, size: 18),
                      title: Text('编辑元数据'),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'topics',
                    child: ListTile(
                      dense: true,
                      leading: Icon(Icons.topic_outlined, size: 18),
                      title: Text('资料主题'),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'chapters',
                    child: ListTile(
                      dense: true,
                      leading: Icon(Icons.history_edu_outlined, size: 18),
                      title: Text('按章节查看学习记录'),
                    ),
                  ),
                  if (ready)
                    const PopupMenuItem(
                      value: 'reindex',
                      child: ListTile(
                        dense: true,
                        leading: Icon(Icons.refresh, size: 18),
                        title: Text('重新索引'),
                      ),
                    ),
                  if (document['status'] == 'failed')
                    const PopupMenuItem(
                      value: 'retry',
                      child: ListTile(
                        dense: true,
                        leading: Icon(Icons.replay, size: 18),
                        title: Text('重试处理'),
                      ),
                    ),
                  const PopupMenuDivider(),
                  const PopupMenuItem(
                    value: 'delete',
                    child: ListTile(
                      dense: true,
                      leading: Icon(Icons.delete_outline, size: 18),
                      title: Text('删除资料'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _tabs() {
    final narrow = MediaQuery.sizeOf(context).width < 600;
    return Container(
      color: const Color(0xFFF5F8FD),
      height: 42,
      alignment: Alignment.centerLeft,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.symmetric(horizontal: narrow ? 8 : 14),
        child: Row(
          children: [
            for (final (i, label) in const [
              '正文预览',
              '已解析正文',
              '知识整理',
              '学习记录',
              '资料信息',
            ].indexed)
              Semantics(
                button: true,
                selected: _detailTab == i,
                child: InkWell(
                  onTap: () => _update(() => _detailTab = i),
                  child: Container(
                    height: 42,
                    alignment: Alignment.center,
                    padding: EdgeInsets.symmetric(horizontal: narrow ? 6 : 9),
                    decoration: BoxDecoration(
                      border: Border(
                        bottom: BorderSide(
                          width: 2,
                          color: _detailTab == i
                              ? const Color(0xFF2958B8)
                              : Colors.transparent,
                        ),
                      ),
                    ),
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: _detailTab == i
                            ? FontWeight.w700
                            : FontWeight.w400,
                        color: _detailTab == i
                            ? const Color(0xFF2958B8)
                            : const Color(0xFF536984),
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

  Widget _parsedToolbar() {
    final body = c.content;
    if (body == null) return const SizedBox.shrink();
    final headings = List<Map<String, dynamic>>.from(body['headings'] ?? []);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 5, 12, 3),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 12,
        children: [
          Text(
            '共 ${body['total']} 块正文',
            style: const TextStyle(fontSize: 13, color: Color(0xFF536984)),
          ),
          if (headings.isNotEmpty)
            PopupMenuButton<String>(
              tooltip: '查看目录',
              enabled: !c.busy,
              onSelected: (id) {
                _update(() => _highlightedBlockId = id);
                c.contentPage(0, blockId: id);
              },
              itemBuilder: (_) => [
                for (final h in headings)
                  PopupMenuItem(
                    value: h['id'] as String?,
                    child: Text(
                      h['text'] as String,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              child: const Padding(
                padding: EdgeInsets.symmetric(horizontal: 4, vertical: 5),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.toc, size: 17),
                    SizedBox(width: 5),
                    Text('目录与章节', style: TextStyle(fontSize: 13)),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _pagination() {
    final body = c.content;
    if (body == null) return const SizedBox.shrink();
    final offset = body['offset'] as int? ?? 0;
    final limit = body['limit'] as int? ?? 20;
    final total = body['total'] as int;
    final end = offset + (body['items'] as List).length;
    void openPage(int start) {
      _update(() => _highlightedBlockId = null);
      c.contentPage(start);
    }

    return Container(
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: Color(0xFFD7E3F2))),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      child: OverflowBar(
        alignment: MainAxisAlignment.end,
        overflowAlignment: OverflowBarAlignment.center,
        spacing: 6,
        children: [
          TextButton(
            onPressed: offset > 0 && !c.busy
                ? () => openPage((offset - limit).clamp(0, total))
                : null,
            child: const Text('上一段'),
          ),
          Text(
            '第 ${total == 0 ? 0 : offset + 1}–$end / $total 块',
            style: const TextStyle(fontSize: 12, color: Color(0xFF536984)),
          ),
          TextButton(
            onPressed: end < total && !c.busy ? () => openPage(end) : null,
            child: const Text('下一段'),
          ),
        ],
      ),
    );
  }

  Widget _metadata(Map<String, dynamic> document) => ListView(
    padding: const EdgeInsets.all(24),
    children: [
      Text('文件与分类', style: Theme.of(context).textTheme.titleMedium),
      const SizedBox(height: 12),
      for (final (label, value) in [
        ('文件名称', document['original_name'] ?? document['display_name']),
        ('格式', (document['format'] ?? '—').toString().toUpperCase()),
        (
          '学科 / 课程 / 主题',
          [
            'subject',
            'course',
            'topic',
          ].map((k) => classification(document[k])).join(' / '),
        ),
        ('标签', tagLabel(document)),
        ('学习状态', learningStatusLabel(document['learning_status'])),
        if (c.content?['total'] != null) ('正文块数', '${c.content!['total']}'),
        ('索引片段', '${document['chunk_count'] ?? 0}'),
        ('更新时间', timeLabel(document['updated_at'] ?? document['created_at'])),
      ])
        Padding(
          padding: const EdgeInsets.only(bottom: 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: const TextStyle(fontSize: 12, color: Color(0xFF536984)),
              ),
              const SizedBox(height: 4),
              SelectableText('$value'),
            ],
          ),
        ),
      Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton.icon(
          onPressed: c.busy ? null : editMetadata,
          icon: const Icon(Icons.edit_outlined, size: 18),
          label: const Text('编辑元数据'),
        ),
      ),
    ],
  );

  Widget _detailPane() {
    final document = c.selected;
    if (document == null)
      return _surface(
        Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.menu_book_outlined,
                  size: 42,
                  color: Color(0xFF2958B8),
                ),
                const SizedBox(height: 18),
                const Text(
                  '从左侧选择一份资料',
                  style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 10),
                const Text('阅读原文、整理知识，或和小七一起学习。', textAlign: TextAlign.center),
              ],
            ),
          ),
        ),
      );
    final parsed = _detailTab == 1;
    final reading = _detailTab == 0 || parsed;
    final body = parsed
        ? c.content
        : c.previewContent ??
              ((c.content?['offset'] ?? 0) == 0 ? c.content : null);
    final readingKey = ValueKey(
      'detail_${document['id']}_${document['active_parse_version']}_'
      '${_detailTab}_${body?['offset']}_${parsed ? _highlightedBlockId : ''}',
    );
    final text = LibraryDocumentText(
      body: body,
      parsed: parsed,
      highlightedBlockId: _highlightedBlockId,
    );
    Widget content() => switch (_detailTab) {
      2 => OrganizationPage(
        key: ValueKey('organization_${document['id']}'),
        library: c,
        documentId: document['id'] as String,
        embedded: true,
      ),
      3 => LearningProgressPage(
        key: ValueKey('learning_${document['id']}'),
        library: c,
        documentId: document['id'] as String,
        embedded: true,
        feedbackAudio: widget.feedbackAudio,
        onResume: widget.onResumeWholeDocument,
      ),
      4 => _metadata(document),
      _ => SingleChildScrollView(key: readingKey, child: text),
    };
    return _surface(
      LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxHeight < 520 || constraints.maxWidth < 520) {
            return ListView(
              key: readingKey,
              children: [
                ...notices(),
                _detailHeader(document),
                _tabs(),
                if (parsed) _parsedToolbar(),
                if (reading) text else SizedBox(height: 600, child: content()),
                if (parsed) _pagination(),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _detailHeader(document),
              _tabs(),
              if (parsed) _parsedToolbar(),
              Expanded(child: content()),
              if (parsed) _pagination(),
            ],
          );
        },
      ),
    );
  }

  Widget header() => Material(
    color: const Color(0xFFFCFDFF),
    child: LayoutBuilder(
      builder: (context, constraints) {
        final narrow = constraints.maxWidth < 600;
        final navStyle = TextButton.styleFrom(
          minimumSize: Size(0, narrow ? 44 : 48),
          padding: EdgeInsets.symmetric(horizontal: narrow ? 8 : 12),
          foregroundColor: const Color(0xFF536984),
        );
        return Padding(
          padding: EdgeInsets.symmetric(
            horizontal: narrow ? 10 : _desktopGutter,
          ),
          child: Row(
            children: [
              Text(
                '小七',
                style: TextStyle(
                  fontSize: narrow ? 22 : 26,
                  fontWeight: FontWeight.w800,
                ),
              ),
              if (!narrow) ...[
                const SizedBox(width: 10),
                const Text(
                  '学习伴侣',
                  style: TextStyle(fontSize: 12, color: Color(0xFF536984)),
                ),
              ],
              SizedBox(width: narrow ? 8 : 24),
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      TextButton(
                        onPressed: widget.onClose,
                        style: navStyle,
                        child: const Text('演播台'),
                      ),
                      const SizedBox(width: 5),
                      Semantics(
                        selected: true,
                        child: DecoratedBox(
                          decoration: const BoxDecoration(
                            border: Border(
                              bottom: BorderSide(
                                color: Color(0xFF2958B8),
                                width: 3,
                              ),
                            ),
                          ),
                          child: TextButton(
                            onPressed: () {
                              _update(() {
                                showCleanup = false;
                                _resetSearchResults();
                              });
                              if (constraints.maxWidth < _desktopBreakpoint)
                                c.back();
                            },
                            style: navStyle.copyWith(
                              minimumSize: WidgetStatePropertyAll(
                                Size(0, narrow ? 50 : 56),
                              ),
                              foregroundColor: const WidgetStatePropertyAll(
                                Color(0xFF2958B8),
                              ),
                            ),
                            child: const Text(
                              '知识库',
                              style: TextStyle(fontWeight: FontWeight.w700),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 5),
                      TextButton(
                        onPressed: () => openLearningRecords(),
                        style: navStyle,
                        child: const Text('学习记录'),
                      ),
                    ],
                  ),
                ),
              ),
              IconButton(
                tooltip: '返回聊天',
                onPressed: widget.onClose,
                icon: const Icon(Icons.arrow_back, size: 18),
              ),
            ],
          ),
        );
      },
    ),
  );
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

  Widget _workspaceBody(bool desktop, double availableHeight) {
    if (showCleanup) return _cleanupPane();
    if (!desktop && c.selected == null && !_showSearchResults) {
      return ListView(
        key: const PageStorageKey('library-mobile-workspace'),
        children: [
          importPanel(),
          const SizedBox(height: 10),
          _originalSearchPanel(),
          const SizedBox(height: 10),
          _listPane(inScrollingPage: true),
        ],
      );
    }
    final detail = _showSearchResults ? _searchResultsPane() : _detailPane();
    if (!desktop) return detail;
    final split = LibraryWorkspaceSplit(
      listTools: importPanel(),
      detailTools: _originalSearchPanel(),
      list: _listPane(),
      detail: detail,
    );
    if (availableHeight < 550) {
      return SingleChildScrollView(child: SizedBox(height: 550, child: split));
    }
    return split;
  }

  Widget _cleanupPane() => _surface(
    ListView(
      key: const PageStorageKey('library-cleanup'),
      padding: const EdgeInsets.all(20),
      children: [
        ...notices(),
        TextButton.icon(
          onPressed: () => _update(() => showCleanup = false),
          icon: const Icon(Icons.arrow_back),
          label: const Text('返回知识库'),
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
                onPressed: c.busy ? null : () => c.cleanup(row['id']),
                child: const Text('重试清理'),
              ),
            ),
          ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final base = Theme.of(context);
    final buttonShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(9),
    );
    return Theme(
      data: base.copyWith(
        scaffoldBackgroundColor: const Color(0xFFFCFDFF),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 42),
            padding: const EdgeInsets.symmetric(horizontal: 18),
            shape: buttonShape,
            textStyle: const TextStyle(
              fontSize: 13,
              fontFamily: 'Microsoft YaHei UI',
            ),
          ),
        ),
        outlinedButtonTheme: OutlinedButtonThemeData(
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, 38),
            shape: buttonShape,
            textStyle: const TextStyle(
              fontSize: 13,
              fontFamily: 'Microsoft YaHei UI',
            ),
          ),
        ),
      ),
      child: AnimatedBuilder(
        animation: c,
        builder: (context, _) => Material(
          color: const Color(0xFFEDF4FC),
          child: Column(
            children: [
              header(),
              if (c.healthError != null ||
                  c.capabilities['status']?['database'] == false ||
                  c.capabilities['status']?['worker'] == false ||
                  c.refreshError != null ||
                  c.error.isNotEmpty ||
                  c.storageError.isNotEmpty)
                healthBanner(),
              Expanded(
                child: DecoratedBox(
                  decoration: const BoxDecoration(
                    image: DecorationImage(
                      image: AssetImage('assets/workspace/daylight-study.webp'),
                      fit: BoxFit.cover,
                      opacity: .65,
                    ),
                  ),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final desktop =
                          constraints.maxWidth >= _desktopBreakpoint;
                      return Padding(
                        padding: EdgeInsets.fromLTRB(
                          desktop ? 24 : 10,
                          desktop ? 18 : 10,
                          desktop ? 24 : 10,
                          desktop ? 20 : 10,
                        ),
                        child: _workspaceBody(desktop, constraints.maxHeight),
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
