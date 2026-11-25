enum GenerationStatus { pending, completed, failed, cancelled, interrupted }

enum TurnSource { text, voice }

class ConversationTurnMetric {
  const ConversationTurnMetric({
    required this.conversationId,
    required this.startedAt,
    required this.endedAt,
    required this.source,
    required this.status,
    required this.outputCharacters,
    required this.citations,
  });

  final String conversationId;
  final int startedAt, endedAt, outputCharacters, citations;
  final TurnSource source;
  final GenerationStatus status;

  int? get generationMilliseconds =>
      status == GenerationStatus.completed && endedAt >= startedAt
      ? endedAt - startedAt
      : null;
}

class ConversationRecord {
  const ConversationRecord({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
    required this.revision,
    this.scope,
    this.learningTopic,
    this.scopeEpoch = 0,
    this.learningDocumentId,
    this.learningRecordId,
  });
  final String id, title;
  final int createdAt, updatedAt, revision, scopeEpoch;
  final Map<String, dynamic>? scope;
  final String? learningTopic;
  final String? learningDocumentId, learningRecordId;
  bool get isWholeDocumentLearning => learningRecordId != null;
}

/// Only durable conversation data. Audio and connection state belong to a runtime.
class TurnRecord {
  const TurnRecord({
    required this.id,
    required this.conversationId,
    required this.ordinal,
    required this.source,
    required this.userText,
    this.assistantText,
    required this.status,
    this.error,
    required this.createdAt,
    required this.updatedAt,
    this.scopeEpoch = 0,
    this.citations = const [],
    this.segments = const [],
    this.speechText,
  });
  final String id, conversationId, userText;
  final String? assistantText, error;
  final String? speechText;
  final int ordinal, createdAt, updatedAt, scopeEpoch;
  final List<Map<String, dynamic>> citations;
  final List<Map<String, dynamic>> segments;
  final TurnSource source;
  final GenerationStatus status;

  Map<String, dynamic> toJson() => {
    'id': id,
    'conversationId': conversationId,
    'ordinal': ordinal,
    'source': source.name,
    'userText': userText,
    'assistantText': assistantText,
    'status': status.name,
    'error': error,
    'createdAt': createdAt,
    'updatedAt': updatedAt,
    'scopeEpoch': scopeEpoch,
    'citations': citations,
    'segments': segments,
    'speechText': speechText,
  };

  factory TurnRecord.fromJson(Map<String, dynamic> json) {
    try {
      final record = TurnRecord(
        id: json['id'] as String,
        conversationId: json['conversationId'] as String,
        ordinal: json['ordinal'] as int,
        source: TurnSource.values.byName(json['source'] as String),
        userText: json['userText'] as String,
        assistantText: json['assistantText'] as String?,
        status: GenerationStatus.values.byName(json['status'] as String),
        error: json['error'] as String?,
        createdAt: json['createdAt'] as int,
        updatedAt: json['updatedAt'] as int,
        scopeEpoch: (json['scopeEpoch'] ?? 0) as int,
        citations: ((json['citations'] ?? []) as List)
            .map((item) => Map<String, dynamic>.from(item as Map))
            .toList(),
        segments: ((json['segments'] ?? []) as List)
            .map((item) => Map<String, dynamic>.from(item as Map))
            .toList(),
        speechText: json['speechText'] as String?,
      );
      if (record.id.isEmpty ||
          record.conversationId.isEmpty ||
          record.ordinal < 0 ||
          record.scopeEpoch < 0 ||
          record.userText.trim().isEmpty ||
          record.status == GenerationStatus.completed &&
              (record.assistantText?.trim().isEmpty ?? true)) {
        throw const FormatException('会话记录不完整');
      }
      return record;
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('无法读取会话记录，请保留原数据');
    }
  }

  TurnRecord finish(
    GenerationStatus state, {
    String? answer,
    String? reason,
    List<Map<String, dynamic>>? citations,
    List<Map<String, dynamic>>? segments,
    String? speechText,
    required int at,
  }) => TurnRecord(
    id: id,
    conversationId: conversationId,
    ordinal: ordinal,
    source: source,
    userText: userText,
    assistantText: answer ?? assistantText,
    status: state,
    error: reason,
    createdAt: createdAt,
    updatedAt: at,
    scopeEpoch: scopeEpoch,
    citations: citations ?? this.citations,
    segments: segments ?? this.segments,
    speechText: speechText ?? this.speechText,
  );
}

List<Map<String, String>> validContext(
  Iterable<TurnRecord> turns,
  String conversationId, {
  int maxMessages = 20,
  int maxCharacters = 16000,
  int? scopeEpoch,
}) {
  final result = <Map<String, String>>[];
  for (final turn in turns) {
    if (turn.conversationId != conversationId ||
        (scopeEpoch != null && turn.scopeEpoch != scopeEpoch) ||
        turn.status != GenerationStatus.completed ||
        turn.userText.trim().isEmpty ||
        (turn.assistantText?.trim().isEmpty ?? true))
      continue;
    result.addAll([
      {'role': 'user', 'content': turn.userText},
      {
        'role': 'assistant',
        'content': turn.assistantText!.runes.length > 4000
            ? '${String.fromCharCodes(turn.assistantText!.runes.take(3999))}…'
            : turn.assistantText!,
      },
    ]);
  }
  while (result.isNotEmpty &&
      (result.length > maxMessages ||
          result.fold<int>(0, (n, m) => n + m['content']!.length) >
              maxCharacters)) {
    result.removeRange(0, 2);
  }
  return result;
}
