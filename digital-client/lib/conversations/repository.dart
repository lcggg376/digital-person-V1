import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import 'models.dart';

class ConversationConflict implements Exception {
  const ConversationConflict([this.message = '会话已在其他页面更新或删除，请重新打开']);
  final String message;
  @override
  String toString() => message;
}

abstract interface class ConversationRepository {
  String get storageMode;
  Future<List<ConversationRecord>> list();
  Future<ConversationRecord> create({String? id});
  Future<List<TurnRecord>> turns(String id);
  Future<String?> lastConversation();
  Future<void> select(String id);
  Future<bool> claim(String id, String owner);
  Future<void> renew(String id, String owner);
  Future<void> release(String id, String owner);
  Future<int> saveTurn(TurnRecord turn, String owner, int revision);
  Future<int> updateContext(
    String id,
    String owner,
    int revision, {
    required Map<String, dynamic>? scope,
    required String? learningTopic,
    required int scopeEpoch,
  });
  Future<void> delete(String id, {String? owner});
  Future<String?> preferences();
  Future<bool> preferencesMigrated();
  Future<void> migratePreferences(String? legacy);
  Future<void> savePreferences(String json);
  Future<void> close();
}

enum LearningConversationMode { free, teaching, paused }

typedef LearningConversationSession = ({
  LearningConversationMode mode,
  String? recordId,
});

abstract interface class LearningConversationStorage {
  Future<List<String>> learningReferences(String conversationId);
  Future<void> addLearningReference(
    String conversationId,
    String owner,
    String recordId,
  );
  Future<void> removeLearningReference(
    String conversationId,
    String owner,
    String recordId,
  );
  Future<LearningConversationSession> learningSession(String conversationId);
  Future<void> saveLearningSession(
    String conversationId,
    String owner, {
    required LearningConversationMode mode,
    String? recordId,
  });
}

abstract interface class WholeDocumentConversationStorage {
  Future<ConversationRecord> openLearningConversation({
    required String documentId,
    required String recordId,
    required String title,
    String? parseVersion,
    String? learningTopic,
  });
}

abstract interface class WholeDocumentOpeningStorage {
  Future<String?> displayedOpening(String recordId);
  Future<void> saveDisplayedOpening(String recordId, String openingId);
  Future<void> clearDisplayedOpening(String recordId, String openingId);
}

const _wholeLearningIndex = '''CREATE UNIQUE INDEX whole_learning_record
  ON conversations(whole_learning_record_id) WHERE whole_learning_record_id IS NOT NULL''';
const conversationSchemaVersion = 5;

class ConversationHistoryError implements Exception {
  const ConversationHistoryError(this.code, this.message);

  final String code;
  final String message;
}

const historyNeedsInitialization = ConversationHistoryError(
  'HISTORY_NOT_INITIALIZED',
  '此浏览器尚未创建会话库，请先打开学习端，再回来重试',
);
const historyNeedsMigration = ConversationHistoryError(
  'HISTORY_MIGRATION_REQUIRED',
  '请先在学习端升级会话库，再回来重试',
);
const historyUnavailable = ConversationHistoryError(
  'HISTORY_UNAVAILABLE',
  '无法读取本地会话库，请检查站点存储权限后重试',
);

class _ConversationDatabase extends GeneratedDatabase {
  _ConversationDatabase(super.executor, {required this.existingOnly});
  final bool existingOnly;

  @override
  int get schemaVersion => conversationSchemaVersion;
  @override
  Iterable<TableInfo> get allTables => const [];
  @override
  MigrationStrategy get migration => existingOnly
      ? MigrationStrategy(
          onCreate: (_) async => throw historyNeedsInitialization,
          onUpgrade: (_, from, to) async => throw historyNeedsMigration,
        )
      : _learningMigration;

  MigrationStrategy get _learningMigration => MigrationStrategy(
    onCreate: (_) => transaction(() async {
      await customStatement('''CREATE TABLE conversations (
        id TEXT PRIMARY KEY, title TEXT NOT NULL, created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL, revision INTEGER NOT NULL DEFAULT 0,
        owner TEXT, lease_until INTEGER NOT NULL DEFAULT 0,
        scope_json TEXT, learning_topic TEXT, scope_epoch INTEGER NOT NULL DEFAULT 0,
        learning_document_id TEXT, whole_learning_record_id TEXT)''');
      await customStatement(_wholeLearningIndex);
      await customStatement('''CREATE TABLE turns (
        id TEXT PRIMARY KEY, conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
        ordinal INTEGER NOT NULL, payload TEXT NOT NULL,
        UNIQUE(conversation_id, ordinal))''');
      await customStatement(
        'CREATE TABLE metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
      );
      await customStatement(
        'CREATE TABLE preferences (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at INTEGER NOT NULL)',
      );
      await customStatement('''CREATE TABLE learning_references (
        conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
        record_id TEXT NOT NULL, PRIMARY KEY(conversation_id, record_id))''');
      await customStatement('''CREATE TABLE learning_sessions (
        conversation_id TEXT PRIMARY KEY REFERENCES conversations(id) ON DELETE CASCADE,
        teaching INTEGER NOT NULL DEFAULT 0, record_id TEXT)''');
    }),
    onUpgrade: (_, from, to) async {
      if (from < 1 || from > 4 || to != 5) {
        throw FormatException('不支持的会话数据库版本 $from → $to；原数据已保留');
      }
      await transaction(() async {
        if (from == 1) {
          await customStatement(
            'ALTER TABLE conversations ADD COLUMN scope_json TEXT',
          );
          await customStatement(
            'ALTER TABLE conversations ADD COLUMN learning_topic TEXT',
          );
          await customStatement(
            'ALTER TABLE conversations ADD COLUMN scope_epoch INTEGER NOT NULL DEFAULT 0',
          );
        }
        if (from < 3)
          await customStatement('''CREATE TABLE learning_references (
          conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
          record_id TEXT NOT NULL, PRIMARY KEY(conversation_id, record_id))''');
        await customStatement('''CREATE TABLE IF NOT EXISTS learning_sessions (
          conversation_id TEXT PRIMARY KEY REFERENCES conversations(id) ON DELETE CASCADE,
          teaching INTEGER NOT NULL DEFAULT 0, record_id TEXT)''');
        await customStatement(
          'ALTER TABLE conversations ADD COLUMN learning_document_id TEXT',
        );
        await customStatement(
          'ALTER TABLE conversations ADD COLUMN whole_learning_record_id TEXT',
        );
        await customStatement(_wholeLearningIndex);
      });
    },
    beforeOpen: (_) async => customStatement('PRAGMA foreign_keys = ON'),
  );
}

/// Operations are transactional and use both ownership and revision checks.
/// A missing parent is always a conflict, never an implicit INSERT/upsert.
class DriftConversationRepository
    implements
        ConversationRepository,
        LearningConversationStorage,
        WholeDocumentConversationStorage,
        WholeDocumentOpeningStorage {
  DriftConversationRepository(
    QueryExecutor executor, {
    int Function()? clock,
    this.storageMode = 'sqlite',
    bool writable = true,
    bool readExistingOnly = false,
  }) : writable = writable && !readExistingOnly,
       _db = _ConversationDatabase(executor, existingOnly: readExistingOnly),
       _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);
  final _ConversationDatabase _db;
  final int Function() _clock;
  final bool writable;
  @override
  final String storageMode;
  static const leaseMilliseconds = 45000;

  void _checkWritable() {
    if (!writable)
      throw const ConversationConflict(
        '当前浏览器存储无法安全支持多页面写入，请使用支持共享存储的浏览器；历史仍可读取',
      );
  }

  Future<List<QueryRow>> _rows(String sql, [List<Object> args = const []]) =>
      _db
          .customSelect(sql, variables: args.map((v) => Variable(v)).toList())
          .get();
  Future<int> _write(String sql, [List<Object?> args = const []]) {
    _checkWritable();
    return _db.customUpdate(
      sql,
      variables: args.map((v) => Variable(v)).toList(),
    );
  }

  @override
  Future<List<String>> learningReferences(String conversationId) async =>
      (await _rows(
        'SELECT record_id FROM learning_references WHERE conversation_id=? ORDER BY rowid',
        [conversationId],
      )).map((row) => row.read<String>('record_id')).toList();

  @override
  Future<void> addLearningReference(
    String conversationId,
    String owner,
    String recordId,
  ) => _db.transaction(() async {
    final owned = await _rows(
      'SELECT id FROM conversations WHERE id=? AND owner=? AND lease_until>?',
      [conversationId, owner, _clock()],
    );
    if (owned.isEmpty) throw const ConversationConflict();
    await _write(
      'INSERT OR IGNORE INTO learning_references(conversation_id,record_id) VALUES(?,?)',
      [conversationId, recordId],
    );
  });

  @override
  Future<void> removeLearningReference(
    String conversationId,
    String owner,
    String recordId,
  ) => _db.transaction(() async {
    final owned = await _rows(
      'SELECT id FROM conversations WHERE id=? AND owner=? AND lease_until>?',
      [conversationId, owner, _clock()],
    );
    if (owned.isEmpty) throw const ConversationConflict();
    await _write(
      'DELETE FROM learning_references WHERE conversation_id=? AND record_id=?',
      [conversationId, recordId],
    );
  });

  @override
  Future<LearningConversationSession> learningSession(
    String conversationId,
  ) async {
    final rows = await _rows(
      'SELECT teaching,record_id FROM learning_sessions WHERE conversation_id=?',
      [conversationId],
    );
    final row = rows.singleOrNull;
    final recordId = row?.readNullable<String>('record_id');
    final mode = switch (row?.read<int>('teaching')) {
      1 => LearningConversationMode.teaching,
      2 when recordId != null && recordId.trim().isNotEmpty =>
        LearningConversationMode.paused,
      _ => LearningConversationMode.free,
    };
    return (
      mode: mode,
      recordId: mode == LearningConversationMode.free ? null : recordId,
    );
  }

  @override
  Future<void> saveLearningSession(
    String conversationId,
    String owner, {
    required LearningConversationMode mode,
    String? recordId,
  }) => _db.transaction(() async {
    if (mode == LearningConversationMode.paused &&
        (recordId == null || recordId.trim().isEmpty)) {
      throw ArgumentError.value(
        recordId,
        'recordId',
        '暂停学习需要有效的学习记录标识',
      );
    }
    final owned = await _rows(
      'SELECT id FROM conversations WHERE id=? AND owner=? AND lease_until>?',
      [conversationId, owner, _clock()],
    );
    if (owned.isEmpty) throw const ConversationConflict();
    final storedMode = switch (mode) {
      LearningConversationMode.free => 0,
      LearningConversationMode.teaching => 1,
      LearningConversationMode.paused => 2,
    };
    await _write(
      'INSERT INTO learning_sessions(conversation_id,teaching,record_id) VALUES(?,?,?) ON CONFLICT(conversation_id) DO UPDATE SET teaching=excluded.teaching,record_id=excluded.record_id',
      [
        conversationId,
        storedMode,
        mode == LearningConversationMode.free ? null : recordId,
      ],
    );
  });

  ConversationRecord _conversation(QueryRow row) => ConversationRecord(
    id: row.read<String>('id'),
    title: row.read<String>('title'),
    createdAt: row.read<int>('created_at'),
    updatedAt: row.read<int>('updated_at'),
    revision: row.read<int>('revision'),
    scope: row.readNullable<String>('scope_json') == null
        ? null
        : Map<String, dynamic>.from(
            jsonDecode(row.read<String>('scope_json')) as Map,
          ),
    learningTopic: row.readNullable<String>('learning_topic'),
    scopeEpoch: row.read<int>('scope_epoch'),
    learningDocumentId: row.readNullable<String>('learning_document_id'),
    learningRecordId: row.readNullable<String>('whole_learning_record_id'),
  );

  @override
  Future<List<ConversationRecord>> list() async =>
      (await _rows('SELECT * FROM conversations ORDER BY updated_at DESC, id'))
          .map(_conversation)
          .toList();

  Future<({List<ConversationRecord> records, int total})> readHistoryPage({
    required int page,
    required int perPage,
  }) {
    RangeError.checkValueInInterval(page, 1, 10000000, 'page');
    RangeError.checkValueInInterval(perPage, 1, 100, 'perPage');
    return _db.transaction(() async {
      final total = (await _rows('SELECT COUNT(*) AS total FROM conversations'))
          .single
          .read<int>('total');
      final rows = await _rows(
        'SELECT * FROM conversations ORDER BY updated_at DESC, id LIMIT ? OFFSET ?',
        [perPage, (page - 1) * perPage],
      );
      return (records: rows.map(_conversation).toList(), total: total);
    });
  }

  Future<({ConversationRecord record, List<TurnRecord> turns})?> readHistory(
    String id,
  ) => _db.transaction(() async {
    final record = (await _rows('SELECT * FROM conversations WHERE id=?', [
      id,
    ])).singleOrNull;
    if (record == null) return null;
    return (record: _conversation(record), turns: await turns(id));
  });

  static const _historyTurnColumns =
      '''SELECT t.payload, c.title AS conversation_title,
      c.learning_document_id FROM turns t JOIN conversations c ON c.id=t.conversation_id''';

  Map<String, Object?> _historyTurn(QueryRow row) => {
    ...(TurnRecord.fromJson(
      Map<String, dynamic>.from(jsonDecode(row.read<String>('payload')) as Map),
    ).toJson()..remove('historyProof')),
    'conversation_title': row.read<String>('conversation_title'),
    'learning_document_id': row.readNullable<String>('learning_document_id'),
  };

  Future<({List<Map<String, Object?>> records, int total})>
  readHistoryTurnPage({required int page, required int perPage}) {
    RangeError.checkValueInInterval(page, 1, 10000000, 'page');
    RangeError.checkValueInInterval(perPage, 1, 100, 'perPage');
    return _db.transaction(() async {
      final total = (await _rows('SELECT COUNT(*) AS total FROM turns')).single
          .read<int>('total');
      final rows = await _rows(
        '$_historyTurnColumns '
        "ORDER BY json_extract(t.payload,'\$.createdAt') DESC,t.id LIMIT ? OFFSET ?",
        [perPage, (page - 1) * perPage],
      );
      return (records: rows.map(_historyTurn).toList(), total: total);
    });
  }

  Future<Map<String, Object?>?> readHistoryTurn(String id) async {
    final row = (await _rows('$_historyTurnColumns WHERE t.id=?', [
      id,
    ])).singleOrNull;
    return row == null ? null : _historyTurn(row);
  }

  Future<int> countHistoryTurns(int start, int end) async => (await _rows(
    "SELECT COUNT(*) AS total FROM turns WHERE json_extract(payload,'\$.createdAt')>=? "
    "AND json_extract(payload,'\$.createdAt')<?",
    [start, end],
  )).single.read<int>('total');

  @override
  Future<ConversationRecord> create({String? id}) => _db.transaction(() async {
    id ??= const Uuid().v4();
    final now = _clock();
    await _write(
      'INSERT INTO conversations(id,title,created_at,updated_at) VALUES(?,?,?,?)',
      [id, '新会话', now, now],
    );
    await select(id!);
    return ConversationRecord(
      id: id!,
      title: '新会话',
      createdAt: now,
      updatedAt: now,
      revision: 0,
    );
  });

  @override
  Future<ConversationRecord> openLearningConversation({
    required String documentId,
    required String recordId,
    required String title,
    String? parseVersion,
    String? learningTopic,
  }) => _db.transaction(() async {
    final now = _clock();
    final scope = parseVersion == null
        ? null
        : jsonEncode({
            'documents': [
              {'document_id': documentId, 'parse_version': parseVersion},
            ],
          });
    await _write(
      '''INSERT OR IGNORE INTO conversations(
      id,title,created_at,updated_at,scope_json,learning_topic,learning_document_id,whole_learning_record_id
    ) VALUES(?,?,?,?,?,?,?,?)''',
      [
        const Uuid().v4(),
        title,
        now,
        now,
        scope,
        learningTopic,
        documentId,
        recordId,
      ],
    );
    final row = (await _rows(
      'SELECT * FROM conversations WHERE whole_learning_record_id=?',
      [recordId],
    )).single;
    final stored = _conversation(row);
    if (stored.learningDocumentId != documentId)
      throw const ConversationConflict();
    return stored;
  });

  @override
  Future<List<TurnRecord>> turns(String id) async =>
      (await _rows(
            'SELECT payload FROM turns WHERE conversation_id=? ORDER BY ordinal',
            [id],
          ))
          .map(
            (row) => TurnRecord.fromJson(
              jsonDecode(row.read<String>('payload')) as Map<String, dynamic>,
            ),
          )
          .toList();

  Future<List<ConversationTurnMetric>> turnMetrics({
    required int from,
    required int through,
  }) async {
    final rows = await _rows(
      '''
      SELECT id, conversation_id,
             json_extract(payload, '\$.createdAt') AS started_at,
             json_extract(payload, '\$.updatedAt') AS ended_at,
             json_extract(payload, '\$.source') AS source,
             json_extract(payload, '\$.status') AS status,
             length(coalesce(json_extract(payload, '\$.assistantText'), '')) AS output_characters,
             coalesce(json_array_length(payload, '\$.citations'), 0) AS citations
        FROM turns
       WHERE json_extract(payload, '\$.createdAt') BETWEEN ? AND ?
       ORDER BY started_at DESC, id
      ''',
      [from, through],
    );
    return rows
        .map(
          (row) => ConversationTurnMetric(
            turnId: row.read<String>('id'),
            conversationId: row.read<String>('conversation_id'),
            startedAt: row.read<int>('started_at'),
            endedAt: row.read<int>('ended_at'),
            source: TurnSource.values.byName(row.read<String>('source')),
            status: GenerationStatus.values.byName(row.read<String>('status')),
            outputCharacters: row.read<int>('output_characters'),
            citations: row.read<int>('citations'),
          ),
        )
        .toList();
  }

  @override
  Future<String?> lastConversation() async => (await _rows(
    "SELECT value FROM metadata WHERE key='lastConversationId' AND value IN (SELECT id FROM conversations)",
  )).firstOrNull?.read<String>('value');

  @override
  Future<void> select(String id) => _db.transaction(() async {
    if ((await _rows('SELECT id FROM conversations WHERE id=?', [id])).isEmpty)
      throw const ConversationConflict();
    await _write(
      "INSERT INTO metadata(key,value) VALUES('lastConversationId',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
      [id],
    );
  });

  @override
  Future<bool> claim(String id, String owner) {
    if (!writable) return Future.value(false);
    return _db.transaction(() async {
      final rows = await _rows(
        'SELECT owner,lease_until FROM conversations WHERE id=?',
        [id],
      );
      if (rows.isEmpty) throw const ConversationConflict();
      final oldOwner = rows.single.readNullable<String>('owner');
      final until = rows.single.read<int>('lease_until');
      final now = _clock();
      if (oldOwner != null && oldOwner != owner && until > now) return false;
      // Read/validate all records before any recovery writes. Corruption never clears history.
      final records = oldOwner == owner && until > now
          ? <TurnRecord>[]
          : await turns(id);
      await _write(
        'UPDATE conversations SET owner=?,lease_until=? WHERE id=?',
        [owner, now + leaseMilliseconds, id],
      );
      var recovered = false;
      for (final record in records.where(
        (r) => r.status == GenerationStatus.pending,
      )) {
        final interrupted = record.finish(
          GenerationStatus.interrupted,
          reason: '上次会话已中断，请主动重新提问',
          at: now,
        );
        await _write(
          'UPDATE turns SET payload=? WHERE id=? AND conversation_id=?',
          [jsonEncode(interrupted.toJson()), record.id, id],
        );
        recovered = true;
      }
      if (recovered)
        await _write(
          'UPDATE conversations SET revision=revision+1 WHERE id=?',
          [id],
        );
      return true;
    });
  }

  @override
  Future<void> renew(String id, String owner) async {
    final now = _clock();
    if (await _write(
          'UPDATE conversations SET lease_until=? WHERE id=? AND owner=? AND lease_until>?',
          [now + leaseMilliseconds, id, owner, now],
        ) !=
        1)
      throw const ConversationConflict('当前会话写入权已失效，请重新打开；未保存内容仍保留在此页面');
  }

  @override
  Future<void> release(String id, String owner) async {
    await _write(
      'UPDATE conversations SET owner=NULL,lease_until=0 WHERE id=? AND owner=?',
      [id, owner],
    );
  }

  @override
  Future<int> saveTurn(
    TurnRecord turn,
    String owner,
    int revision,
  ) => _db.transaction(() async {
    TurnRecord.fromJson(turn.toJson());
    final now = _clock();
    if (await _write(
          '''UPDATE conversations SET revision=revision+1,updated_at=?,lease_until=?
      WHERE id=? AND owner=? AND lease_until>? AND revision=? AND scope_epoch=?''',
          [
            now,
            now + leaseMilliseconds,
            turn.conversationId,
            owner,
            now,
            revision,
            turn.scopeEpoch,
          ],
        ) !=
        1)
      throw const ConversationConflict();
    final prior = await _rows(
      'SELECT conversation_id,payload FROM turns WHERE id=?',
      [turn.id],
    );
    if (prior.isNotEmpty) {
      final old = TurnRecord.fromJson(
        jsonDecode(prior.single.read<String>('payload'))
            as Map<String, dynamic>,
      );
      if (old.conversationId != turn.conversationId ||
          old.ordinal != turn.ordinal ||
          old.scopeEpoch != turn.scopeEpoch ||
          old.studyRecordId != turn.studyRecordId ||
          old.userText != turn.userText ||
          old.status != GenerationStatus.pending &&
              jsonEncode(old.toJson()) != jsonEncode(turn.toJson())) {
        throw const ConversationConflict('话轮已结束，旧结果不能覆盖历史');
      }
      await _write('UPDATE turns SET payload=? WHERE id=?', [
        jsonEncode(turn.toJson()),
        turn.id,
      ]);
    } else {
      await _write(
        'INSERT INTO turns(id,conversation_id,ordinal,payload) VALUES(?,?,?,?)',
        [turn.id, turn.conversationId, turn.ordinal, jsonEncode(turn.toJson())],
      );
    }
    if (turn.ordinal == 0 && turn.studyRecordId == null) {
      final title = turn.userText.replaceAll(RegExp(r'\s+'), ' ').trim();
      await _write('UPDATE conversations SET title=? WHERE id=?', [
        String.fromCharCodes(title.runes.take(32)),
        turn.conversationId,
      ]);
    }
    return revision + 1;
  });

  @override
  Future<int> updateContext(
    String id,
    String owner,
    int revision, {
    required Map<String, dynamic>? scope,
    required String? learningTopic,
    required int scopeEpoch,
  }) => _db.transaction(() async {
    if (scopeEpoch < 0) throw const FormatException('资料范围版本无效');
    final now = _clock();
    if (await _write(
          '''UPDATE conversations SET scope_json=?,learning_topic=?,scope_epoch=?,
             revision=revision+1,updated_at=?,lease_until=?
             WHERE id=? AND owner=? AND lease_until>? AND revision=?
             AND scope_epoch<=?''',
          [
            scope == null ? null : jsonEncode(scope),
            learningTopic,
            scopeEpoch,
            now,
            now + leaseMilliseconds,
            id,
            owner,
            now,
            revision,
            scopeEpoch,
          ],
        ) !=
        1) {
      throw const ConversationConflict();
    }
    return revision + 1;
  });

  @override
  Future<void> delete(String id, {String? owner}) => _db.transaction(() async {
    final deleted = await _write(
      'DELETE FROM conversations WHERE id=? '
      'AND (owner IS NULL OR lease_until<=? OR owner=?)',
      [id, _clock(), owner],
    );
    if (deleted == 0 &&
        (await _rows('SELECT id FROM conversations WHERE id=?', [
          id,
        ])).isNotEmpty) {
      throw const ConversationConflict('另一页面正在使用此会话，结束使用后再删除');
    }
    await _write(
      "DELETE FROM metadata WHERE key='lastConversationId' AND value=?",
      [id],
    );
  });

  static void validatePreferences(String json) {
    final value = jsonDecode(json);
    if (value is! Map ||
        value['version'] != 1 ||
        !['neutral', 'warm', 'blue', 'dark'].contains(value['theme']) ||
        value['textAutoSpeak'] is! bool) {
      throw const FormatException('偏好版本或内容无法识别，原数据已保留');
    }
  }

  @override
  Future<String?> displayedOpening(String recordId) async {
    final rows = await _rows('SELECT value FROM metadata WHERE key=?', [
      'displayedOpening:$recordId',
    ]);
    return rows.isEmpty ? null : rows.single.read<String>('value');
  }

  @override
  Future<void> saveDisplayedOpening(String recordId, String openingId) async {
    await _write(
      'INSERT INTO metadata(key,value) VALUES(?,?) '
      'ON CONFLICT(key) DO UPDATE SET value=excluded.value',
      ['displayedOpening:$recordId', openingId],
    );
  }

  @override
  Future<void> clearDisplayedOpening(String recordId, String openingId) async {
    await _write('DELETE FROM metadata WHERE key=? AND value=?', [
      'displayedOpening:$recordId',
      openingId,
    ]);
  }

  @override
  Future<String?> preferences() async {
    final value = (await _rows(
      "SELECT value FROM preferences WHERE key='companion'",
    )).firstOrNull?.read<String>('value');
    if (value != null) validatePreferences(value);
    return value;
  }

  @override
  Future<bool> preferencesMigrated() async => (await _rows(
    "SELECT value FROM metadata WHERE key='preferencesMigrated'",
  )).isNotEmpty;

  @override
  Future<void> migratePreferences(String? legacy) => _db.transaction(() async {
    if ((await _rows(
      "SELECT value FROM metadata WHERE key='preferencesMigrated'",
    )).isNotEmpty)
      return;
    if (legacy != null) {
      validatePreferences(legacy);
      if (await preferences() == null) await savePreferences(legacy);
    }
    await _write(
      "INSERT INTO metadata(key,value) VALUES('preferencesMigrated','1')",
    );
  });

  @override
  Future<void> savePreferences(String json) async {
    validatePreferences(json);
    await _write(
      "INSERT INTO preferences(key,value,updated_at) VALUES('companion',?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value,updated_at=excluded.updated_at",
      [json, _clock()],
    );
  }

  @override
  Future<void> close() => _db.close();
}
