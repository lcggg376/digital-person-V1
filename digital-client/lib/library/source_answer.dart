import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../conversations/models.dart';
import 'controller.dart';

final _monitors = Expando<_SourceStatusMonitor>();

class _SourceStatusMonitor extends ChangeNotifier {
  _SourceStatusMonitor(this.library);
  final LibraryController library;
  final registrations = <Object, Set<String>>{};
  final values = <String, Map<String, dynamic>>{};
  Timer? timer;
  bool refreshing = false, pending = false;

  void register(Object owner, Set<String> ids) {
    if (ids.isEmpty) return;
    registrations[owner] = ids;
    timer ??= Timer.periodic(const Duration(seconds: 5), (_) => refresh());
    if (refreshing) {
      pending = true;
    } else {
      scheduleMicrotask(refresh);
    }
  }

  void unregister(Object owner) {
    registrations.remove(owner);
    if (registrations.isEmpty) {
      timer?.cancel();
      timer = null;
      values.clear();
    }
  }

  Future<void> refresh() async {
    if (refreshing || registrations.isEmpty) return;
    refreshing = true;
    final ids = registrations.values.expand((ids) => ids).toSet().toList();
    final next = <String, Map<String, dynamic>>{};
    try {
      for (var start = 0; start < ids.length; start += 100) {
        final end = (start + 100).clamp(0, ids.length);
        final result = await library.request(
          'POST',
          'sources/status',
          body: {'document_ids': ids.sublist(start, end)},
        );
        for (final item in List<Map<String, dynamic>>.from(result['items'])) {
          next[item['document_id'] as String] = item;
        }
      }
    } catch (_) {
      next.clear();
    } finally {
      refreshing = false;
    }
    if (registrations.isEmpty) return;
    values
      ..clear()
      ..addAll(next);
    notifyListeners();
    if (pending) {
      pending = false;
      scheduleMicrotask(refresh);
    }
  }
}

class SourceAnswer extends StatefulWidget {
  const SourceAnswer({super.key, required this.record, required this.library});
  final TurnRecord record;
  final LibraryController library;

  @override
  State<SourceAnswer> createState() => _SourceAnswerState();
}

class _SourceAnswerState extends State<SourceAnswer> {
  late _SourceStatusMonitor monitor;

  @override
  void initState() {
    super.initState();
    attach();
  }

  void attach() {
    monitor = _monitors[widget.library] ??= _SourceStatusMonitor(
      widget.library,
    );
    final ids = widget.record.citations
        .map((c) => c['document_id'] as String)
        .toSet();
    monitor.addListener(changed);
    monitor.register(this, ids);
  }

  void changed() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(SourceAnswer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.library != widget.library ||
        oldWidget.record != widget.record) {
      monitor.unregister(this);
      monitor.removeListener(changed);
      attach();
    }
  }

  @override
  void dispose() {
    monitor.unregister(this);
    monitor.removeListener(changed);
    super.dispose();
  }

  String citationText(
    Map<String, dynamic> citation,
    Map<String, Map<String, dynamic>> statuses,
  ) {
    final status = statuses[citation['document_id']];
    if (status == null) return '来源暂不可确认';
    if (status['status'] == 'deleted') return '来源已删除';
    if (status['status'] != 'available') return '来源暂不可确认';
    final locator = Map<String, dynamic>.from(citation['locator'] as Map);
    final parts = <String>['《${status['display_name']}》'];
    if (status['name_collision'] == true) {
      parts.add('[${citation['document_id']}]');
    } else if (!status.containsKey('name_collision') &&
        citation['identity_hint'] != null) {
      parts.add('[${citation['identity_hint']}]');
    }
    if (locator['page'] != null) parts.add('第 ${locator['page']} 页');
    if (locator['kind'] == 'pdf' || locator['page'] != null) {
      if (locator['block'] != null) parts.add('解析文本块 ${locator['block']}');
    } else if (locator['paragraph'] != null) {
      parts.add('第 ${locator['paragraph']} 段');
    } else if (locator['block'] != null) {
      parts.add('正文块 ${locator['block']}');
    }
    return parts.join(' ');
  }

  @override
  Widget build(BuildContext context) {
    if (widget.record.segments.isEmpty)
      return SelectableText(widget.record.assistantText ?? '');
    {
      final current = monitor.values;
      final lines = <String>[];
      for (final segment in widget.record.segments) {
        final text = segment['text'] as String;
        final references = <String>[];
        for (final index in (segment['citations'] as List)) {
          if (index is int &&
              index >= 0 &&
              index < widget.record.citations.length) {
            references.add(
              citationText(widget.record.citations[index], current),
            );
          }
        }
        final prefix = segment['kind'] == 'general' ? '一般知识补充：' : '';
        lines.add(
          '$prefix$text${references.isEmpty ? '' : '（${references.join('；')}）'}',
        );
      }
      return SelectableText(lines.join('\n'));
    }
  }
}
