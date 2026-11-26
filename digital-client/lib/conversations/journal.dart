import 'dart:async';

import 'models.dart';
import 'repository.dart';

/// Serializes storage writes; unsaved snapshots remain attached to their conversation.
class ConversationJournal {
  ConversationJournal({
    required this.repository,
    required this.conversationId,
    required this.owner,
    required this.revision,
    required List<TurnRecord> restored,
    this.scope,
    this.learningTopic,
    this.scopeEpoch = 0,
  }) : records = List.of(restored);
  final ConversationRepository repository;
  final String conversationId, owner;
  int revision;
  Map<String, dynamic>? scope;
  String? learningTopic;
  int scopeEpoch;
  final List<TurnRecord> records;
  final Map<String, TurnRecord> _unsaved = {};
  final List<TurnRecord> _localCopies = [];
  Future<void>? _saving;
  bool _contextChanging = false;
  void Function()? onChanged;
  String _saveError = '';
  bool conflicted = false;
  bool get hasPendingWrites => _unsaved.isNotEmpty;
  bool get hasUnsaved => hasPendingWrites || _localCopies.isNotEmpty;
  String get error => _saveError.isNotEmpty
      ? _saveError
      : _localCopies.isNotEmpty
      ? '其他页面已更新同一话轮，本页副本保留在聊天记录中，未写入历史'
      : '';

  Future<void> waitForSave() async {
    await _saving;
  }

  void reload(
    int storedRevision,
    List<TurnRecord> restored, {
    Map<String, dynamic>? storedScope,
    String? storedTopic,
    int storedScopeEpoch = 0,
  }) {
    final pendingWrites = _unsaved.values.toList();
    final storedById = {for (final turn in restored) turn.id: turn};
    records
      ..clear()
      ..addAll(restored);
    _unsaved.clear();
    revision = storedRevision;
    scope = storedScope;
    learningTopic = storedTopic;
    scopeEpoch = storedScopeEpoch;
    conflicted = false;

    for (final pending in pendingWrites) {
      final local = pending.status == GenerationStatus.pending
          ? pending.finish(
              GenerationStatus.interrupted,
              reason: '上次会话已中断，请主动重新提问',
              at: DateTime.now().millisecondsSinceEpoch,
            )
          : pending;
      final stored = storedById[local.id];
      if (stored == null) {
        // Only new turns can be appended. Never overwrite a concurrent result.
        final appended = TurnRecord.fromJson({
          ...local.toJson(),
          'ordinal': records.isEmpty ? 0 : records.last.ordinal + 1,
        });
        records.add(appended);
        _unsaved[appended.id] = appended;
      } else if (stored.status != local.status ||
          stored.userText != local.userText ||
          stored.assistantText != local.assistantText) {
        _localCopies.add(local);
      }
    }
    _saveError = hasPendingWrites ? '本页未保存的消息仍待写入' : '';
  }

  Future<void> begin(
    String id,
    String text,
    TurnSource source, {
    String? studyRecordId,
  }) {
    if (_contextChanging) {
      return Future.error(const ConversationConflict('正在保存资料范围，请稍后再提问'));
    }
    if (text.trim().isEmpty || records.any((r) => r.id == id))
      return Future.value();
    final now = DateTime.now().millisecondsSinceEpoch;
    final record = TurnRecord(
      id: id,
      conversationId: conversationId,
      ordinal: records.isEmpty ? 0 : records.last.ordinal + 1,
      source: source,
      userText: text.trim(),
      status: GenerationStatus.pending,
      createdAt: now,
      updatedAt: now,
      scopeEpoch: scopeEpoch,
      studyRecordId: studyRecordId,
    );
    records.add(record);
    return _queue(record);
  }

  Future<void> finish(
    String? id,
    GenerationStatus status, {
    String? answer,
    String? reason,
    List<Map<String, dynamic>>? citations,
    List<Map<String, dynamic>>? segments,
    String? speechText,
    AnswerStatus? answerStatus,
    String? historyProof,
  }) {
    final index = records.indexWhere((r) => r.id == id);
    if (index < 0 || records[index].status != GenerationStatus.pending)
      return Future.value();
    final record = records[index].finish(
      status,
      answer: answer,
      reason: reason,
      citations: citations,
      segments: segments,
      speechText: speechText,
      answerStatus: answerStatus,
      historyProof: historyProof,
      at: DateTime.now().millisecondsSinceEpoch,
    );
    records[index] = record;
    return _queue(record);
  }

  Future<void> _queue(TurnRecord record) {
    _unsaved[record.id] = record;
    onChanged?.call();
    return retry();
  }

  Future<void> changeScope(Map<String, dynamic>? value) async {
    if (_contextChanging) throw const ConversationConflict('正在保存资料范围');
    _contextChanging = true;
    try {
      await waitForSave();
      if (hasUnsaved ||
          records.any((record) => record.status == GenerationStatus.pending)) {
        throw const ConversationConflict('请先结束当前问答并保存消息');
      }
      final nextEpoch = scopeEpoch + 1;
      revision = await repository.updateContext(
        conversationId,
        owner,
        revision,
        scope: value,
        learningTopic: learningTopic,
        scopeEpoch: nextEpoch,
      );
      scope = value;
      scopeEpoch = nextEpoch;
      onChanged?.call();
    } finally {
      _contextChanging = false;
    }
  }

  Future<void> setLearningTopic(String? value) async {
    if (_contextChanging) throw const ConversationConflict('正在保存资料范围');
    _contextChanging = true;
    try {
      await waitForSave();
      if (hasUnsaved ||
          records.any((record) => record.status == GenerationStatus.pending)) {
        throw const ConversationConflict('请先结束当前问答并保存消息');
      }
      final topic = value?.trim();
      revision = await repository.updateContext(
        conversationId,
        owner,
        revision,
        scope: scope,
        learningTopic: topic == null || topic.isEmpty ? null : topic,
        scopeEpoch: scopeEpoch,
      );
      learningTopic = topic == null || topic.isEmpty ? null : topic;
      onChanged?.call();
    } finally {
      _contextChanging = false;
    }
  }

  Future<void> retry() =>
      _saving ??= _flush().whenComplete(() => _saving = null);

  Future<void> _flush() async {
    while (_unsaved.isNotEmpty) {
      final record = _unsaved.values.first;
      try {
        revision = await repository.saveTurn(record, owner, revision);
        if (identical(_unsaved[record.id], record)) _unsaved.remove(record.id);
        _saveError = '';
        conflicted = false;
      } catch (e) {
        conflicted = e is ConversationConflict;
        _saveError = '消息尚未保存：$e';
        onChanged?.call();
        return;
      }
    }
    onChanged?.call();
  }

  List<Map<String, String>> get messages => [
    for (final record in records) ...[
      {
        'role': 'user',
        'content': record.userText,
        'source': record.source.name,
        'turn_id': record.id,
        'generation_status': record.status.name,
        if (record.status != GenerationStatus.completed) 'pending': 'true',
        if (record.error != null) 'generation_error': record.error!,
      },
      if (record.assistantText != null)
        {
          'role': 'assistant',
          'content': record.assistantText!,
          'turn_id': record.id,
          if (record.answerStatus != null)
            'answer_status': record.answerStatus!.wireValue,
        },
    ],
    for (final copy in _localCopies) ...[
      {'role': 'user', 'content': '本页未保存副本：${copy.userText}'},
      if (copy.assistantText != null)
        {'role': 'assistant', 'content': '本页未保存副本：${copy.assistantText}'},
    ],
  ];
}
