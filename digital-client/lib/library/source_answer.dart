import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import '../conversations/models.dart';
import 'controller.dart';
import 'source_location.dart';

final _monitors = Expando<_SourceStatusMonitor>();
const _identityFields = ['document_id', 'parse_version', 'block_id'];

bool _hasIdentity(Map<String, dynamic> source, String field) =>
    source[field] is String && (source[field] as String).isNotEmpty;

Map<String, dynamic> _requestFor(Map<String, dynamic> source) {
  if (!_identityFields.every((field) => _hasIdentity(source, field))) {
    return {'document_id': source['document_id']};
  }
  final locator = source['locator'];
  return {
    for (final field in _identityFields) field: source[field],
    if (locator is Map<String, dynamic>)
      'locator': {
        for (final key in locator.keys.toList()..sort()) key: locator[key],
      },
    for (final field in ['start_offset', 'end_offset', 'quote'])
      if (source[field] != null) field: source[field],
  };
}

class _SourceStatusMonitor extends ChangeNotifier {
  _SourceStatusMonitor(this.library);

  final LibraryController library;
  final registrations = <Object, Map<String, Map<String, dynamic>>>{};
  final values = <String, Map<String, dynamic>>{};
  final invalidatedDuringRefresh = <String>{};
  Timer? timer;
  bool refreshing = false, pending = false;

  void register(Object owner, List<Map<String, dynamic>> sources) {
    final requests = <String, Map<String, dynamic>>{};
    for (final source in sources) {
      if (!_hasIdentity(source, 'document_id')) continue;
      final request = _requestFor(source);
      requests[jsonEncode(request)] = request;
    }
    if (requests.isEmpty) {
      unregister(owner);
      return;
    }
    if (setEquals(registrations[owner]?.keys.toSet(), requests.keys.toSet())) {
      return;
    }
    registrations[owner] = requests;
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

  void invalidate(String key) {
    if (!values.containsKey(key)) return;
    values[key] = {...values[key]!, 'status': 'invalid_location'};
    if (refreshing) invalidatedDuringRefresh.add(key);
    notifyListeners();
  }

  Future<void> refresh() async {
    if (refreshing || registrations.isEmpty) return;
    refreshing = true;
    final requests = {for (final requests in registrations.values) ...requests};
    final next = <String, Map<String, dynamic>>{};
    try {
      for (final exact in [false, true]) {
        final selected = requests.entries
            .where((entry) => entry.value.containsKey('block_id') == exact)
            .toList();
        for (var start = 0; start < selected.length; start += 100) {
          final end = (start + 100).clamp(0, selected.length);
          final batch = selected.sublist(start, end);
          try {
            final result = await library.request(
              'POST',
              'sources/status',
              body: exact
                  ? {
                      'sources': [for (final entry in batch) entry.value],
                    }
                  : {
                      'document_ids': [
                        for (final entry in batch) entry.value['document_id'],
                      ],
                    },
            );
            final items = List<Map<String, dynamic>>.from(result['items']);
            final identity = exact ? _identityFields : const ['document_id'];
            for (var i = 0; i < batch.length && i < items.length; i++) {
              final expected = batch[i].value;
              final received = items[i];
              if (identity.every(
                (field) => received[field] == expected[field],
              )) {
                next[batch[i].key] = received;
              }
            }
          } catch (_) {
            // Unconfirmed references stay closed until a successful refresh.
          }
        }
      }
    } finally {
      refreshing = false;
      if (registrations.isNotEmpty) {
        for (final key in invalidatedDuringRefresh) {
          if (values.containsKey(key)) next[key] = values[key]!;
        }
        values
          ..clear()
          ..addAll(next);
        notifyListeners();
      }
      invalidatedDuringRefresh.clear();
      if (pending) {
        pending = false;
        scheduleMicrotask(refresh);
      }
    }
  }
}

class _Reference {
  _Reference(this.source, this.monitor) : key = jsonEncode(_requestFor(source));

  final Map<String, dynamic> source;
  final _SourceStatusMonitor monitor;
  final String key;

  Map<String, dynamic>? get current => monitor.values[key];
  bool get exact =>
      _identityFields.every((field) => _hasIdentity(source, field));
  bool get available =>
      source['available'] != false &&
      exact &&
      current?['status'] == 'available';

  String? get displayName {
    final name = current?['display_name'] ?? source['display_name'];
    return name is String && name.isNotEmpty ? name : null;
  }

  String? get identityHint {
    if (current?['name_collision'] == true) return '${source['document_id']}';
    if (current?['name_collision'] == null && source['identity_hint'] != null) {
      return '${source['identity_hint']}';
    }
    return null;
  }

  String location({bool detailed = false, bool learning = false}) {
    final locator = source['locator'] is Map
        ? Map<String, dynamic>.from(source['locator'])
        : <String, dynamic>{};
    if (learning) return learningSourceLocation(locator);
    final normalized = sourceLocation(locator, detailed: detailed);
    return normalized.isEmpty && source['label'] is String
        ? source['label'] as String
        : normalized;
  }

  String? get warning => switch (current?['status']) {
    'deleted' => '来源已删除',
    'missing' => '找不到原资料',
    'not_ready' => '资料尚不可用',
    'version_changed' || 'invalid_location' => '原出处已失效',
    _ when source['available'] == false => '来源已失效',
    'available' when exact => null,
    'available' => '旧出处待核对',
    _ => '来源暂不可确认',
  };

  String label({bool detailed = false, bool learning = false}) {
    final position = location(detailed: detailed, learning: learning);
    final parts = [
      if (displayName case final name?) '《$name》',
      if (identityHint case final hint?) '[$hint]',
      if (position.isNotEmpty) position,
    ];
    return [
      if (parts.isNotEmpty) parts.join(' '),
      if (warning case final status?) status,
    ].join(' · ');
  }

  Future<void> open(BuildContext context) async {
    if (!available) return;
    final future = _read();
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('资料原文'),
        content: FutureBuilder<({String? text, String? problem})>(
          future: future,
          builder: (context, snapshot) {
            final result = snapshot.data;
            if (result == null) return const LinearProgressIndicator();
            if (result.problem != null) return Text(result.problem!);
            return SingleChildScrollView(child: SelectableText(result.text!));
          },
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

  Future<({String? text, String? problem})> _read() async {
    try {
      final result = await monitor.library.request(
        'GET',
        'documents/${source['document_id']}/content',
        query: {
          'blockId': source['block_id'],
          'parseVersion': source['parse_version'],
          'limit': 1,
        },
      );
      final items = result['items'] as List?;
      if (items == null ||
          items.isEmpty ||
          items.first['id'] != source['block_id'] ||
          items.first['parse_version'] != source['parse_version']) {
        throw const LibraryException('原出处已失效', 409);
      }
      return (text: items.first['text'] as String, problem: null);
    } on LibraryException catch (error) {
      if (error.status == 404 || error.status == 409) {
        monitor.invalidate(key);
        return (text: null, problem: '原出处已失效');
      }
      return (text: null, problem: error.message);
    } catch (_) {
      return (text: null, problem: '暂无法核对资料原文');
    }
  }
}

class _SourceStatus extends StatefulWidget {
  const _SourceStatus({
    required this.library,
    required this.sources,
    required this.builder,
  });

  final LibraryController library;
  final List<Map<String, dynamic>> sources;
  final Widget Function(BuildContext, List<_Reference>) builder;

  @override
  State<_SourceStatus> createState() => _SourceStatusState();
}

class _SourceStatusState extends State<_SourceStatus> {
  late _SourceStatusMonitor monitor;

  void attach() {
    monitor = _monitors[widget.library] ??= _SourceStatusMonitor(
      widget.library,
    );
    monitor.register(this, widget.sources);
  }

  @override
  void initState() {
    super.initState();
    attach();
  }

  @override
  void didUpdateWidget(_SourceStatus oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.library == widget.library &&
        identical(oldWidget.sources, widget.sources)) {
      return;
    }
    if (oldWidget.library != widget.library) monitor.unregister(this);
    attach();
  }

  @override
  void dispose() {
    monitor.unregister(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: monitor,
    builder: (context, _) => widget.builder(context, [
      for (final source in widget.sources) _Reference(source, monitor),
    ]),
  );
}

class SourceReferences extends StatelessWidget {
  const SourceReferences({
    super.key,
    required this.library,
    required this.sources,
    this.stacked = false,
    this.learning = false,
  });

  final LibraryController library;
  final List<Map<String, dynamic>> sources;
  final bool stacked, learning;

  @override
  Widget build(BuildContext context) => _SourceStatus(
    library: library,
    sources: sources,
    builder: (context, references) => Wrap(
      children: [
        for (final reference in references)
          TextButton.icon(
            onPressed: reference.available
                ? () => reference.open(context)
                : null,
            icon: const Icon(Icons.source_outlined),
            label: stacked
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        reference.displayName ?? '资料',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (reference.identityHint case final hint?)
                        Text('[$hint]'),
                      if (reference.location(detailed: true, learning: learning)
                          case final location when location.isNotEmpty)
                        Text(location),
                      if (reference.warning case final status?) Text(status),
                    ],
                  )
                : Text(reference.label(detailed: true, learning: learning)),
          ),
      ],
    ),
  );
}

class SourceAnswer extends StatefulWidget {
  const SourceAnswer({super.key, required this.record, required this.library});
  final TurnRecord record;
  final LibraryController library;

  @override
  State<SourceAnswer> createState() => _SourceAnswerState();
}

class _SourceAnswerState extends State<SourceAnswer> {
  final links = <int, TapGestureRecognizer>{};

  @override
  void dispose() {
    for (final link in links.values) {
      link.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.record.segments.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SelectableText(widget.record.assistantText ?? ''),
          SourceReferences(
            library: widget.library,
            sources: widget.record.citations,
          ),
        ],
      );
    }
    return _SourceStatus(
      library: widget.library,
      sources: widget.record.citations,
      builder: (context, references) {
        final children = <TextSpan>[];
        for (final segment in widget.record.segments) {
          if (children.isNotEmpty) children.add(const TextSpan(text: '\n'));
          final prefix = segment['kind'] == 'general' ? '模型补充：' : '';
          children.add(TextSpan(text: '$prefix${segment['text']}'));
          final indices = (segment['citations'] as List? ?? const [])
              .whereType<int>()
              .where((index) => index >= 0 && index < references.length);
          if (indices.isEmpty) continue;
          children.add(const TextSpan(text: '（'));
          for (final (position, index) in indices.indexed) {
            if (position > 0) children.add(const TextSpan(text: '；'));
            final reference = references[index];
            final link = reference.available
                ? (links[index] ??= TapGestureRecognizer())
                : null;
            link?.onTap = () => reference.open(context);
            children.add(
              TextSpan(
                text: reference.label(),
                recognizer: link,
                style: link == null
                    ? null
                    : const TextStyle(decoration: TextDecoration.underline),
              ),
            );
          }
          children.add(const TextSpan(text: '）'));
        }
        return SelectableText.rich(TextSpan(children: children));
      },
    );
  }
}
