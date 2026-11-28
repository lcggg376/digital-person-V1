enum GenerationStatus { pending, completed, failed, cancelled, interrupted }

enum TurnSource { text, voice }

enum AnswerStatus {
  answered('answered', null),
  partial('partial', '部分内容有依据'),
  clarification('clarification', '需要澄清'),
  insufficientEvidence('insufficient_evidence', '资料依据不足');

  const AnswerStatus(this.wireValue, this.label);

  final String wireValue;
  final String? label;

  static AnswerStatus? fromWire(Object? value) =>
      values.where((status) => status.wireValue == value).firstOrNull;
}

class ConversationTurnMetric {
  const ConversationTurnMetric({
    this.turnId,
    required this.conversationId,
    required this.startedAt,
    required this.endedAt,
    required this.source,
    required this.status,
    required this.outputCharacters,
    required this.citations,
  });

  final String? turnId;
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
    this.answerStatus,
    this.historyProof,
    this.studyRecordId,
  });
  final String id, conversationId, userText;
  final String? assistantText, error;
  final String? speechText;
  final AnswerStatus? answerStatus;
  final String? historyProof, studyRecordId;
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
    if (answerStatus != null) 'answerStatus': answerStatus!.wireValue,
    if (historyProof != null) 'historyProof': historyProof,
    if (studyRecordId != null) 'studyRecordId': studyRecordId,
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
        answerStatus: AnswerStatus.fromWire(json['answerStatus']),
        historyProof: json['historyProof'] as String?,
        studyRecordId: json['studyRecordId'] as String?,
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
    AnswerStatus? answerStatus,
    String? historyProof,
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
    answerStatus: answerStatus ?? this.answerStatus,
    historyProof: historyProof ?? this.historyProof,
    studyRecordId: studyRecordId,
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
        turn.studyRecordId != null ||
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

List<Map<String, String>> harnessContext(
  List<TurnRecord> turns,
  String conversationId,
  int scopeEpoch, {
  String? studyRecordId,
}) {
  final newestFirst = <Map<String, String>>[];
  var remaining = 6000;
  for (final turn in turns.reversed) {
    if (turn.conversationId != conversationId ||
        turn.scopeEpoch != scopeEpoch ||
        turn.studyRecordId != studyRecordId ||
        turn.status != GenerationStatus.completed) {
      continue;
    }
    final answer = turn.assistantText;
    final proof = turn.historyProof;
    if (answer == null ||
        answer.isEmpty ||
        proof == null ||
        proof.isEmpty ||
        proof.length > 8192 ||
        turn.userText.isEmpty) {
      continue;
    }
    final questionLength = turn.userText.runes.length;
    final answerLength = answer.runes.length;
    if (questionLength > 4000 || answerLength > 4000) continue;
    final characters = questionLength + answerLength;
    if (characters > remaining) break;
    newestFirst.add({
      'question': turn.userText,
      'answer': answer,
      'proof': proof,
    });
    remaining -= characters;
    if (newestFirst.length == 3) break;
  }
  return newestFirst.reversed.toList(growable: false);
}
