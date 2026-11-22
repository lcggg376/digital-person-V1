import 'package:material_ui/material_ui.dart';

import 'controller.dart';
import 'organization_page.dart';
import 'source_location.dart';

class LibraryPane extends StatefulWidget {
  const LibraryPane({
    super.key,
    required this.controller,
    required this.onClose,
    this.audioCleanupPending = false,
    this.onRetryAudio,
  });
  final LibraryController controller;
  final VoidCallback onClose;
  final bool audioCleanupPending;
  final VoidCallback? onRetryAudio;
  @override
  State<LibraryPane> createState() => _LibraryPaneState();
}

class _LibraryPaneState extends State<LibraryPane> {
  LibraryController get c => widget.controller;
  bool showCleanup = false;
  String stateName(dynamic value) =>
      const {
        'queued': '待处理',
        'running': '处理中',
        'ready': '可使用',
        'failed': '失败',
      }[value] ??
      '$value';
  String classification(dynamic value) =>
      (value == null || value == '') ? '未分类' : '$value';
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

  Future<void> editMetadata() async {
    final fields = {
      for (final key in ['display_name', 'subject', 'course', 'topic'])
        key: TextEditingController(text: c.selected?[key] ?? ''),
    };
    var saving = false;
    var failure = '';
    try {
      await showDialog<void>(
        context: context,
        builder: (dialog) => StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            insetPadding: const EdgeInsets.all(12),
            scrollable: true,
            title: const Text('名称与分类'),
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
                        setDialogState(() => saving = true);
                        await c.saveMetadata(
                          fields.map((key, value) => MapEntry(key, value.text)),
                        );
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

  Future<void> confirmDelete(Map<String, dynamic> document) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        insetPadding: const EdgeInsets.all(12),
        scrollable: true,
        title: const Text('删除资料？'),
        content: Text(
          '“${document['display_name']}”将移出资料库，并清理文件和解析内容。正在处理的任务也会停止。'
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
    if (c.error.isNotEmpty || c.storageError.isNotEmpty)
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text(
          [c.error, c.storageError].where((s) => s.isNotEmpty).join('\n'),
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      ),
    if (c.pendingUpload != null)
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

  List<Widget> listView() => [
    Wrap(
      spacing: 8,
      runSpacing: 4,
      children: [
        FilledButton.icon(
          onPressed:
              c.busy ||
                  c.pendingUpload != null ||
                  c.capabilities['status']?['database'] == false
              ? null
              : c.chooseAndUpload,
          icon: const Icon(Icons.upload_file),
          label: Text(c.busy ? '操作中…' : '导入资料'),
        ),
        OutlinedButton(
          onPressed: c.busy ? null : filters,
          child: const Text('筛选'),
        ),
        OutlinedButton.icon(
          onPressed: openOrganization,
          icon: const Icon(Icons.auto_awesome_outlined),
          label: const Text('知识整理'),
        ),
        if (c.filters.isNotEmpty)
          TextButton(
            onPressed: () => c.applyFilters({}),
            child: const Text('清除筛选'),
          ),
        TextButton(
          onPressed: () => setState(() => showCleanup = true),
          child: Text('待清理 (${c.cleanupTotal})'),
        ),
      ],
    ),
    Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Text(
        'PDF、DOCX、Markdown、HTML · 最多 ${byteLimitLabel(c.maximumBytes)}\n'
        '不支持扫描 OCR；上传后需完成解析与索引准备。',
        style: Theme.of(context).textTheme.bodySmall,
      ),
    ),
    if (c.capabilities['limits'] case final Map<String, dynamic> limits)
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          onPressed: () => showImportLimits(limits),
          child: const Text('查看导入限制'),
        ),
      ),
    if (c.capabilities['status']?['worker'] == false)
      const Text('文档处理服务暂未运行，已接收资料会保留在待处理队列。'),
    if (c.filters.isNotEmpty)
      Text(
        '当前筛选：${c.filters.entries.map((e) => '${const {'subject': '学科', 'course': '课程', 'topic': '主题'}[e.key]}=${classification(e.value)}').join('，')}',
      ),
    if (c.documents.isEmpty && !c.loading)
      const Padding(padding: EdgeInsets.all(24), child: Text('暂无符合条件的资料。')),
    for (final document in c.documents)
      Card(
        key: ValueKey(document['id']),
        child: ListTile(
          title: Text(
            document['display_name'],
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            '${document['format'].toString().toUpperCase()} · ${stateName(document['status'])}\n${classification(document['subject'])} / ${classification(document['course'])} / ${classification(document['topic'])}\n${timeLabel(document['created_at'])} · ${shortId(document['id'])}',
          ),
          isThreeLine: true,
          onTap: () => c.select(document),
          trailing: const Icon(Icons.chevron_right),
        ),
      ),
    Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        TextButton(
          onPressed: c.offset > 0
              ? () => c.page((c.offset - 20).clamp(0, c.total))
              : null,
          child: const Text('上一页'),
        ),
        Text('共 ${c.total} 份'),
        TextButton(
          onPressed: c.offset + 20 < c.total
              ? () => c.page(c.offset + 20)
              : null,
          child: const Text('下一页'),
        ),
      ],
    ),
  ];

  List<Widget> details() {
    final document = c.selected!, body = c.content;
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
      Text(
        '${stateName(document['status'])} · ${classification(document['subject'])} / ${classification(document['course'])} / ${classification(document['topic'])}',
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
      Wrap(
        spacing: 8,
        children: [
          OutlinedButton.icon(
            onPressed: () => openOrganization(document['id'] as String),
            icon: const Icon(Icons.auto_awesome_outlined),
            label: const Text('知识整理'),
          ),
          TextButton(
            onPressed: c.busy ? null : editMetadata,
            child: const Text('改名与分类'),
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
      if (body != null) ...[
        Text(body['quality'] == 'partial' ? '部分解析 · 请核对以下限制' : '正文已解析'),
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

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: c,
    builder: (context, _) => Material(
      color: Theme.of(context).colorScheme.surface,
      elevation: 6,
      child: Column(
        children: [
          Row(
            children: [
              IconButton(
                tooltip: '返回聊天',
                onPressed: widget.onClose,
                icon: const Icon(Icons.arrow_back),
              ),
              Expanded(
                child: Text(
                  showCleanup ? '待清理资料' : '资料库',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              IconButton(
                tooltip: '刷新资料',
                onPressed: c.loading ? null : c.refresh,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          const Divider(height: 1),
          Expanded(
            child: ListView(
              key: ValueKey(
                '${showCleanup}_${c.selected?['id']}_${c.content?['offset']}',
              ),
              padding: const EdgeInsets.all(12),
              children: [
                ...notices(),
                if (showCleanup) ...[
                  TextButton(
                    onPressed: () => setState(() => showCleanup = false),
                    child: const Text('返回资料库'),
                  ),
                  const Text('这些资料已移出资料库，无法预览或检索。'),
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
                ] else if (c.selected != null)
                  ...details()
                else
                  ...listView(),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}
