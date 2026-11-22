import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'controller.dart';

String _chapterLabel(
  List<Map<String, dynamic>> chapters,
  Map<String, dynamic> chapter,
) {
  final matches = chapters
      .where((item) => item['title'] == chapter['title'])
      .toList();
  if (matches.length == 1) return chapter['title'] as String;
  final index = matches.indexWhere((item) => item['id'] == chapter['id']);
  return '${chapter['title']}（第 ${index + 1} 处）';
}

class ScopeSummary extends StatefulWidget {
  const ScopeSummary({super.key, required this.library, required this.scope});
  final LibraryController library;
  final Map<String, dynamic> scope;

  @override
  State<ScopeSummary> createState() => _ScopeSummaryState();
}

class _ScopeSummaryState extends State<ScopeSummary> {
  String? description;
  Timer? timer;
  bool refreshing = false;
  int generation = 0;

  @override
  void initState() {
    super.initState();
    refresh();
    timer = Timer.periodic(const Duration(seconds: 5), (_) => refresh());
  }

  @override
  void didUpdateWidget(ScopeSummary oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scope != widget.scope ||
        oldWidget.library != widget.library) {
      generation++;
      description = null;
      if (!refreshing) refresh();
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    generation++;
    super.dispose();
  }

  Future<void> refresh() async {
    if (refreshing) return;
    refreshing = true;
    final previousGeneration = generation;
    final result = await describe();
    refreshing = false;
    if (!mounted) return;
    if (previousGeneration != generation) {
      refresh();
      return;
    }
    setState(() => description = result);
  }

  Future<String> describe() async {
    try {
      final result = await widget.library.request(
        'POST',
        'scopes/validate',
        body: widget.scope,
      );
      final documents = List<Map<String, dynamic>>.from(result['documents']);
      final selected = List<Map<String, dynamic>>.from(
        widget.scope['documents'],
      );
      final labels = <String>[];
      for (final document in documents) {
        var name = document['display_name'] as String;
        final entry = selected.firstWhere(
          (item) => item['document_id'] == document['id'],
        );
        final chapterId = entry['chapter_id'];
        if (chapterId != null) {
          final details = await widget.library.request(
            'GET',
            'documents/${document['id']}/chapters',
          );
          final chapters = List<Map<String, dynamic>>.from(details['items']);
          final chapter = chapters
              .where((item) => item['id'] == chapterId)
              .firstOrNull;
          if (chapter == null || chapter['available'] != true)
            return '资料已失效，请重选';
          name = '$name / ${_chapterLabel(chapters, chapter)}';
        }
        labels.add(name);
      }
      return labels.join('、');
    } on LibraryException catch (e) {
      return e.status == 404 || e.status == 409 || e.status == 422
          ? '资料已失效，请重选'
          : '资料状态暂不可确认';
    } catch (_) {
      return '资料状态暂不可确认';
    }
  }

  @override
  Widget build(BuildContext context) =>
      Text(description ?? '正在检查资料范围', overflow: TextOverflow.ellipsis);
}

/// The selection is resolved against all pages before the user confirms it.
class ScopeDialog extends StatefulWidget {
  const ScopeDialog({super.key, required this.library});
  final LibraryController library;

  @override
  State<ScopeDialog> createState() => _ScopeDialogState();
}

class _ScopeDialogState extends State<ScopeDialog> {
  final selected = <String>{};
  List<Map<String, dynamic>> documents = [];
  List<Map<String, dynamic>> chapters = [];
  String mode = '资料';
  String? course, chapterDocument, chapter;
  String error = '';
  bool loading = true, validating = false;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      final all = <Map<String, dynamic>>[];
      var offset = 0;
      while (true) {
        final page = await widget.library.request(
          'GET',
          'documents',
          query: {'offset': offset, 'limit': 100},
        );
        final items = List<Map<String, dynamic>>.from(page['items']);
        all.addAll(
          items.where(
            (d) => d['status'] == 'ready' && d['active_parse_version'] != null,
          ),
        );
        offset += items.length;
        if (offset >= (page['total'] as int) || items.isEmpty) break;
      }
      if (mounted)
        setState(() {
          documents = all;
          loading = false;
        });
    } catch (e) {
      if (mounted)
        setState(() {
          error = '资料加载失败：$e';
          loading = false;
        });
    }
  }

  String courseKey(Map<String, dynamic> document) =>
      '${document['subject'] ?? ''}\u0000${document['course'] ?? ''}';

  String courseLabel(String value) {
    final parts = value.split('\u0000');
    return '${parts.first.isEmpty ? '未分类学科' : parts.first} / ${parts.last}';
  }

  Future<void> loadChapters(String id) async {
    setState(() {
      chapterDocument = id;
      chapter = null;
      chapters = [];
      error = '';
    });
    try {
      final result = await widget.library.request(
        'GET',
        'documents/$id/chapters',
      );
      if (mounted && chapterDocument == id) {
        setState(
          () => chapters = List<Map<String, dynamic>>.from(result['items']),
        );
      }
    } catch (e) {
      if (mounted && chapterDocument == id) setState(() => error = '章节加载失败：$e');
    }
  }

  Future<void> confirm() async {
    final chosen = switch (mode) {
      '课程' =>
        documents
            .where((d) => course != null && courseKey(d) == course)
            .toList(),
      '章节' =>
        documents
            .where((d) => d['id'] == chapterDocument && chapter != null)
            .toList(),
      _ => documents.where((d) => selected.contains(d['id'])).toList(),
    };
    if (chosen.isEmpty) {
      setState(() => error = '请选择可使用的资料或章节');
      return;
    }
    final scope = <String, dynamic>{
      'documents': [
        for (final document in chosen)
          {
            'document_id': document['id'],
            'parse_version': document['active_parse_version'],
            'chapter_id': mode == '章节' ? chapter : null,
          },
      ],
    };
    setState(() {
      validating = true;
      error = '';
    });
    try {
      await widget.library.request('POST', 'scopes/validate', body: scope);
      if (mounted) Navigator.pop(context, scope);
    } catch (e) {
      if (mounted) setState(() => error = '资料范围不可用，请重新选择：$e');
    } finally {
      if (mounted) setState(() => validating = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final courses =
        documents
            .where((d) => (d['course'] as String? ?? '').isNotEmpty)
            .map(courseKey)
            .toSet()
            .toList()
          ..sort();
    final courseDocuments = documents
        .where((d) => course != null && courseKey(d) == course)
        .toList();
    return AlertDialog(
      title: const Text('选择资料范围'),
      content: SizedBox(
        width: 500,
        height: (MediaQuery.sizeOf(context).height * .55)
            .clamp(100, 440)
            .toDouble(),
        child: loading
            ? const Center(child: CircularProgressIndicator())
            : SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    DropdownButton<String>(
                      value: mode,
                      isExpanded: true,
                      items: ['资料', '课程', '章节']
                          .map(
                            (v) => DropdownMenuItem(value: v, child: Text(v)),
                          )
                          .toList(),
                      onChanged: validating
                          ? null
                          : (v) => setState(() {
                              mode = v!;
                              error = '';
                            }),
                    ),
                    if (error.isNotEmpty) Text(error),
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (documents.isEmpty) const Text('暂无可使用的资料'),
                        if (mode == '资料')
                          for (final doc in documents)
                            CheckboxListTile(
                              value: selected.contains(doc['id']),
                              title: Text(doc['display_name']),
                              subtitle: Text(
                                '${doc['subject'] ?? ''} ${doc['course'] ?? ''}',
                              ),
                              onChanged: validating
                                  ? null
                                  : (v) => setState(() {
                                      if (v == true) {
                                        selected.add(doc['id']);
                                      } else {
                                        selected.remove(doc['id']);
                                      }
                                    }),
                            ),
                        if (mode == '课程') ...[
                          DropdownButton<String>(
                            value: course,
                            hint: const Text('选择课程'),
                            isExpanded: true,
                            items: courses
                                .map(
                                  (v) => DropdownMenuItem(
                                    value: v,
                                    child: Text(courseLabel(v)),
                                  ),
                                )
                                .toList(),
                            onChanged: validating
                                ? null
                                : (v) => setState(() => course = v),
                          ),
                          for (final doc in courseDocuments)
                            ListTile(title: Text(doc['display_name'])),
                        ],
                        if (mode == '章节') ...[
                          DropdownButton<String>(
                            value: chapterDocument,
                            hint: const Text('选择资料'),
                            isExpanded: true,
                            items: documents
                                .map(
                                  (d) => DropdownMenuItem(
                                    value: d['id'] as String,
                                    child: Text(
                                      d['display_name'],
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                )
                                .toList(),
                            onChanged: validating
                                ? null
                                : (v) {
                                    if (v != null) loadChapters(v);
                                  },
                          ),
                          for (final item in chapters)
                            CheckboxListTile(
                              value: chapter == item['id'],
                              title: Text(_chapterLabel(chapters, item)),
                              subtitle: item['available'] == true
                                  ? null
                                  : const Text('章节边界无法确认'),
                              onChanged:
                                  item['available'] == true && !validating
                                  ? (v) => setState(
                                      () => chapter = v == true
                                          ? item['id']
                                          : null,
                                    )
                                  : null,
                            ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
      ),
      actions: [
        TextButton(
          onPressed: validating ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: loading || validating ? null : confirm,
          child: const Text('确认范围'),
        ),
      ],
    );
  }
}
