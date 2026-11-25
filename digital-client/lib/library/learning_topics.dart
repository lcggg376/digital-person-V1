import 'package:material_ui/material_ui.dart';

import 'controller.dart';

class LearningTopicsPage extends StatefulWidget {
  const LearningTopicsPage({
    super.key,
    required this.library,
    required this.documentId,
    required this.documentName,
  });

  final LibraryController library;
  final String documentId;
  final String documentName;

  @override
  State<LearningTopicsPage> createState() => _LearningTopicsPageState();
}

class _LearningTopicsPageState extends State<LearningTopicsPage> {
  late Future<Map<String, dynamic>> _topics;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _topics = _load();
  }

  Future<Map<String, dynamic>> _load() => widget.library.learningRequest(
    'GET',
    'topics',
    query: {'document_id': widget.documentId},
  );

  Future<void> _update(
    String method,
    String route,
    Map<String, dynamic> body,
  ) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.library.learningRequest(method, route, body: body);
      if (mounted) setState(() => _topics = _load());
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _edit([Map<String, dynamic>? topic]) async {
    var value = '${topic?['name'] ?? ''}';
    final name = await showDialog<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: Text(topic == null ? '登记资料主题' : '修改资料主题名称'),
          content: TextFormField(
            autofocus: true,
            initialValue: value,
            maxLength: 120,
            decoration: const InputDecoration(labelText: '主题名称'),
            onChanged: (text) => update(() => value = text),
            onFieldSubmitted: (_) {
              if (value.trim().isNotEmpty)
                Navigator.of(context).pop(value.trim());
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: value.trim().isEmpty
                  ? null
                  : () => Navigator.of(context).pop(value.trim()),
              child: const Text('保存主题'),
            ),
          ],
        ),
      ),
    );
    if (name == null || !mounted) return;
    if (topic == null) {
      await _update('POST', 'topics', {
        'document_id': widget.documentId,
        'name': name,
      });
    } else {
      await _update('PATCH', "topics/${topic['id']}", {'name': name});
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('资料主题')),
    body: SafeArea(
      child: FutureBuilder<Map<String, dynamic>>(
        future: _topics,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return Center(
              child: TextButton(
                onPressed: () => setState(() => _topics = _load()),
                child: Text('${snapshot.error} · 重试'),
              ),
            );
          }
          final items = (snapshot.data?['items'] as List? ?? const [])
              .whereType<Map<String, dynamic>>();
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Text(
                widget.documentName,
                style: Theme.of(context).textTheme.titleLarge,
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: FilledButton(
                  onPressed: _saving ? null : _edit,
                  child: const Text('登记主题'),
                ),
              ),
              if (_error case final problem?) Text(problem),
              if (items.isEmpty) const Text('还没有资料主题'),
              for (final topic in items)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${topic['name']}',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        Text(topic['enabled'] == true ? '已启用' : '已停用'),
                        Wrap(
                          children: [
                            TextButton(
                              onPressed: _saving ? null : () => _edit(topic),
                              child: const Text('改名'),
                            ),
                            TextButton(
                              onPressed: _saving
                                  ? null
                                  : () => _update(
                                      'PATCH',
                                      "topics/${topic['id']}",
                                      {'enabled': topic['enabled'] != true},
                                    ),
                              child: Text(
                                topic['enabled'] == true ? '停用' : '启用',
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    ),
  );
}
