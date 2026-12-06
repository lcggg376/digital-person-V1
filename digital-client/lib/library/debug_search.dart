import 'package:material_ui/material_ui.dart';

import 'controller.dart';
import 'scope_dialog.dart';
import 'source_location.dart';

class LibraryDebugSearch extends StatefulWidget {
  const LibraryDebugSearch({super.key, required this.library});

  final LibraryController library;

  @override
  State<LibraryDebugSearch> createState() => _LibraryDebugSearchState();
}

class _LibraryDebugSearchState extends State<LibraryDebugSearch> {
  final _query = TextEditingController();
  Map<String, dynamic>? _scope;
  bool _searching = false;
  String? _error;
  List<Map<String, dynamic>>? _hits;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _selectScope() async {
    final scope = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => ScopeDialog(library: widget.library, documentsOnly: true),
    );
    if (mounted && scope != null) _changeScope(scope);
  }

  void _changeScope(Map<String, dynamic>? scope) => setState(() {
    _scope = scope;
    _hits = null;
    _error = null;
  });

  Future<void> _search() async {
    final query = _query.text.trim();
    if (_searching || query.isEmpty) return;
    setState(() {
      _searching = true;
      _hits = null;
      _error = null;
    });
    try {
      final result = await widget.library.request(
        'POST',
        'search/debug',
        body: {'query': query, if (_scope != null) 'scope': _scope},
      );
      if (mounted) {
        setState(
          () => _hits = List<Map<String, dynamic>>.from(result['items']),
        );
      }
    } on LibraryException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (_) {
      if (mounted) setState(() => _error = '暂时无法连接检索服务，请重试。');
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  Widget _hit(Map<String, dynamic> hit) {
    final theme = Theme.of(context);
    final locator = hit['locator'];
    final headings =
        hit['chapter_path'] ??
        (locator is Map<String, dynamic> ? locator['heading_path'] : null);
    final path = headings is List
        ? headings.whereType<String>().join(' / ')
        : '';
    final location = locator is Map<String, dynamic>
        ? sourceLocation(locator, detailed: false)
        : '';
    final score = hit['score'] as num;
    final name = hit['display_name'] as String;
    final filename = hit['original_name'] as String?;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 6,
      children: [
        Text(name, style: theme.textTheme.titleSmall),
        if (filename != null && filename != name)
          Text(filename, style: theme.textTheme.bodySmall),
        Text(
          '标题路径：${path.isEmpty ? '无标题' : path}${location.isEmpty ? '' : ' · $location'}',
          style: theme.textTheme.bodySmall,
        ),
        Text(
          '分数 ${score.toStringAsPrecision(6)}',
          style: theme.textTheme.bodySmall,
        ),
        Text(hit['text'] as String),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 12,
    children: [
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8,
        children: [
          Expanded(
            child: TextField(
              controller: _query,
              readOnly: _searching,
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
          FilledButton(
            onPressed: _searching || _query.text.trim().isEmpty
                ? null
                : _search,
            child: const Text('检索'),
          ),
        ],
      ),
      Wrap(
        spacing: 8,
        children: [
          TextButton.icon(
            onPressed: _searching ? null : _selectScope,
            icon: const Icon(Icons.filter_list, size: 18),
            label: Text(_scope == null ? '选择资料范围' : '更换资料范围'),
          ),
          if (_scope != null)
            TextButton(
              onPressed: _searching ? null : () => _changeScope(null),
              child: const Text('查全库'),
            ),
          if (_scope != null)
            ScopeSummary(library: widget.library, scope: _scope!),
        ],
      ),
      if (_searching)
        const LinearProgressIndicator(semanticsLabel: '正在查询索引')
      else if (_error case final error?)
        Semantics(
          liveRegion: true,
          child: Text(
            error,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        )
      else if (_hits case final hits?) ...[
        Text(hits.isEmpty ? '没有找到匹配的片段' : '${hits.length} 条命中'),
        for (final hit in hits) ...[const Divider(height: 1), _hit(hit)],
      ] else if (_scope == null)
        const Text('查询所有已就绪的资料。'),
    ],
  );
}
