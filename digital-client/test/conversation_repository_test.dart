import 'package:digital_companion_demo/conversations/models.dart';
import 'package:digital_companion_demo/conversations/repository.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

void main() {
  late DriftConversationRepository repository;
  var now = 1000;
  setUp(() {
    now = 1000;
    repository = DriftConversationRepository(
      NativeDatabase.memory(),
      clock: () => now,
    );
  });
  tearDown(() => repository.close());

  test(
    'admin readers page saved history with a stable order and total',
    () async {
      await repository.create(id: 'c');
      now += 1;
      await repository.create(id: 'z');
      await repository.create(id: 'a');
      await repository.create(id: 'b');

      final first = await repository.readHistoryPage(page: 1, perPage: 2);
      final second = await repository.readHistoryPage(page: 2, perPage: 2);
      final empty = await repository.readHistoryPage(page: 3, perPage: 2);
      expect(first.records.map((record) => record.id), ['a', 'b']);
      expect(second.records.map((record) => record.id), ['z', 'c']);
      expect(empty.records, isEmpty);
      expect([first.total, second.total, empty.total], [4, 4, 4]);
      expect((await repository.readHistory('z'))?.record.id, 'z');
      expect(await repository.readHistory('missing'), isNull);
    },
  );

  TurnRecord question(
    String conversation, {
    GenerationStatus status = GenerationStatus.pending,
  }) => TurnRecord(
    id: 'turn-1',
    conversationId: conversation,
    ordinal: 0,
    source: TurnSource.voice,
    userText: '光合作用是什么',
    assistantText: status == GenerationStatus.completed ? '植物利用光能合成有机物' : null,
    status: status,
    createdAt: 1000,
    updatedAt: 1000,
  );

  test('harness history projects only signed, completed pairs for the same scope and study', () {
    TurnRecord pair(
      String text, {
      String conversation = 'current',
      int scopeEpoch = 3,
      String? study,
      String? proof = 'proof',
      GenerationStatus status = GenerationStatus.completed,
      String answer = '正文及空白必须与原回执一致  ',
    }) => TurnRecord(
      id: text,
      conversationId: conversation,
      ordinal: 0,
      source: TurnSource.text,
      userText: text,
      assistantText: answer,
      status: status,
      createdAt: 0,
      updatedAt: 0,
      scopeEpoch: scopeEpoch,
      studyRecordId: study,
      historyProof: proof,
      answerStatus: AnswerStatus.partial,
    );

    final records = [
      pair('最早'),
      pair('第一'),
      pair('第二'),
      pair('第三'),
      pair('其他会话', conversation: 'other'),
      pair('旧范围', scopeEpoch: 2),
      pair('自学追问', study: 'round'),
      pair('旧轮未签名', proof: null),
      pair('待完成', status: GenerationStatus.pending),
    ];
    expect(
      harnessContext(records, 'current', 3).map((pair) => pair['question']),
      ['第一', '第二', '第三'],
    );
    expect(harnessContext(records, 'current', 3, studyRecordId: 'round'), [
      {'question': '自学追问', 'answer': '正文及空白必须与原回执一致  ', 'proof': 'proof'},
    ]);
    final oversized = pair('大回复', answer: '证' * 6000);
    expect(
      harnessContext(
        [...records, oversized],
        'current',
        3,
      ).map((pair) => pair['question']),
      ['第一', '第二', '第三'],
    );
    final longAnswer1 = pair('长回复一', answer: '证' * 4000);
    final longAnswer2 = pair('长回复二', answer: '证' * 4000);
    expect(
      harnessContext(
        [...records, longAnswer1, longAnswer2],
        'current',
        3,
      ).map((pair) => pair['question']),
      ['长回复二'],
    );
    final restored = TurnRecord.fromJson(records[1].toJson());
    expect(restored.answerStatus, AnswerStatus.partial);
    expect(restored.historyProof, 'proof');
    expect(
      validContext(
        records,
        'current',
        scopeEpoch: 3,
      ).map((message) => message['content']),
      isNot(contains('自学追问')),
    );
  });

  test('save and reload preserve history and last selection', () async {
    final a = await repository.create();
    await repository.claim(a.id, 'page-a');
    await repository.saveTurn(
      question(a.id, status: GenerationStatus.completed),
      'page-a',
      0,
    );
    expect((await repository.turns(a.id)).single.assistantText, '植物利用光能合成有机物');
    expect((await repository.list()).single.title, '光合作用是什么');
    expect(await repository.lastConversation(), a.id);
  });

  test(
    'typed learning conversation restores its document and existing round',
    () async {
      final ordinary = await repository.create();
      final learning = await repository.openLearningConversation(
        documentId: 'material-1',
        recordId: 'round-1',
        title: '分类汇总',
        learningTopic: '练习销售汇总',
      );
      final reopened = await repository.openLearningConversation(
        documentId: 'material-1',
        recordId: 'round-1',
        title: '更新名称',
        learningTopic: '另一个主题',
      );
      expect(reopened.id, learning.id);
      final stored = (await repository.list()).firstWhere(
        (row) => row.id == learning.id,
      );
      expect(stored.isWholeDocumentLearning, isTrue);
      expect(stored.learningDocumentId, 'material-1');
      expect(stored.learningRecordId, 'round-1');
      expect(stored.learningTopic, '练习销售汇总');
      expect(
        (await repository.list())
            .firstWhere((row) => row.id == ordinary.id)
            .isWholeDocumentLearning,
        isFalse,
      );
      expect(await repository.lastConversation(), ordinary.id);
      await expectLater(
        repository.openLearningConversation(
          documentId: 'other',
          recordId: 'round-1',
          title: '其他资料',
        ),
        throwsA(isA<ConversationConflict>()),
      );
    },
  );

  test('learning references follow the conversation lease and are removed with the conversation', () async {
    final conversation = await repository.create();
    await repository.claim(conversation.id, 'page-a');
    await repository.addLearningReference(
      conversation.id,
      'page-a',
      'learning-1',
    );
    await repository.saveLearningSession(
      conversation.id,
      'page-a',
      mode: LearningConversationMode.teaching,
      recordId: 'learning-1',
    );
    expect(
      await repository.learningSession(conversation.id),
      (mode: LearningConversationMode.teaching, recordId: 'learning-1'),
    );
    await repository.addLearningReference(
      conversation.id,
      'page-a',
      'learning-1',
    );
    expect(await repository.learningReferences(conversation.id), [
      'learning-1',
    ]);
    await repository.saveLearningSession(
      conversation.id,
      'page-a',
      mode: LearningConversationMode.paused,
      recordId: 'whole-doc-record',
    );
    expect(
      await repository.learningSession(conversation.id),
      (mode: LearningConversationMode.paused, recordId: 'whole-doc-record'),
    );
    await expectLater(
      repository.addLearningReference(conversation.id, 'page-b', 'learning-2'),
      throwsA(isA<ConversationConflict>()),
    );
    await repository.delete(conversation.id, owner: 'page-a');
    expect(await repository.learningReferences(conversation.id), isEmpty);
    expect(
      await repository.learningSession(conversation.id),
      (mode: LearningConversationMode.free, recordId: null),
    );
    await expectLater(
      repository.addLearningReference(conversation.id, 'page-a', 'learning-1'),
      throwsA(isA<ConversationConflict>()),
    );
  });

  test('rejecting an empty pause preserves the learning session', () async {
    final conversation = await repository.create();
    await repository.claim(conversation.id, 'page-a');
    await repository.saveLearningSession(
      conversation.id,
      'page-a',
      mode: LearningConversationMode.teaching,
    );
    await expectLater(
      repository.saveLearningSession(
        conversation.id,
        'page-a',
        mode: LearningConversationMode.paused,
      ),
      throwsArgumentError,
    );
    expect(
      await repository.learningSession(conversation.id),
      (mode: LearningConversationMode.teaching, recordId: null),
    );
  });

  test('legacy pause without a record opens as ordinary chat', () async {
    await repository.close();
    final database = sqlite.sqlite3.openInMemory();
    repository = DriftConversationRepository(NativeDatabase.opened(database));
    final conversation = await repository.create();
    database.execute(
      'INSERT INTO learning_sessions(conversation_id, teaching) VALUES(?, 2)',
      [conversation.id],
    );
    expect(
      await repository.learningSession(conversation.id),
      (mode: LearningConversationMode.free, recordId: null),
    );
    database.execute(
      'UPDATE learning_sessions SET record_id=? WHERE conversation_id=?',
      ['legacy-round', conversation.id],
    );
    expect(
      await repository.learningSession(conversation.id),
      (mode: LearningConversationMode.paused, recordId: 'legacy-round'),
    );
  });

  test(
    'context updates are revision checked and reject old scope turns',
    () async {
      final conversation = await repository.create();
      await repository.claim(conversation.id, 'owner');
      final scope = {
        'documents': [
          {'document_id': 'd', 'parse_version': 'v'},
        ],
      };
      final revision = await repository.updateContext(
        conversation.id,
        'owner',
        0,
        scope: scope,
        learningTopic: '排序',
        scopeEpoch: 1,
      );
      final restored = (await repository.list()).single;
      expect(restored.scope, scope);
      expect(restored.learningTopic, '排序');
      expect(restored.scopeEpoch, 1);
      await expectLater(
        repository.saveTurn(question(conversation.id), 'owner', revision),
        throwsA(isA<ConversationConflict>()),
      );
      await expectLater(
        repository.updateContext(
          conversation.id,
          'other',
          revision,
          scope: null,
          learningTopic: null,
          scopeEpoch: 2,
        ),
        throwsA(isA<ConversationConflict>()),
      );
      expect((await repository.list()).single.revision, revision);
    },
  );

  test(
    'deletion respects a foreign lease and leaves the selected history intact',
    () async {
      final record = await repository.create();
      expect(await repository.claim(record.id, 'active-page'), true);
      await repository.saveTurn(question(record.id), 'active-page', 0);
      await expectLater(
        repository.delete(record.id),
        throwsA(isA<ConversationConflict>()),
      );
      expect(await repository.lastConversation(), record.id);
      expect(
        (await repository.turns(record.id)).single.status,
        GenerationStatus.pending,
      );

      now += DriftConversationRepository.leaseMilliseconds;
      await repository.delete(record.id);
      expect(await repository.lastConversation(), isNull);
      expect(await repository.turns(record.id), isEmpty);
    },
  );

  test(
    'active owner is not interrupted; expired owner cannot overwrite takeover',
    () async {
      final a = await repository.create();
      expect(await repository.claim(a.id, 'page-a'), true);
      await repository.saveTurn(question(a.id), 'page-a', 0);
      expect(await repository.claim(a.id, 'page-b'), false);
      expect(
        (await repository.turns(a.id)).single.status,
        GenerationStatus.pending,
      );
      now += 60001;
      expect(await repository.claim(a.id, 'page-b'), true);
      expect(
        (await repository.turns(a.id)).single.status,
        GenerationStatus.interrupted,
      );
      await expectLater(
        repository.saveTurn(
          question(a.id, status: GenerationStatus.completed),
          'page-a',
          1,
        ),
        throwsA(isA<ConversationConflict>()),
      );
    },
  );

  test(
    'stale revision and late writes cannot replace or resurrect data',
    () async {
      final a = await repository.create();
      await repository.claim(a.id, 'page-a');
      await repository.saveTurn(
        question(a.id, status: GenerationStatus.completed),
        'page-a',
        0,
      );
      await expectLater(
        repository.saveTurn(question(a.id), 'page-a', 0),
        throwsA(isA<ConversationConflict>()),
      );
      expect(
        (await repository.turns(a.id)).single.status,
        GenerationStatus.completed,
      );
      await repository.delete(a.id, owner: 'page-a');
      await expectLater(
        repository.saveTurn(question(a.id), 'page-a', 1),
        throwsA(isA<ConversationConflict>()),
      );
      expect(await repository.list(), isEmpty);
    },
  );

  test('legacy preferences migrate once and malformed migration leaves data intact', () async {
    await repository.migratePreferences(
      '{"version":1,"theme":"warm","textAutoSpeak":true}',
    );
    await repository.savePreferences(
      '{"version":1,"theme":"dark","textAutoSpeak":false}',
    );
    await repository.migratePreferences(
      '{"version":1,"theme":"warm","textAutoSpeak":true}',
    );
    expect(await repository.preferences(), contains('dark'));
    await expectLater(
      repository.savePreferences('{"version":99}'),
      throwsFormatException,
    );
    expect(await repository.preferences(), contains('dark'));
  });

  test(
    'invalid terminal overwrite rolls back revision and original answer',
    () async {
      final a = await repository.create();
      await repository.claim(a.id, 'page-a');
      await repository.saveTurn(
        question(a.id, status: GenerationStatus.completed),
        'page-a',
        0,
      );
      await expectLater(
        repository.saveTurn(question(a.id), 'page-a', 1),
        throwsA(isA<ConversationConflict>()),
      );
      expect((await repository.list()).single.revision, 1);
      expect(
        (await repository.turns(a.id)).single.assistantText,
        '植物利用光能合成有机物',
      );
    },
  );

  test('corrupt record cannot trigger recovery writes or erase another conversation', () async {
    await repository.close();
    final database = sqlite.sqlite3.openInMemory();
    repository = DriftConversationRepository(
      NativeDatabase.opened(database, closeUnderlyingOnClose: false),
    );
    final a = await repository.create();
    await repository.claim(a.id, 'owner');
    await repository.saveTurn(question(a.id), 'owner', 0);
    final b = await repository.create();
    database.execute('UPDATE turns SET payload=?', ['not-json']);
    await repository.release(a.id, 'owner');
    await expectLater(
      repository.claim(a.id, 'new-owner'),
      throwsFormatException,
    );
    expect(
      (await repository.list()).map((c) => c.id),
      containsAll([a.id, b.id]),
    );
    expect(await repository.turns(b.id), isEmpty);
    await repository.close();
    database.close();
    repository = DriftConversationRepository(NativeDatabase.memory());
  });

  test(
    'unknown database version is rejected without replacing original tables',
    () async {
      final database = sqlite.sqlite3.openInMemory();
      database.execute('CREATE TABLE future_history(text TEXT)');
      database.execute(
        "INSERT INTO future_history VALUES('keep this history')",
      );
      database.execute('PRAGMA user_version=99');
      final future = DriftConversationRepository(
        NativeDatabase.opened(database, closeUnderlyingOnClose: false),
      );
      await expectLater(future.list(), throwsFormatException);
      await future.close();
      expect(
        database.select('SELECT text FROM future_history').single['text'],
        'keep this history',
      );
      expect(database.userVersion, 99);
      database.close();
    },
  );

  test('version one history migrates without losing messages', () async {
    final database = sqlite.sqlite3.openInMemory();
    database.execute(
      'CREATE TABLE conversations (id TEXT PRIMARY KEY, title TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, revision INTEGER NOT NULL DEFAULT 0, owner TEXT, lease_until INTEGER NOT NULL DEFAULT 0)',
    );
    database.execute(
      'CREATE TABLE turns (id TEXT PRIMARY KEY, conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE, ordinal INTEGER NOT NULL, payload TEXT NOT NULL, UNIQUE(conversation_id,ordinal))',
    );
    database.execute(
      'CREATE TABLE metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
    );
    database.execute(
      'CREATE TABLE preferences (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at INTEGER NOT NULL)',
    );
    database.execute(
      "INSERT INTO conversations VALUES('old','历史',1,1,0,NULL,0)",
    );
    database.execute('INSERT INTO turns VALUES(?,?,?,?)', [
      'old-turn',
      'old',
      0,
      '{"id":"old-turn","conversationId":"old","ordinal":0,"source":"text","userText":"问题","assistantText":"回答","status":"completed","createdAt":1,"updatedAt":1}',
    ]);
    database.execute('PRAGMA user_version=1');
    final reader = DriftConversationRepository(
      NativeDatabase.opened(database, closeUnderlyingOnClose: false),
      readExistingOnly: true,
    );
    await expectLater(
      reader.readHistoryPage(page: 1, perPage: 25),
      throwsA(isA<ConversationHistoryError>().having(
        (error) => error.code,
        'code',
        'HISTORY_MIGRATION_REQUIRED',
      )),
    );
    await reader.close();
    expect(database.select('PRAGMA user_version').single['user_version'], 1);
    final migrated = DriftConversationRepository(
      NativeDatabase.opened(database, closeUnderlyingOnClose: false),
    );
    final old = (await migrated.list()).single;
    expect(old.id, 'old');
    expect(old.scope, isNull);
    expect(old.scopeEpoch, 0);
    expect(old.isWholeDocumentLearning, isFalse);
    final turns = await migrated.turns('old');
    expect(turns.single.assistantText, '回答');
    expect(turns.single.scopeEpoch, 0);
    expect(turns.single.citations, isEmpty);
    expect(turns.single.segments, isEmpty);
    expect(turns.single.speechText, isNull);
    expect(database.userVersion, 5);
    await migrated.close();
    database.close();
  });

  test(
    'unsafe concurrent storage remains readable and rejects every write',
    () async {
      await repository.close();
      final database = sqlite.sqlite3.openInMemory();
      repository = DriftConversationRepository(
        NativeDatabase.opened(database, closeUnderlyingOnClose: false),
      );
      final record = await repository.create();
      await repository.claim(record.id, 'writer');
      await repository.saveTurn(
        question(record.id, status: GenerationStatus.completed),
        'writer',
        0,
      );
      await repository.close();
      repository = DriftConversationRepository(
        NativeDatabase.opened(database, closeUnderlyingOnClose: false),
        storageMode: 'unsafeIndexedDb',
        writable: false,
      );
      expect((await repository.list()).single.id, record.id);
      expect(
        (await repository.turns(record.id)).single.assistantText,
        '植物利用光能合成有机物',
      );
      expect(await repository.claim(record.id, 'reader'), false);
      await expectLater(
        repository.create(),
        throwsA(isA<ConversationConflict>()),
      );
      await expectLater(
        repository.delete(record.id),
        throwsA(isA<ConversationConflict>()),
      );
      await expectLater(
        repository.savePreferences(
          '{"version":1,"theme":"warm","textAutoSpeak":false}',
        ),
        throwsA(isA<ConversationConflict>()),
      );
      expect(
        (await repository.turns(record.id)).single.status,
        GenerationStatus.completed,
      );
      await repository.close();
      database.close();
      repository = DriftConversationRepository(NativeDatabase.memory());
    },
  );
}
