import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../library/controller.dart';
import '../library/source_location.dart';
import '../demo_controller.dart';

class LearningRequestException implements Exception {
  const LearningRequestException(this.message, this.status);
  final String message;
  final int status;
  @override
  String toString() => message;
}

class LearningPage extends StatefulWidget {
  const LearningPage({
    super.key,
    required this.library,
    this.scope,
    this.conversationId,
    this.recordsOnly = false,
    this.demo,
    this.documentId,
    this.chapterId,
    this.initialRecordId,
    this.onRecordSelected,
    this.statusInterval = const Duration(seconds: 2),
  });

  final LibraryController library;
  final Map<String, dynamic>? scope;
  final String? conversationId;
  final bool recordsOnly;
  final DemoController? demo;
  final String? documentId;
  final String? chapterId;
  final String? initialRecordId;
  final Future<void> Function(String)? onRecordSelected;
  final Duration statusInterval;

  @override
  State<LearningPage> createState() => _LearningPageState();
}

class _LearningPageState extends State<LearningPage> {
  final input = TextEditingController();
  Map<String, dynamic>? draft, record, active, lastMessage, stageDraft;
  List<dynamic> records = [];
  int recordsOffset = 0, recordsTotal = 0;
  String view = 'loading', error = '', notice = '';
  bool busy = false;
  bool allowPop = false, leaving = false;
  bool invalidated = false, checkingStatus = false;
  int activityEpoch = 0;
  Timer? statusTimer;
  String? pendingOperation, pendingRecord;
  String? pendingPlan;
  Map<String, dynamic>? failedAction;
  final removed = <String>{};

  bool get voiceScopeMatches {
    final documents = widget.demo?.journal?.scope?['documents'];
    if (documents is! List ||
        documents.length != 1 ||
        documents.first is! Map ||
        record == null)
      return false;
    final source = documents.first as Map;
    return [
      'document_id',
      'parse_version',
      'chapter_id',
    ].every((key) => source[key] == record![key]);
  }

  Future<Map<String, dynamic>> request(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Map<String, String>? query,
  }) async {
    final uri = Uri.parse(
      '${widget.library.api.replaceFirst(RegExp(r'/$'), '')}/api/v1/learning/$path',
    ).replace(queryParameters: query);
    final req = http.Request(method, uri);
    if (body != null) {
      req.headers['content-type'] = 'application/json';
      req.body = jsonEncode(body);
    }
    final response = await http.Response.fromStream(
      await widget.library.client
          .send(req)
          .timeout(const Duration(seconds: 120)),
    );
    if (response.statusCode == 204) return {};
    final data = jsonDecode(utf8.decode(response.bodyBytes));
    if (response.statusCode >= 400) {
      throw LearningRequestException(
        data is Map
            ? (data['error']?['message'] ?? data['detail'] ?? '操作失败')
            : '操作失败',
        response.statusCode,
      );
    }
    if (data is List) return {'items': data};
    return Map<String, dynamic>.from(data as Map);
  }

  Future<void> run(Future<void> Function() operation) async {
    if (busy || invalidated) return;
    final epoch = activityEpoch;
    setState(() {
      busy = true;
      error = '';
    });
    try {
      await operation();
    } catch (e) {
      if (mounted && epoch == activityEpoch) error = '$e';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  void initState() {
    super.initState();
    widget.demo?.learningVoiceContext = () =>
        invalidated ||
            record == null ||
            record?['status'] != 'active' ||
            !voiceScopeMatches
        ? null
        : {'record_id': record!['id'], 'revision': record!['revision']};
    widget.demo?.onLearningVoiceRecord = (updated) {
      if (mounted && !invalidated)
        setState(() {
          acceptRecord(updated);
          view = 'record';
        });
    };
    widget.demo?.onLearningVoiceMessage = (message) {
      if (!mounted || invalidated) return;
      setState(() {
        lastMessage = {
          'assistant_text': message['text'],
          'speech_text': message['speech_text'],
          'citations': message['citations'],
        };
        notice = '${message['text'] ?? ''}';
      });
    };
    widget.demo?.onLearningExitRequested = () {
      unawaited(requestLeave());
    };
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => widget.initialRecordId != null
          ? openRecord(widget.initialRecordId!)
          : widget.recordsOnly
          ? loadRecords()
          : prepare(),
    );
    if (!widget.recordsOnly) {
      statusTimer = Timer.periodic(
        widget.statusInterval,
        (_) => unawaited(checkStatus()),
      );
    }
  }

  Future<void> checkStatus() async {
    if (checkingStatus || invalidated || !mounted) return;
    checkingStatus = true;
    final current = record;
    try {
      if (current != null) {
        final latest = await request('GET', 'records/${current['id']}');
        if (!mounted || invalidated || record?['id'] != current['id']) return;
        if (latest['source_available'] == false &&
            current['source_available'] != false) {
          invalidate('资料来源已失效，请重新选择可用内容。', sourceInvalid: true);
        }
      } else if (widget.scope != null) {
        await widget.library.request(
          'POST',
          'scopes/validate',
          body: widget.scope,
        );
      }
    } on LearningRequestException catch (e) {
      if (e.status == 404 &&
          current != null &&
          record?['id'] == current['id']) {
        invalidate('本次学习记录已删除，请返回学习记录。');
      }
    } on LibraryException catch (e) {
      if (current == null &&
          record == null &&
          (e.status == 404 || e.status == 409 || e.status == 422)) {
        invalidate('资料来源已失效，请重新选择可用内容。', sourceInvalid: true);
      }
    } catch (_) {
      // A temporary connection failure does not mean the source was deleted.
    } finally {
      checkingStatus = false;
    }
  }

  void invalidate(String reason, {bool sourceInvalid = false}) {
    if (!mounted || invalidated) return;
    activityEpoch++;
    setState(() {
      invalidated = true;
      error = reason;
      notice = '';
      lastMessage = null;
      failedAction = null;
      if (sourceInvalid && record != null)
        record = {...record!, 'source_available': false};
      if (!sourceInvalid) record = null;
    });
    final plan = pendingPlan;
    final operation = pendingOperation;
    final recordId = pendingRecord;
    pendingPlan = null;
    pendingOperation = null;
    pendingRecord = null;
    if (plan != null)
      unawaited(
        request(
          'POST',
          'plans/cancel',
          body: {'operation_id': plan},
        ).catchError((_) => <String, dynamic>{}),
      );
    if (operation != null && recordId != null)
      unawaited(
        request(
          'POST',
          'records/$recordId/cancel',
          body: {'operation_id': operation},
        ).catchError((_) => <String, dynamic>{}),
      );
    if (widget.demo != null)
      unawaited(widget.demo!.interrupt(background: false));
  }

  @override
  void dispose() {
    statusTimer?.cancel();
    if (pendingPlan != null) {
      unawaited(
        request(
          'POST',
          'plans/cancel',
          body: {'operation_id': pendingPlan},
        ).catchError((_) => <String, dynamic>{}),
      );
    }
    if (pendingOperation != null && pendingRecord != null) {
      unawaited(
        request(
          'POST',
          'records/$pendingRecord/cancel',
          body: {'operation_id': pendingOperation},
        ).catchError((_) => <String, dynamic>{}),
      );
    }
    widget.demo?.learningVoiceContext = null;
    widget.demo?.onLearningVoiceRecord = null;
    widget.demo?.onLearningVoiceMessage = null;
    widget.demo?.onLearningExitRequested = null;
    if (widget.demo != null) {
      unawaited(widget.demo!.closeVoice());
      unawaited(widget.demo!.stop());
    }
    input.dispose();
    super.dispose();
  }

  Future<void> prepare({bool replan = false}) => run(() async {
    final epoch = activityEpoch;
    if (widget.scope == null) throw Exception('请先选择一个资料章节或一份没有章节的资料');
    final response = await request(
      'POST',
      'prepare',
      body: {
        'scope': widget.scope,
        'conversation_id': widget.conversationId,
        'replan': replan,
      },
    );
    if (!mounted || epoch != activityEpoch) return;
    active = response['active_record'] is Map
        ? Map<String, dynamic>.from(response['active_record'])
        : null;
    notice = response['prompt']?.toString() ?? '你现在对这部分已经会什么？';
    view = active != null && !replan ? 'choose' : 'baseline';
  });

  Future<void> makePlan({String? instruction}) => run(() async {
    final epoch = activityEpoch;
    if (instruction == null && input.text.trim().isEmpty)
      throw Exception('请先说说你目前会什么');
    final requestId = const Uuid().v4();
    pendingPlan = requestId;
    final result = await request(
      'POST',
      'plan',
      body: {
        'scope': widget.scope,
        'baseline': input.text.trim(),
        if (draft != null) 'draft_id': draft!['id'],
        if (instruction != null) 'instruction': instruction,
        'request_id': requestId,
      },
    );
    if (!mounted || epoch != activityEpoch) return;
    pendingPlan = null;
    draft = result;
    removed.clear();
    input.clear();
    view = 'draft';
  });

  Future<void> confirmPlan() => run(() async {
    final epoch = activityEpoch;
    final confirmed = await request(
      'POST',
      'confirm',
      body: {'draft_id': draft!['id'], 'remove_stage_ids': removed.toList()},
    );
    if (!mounted || epoch != activityEpoch) return;
    record = confirmed;
    await widget.onRecordSelected?.call('${record!['id']}');
    view = 'record';
  });

  Future<void> action(
    String name, {
    String? stageId,
    String? questionId,
    String? text,
    String? pointId,
    String? rating,
    List<String>? removeStageIds,
    String? draftId,
    String? operationId,
  }) => run(() async {
    final epoch = activityEpoch;
    if (widget.demo?.voiceOn == true) throw Exception('请先关闭语音，再进行文字操作');
    if (widget.demo != null && !voiceScopeMatches)
      throw Exception('请先在聊天中选择与学习记录相同的资料范围');
    final operation = operationId ?? const Uuid().v4();
    final recordId = '${record!['id']}';
    pendingOperation = operation;
    pendingRecord = recordId;
    final body = <String, dynamic>{
      'action': name,
      'revision': record!['revision'],
      'operation_id': operation,
      if (stageId != null) 'stage_id': stageId,
      if (questionId != null) 'question_id': questionId,
      if (text != null) 'text': text,
      if (pointId != null) 'point_id': pointId,
      if (rating != null) 'rating': rating,
      if (removeStageIds != null) 'remove_stage_ids': removeStageIds,
      if (draftId != null) 'draft_id': draftId,
    };
    Map<String, dynamic> result;
    try {
      result = await request('POST', 'records/$recordId/actions', body: body);
    } catch (e) {
      if (epoch != activityEpoch) return;
      if (e is LearningRequestException && e.status == 409) {
        final refreshed = await request('GET', 'records/$recordId');
        if (epoch != activityEpoch) return;
        record = refreshed;
        failedAction = null;
        pendingOperation = null;
        pendingRecord = null;
        throw Exception('学习进度已更新，请查看最新状态后重试');
      }
      if (epoch == activityEpoch) failedAction = body;
      pendingOperation = null;
      pendingRecord = null;
      rethrow;
    }
    failedAction = null;
    pendingOperation = null;
    pendingRecord = null;
    if (!mounted || epoch != activityEpoch) return;
    acceptRecord(Map<String, dynamic>.from(result['record'] as Map));
    if (result['stage_draft'] is Map)
      stageDraft = Map<String, dynamic>.from(result['stage_draft']);
    if (name == 'confirm-stage-edit') stageDraft = null;
    final message = result['message'];
    lastMessage = message is Map ? Map<String, dynamic>.from(message) : null;
    notice = [
      result['notice'],
      if (message is Map) message['assistant_text'],
    ].whereType<String>().where((text) => text.isNotEmpty).join('\n');
    if (widget.demo?.textAutoSpeak == true &&
        message is Map &&
        message['speech_text'] is String) {
      unawaited(widget.demo!.readAnswer(message['speech_text'] as String));
    }
    input.clear();
    view = 'record';
  });

  Future<void> retryAction() => run(() async {
    final epoch = activityEpoch;
    final body = failedAction;
    if (body == null || record == null) return;
    final recordId = '${record!['id']}';
    pendingOperation = '${body['operation_id']}';
    pendingRecord = recordId;
    try {
      final result = await request(
        'POST',
        'records/$recordId/actions',
        body: body,
      );
      if (!mounted || epoch != activityEpoch) return;
      acceptRecord(Map<String, dynamic>.from(result['record'] as Map));
      final message = result['message'];
      notice = message is Map ? '${message['assistant_text'] ?? ''}' : '';
      failedAction = null;
      input.clear();
    } on LearningRequestException catch (e) {
      if (epoch != activityEpoch) return;
      if (e.status == 409) {
        final refreshed = await request('GET', 'records/$recordId');
        if (epoch != activityEpoch) return;
        record = refreshed;
        failedAction = null;
        throw Exception('学习进度已更新，请查看最新状态后重试');
      }
      rethrow;
    } finally {
      pendingOperation = null;
      pendingRecord = null;
    }
  });

  Future<void> openRecord(String id) => run(() async {
    final epoch = activityEpoch;
    final selected = await request('GET', 'records/$id');
    if (!mounted || epoch != activityEpoch) return;
    record = selected;
    if (!widget.recordsOnly && selected['source_available'] == false) {
      invalidate('资料来源已失效，请重新选择可用内容。', sourceInvalid: true);
      return;
    }
    await widget.onRecordSelected?.call(id);
    notice = '';
    lastMessage = null;
    view = 'record';
  });

  void acceptRecord(Map<String, dynamic> next) {
    final previous = record;
    if (invalidated || previous != null && previous['id'] != next['id']) return;
    if (previous != null &&
        previous['id'] == next['id'] &&
        previous['revision'] is int &&
        next['revision'] is int &&
        (next['revision'] as int) < (previous['revision'] as int))
      return;
    record = next;
  }

  Future<void> loadRecords([int offset = 0]) => run(() async {
    final result = await request(
      'GET',
      'records',
      query: {
        'offset': '$offset',
        'limit': '20',
        if (widget.documentId != null) 'document_id': widget.documentId!,
        if (widget.chapterId != null) 'chapter_id': widget.chapterId!,
      },
    );
    records = (result['items'] ?? result['records'] ?? []) as List;
    recordsOffset = offset;
    recordsTotal = result['total'] as int? ?? records.length;
    view = 'records';
  });

  Future<void> deleteRecord(Map<String, dynamic> item) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除本次学习记录？'),
        content: const Text('本次规划、题目、反馈和总结将被删除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await run(() async {
      await request('DELETE', 'records/${item['id']}');
      records.removeWhere((row) => row['id'] == item['id']);
    });
  }

  List<dynamic> stages(Map<String, dynamic>? value) =>
      (value?['stages'] as List?) ?? [];
  Map<String, dynamic> get state =>
      Map<String, dynamic>.from((record?['state'] as Map?) ?? {});

  Widget stageCard(Map stage, {bool editable = false}) {
    final id = '${stage['id']}';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${stage['title'] ?? '学习阶段'}',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            if (stage['goal'] != null) Text('学习目标：${stage['goal']}'),
            for (final reading in (stage['readings'] as List? ?? [])) ...[
              Text(
                '阅读：${reading is Map ? reading['text'] : reading}${reading is Map && reading['supplemental'] == true ? '（建议补读）' : ''}',
              ),
              if (reading is Map && reading['source'] != null)
                sources(reading['source']),
            ],
            if (stage['prerequisite'] is String &&
                (stage['prerequisite'] as String).trim().isNotEmpty)
              Text('先修建议：${stage['prerequisite']}'),
            if (editable)
              CheckboxListTile(
                value: !removed.contains(id),
                title: const Text('保留这个阶段'),
                onChanged: busy
                    ? null
                    : (value) => setState(() {
                        if (value == true) {
                          removed.remove(id);
                        } else {
                          removed.add(id);
                        }
                      }),
              ),
          ],
        ),
      ),
    );
  }

  Widget editableInput(String label) => TextField(
    controller: input,
    minLines: 1,
    maxLines: 4,
    decoration: InputDecoration(labelText: label),
  );

  Future<void> editStage(String stageId) async {
    final controller = TextEditingController();
    final value = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('调整这个阶段'),
        content: TextField(
          controller: controller,
          decoration: const InputDecoration(labelText: '告诉小七你希望怎样调整'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('生成建议'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (value != null && value.isNotEmpty && mounted)
      await action('propose-stage-edit', stageId: stageId, text: value);
  }

  Future<bool> leaveLearning() async {
    try {
      if (pendingPlan != null) {
        await request(
          'POST',
          'plans/cancel',
          body: {'operation_id': pendingPlan},
        );
        pendingPlan = null;
      }
      if (pendingRecord != null && pendingOperation != null) {
        await request(
          'POST',
          'records/$pendingRecord/cancel',
          body: {'operation_id': pendingOperation},
        );
        pendingRecord = null;
        pendingOperation = null;
      }
      await widget.demo?.closeVoice();
      await widget.demo?.stop();
      if (widget.demo?.cleanupError.isNotEmpty == true)
        throw Exception(widget.demo!.cleanupError);
      return true;
    } catch (e) {
      if (mounted) setState(() => error = '停止当前学习操作失败：$e');
      return false;
    }
  }

  Future<void> requestLeave() async {
    if (leaving) return;
    leaving = true;
    final ok = await leaveLearning();
    leaving = false;
    if (!ok || !mounted) return;
    setState(() => allowPop = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).pop();
    });
  }

  void sendLearningText() {
    final text = input.text.trim().replaceAll(RegExp(r'[。！!？?\s]+$'), '');
    if (const {'退出教学', '结束教学', '回到自由问答', '返回自由问答'}.contains(text)) {
      unawaited(requestLeave());
      return;
    }
    unawaited(action('text', text: text));
  }

  Widget sources(Object? value) {
    final entries = value is List
        ? value.whereType<Map>()
        : value is Map
        ? [value]
        : <Map>[];
    return Wrap(
      children: [
        for (final source in entries)
          TextButton.icon(
            onPressed:
                record?['source_available'] == false ||
                    source['block_id'] == null
                ? null
                : () async {
                    final document =
                        source['document_id'] ?? record?['document_id'];
                    final block = source['block_id'];
                    final future = widget.library.request(
                      'GET',
                      'documents/$document/content',
                      query: {'blockId': block, 'limit': 1},
                    );
                    await showDialog<void>(
                      context: context,
                      builder: (context) => AlertDialog(
                        title: const Text('资料原文'),
                        content: FutureBuilder<Map<String, dynamic>>(
                          future: future,
                          builder: (context, snapshot) {
                            if (snapshot.hasError)
                              return Text('${snapshot.error}');
                            if (!snapshot.hasData)
                              return const LinearProgressIndicator();
                            final items =
                                snapshot.data!['items'] as List? ?? [];
                            return SingleChildScrollView(
                              child: SelectableText(
                                items.isEmpty
                                    ? '来源已失效'
                                    : '${items.first['text']}',
                              ),
                            );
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
                  },
            icon: const Icon(Icons.source_outlined),
            label: Text(
              record?['source_available'] == false
                  ? '来源已失效'
                  : source['locator'] is Map
                  ? sourceLocation(Map<String, dynamic>.from(source['locator']))
                  : '查看原文',
            ),
          ),
      ],
    );
  }

  Widget recordBody() {
    final s = state;
    final list = stages(s);
    final selected = list
        .where((x) => x is Map && x['id'] == s['current_stage_id'])
        .firstOrNull;
    final stage = selected is Map
        ? selected
        : (list.isNotEmpty && list.first is Map ? list.first as Map : null);
    final assessment = stage?['assessment'] is Map
        ? stage!['assessment'] as Map
        : null;
    final pendingAnswer = assessment?['pending_answer'] is Map
        ? assessment!['pending_answer'] as Map
        : null;
    final questions = assessment?['questions'] as List? ?? [];
    final position = assessment?['position'] is int
        ? assessment!['position'] as int
        : 0;
    final question =
        position >= 0 &&
            position < questions.length &&
            questions[position] is Map
        ? questions[position] as Map
        : null;
    final currentIndex = list.indexWhere(
      (item) => item is Map && item['id'] == s['current_stage_id'],
    );
    final unfinishedEarlier = <String>[];
    if (s['phase'] == 'results' && currentIndex > 0) {
      for (var i = 0; i < currentIndex; i++) {
        final earlier = list[i];
        if (earlier is Map &&
            (earlier['assessment'] is! Map ||
                earlier['assessment']['position'] != 5)) {
          unfinishedEarlier.add('第 ${i + 1} 阶段：${earlier['title'] ?? '学习阶段'}');
        }
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${s['title'] ?? '学习规划'}',
          style: Theme.of(context).textTheme.titleLarge,
        ),
        if (record?['source_available'] == false) const Text('来源已失效，请重新选择可用内容'),
        if (notice.isNotEmpty) SelectableText(notice),
        if (unfinishedEarlier.isNotEmpty)
          SelectableText(
            '尚未完成：${unfinishedEarlier.join('、')}。你可以在对应阶段选择“已掌握这一阶段”或“稍后学习”。',
          ),
        if (lastMessage != null) sources(lastMessage!['citations']),
        if (widget.demo != null &&
            widget.demo!.audioAvailable &&
            lastMessage?['speech_text'] is String)
          TextButton.icon(
            onPressed: busy
                ? null
                : () => widget.demo!.readAnswer(
                    lastMessage!['speech_text'] as String,
                  ),
            icon: const Icon(Icons.volume_up_outlined),
            label: const Text('朗读此回答'),
          ),
        if (s['summary'] != null)
          SelectableText(
            '${s['summary'] is Map ? s['summary']['assistant_text'] : s['summary']}',
          ),
        if (s['summary'] is Map) sources(s['summary']['citations']),
        if (record?['status'] == 'finished' && s['summary'] == null)
          TextButton(
            onPressed: busy ? null : () => action('summarize'),
            child: const Text('生成总结'),
          ),
        if (stageDraft != null) ...[
          const Text('调整后的阶段'),
          stageCard(stageDraft!['stage'] as Map),
          FilledButton(
            onPressed: busy
                ? null
                : () => action(
                    'confirm-stage-edit',
                    draftId: '${stageDraft!['id']}',
                  ),
            child: const Text('确认修改'),
          ),
          TextButton(
            onPressed: busy ? null : () => setState(() => stageDraft = null),
            child: const Text('取消修改'),
          ),
        ],
        if (widget.demo != null &&
            widget.demo!.audioAvailable &&
            record?['status'] == 'active' &&
            voiceScopeMatches)
          AnimatedBuilder(
            animation: widget.demo!,
            builder: (_, _) => Wrap(
              children: [
                Text(widget.demo!.status),
                TextButton(
                  onPressed: busy ? null : widget.demo!.toggleVoice,
                  child: Text(widget.demo!.voiceOn ? '关闭语音' : '开启语音'),
                ),
                if (widget.demo!.playing)
                  TextButton(
                    onPressed: widget.demo!.stop,
                    child: const Text('停止播放'),
                  ),
                if (widget.demo!.subtitle.isNotEmpty)
                  Text(widget.demo!.subtitle),
              ],
            ),
          ),
        if (widget.demo != null &&
            record?['status'] == 'active' &&
            !voiceScopeMatches)
          const Text('要使用语音，请在聊天中选择与学习记录相同的资料范围。'),
        for (final item in list.whereType<Map>()) ...[
          stageCard(item),
          if (record?['status'] == 'active' && !widget.recordsOnly)
            Wrap(
              spacing: 8,
              children: [
                if (s['started'] == true)
                  TextButton(
                    onPressed: busy
                        ? null
                        : () => action('enter-stage', stageId: '${item['id']}'),
                    child: const Text('学习这一阶段'),
                  ),
                if (s['started'] == true)
                  TextButton(
                    onPressed: busy
                        ? null
                        : () => action('assessment', stageId: '${item['id']}'),
                    child: const Text('考核这一阶段'),
                  ),
                if (s['phase'] == 'results' &&
                    list.indexOf(item) <
                        list.indexWhere(
                          (entry) =>
                              entry is Map &&
                              entry['id'] == s['current_stage_id'],
                        ) &&
                    (item['assessment'] is! Map ||
                        item['assessment']['position'] != 5))
                  TextButton(
                    onPressed: busy
                        ? null
                        : () => action(
                            'stage-self-rating',
                            stageId: '${item['id']}',
                            rating: 'mastered',
                          ),
                    child: const Text('已掌握这一阶段'),
                  ),
                if (s['phase'] == 'results' &&
                    list.indexOf(item) <
                        list.indexWhere(
                          (entry) =>
                              entry is Map &&
                              entry['id'] == s['current_stage_id'],
                        ) &&
                    (item['assessment'] is! Map ||
                        item['assessment']['position'] != 5))
                  TextButton(
                    onPressed: busy
                        ? null
                        : () => action(
                            'stage-self-rating',
                            stageId: '${item['id']}',
                            rating: 'later',
                          ),
                    child: const Text('稍后学习'),
                  ),
                if (s['started'] == true &&
                    item['started'] != true &&
                    list.length > 1)
                  TextButton(
                    onPressed: busy
                        ? null
                        : () => action(
                            'remove-stages',
                            removeStageIds: ['${item['id']}'],
                          ),
                    child: const Text('移除未开始阶段'),
                  ),
                if (s['started'] == true && item['started'] != true)
                  TextButton(
                    onPressed: busy ? null : () => editStage('${item['id']}'),
                    child: const Text('调整阶段'),
                  ),
              ],
            ),
          if (item['intro'] is Map)
            SelectableText('${item['intro']['assistant_text'] ?? ''}'),
          if (item['intro'] is Map) sources(item['intro']['citations']),
          if (item['stage_rating'] != null)
            Text('阶段自评：${item['stage_rating'] == 'mastered' ? '已掌握' : '稍后学习'}'),
          for (final point
              in (item['review_points'] as List? ?? []).whereType<Map>())
            Text('值得回顾：${point['title']}'),
          if (item['assessment'] is Map)
            for (final question
                in (item['assessment']['questions'] as List? ?? [])
                    .whereType<Map>())
              if ((item['assessment']['results'] as Map?)?[question['id']]
                  is Map) ...[
                SelectableText('题目：${question['text']}'),
                if (question['source'] != null) sources(question['source']),
                Builder(
                  builder: (_) {
                    final result =
                        item['assessment']['results'][question['id']] as Map;
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (result['answer'] != null)
                          SelectableText('作答：${result['answer']}'),
                        Text(
                          result['status'] == 'skipped'
                              ? '未作答'
                              : '${result['rating'] ?? ''} ${result['feedback'] ?? ''}',
                        ),
                        if (result['source_explanation'] != null)
                          SelectableText(
                            '原文依据：${result['source_explanation']}',
                          ),
                        if (result['source'] != null) sources(result['source']),
                      ],
                    );
                  },
                ),
              ],
          for (final point in (item['points'] as List? ?? []).whereType<Map>())
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('${point['title']}'),
                if (item['point_ratings'] is Map &&
                    item['point_ratings'][point['id']] != null)
                  Text(
                    '自评：${const {'mastered': '已掌握', 'not-mastered': '未掌握', 'unclear': '模糊'}[item['point_ratings'][point['id']]] ?? item['point_ratings'][point['id']]}',
                  ),
                for (final entry in {
                  '已掌握': 'mastered',
                  '未掌握': 'not-mastered',
                  '模糊': 'unclear',
                }.entries)
                  TextButton(
                    onPressed:
                        busy ||
                            widget.recordsOnly ||
                            record?['status'] != 'active' ||
                            item['assessment'] is! Map ||
                            item['assessment']['position'] != 5
                        ? null
                        : () => action(
                            'point-self-rating',
                            stageId: '${item['id']}',
                            pointId: '${point['id']}',
                            rating: entry.value,
                          ),
                    child: Text(entry.key),
                  ),
              ],
            ),
        ],
        if (!widget.recordsOnly &&
            question != null &&
            s['phase'] == 'assessment') ...[
          Text(
            '第 ${position + 1} 题 / 5',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          SelectableText('${question['text']}'),
          if (question['basis'] == 'general') const Text('通用知识'),
          if (question['source'] != null) sources(question['source']),
          if (pendingAnswer == null)
            editableInput('你的回答')
          else
            Text('待完成反馈的作答：${pendingAnswer['answer']}'),
          Wrap(
            children: [
              FilledButton(
                onPressed: busy
                    ? null
                    : () => pendingAnswer != null
                          ? action(
                              'answer',
                              stageId: '${stage!['id']}',
                              questionId: '${pendingAnswer['question_id']}',
                              text: '${pendingAnswer['answer']}',
                              operationId: '${pendingAnswer['operation_id']}',
                            )
                          : action(
                              'answer',
                              stageId: '${stage!['id']}',
                              questionId: '${question['id']}',
                              text: input.text,
                            ),
                child: Text(pendingAnswer == null ? '提交答案' : '重试反馈'),
              ),
              TextButton(
                onPressed: busy
                    ? null
                    : () => action(
                        'skip',
                        stageId: '${stage!['id']}',
                        questionId: '${question['id']}',
                      ),
                child: const Text('跳过'),
              ),
              TextButton(
                onPressed: busy ? null : () => action('end'),
                child: const Text('结束学习'),
              ),
            ],
          ),
        ] else if (!widget.recordsOnly && record?['status'] == 'active') ...[
          editableInput('提问或输入学习指令'),
          Wrap(
            children: [
              TextButton(
                onPressed: busy ? null : sendLearningText,
                child: const Text('发送'),
              ),
              if (s['phase'] == 'planned')
                FilledButton(
                  onPressed: busy ? null : () => action('start'),
                  child: const Text('开始学习'),
                ),
              TextButton(
                onPressed: busy
                    ? null
                    : () => action('review', stageId: stage?['id']?.toString()),
                child: const Text('复习'),
              ),
              TextButton(
                onPressed: busy ? null : () => action('end'),
                child: const Text('结束学习'),
              ),
            ],
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: allowPop,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) unawaited(requestLeave());
    },
    child: Scaffold(
      appBar: AppBar(title: Text(widget.recordsOnly ? '学习记录' : '带我学习')),
      body: AbsorbPointer(
        absorbing: invalidated,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (error.isNotEmpty)
              Text(
                error,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            if (failedAction != null)
              TextButton(
                onPressed: busy ? null : retryAction,
                child: const Text('重试上次操作'),
              ),
            if (busy) const LinearProgressIndicator(),
            if (view == 'choose') ...[
              const Text('这个学习对象有未完成的学习。'),
              FilledButton(
                onPressed: busy ? null : () => openRecord('${active!['id']}'),
                child: const Text('继续上次学习'),
              ),
              TextButton(
                onPressed: busy ? null : () => prepare(replan: true),
                child: const Text('重新规划'),
              ),
            ],
            if (view == 'baseline') ...[
              Text(notice),
              editableInput('我现在会什么'),
              FilledButton(
                onPressed: busy ? null : makePlan,
                child: const Text('生成规划'),
              ),
            ],
            if (view == 'draft') ...[
              const Text('学习规划'),
              for (final stage in stages(draft).whereType<Map>())
                stageCard(stage, editable: true),
              editableInput('告诉小七你想怎么调整'),
              Wrap(
                children: [
                  TextButton(
                    onPressed: busy
                        ? null
                        : () => makePlan(instruction: input.text),
                    child: const Text('按要求修改'),
                  ),
                  TextButton(
                    onPressed: busy
                        ? null
                        : () {
                            input.clear();
                            setState(() {
                              notice = '你想怎样调整规划，或者更想学什么？';
                              draft = null;
                              view = 'baseline';
                            });
                          },
                    child: const Text('拒绝并调整'),
                  ),
                  FilledButton(
                    onPressed: busy ? null : confirmPlan,
                    child: const Text('接受规划'),
                  ),
                ],
              ),
            ],
            if (view == 'record' && record != null) recordBody(),
            if (view == 'records') ...[
              Wrap(
                children: [
                  TextButton(
                    onPressed: busy || recordsOffset == 0
                        ? null
                        : () => loadRecords(
                            (recordsOffset - 20).clamp(0, recordsTotal),
                          ),
                    child: const Text('上一页'),
                  ),
                  TextButton(
                    onPressed:
                        busy || recordsOffset + records.length >= recordsTotal
                        ? null
                        : () => loadRecords(recordsOffset + records.length),
                    child: const Text('下一页'),
                  ),
                ],
              ),
              if (records.isEmpty) const Text('暂无学习记录'),
              for (final item in records.whereType<Map>())
                Card(
                  child: ListTile(
                    title: Text(
                      '${item['state'] is Map ? (item['state']['title'] ?? item['document_name'] ?? '学习记录') : (item['document_name'] ?? '学习记录')}',
                    ),
                    subtitle: Text(
                      '${item['document_name'] ?? ''} ${item['chapter_name'] ?? ''} ${item['created_at'] ?? ''}${item['source_available'] == false ? ' · 来源已失效' : ''}',
                    ),
                    onTap: busy ? null : () => openRecord('${item['id']}'),
                    trailing: IconButton(
                      tooltip: '删除本次记录',
                      onPressed: busy
                          ? null
                          : () => deleteRecord(Map<String, dynamic>.from(item)),
                      icon: const Icon(Icons.delete_outline),
                    ),
                  ),
                ),
            ],
          ],
        ),
      ),
    ),
  );
}
