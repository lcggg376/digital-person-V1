enum GenerationStatus { pending, completed, failed, cancelled, interrupted }

enum TurnSource { text, voice }

class ConversationRecord {
  const ConversationRecord({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
    required this.revision,
  });
  final String id, title;
  final int createdAt, updatedAt, revision;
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
  });
  final String id, conversationId, userText;
  final String? assistantText, error;
  final int ordinal, createdAt, updatedAt;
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
      );
      if (record.id.isEmpty ||
          record.conversationId.isEmpty ||
          record.ordinal < 0 ||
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
  );
}

List<Map<String, String>> validContext(
  Iterable<TurnRecord> turns,
  String conversationId, {
  int maxMessages = 20,
  int maxCharacters = 16000,
}) {
  final result = <Map<String, String>>[];
  for (final turn in turns) {
    if (turn.conversationId != conversationId ||
        turn.status != GenerationStatus.completed ||
        turn.userText.trim().isEmpty ||
        (turn.assistantText?.trim().isEmpty ?? true))
      continue;
    result.addAll([
      {'role': 'user', 'content': turn.userText},
      {'role': 'assistant', 'content': turn.assistantText!},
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
