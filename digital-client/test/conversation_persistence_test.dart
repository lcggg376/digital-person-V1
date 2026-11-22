import 'dart:async';
import 'dart:convert';

import 'package:digital_companion_demo/conversations/journal.dart';
import 'package:digital_companion_demo/conversations/models.dart';
import 'package:digital_companion_demo/conversations/repository.dart';
import 'package:digital_companion_demo/demo_controller.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'demo_controller_test.dart' as fixture;

class DelayedRepository extends DriftConversationRepository {
  DelayedRepository() : super(NativeDatabase.memory());
  Completer<void>? gate;
  bool failWrites = false;
  @override
  Future<int> saveTurn(TurnRecord turn, String owner, int revision) async {
    await gate?.future;
    if (failWrites) throw StateError('quota exceeded');
    return super.saveTurn(turn, owner, revision);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DriftConversationRepository repository;
  late ConversationJournal journal;
  setUp(() async {
    repository = DelayedRepository();
    final conversation = await repository.create();
    await repository.claim(conversation.id, 'owner');
    journal = ConversationJournal(
      repository: repository,
      conversationId: conversation.id,
      owner: 'owner',
      revision: 0,
      restored: [],
    );
  });
  tearDown(() => repository.close());

  test('legacy oversized answer is bounded only in outgoing history', () async {
    final longAnswer = '😀' * 4100;
    await journal.begin('old-long', '旧问题', TurnSource.text);
    await journal.finish(
      'old-long',
      GenerationStatus.completed,
      answer: longAnswer,
    );
    final saved = await repository.turns(journal.conversationId);
    final history = validContext(saved, journal.conversationId);
    expect(history.last['content']!.runes.length, 4000);
    expect(history.last['content'], endsWith('…'));
    expect(saved.single.assistantText, longAnswer);
  });

  test(
    'scope epochs and citations survive storage and isolate context',
    () async {
      await journal.begin('first', '旧问题', TurnSource.text);
      await journal.finish('first', GenerationStatus.completed, answer: '旧答案');
      final scope = {
        'documents': [
          {'document_id': 'd', 'parse_version': 'v'},
        ],
      };
      await journal.changeScope(scope);
      await journal.setLearningTopic('算法');
      await journal.begin('second', '新问题', TurnSource.text);
      await journal.finish(
        'second',
        GenerationStatus.completed,
        answer: '新答案',
        citations: [
          {'document_id': 'd', 'block_id': 'b', 'label': '第 2 段'},
        ],
        segments: [
          {
            'text': '新答案',
            'citations': [0],
            'kind': 'grounded',
          },
        ],
        speechText: '新答案',
      );
      final stored = await repository.turns(journal.conversationId);
      expect(stored.last.citations.single['block_id'], 'b');
      expect(stored.last.segments.single['citations'], [0]);
      expect(stored.last.speechText, '新答案');
      expect(stored.first.segments, isEmpty);
      expect(stored.first.speechText, isNull);
      expect(
        validContext(
          stored,
          journal.conversationId,
          scopeEpoch: journal.scopeEpoch,
        ),
        [
          {'role': 'user', 'content': '新问题'},
          {'role': 'assistant', 'content': '新答案'},
        ],
      );
      await journal.changeScope(null);
      await journal.changeScope(scope);
      expect(
        validContext(
          stored,
          journal.conversationId,
          scopeEpoch: journal.scopeEpoch,
        ),
        isEmpty,
      );
      expect((await repository.list()).single.learningTopic, '算法');
    },
  );

  test(
    'deleted conversation cannot send another request or resurrect history',
    () async {
      var calls = 0;
      final controller = DemoController(
        journal: journal,
        recorder: fixture.TestRecorder(),
        client: MockClient((_) async {
          calls++;
          return http.Response('{"assistant_text":"unexpected"}', 200);
        }),
      );
      addTearDown(controller.dispose);
      await repository.delete(journal.conversationId, owner: journal.owner);
      await controller.sendText('stale page question');
      expect(calls, 0);
      expect(controller.writable, false);
      expect(controller.error, contains('尚未保存'));
      expect(await repository.list(), isEmpty);
    },
  );

  test(
    'text answer is durable before TTS fails; restoring makes no requests',
    () async {
      var calls = 0;
      final controller = DemoController(
        conversationId: journal.conversationId,
        journal: journal,
        recorder: fixture.TestRecorder(),
        client: MockClient((request) async {
          if (request.url.path.endsWith('speech/cancel'))
            return http.Response(
              jsonEncode({...jsonDecode(request.body), 'cancelled': true}),
              200,
            );
          calls++;
          if (request.url.path.endsWith('speech/render'))
            return http.Response(
              '{"error":{"message":"TTS unavailable"}}',
              503,
            );
          expect(
            (await repository.turns(journal.conversationId)).single.status,
            GenerationStatus.pending,
          );
          return http.Response('{"assistant_text":"saved answer"}', 200);
        }),
      )..textAutoSpeak = true;
      addTearDown(controller.dispose);
      await controller.sendText('question');
      expect(
        (await repository.turns(journal.conversationId)).single.status,
        GenerationStatus.completed,
      );
      expect(calls, 2);
      final restored = DemoController(
        conversationId: journal.conversationId,
        journal: journal,
        recorder: fixture.TestRecorder(),
      );
      addTearDown(restored.dispose);
      expect(restored.messages.last['content'], 'saved answer');
      expect(restored.voiceOn, false);
      expect(restored.playing, false);
      expect(calls, 2);
    },
  );

  test(
    'cancelled late answer cannot complete history or enter context',
    () async {
      final response = Completer<http.Response>();
      final controller = DemoController(
        conversationId: journal.conversationId,
        journal: journal,
        recorder: fixture.TestRecorder(),
        client: MockClient((request) async {
          final body = jsonDecode(request.body);
          if (request.url.path.endsWith('/cancel'))
            return http.Response(jsonEncode({...body, 'cancelled': true}), 200);
          return response.future;
        }),
      );
      addTearDown(controller.dispose);
      final sending = controller.sendText('cancel me');
      await fixture.flush();
      await controller.stop();
      response.complete(http.Response('{"assistant_text":"late"}', 200));
      await sending;
      await journal.retry();
      expect(
        (await repository.turns(journal.conversationId)).single.status,
        GenerationStatus.cancelled,
      );
      expect(controller.history, isEmpty);
    },
  );

  test(
    'scope switching isolates late answers and same-scope history',
    () async {
      final scopeA = {
        'documents': [
          {'document_id': 'a', 'parse_version': 'v'},
        ],
      };
      final scopeB = {
        'documents': [
          {'document_id': 'b', 'parse_version': 'v'},
        ],
      };
      final requests = <Map<String, dynamic>>[];
      final delayed = Completer<http.Response>();
      var firstRequest = true;
      final controller = DemoController(
        journal: journal,
        recorder: fixture.TestRecorder(),
        client: MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          if (request.url.path.endsWith('/knowledge/scopes/validate')) {
            return http.Response('{"valid":true}', 200);
          }
          if (request.url.path.endsWith('/cancel')) {
            return http.Response(jsonEncode({...body, 'cancelled': true}), 200);
          }
          requests.add(body);
          if (firstRequest) {
            firstRequest = false;
            return delayed.future;
          }
          return http.Response(
            jsonEncode({
              'assistant_text': '答案',
              'speech_text': '答案',
              'citations': [],
              'segments': [],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      addTearDown(controller.dispose);

      await journal.changeScope(scopeA);
      final first = controller.sendText('甲问题');
      await fixture.flush();
      await controller.closeVoice();
      await controller.stop();
      await journal.waitForSave();
      await journal.changeScope(scopeB);
      delayed.complete(
        http.Response(
          jsonEncode({
            'assistant_text': '迟到甲答案',
            'speech_text': '迟到甲答案',
            'citations': [],
            'segments': [],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      );
      await first;
      await controller.sendText('乙问题');
      expect(requests.last['scope'], scopeB);
      expect(requests.last['history'], isEmpty);
      final epoch = journal.scopeEpoch;
      await journal.setLearningTopic('算法');
      expect(journal.scopeEpoch, epoch);
      expect(journal.scope, scopeB);
      await controller.sendText('乙追问');
      expect(requests.last['history'], [
        {'role': 'user', 'content': '乙问题'},
        {'role': 'assistant', 'content': '答案'},
      ]);
      await controller.stop();
      await journal.waitForSave();
      await journal.changeScope(scopeA);
      await controller.sendText('甲新问题');
      expect(requests.last['history'], isEmpty);
      expect(requests.last['scope'], scopeA);
      expect(journal.records.first.status, GenerationStatus.cancelled);
      expect(controller.messages.any((m) => m['content'] == '迟到甲答案'), isFalse);
    },
  );

  test('delayed ASR save never overwrites completed answer and empty ASR adds nothing', () async {
    final socket = fixture.TestSocket();
    final controller = DemoController(
      journal: journal,
      recorder: fixture.TestRecorder(),
      connect: (_) => socket,
    );
    addTearDown(controller.dispose);
    await controller.toggleVoice();
    socket.event(controller, 'session.ready');
    await fixture.flush();
    socket.event(controller, 'asr.final', {'text': '   '});
    await fixture.flush();
    expect(controller.messages, isEmpty);
    final delayed = repository as DelayedRepository;
    delayed.gate = Completer<void>();
    socket.event(controller, 'asr.final', {'text': '有效问题'});
    socket.event(controller, 'llm.done', {'text': '完整答案'});
    await fixture.flush();
    expect(controller.messages.last['content'], '完整答案');
    expect(journal.records.single.status, GenerationStatus.completed);
    delayed.gate!.complete();
    await journal.retry();
    expect(
      (await repository.turns(journal.conversationId)).single.status,
      GenerationStatus.completed,
    );
    await controller.stop();
    expect(
      (await repository.turns(journal.conversationId)).single.assistantText,
      '完整答案',
    );
  });

  test('storage retry preserves unsaved completed answer without another model call', () async {
    (repository as DelayedRepository).failWrites = true;
    var modelRequests = 0;
    final controller = DemoController(
      journal: journal,
      recorder: fixture.TestRecorder(),
      client: MockClient((_) async {
        modelRequests++;
        return http.Response('{"assistant_text":"keep me"}', 200);
      }),
    );
    addTearDown(controller.dispose);
    await controller.sendText('question');
    expect(journal.error, contains('尚未保存'));
    expect(journal.records.single.assistantText, 'keep me');
    (repository as DelayedRepository).failWrites = false;
    await journal.retry();
    expect(journal.hasUnsaved, false);
    expect(
      (await repository.turns(journal.conversationId)).single.assistantText,
      'keep me',
    );
    expect(modelRequests, 1);
  });

  test(
    'background interruption persists interrupted and never resubmits',
    () async {
      final response = Completer<http.Response>();
      final controller = DemoController(
        journal: journal,
        recorder: fixture.TestRecorder(),
        client: MockClient((request) async {
          if (request.url.path.endsWith('/cancel'))
            return http.Response(
              jsonEncode({...jsonDecode(request.body), 'cancelled': true}),
              200,
            );
          return response.future;
        }),
      );
      addTearDown(controller.dispose);
      final pending = controller.sendText('interrupted');
      await fixture.flush();
      await controller.interrupt();
      response.complete(http.Response('{"assistant_text":"late"}', 200));
      await pending;
      await journal.retry();
      expect(
        (await repository.turns(journal.conversationId)).single.status,
        GenerationStatus.interrupted,
      );
      expect(controller.history, isEmpty);
    },
  );
}
