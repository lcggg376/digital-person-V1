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
