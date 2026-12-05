import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../demo_controller.dart';
import 'journal.dart';
import 'models.dart';
import 'repository.dart';

typedef ConversationRuntimeFactory = DemoController Function(
  String id,
  ConversationJournal journal,
);

class ConversationCoordinator extends ChangeNotifier {
  ConversationCoordinator(
    this.repository, {
    ConversationRuntimeFactory? createRuntime,
  }) : _createRuntime =
           createRuntime ??
           ((id, journal) =>
               DemoController(conversationId: id, journal: journal));
  final ConversationRepository repository;
  final ConversationRuntimeFactory _createRuntime;
  final _journals = <String, ConversationJournal>{};
  final drafts = <String, String>{};
  final _cleanup = <DemoController>[];
  List<ConversationRecord> conversations = [];
  DemoController? current;
  bool switching = false, _closed = false;
  String error = '';
  Timer? _heartbeat;
  bool _renewing = false;
  bool get needsCleanup => _cleanup.isNotEmpty;
  bool hasUnsaved(String id) => _journals[id]?.hasUnsaved ?? false;
  List<ConversationJournal> get unsaved =>
      _journals.values.where((j) => j.hasUnsaved).toList();

  void _changed() {
    if (!_closed) notifyListeners();
  }

  void _journalChanged(ConversationJournal journal) {
    final runtime = current;
    if (journal.conflicted &&
        identical(runtime?.journal, journal) &&
        runtime!.writable) {
      runtime.writable = false;
      unawaited(runtime.interrupt());
      error = '当前会话已在其他页面更新或删除，请重新打开或新建；本页未保存内容仍保留';
    }
    _changed();
  }

  Future<void> initialize() async {
    await refresh();
    final selected = await repository.lastConversation();
    if (conversations.isEmpty) {
      await create();
    } else {
      await open(selected ?? conversations.first.id);
    }
    _heartbeat ??= Timer.periodic(
      const Duration(seconds: 10),
      (_) => unawaited(_renew()),
    );
  }

  Future<void> refresh() async {
    conversations = await repository.list();
    _changed();
  }

  Future<void> saveTemporary(DemoController temporary) async {
    final id = temporary.conversation;
    var journal = _journals[id];
    if (journal == null) {
      final existing = (await repository.list())
          .where((c) => c.id == id)
          .firstOrNull;
      final record = existing ?? await repository.create(id: id);
      final owner = const Uuid().v4();
      if (!await repository.claim(id, owner))
        throw const ConversationConflict();
      journal = ConversationJournal(
        repository: repository,
        conversationId: id,
        owner: owner,
        revision: record.revision,
        restored: await repository.turns(id),
        scope: record.scope,
        learningTopic: record.learningTopic,
        scopeEpoch: record.scopeEpoch,
      );
      final activeJournal = journal;
      journal.onChanged = () => _journalChanged(activeJournal);
      _journals[id] = journal;
    }
    for (final message in temporary.messages.where(
      (m) => m['role'] == 'user',
    )) {
      final turnId = message['turn_id'];
      if (turnId == null) throw const FormatException('临时消息缺少话轮标识，原消息已保留');
      final answer = temporary.messages
          .where((m) => m['role'] == 'assistant' && m['turn_id'] == turnId)
          .firstOrNull;
      await journal.begin(
        turnId,
        message['content']!,
        message['source'] == 'voice' ? TurnSource.voice : TurnSource.text,
      );
      await journal.finish(
        turnId,
        answer != null
            ? GenerationStatus.completed
            : GenerationStatus.values
                      .where(
                        (s) =>
                            s.name == message['generation_status'] &&
                            s != GenerationStatus.pending,
                      )
                      .firstOrNull ??
                  GenerationStatus.interrupted,
        answer: answer?['content'],
        reason: answer == null
            ? message['generation_error'] ?? '临时会话已停止'
            : null,
      );
    }
    await journal.retry();
    if (journal.hasUnsaved) throw StateError(journal.error);
    await repository.select(id);
  }

  Future<void> create() async {
    if (switching) return;
    try {
      final created = await repository.create();
      await open(created.id);
    } catch (e) {
      error = '新建会话未成功：$e';
      _changed();
    }
  }

  Future<bool> openLearningConversation({
    required String documentId,
    required String recordId,
    required String documentName,
    required String parseVersion,
    String? learningTopic,
  }) async {
    if (switching) return false;
    final storage = repository;
    if (storage is! WholeDocumentConversationStorage) return false;
    final previous = current;
    try {
      final selected = await (storage as WholeDocumentConversationStorage)
          .openLearningConversation(
            documentId: documentId,
            recordId: recordId,
            title: documentName,
            parseVersion: parseVersion,
            learningTopic: learningTopic,
          );
      if (_closed || switching || !identical(current, previous)) return false;
      await open(selected.id);
      return current?.conversation == selected.id;
    } catch (e) {
      error = '无法打开学习会话：$e';
      _changed();
      return false;
    }
  }

  Future<void> _retireCurrent() async {
    final old = current;
    if (old == null) return;
    final retired = await old.retire();
    current = null;
    if (retired) {
      old.dispose();
    } else {
      _cleanup.add(old);
    }
  }

  bool _idle(ConversationJournal journal) =>
      !identical(current?.journal, journal) &&
      !journal.hasPendingWrites &&
      !_cleanup.any((runtime) => identical(runtime.journal, journal));

  Future<void> _releaseIdleJournals({String? except}) async {
    for (final journal in _journals.values.toList()) {
      final id = journal.conversationId;
      if (id == except || !_idle(journal)) continue;
      await repository.release(id, journal.owner);
      if (!journal.hasUnsaved && _idle(journal)) _journals.remove(id);
    }
  }

  Future<void> open(String id) async {
    if (switching) return;
    // Retrying an active read-only conversation first retires that runtime too.
    if (current?.conversation == id && current!.writable) return;
    switching = true;
    _changed();
    try {
      if (_cleanup.any((r) => r.conversation == id)) {
        throw const ConversationConflict('此会话尚有任务未清理，请先重试清理');
      }
      await _retireCurrent();
      await _releaseIdleJournals(except: id);
      final retained = _journals[id];
      await retained?.waitForSave();
      final owner = retained?.owner ?? const Uuid().v4();
      final owned = await repository.claim(id, owner);
      await refresh();
      final record = conversations.where((c) => c.id == id).firstOrNull;
      if (record == null) throw const ConversationConflict();
      final restored = await repository.turns(id);
      final journal =
          retained ??
          ConversationJournal(
            repository: repository,
            conversationId: id,
            owner: owner,
            revision: record.revision,
            restored: restored,
            scope: record.scope,
            learningTopic: record.learningTopic,
            scopeEpoch: record.scopeEpoch,
          );
      retained?.reload(
        record.revision,
        restored,
        storedScope: record.scope,
        storedTopic: record.learningTopic,
        storedScopeEpoch: record.scopeEpoch,
      );
      if (owned && journal.hasPendingWrites) await journal.retry();
      if (owned) _journals[id] = journal;
      journal.onChanged = () => _journalChanged(journal);
      current = _createRuntime(id, journal)
        ..writable = owned && !journal.conflicted
        ..audioBlocked = needsCleanup;
      if (owned) await repository.select(id);
      error = owned
          ? journal.error
          : repository.storageMode == 'unsafeIndexedDb'
          ? '当前浏览器存储无法安全支持多页面写入，已限制为只读；历史仍可查看，请使用支持共享存储的浏览器。'
          : '会话写入权由另一页面持有。若刚关闭或刷新原页面，请等待最多 45 秒后重试；历史仍可查看。';
    } catch (e) {
      error = '无法打开会话：$e';
    } finally {
      switching = false;
      _changed();
    }
  }

  Future<void> retryStorage() async {
    if (switching) return;
    final active = current;
    if (active != null &&
        !active.writable &&
        _journals[active.conversation]?.hasPendingWrites == true) {
      await open(active.conversation);
      return;
    }
    for (final journal in _journals.values.toList()) {
      if (switching) return;
      if (journal.hasPendingWrites && !journal.conflicted)
        await journal.retry();
    }
    try {
      await refresh();
    } catch (e) {
      error = '无法刷新列表：$e';
    }
    _changed();
  }

  Future<void> retryCleanup() async {
    for (final old in _cleanup.toList()) {
      if (await old.retire()) {
        _cleanup.remove(old);
        old.dispose();
      }
    }
    current?.audioBlocked = needsCleanup;
    try {
      await _releaseIdleJournals();
    } catch (e) {
      error = '无法释放已关闭会话的写入权：$e';
    }
    _changed();
  }

  Future<void> delete(String id) async {
    if (switching) return;
    switching = true;
    _changed();
    String? next;
    try {
      if (current?.conversation == id) await _retireCurrent();
      if (_cleanup.any((runtime) => runtime.conversation == id)) {
        throw const ConversationConflict('此会话尚有任务未清理，请先重试清理');
      }
      await repository.delete(id, owner: _journals[id]?.owner);
      _journals.remove(id);
      drafts.remove(id);
      await refresh();
      if (current == null) next = conversations.firstOrNull?.id;
      error = '';
    } catch (e) {
      error = '删除未成功，可重试：$e';
    } finally {
      switching = false;
      _changed();
    }
    if (next != null) await open(next);
  }

  Future<void> _renew() async {
    if (_renewing || switching || _closed) return;
    _renewing = true;
    try {
      for (final journal in _journals.values.toList()) {
        final runtime = current;
        final active = identical(runtime?.journal, journal);
        if (_idle(journal) ||
            journal.conflicted ||
            active && !runtime!.writable)
          continue;
        try {
          await repository.renew(journal.conversationId, journal.owner);
        } catch (e) {
          if (_closed || switching) return;
          if (!identical(current, runtime)) continue;
          if (active) {
            runtime!.writable = false;
            unawaited(runtime.interrupt());
          }
          error = '会话写入权已失效：$e';
        }
        if (_closed || switching) return;
      }
      await refresh();
    } catch (e) {
      error = '无法同步会话列表：$e';
    } finally {
      _renewing = false;
      _changed();
    }
  }

  @override
  void dispose() {
    _closed = true;
    _heartbeat?.cancel();
    current?.dispose();
    for (final runtime in _cleanup) {
      runtime.dispose();
    }
    for (final journal in _journals.values) {
      journal.onChanged = null;
    }
    // A page close may prevent async cleanup. Lease expiry performs safe recovery.
    super.dispose();
  }
}
