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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('scoped answer and citations survive failed automatic speech', () async {
    final repository = DriftConversationRepository(NativeDatabase.memory());
    addTearDown(repository.close);
    final conversation = await repository.create();
    await repository.claim(conversation.id, 'owner');
    final journal = ConversationJournal(
      repository: repository,
      conversationId: conversation.id,
      owner: 'owner',
      revision: 0,
      restored: [],
    );
    await journal.changeScope({
      'documents': [
        {'document_id': 'd', 'parse_version': 'v'},
      ],
    });
    final speech = <String>[];
    final controller = DemoController(
      journal: journal,
      recorder: fixture.TestRecorder(),
      client: MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        if (request.url.path.endsWith('/knowledge/scopes/validate')) {
          return http.Response('{"valid":true}', 200);
        }
        if (request.url.path.endsWith('/speech/render')) {
          speech.add(body['text'] as String);
          return http.Response('{"error":{"message":"TTS unavailable"}}', 503);
        }
        if (request.url.path.endsWith('/speech/cancel')) {
          return http.Response(jsonEncode({...body, 'cancelled': true}), 200);
        }
        return http.Response(
          jsonEncode({
            'assistant_text': '结论（《讲义.md》第 1 段）',
            'speech_text': '结论',
            'citations': [
              {'document_id': 'd', 'block_id': 'b'},
            ],
            'segments': [
              {
                'kind': 'grounded',
                'text': '结论',
                'citations': [0],
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    )..textAutoSpeak = true;
    addTearDown(controller.dispose);
    await controller.sendText('问题');
    final saved = (await repository.turns(conversation.id)).single;
    expect(saved.status, GenerationStatus.completed, reason: controller.error);
    expect(saved.assistantText, contains('讲义.md'));
    expect(saved.citations.single['block_id'], 'b');
    expect(saved.segments.single['text'], '结论');
    expect(saved.speechText, '结论');
    expect(speech, ['结论']);
    expect(controller.error, contains('TTS unavailable'));
  });

  test(
    'invalid or unavailable scope keeps draft and does not send or record',
    () async {
      final repository = DriftConversationRepository(NativeDatabase.memory());
      addTearDown(repository.close);
      final conversation = await repository.create();
      await repository.claim(conversation.id, 'owner');
      final journal = ConversationJournal(
        repository: repository,
        conversationId: conversation.id,
        owner: 'owner',
        revision: 0,
        restored: [],
      );
      await journal.changeScope({
        'documents': [
          {'document_id': 'd', 'parse_version': 'v'},
        ],
      });
      var status = 409;
      var chatCalls = 0;
      var accepted = false;
      final recorder = fixture.TestRecorder();
      final controller = DemoController(
        journal: journal,
        recorder: recorder,
        client: MockClient((request) async {
          if (request.url.path.endsWith('/knowledge/scopes/validate')) {
            return status == 200
                ? http.Response('{"valid":true}', 200)
                : http.Response(
                    '{"error":{"message":"scope unavailable"}}',
                    status,
                  );
          }
          chatCalls++;
          return http.Response(
            '{"assistant_text":"ok","speech_text":"ok","citations":[],"segments":[]}',
            200,
          );
        }),
      );
      addTearDown(controller.dispose);
      for (final failure in [409, 503]) {
        status = failure;
        await controller.sendText('保留草稿', onAccepted: () => accepted = true);
        await controller.toggleVoice();
        expect(accepted, isFalse);
        expect(journal.records, isEmpty);
        expect(recorder.starts, 0);
        expect(chatCalls, 0);
        expect(controller.error, contains('资料范围不可用'));
      }
      status = 200;
      await controller.sendText('保留草稿', onAccepted: () => accepted = true);
      expect(accepted, isTrue);
      expect(chatCalls, 1);
      expect(journal.records.single.status, GenerationStatus.completed);
    },
  );

  test('old long answer remains stored and is read in consecutive bounded segments', () async {
    final players = fixture.TestPlayers();
    final spoken = <String>[];
    final controller = DemoController(
      recorder: fixture.TestRecorder(),
      createPlayer: players.create,
      client: MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        if (request.url.path.endsWith('speech/render'))
          spoken.add(body['text'] as String);
        return fixture.speechResponse(request);
      }),
    );
    addTearDown(controller.dispose);
    final original = '长' * 8001;
    await controller.readAnswer(original);
    expect(spoken.map((part) => part.length), [3800]);
    players.complete.add(null);
    await fixture.flush();
    expect(spoken.map((part) => part.length), [3800, 3800]);
    players.complete.add(null);
    await fixture.flush();
    expect(spoken.map((part) => part.length), [3800, 3800, 401]);
    expect(spoken.join(), original);
    await controller.stop();
  });

  test(
    'short sentences stay below the speech limit and stop clears the queue',
    () async {
      final players = fixture.TestPlayers();
      final spoken = <String>[];
      final controller = DemoController(
        recorder: fixture.TestRecorder(),
        createPlayer: players.create,
        client: MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          if (request.url.path.endsWith('speech/render'))
            spoken.add(body['text'] as String);
          return fixture.speechResponse(request);
        }),
      );
      addTearDown(controller.dispose);
      await controller.readAnswer('句。' * 150);
      expect('。'.allMatches(spoken.single).length, 50);
      players.complete.add(null);
      await fixture.flush();
      expect(spoken.length, 2);
      expect('。'.allMatches(spoken.last).length, 50);
      await controller.stop();
      await fixture.flush();
      expect(spoken.length, 2);
    },
  );

  test(
    'cancelling during scope check preserves draft and never sends',
    () async {
      final repository = DriftConversationRepository(NativeDatabase.memory());
      addTearDown(repository.close);
      final conversation = await repository.create();
      await repository.claim(conversation.id, 'owner');
      final journal = ConversationJournal(
        repository: repository,
        conversationId: conversation.id,
        owner: 'owner',
        revision: 0,
        restored: [],
      );
      await journal.changeScope({
        'documents': [
          {'document_id': 'd', 'parse_version': 'v'},
        ],
      });
      final gate = Completer<http.Response>();
      var accepted = false;
      var otherCalls = 0;
      final controller = DemoController(
        journal: journal,
        recorder: fixture.TestRecorder(),
        client: MockClient((request) async {
          if (request.url.path.endsWith('/knowledge/scopes/validate'))
            return gate.future;
          otherCalls++;
          return http.Response('{}', 200);
        }),
      );
      addTearDown(controller.dispose);
      final notifications = <String>[];
      controller.addListener(() {
        notifications.add('${controller.busy}:${controller.status}');
      });
      final pending = controller.sendText(
        '草稿',
        onAccepted: () => accepted = true,
      );
      await fixture.flush();
      expect(notifications, contains('true:正在确认资料范围'));
      expect(controller.busy, isTrue);
      await controller.stop();
      expect(controller.busy, isFalse);
      gate.complete(http.Response('{"valid":true}', 200));
      await pending;
      expect(accepted, isFalse);
      expect(otherCalls, 0);
      expect(journal.records, isEmpty);
    },
  );
}
