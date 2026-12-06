import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import 'controller.dart';

class ReindexControl extends StatefulWidget {
  const ReindexControl({
    super.key,
    required this.library,
    required this.documentId,
    this.reindexStatus,
  });

  final LibraryController library;
  final String documentId;
  final String? reindexStatus;

  @override
  State<ReindexControl> createState() => _ReindexControlState();
}

class _ReindexControlState extends State<ReindexControl> {
  Map<String, dynamic>? _job;
  String? _requestId;
  String? _error;
  Timer? _poll;
  bool _loaded = false;
  bool _requesting = false;
  bool _submitting = false;

  String get _route => 'documents/${widget.documentId}/reindex';
  bool get _active => ['queued', 'running'].contains(_job?['status']);

  @override
  void initState() {
    super.initState();
    unawaited(_check());
  }

  @override
  void didUpdateWidget(ReindexControl oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.reindexStatus != oldWidget.reindexStatus &&
        widget.reindexStatus != _job?['status']) {
      unawaited(_check());
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  void _schedulePoll() {
    _poll?.cancel();
    if (_active) {
      _poll = Timer(const Duration(seconds: 2), () => unawaited(_check()));
    }
  }

  Future<void> _check() async {
    if (_requesting || _submitting) return;
    _requesting = true;
    final wasActive = _active;
    try {
      final result = await widget.library.request('GET', _route);
      if (!mounted) return;
      setState(() {
        _loaded = true;
        _job = result['job'] as Map<String, dynamic>?;
        _error = null;
      });
      if (wasActive && !_active) unawaited(widget.library.refresh());
    } catch (error) {
      if (mounted) setState(() => _error = '读取重新索引任务失败：$error');
    } finally {
      _requesting = false;
      if (mounted) _schedulePoll();
    }
  }

  Future<void> _submit() async {
    if (_active || _submitting || _requesting) return;
    setState(() {
      _submitting = true;
      _error = null;
      _requestId ??= const Uuid().v4();
    });
    try {
      final result = await widget.library.request(
        'POST',
        _route,
        body: {'request_id': _requestId},
      );
      if (!mounted) return;
      setState(() {
        _job = result['job'] as Map<String, dynamic>;
        _requestId = null;
      });
      unawaited(widget.library.refresh());
    } catch (error) {
      if (!mounted) return;
      setState(() {
        if (error is LibraryException && error.status < 500) {
          _requestId = null;
          _error = '提交重新索引失败：$error';
        } else {
          _error = '重新索引提交结果未确认。可重试同一次请求：$error';
        }
      });
    } finally {
      if (mounted) {
        setState(() => _submitting = false);
        _schedulePoll();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = _job?['status'];
    final message = _submitting
        ? '正在提交重新索引任务'
        : switch (status) {
            'queued' => '重新索引排队中',
            'running' => '正在重新索引',
            'succeeded' => '重新索引完成',
            'failed' => '重新索引失败',
            _ => null,
          };
    final error = _error ?? _job?['error']?['message'] as String?;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OutlinedButton.icon(
              onPressed: _loaded && !_submitting && !_active ? _submit : null,
              icon: const Icon(Icons.refresh),
              label: const Text('重新索引'),
            ),
            if (message != null) Text(message),
            if (!_loaded && _error == null) const Text('正在读取索引任务'),
            if (!_loaded && _error != null)
              TextButton(onPressed: _check, child: const Text('重试读取')),
          ],
        ),
        if (_submitting || _active)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: LinearProgressIndicator(semanticsLabel: message),
          ),
        if (error != null)
          Text(
            error,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        if (status == 'failed') const Text('旧索引仍可检索。'),
      ],
    );
  }
}
