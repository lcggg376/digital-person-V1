import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import 'library/controller.dart';

const _sceneLabels = {
  'chat': '普通聊天',
  'document_qa': '资料问答',
  'self_study': '自学追问',
  'study_intro': '学习说明',
  'review': '考后复习',
};

enum _Category {
  identity('身份', ['chat', 'self_study', 'study_intro', 'review']),
  speech('说话方式', [
    'chat',
    'document_qa',
    'self_study',
    'study_intro',
    'review',
  ]),
  boundary('禁说边界', [
    'chat',
    'document_qa',
    'self_study',
    'study_intro',
    'review',
  ]),
  learning('学习交互', ['self_study', 'study_intro', 'review']);

  const _Category(this.label, this.scenes);
  final String label;
  final List<String> scenes;
}

class _Entry {
  const _Entry(this.data);
  final Map<String, dynamic> data;
  String get id => data['id'] as String;
  _Category get category => _Category.values.byName(data['category'] as String);
  String get title => data['title'] as String;
  String get body => data['body'] as String;
  bool get enabled => data['enabled'] as bool;
  bool get preset => data['preset'] as bool;
  List<String> get scenes => List<String>.from(data['scenes'] as List);
  List<String> get phrases => List<String>.from(data['banned_phrases'] as List);
}

class PersonalityEditor extends StatefulWidget {
  const PersonalityEditor({super.key, required this.library});

  final LibraryController library;

  @override
  State<PersonalityEditor> createState() => _PersonalityEditorState();
}

class _PersonalityEditorState extends State<PersonalityEditor> {
  int? _version;
  List<_Entry> _entries = [];
  String _error = '';
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _request([Map<String, dynamic>? change]) async {
    final library = widget.library;
    final uri = Uri.parse(
      '${library.api.replaceFirst(RegExp(r'/$'), '')}/api/v1/personality',
    );
    final response =
        await (change == null
                ? library.client.get(uri)
                : library.client.put(
                    uri,
                    headers: {'content-type': 'application/json'},
                    body: jsonEncode({...change, 'version': _version}),
                  ))
            .timeout(const Duration(seconds: 10));
    final data =
        jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
    if (response.statusCode >= 400) {
      throw LibraryException(
        data['error']?['message'] as String? ?? '暂时无法保存人格设定',
        response.statusCode,
      );
    }
    final entries = (data['entries'] as List)
        .cast<Map<String, dynamic>>()
        .map(_Entry.new)
        .toList();
    if (!mounted) return;
    setState(() {
      _entries = entries;
      _version = data['version'] as int;
      _error = '';
    });
  }

  Future<void> _load([Map<String, dynamic>? change]) async {
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      await _request(change);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error is LibraryException ? error.message : '人格设定暂不可用';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => DefaultTabController(
    length: _Category.values.length,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('人格设定'),
        actions: [
          IconButton(
            tooltip: '重新读取',
            onPressed: _busy ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
        bottom: TabBar(
          isScrollable: true,
          tabs: [
            for (final category in _Category.values) Tab(text: category.label),
          ],
        ),
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const ListTile(title: Text('小七'), subtitle: Text('固定角色名称')),
          if (_busy) const LinearProgressIndicator(),
          if (_error.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                _error,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          Expanded(
            child: TabBarView(
              children: [
                for (final category in _Category.values)
                  ListView(
                    padding: const EdgeInsets.all(16),
                    children: [
                      Align(
                        alignment: Alignment.centerLeft,
                        child: FilledButton(
                          onPressed: _busy || _version == null
                              ? null
                              : () => _edit(category),
                          child: const Text('新增条目'),
                        ),
                      ),
                      for (final entry in _entries.where(
                        (entry) => entry.category == category,
                      ))
                        ListTile(
                          title: Text(entry.title),
                          subtitle: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(entry.body),
                              Text(_scenesText(category, entry.scenes)),
                            ],
                          ),
                          onTap: _busy ? null : () => _edit(category, entry),
                          trailing: Switch(
                            value: entry.enabled,
                            onChanged: _busy
                                ? null
                                : (enabled) => _load({
                                    'id': entry.id,
                                    'category': category.name,
                                    'body': entry.body,
                                    'enabled': enabled,
                                    'scenes': entry.scenes,
                                    'banned_phrases': entry.phrases,
                                  }),
                          ),
                        ),
                    ],
                  ),
              ],
            ),
          ),
        ],
      ),
    ),
  );

  Future<void> _edit(_Category category, [_Entry? entry]) async {
    await showDialog<void>(
      context: context,
      builder: (_) =>
          _EntryDialog(category: category, entry: entry, save: _request),
    );
  }
}

String _scenesText(_Category category, Iterable<String> scenes) =>
    category == _Category.boundary
    ? '所有对外表达'
    : scenes.map((scene) => _sceneLabels[scene]).join('、');

class _EntryDialog extends StatefulWidget {
  const _EntryDialog({
    required this.category,
    required this.entry,
    required this.save,
  });
  final _Category category;
  final _Entry? entry;
  final Future<void> Function(Map<String, dynamic>) save;

  @override
  State<_EntryDialog> createState() => _EntryDialogState();
}

class _EntryDialogState extends State<_EntryDialog> {
  final _form = GlobalKey<FormState>();
  late final _body = TextEditingController(text: widget.entry?.body);
  late final _phrases = TextEditingController(
    text: widget.entry?.phrases.join('\n'),
  );
  late final _scenes = {...(widget.entry?.scenes ?? widget.category.scenes)};
  bool _saving = false;
  String _error = '';

  @override
  void dispose() {
    _body.dispose();
    _phrases.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_form.currentState!.validate()) return;
    if (_scenes.isEmpty) {
      setState(() => _error = '请至少选择一个生效场景');
      return;
    }
    setState(() {
      _saving = true;
      _error = '';
    });
    try {
      await widget.save({
        if (widget.entry != null) 'id': widget.entry!.id,
        'category': widget.category.name,
        'body': _body.text.trim(),
        'enabled': widget.entry?.enabled ?? true,
        'scenes': _scenes.toList(),
        'banned_phrases': _phrases.text
            .split('\n')
            .map((line) => line.trim())
            .where((line) => line.isNotEmpty)
            .toList(),
      });
      if (mounted) Navigator.pop(context);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = error is LibraryException ? error.message : '暂时无法保存人格设定';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final category = widget.category;
    final fixedScenes =
        widget.entry?.preset == true || category == _Category.boundary;
    return AlertDialog(
      title: Text(widget.entry?.title ?? '新增${category.label}'),
      scrollable: true,
      content: SizedBox(
        width: 400,
        child: Form(
          key: _form,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                controller: _body,
                enabled: !_saving,
                minLines: 2,
                maxLines: 5,
                decoration: const InputDecoration(labelText: '设定正文（一至三句话）'),
                validator: (value) {
                  final sentences = (value ?? '')
                      .split(RegExp(r'[。！？!?]+|\.(?=\s|$)|\n+'))
                      .where((sentence) => sentence.trim().isNotEmpty);
                  if (sentences.isEmpty || sentences.length > 3)
                    return '请写一到三句话';
                  return null;
                },
              ),
              const SizedBox(height: 16),
              const Text('生效场景'),
              if (fixedScenes)
                Text(_scenesText(category, _scenes))
              else
                Wrap(
                  spacing: 8,
                  children: [
                    for (final scene in category.scenes)
                      FilterChip(
                        label: Text(_sceneLabels[scene]!),
                        selected: _scenes.contains(scene),
                        onSelected: _saving
                            ? null
                            : (selected) => setState(() {
                                if (selected) {
                                  _scenes.add(scene);
                                } else {
                                  _scenes.remove(scene);
                                }
                              }),
                      ),
                  ],
                ),
              if (category == _Category.boundary)
                TextFormField(
                  controller: _phrases,
                  enabled: !_saving,
                  minLines: 2,
                  maxLines: 5,
                  decoration: const InputDecoration(labelText: '具体禁语（每行一条）'),
                ),
              if (_error.isNotEmpty)
                Text(
                  _error,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving ? null : _save,
          child: const Text('保存'),
        ),
      ],
    );
  }
}
