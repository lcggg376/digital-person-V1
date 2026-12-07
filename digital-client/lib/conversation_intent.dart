Map<String, dynamic>? _object(Object? value) =>
    value is Map<String, dynamic> ? value : null;

class IntentCandidate {
  const IntentCandidate({
    required this.id,
    required this.label,
    this.detail,
    this.scope,
    this.documentId,
    this.recordId,
    this.href,
    this.status,
    this.revision,
    this.members = const [],
  });

  static IntentCandidate? fromWire(Object? value) {
    final raw = _object(value);
    if (raw == null ||
        raw['id'] is! String ||
        raw['label'] is! String ||
        (raw['label'] as String).trim().isEmpty) {
      return null;
    }
    String? string(String name) =>
        raw[name] is String ? raw[name] as String : null;
    return IntentCandidate(
      id: raw['id'] as String,
      label: raw['label'] as String,
      detail: string('detail'),
      scope: _object(raw['scope']),
      documentId: string('document_id'),
      recordId: string('record_id'),
      href: string('href'),
      status: string('status'),
      revision: raw['revision'] is int ? raw['revision'] as int : null,
      members: raw['members'] is List
          ? (raw['members'] as List).whereType<String>().toList()
          : const [],
    );
  }

  final String id, label;
  final String? detail, documentId, recordId, href, status;
  final Map<String, dynamic>? scope;
  final List<String> members;
  final int? revision;
}

enum IntentDecision { reply, openEntry, showCandidates, ask, preview }

class ConversationIntent {
  const ConversationIntent({
    required this.action,
    required this.decision,
    this.entity,
    this.options = const [],
    this.message,
    this.replyText,
    this.sourceMode,
    this.taskKind,
    this.answerMode,
    this.reasonCode,
    this.next,
  });

  factory ConversationIntent.fromWire(Object? value, {bool allowNext = true}) {
    final raw = _object(value);
    final action = raw?['action'];
    final decision = switch (raw?['decision']) {
      'reply' => IntentDecision.reply,
      'open_entry' => IntentDecision.openEntry,
      'show_candidates' => IntentDecision.showCandidates,
      'ask' => IntentDecision.ask,
      'preview' => IntentDecision.preview,
      _ => null,
    };
    if (raw == null ||
        decision == null ||
        (action != null && action is! String)) {
      throw const FormatException('意图判断返回了无效结果');
    }
    final constraints = _object(raw['constraints']);
    return ConversationIntent(
      action: action as String? ?? '',
      decision: decision,
      entity: IntentCandidate.fromWire(raw['entity']),
      options: [
        if (raw['options'] case final List options)
          for (final option in options.take(3))
            if (IntentCandidate.fromWire(option) case final candidate?)
              candidate,
      ],
      message: raw['message'] is String ? raw['message'] as String : null,
      replyText: raw['reply_text'] is String
          ? raw['reply_text'] as String
          : null,
      sourceMode: constraints?['source_mode'] is String
          ? constraints!['source_mode'] as String
          : null,
      taskKind: constraints?['task_kind'] is String
          ? constraints!['task_kind'] as String
          : null,
      answerMode: constraints?['answer_mode'] is String
          ? constraints!['answer_mode'] as String
          : null,
      reasonCode: raw['reason_code'] is String
          ? raw['reason_code'] as String
          : null,
      next: allowNext && raw['next'] != null
          ? ConversationIntent.fromWire(raw['next'], allowNext: false)
          : null,
    );
  }

  final String action;
  final IntentDecision decision;
  final IntentCandidate? entity;
  final List<IntentCandidate> options;
  final String? message,
      replyText,
      sourceMode,
      taskKind,
      answerMode,
      reasonCode;
  final ConversationIntent? next;

  bool get canSelectMaterial => const {
    'teach.start',
    'chat.ask_material',
    'chat.source',
    'task.deliver',
  }.contains(action);

  List<IntentCandidate> get candidates => options.isNotEmpty
      ? options
      : [if (entity case final candidate?) candidate];
}
