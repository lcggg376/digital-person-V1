import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:digital_companion_demo/conversations/coordinator.dart';
import 'package:digital_companion_demo/conversations/models.dart';
import 'package:digital_companion_demo/conversations/repository.dart';
import 'package:digital_companion_demo/demo_controller.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:record/record.dart';

import 'demo_controller_test.dart' as fixture;

class DelayedRecorder extends fixture.TestRecorder {
  final gate = Completer<void>();
  @override
  Future<Stream<Uint8List>> startStream(RecordConfig config) async {
    await gate.future;
    return super.startStream(config);
  }
}

class UnreleasedPlayer extends fixture.TestPlayer {
  bool failStop = true;
  @override
  Future<void> stop() async {
    if (failStop) throw StateError('device busy');
    await super.stop();
  }
}

class DeleteFailureRepository extends DriftConversationRepository {
  DeleteFailureRepository() : super(NativeDatabase.memory());
  bool failDelete = true;
  @override
  Future<void> delete(String id, {String? owner}) async {
    if (failDelete) throw StateError('storage blocked');
    await super.delete(id, owner: owner);
  }
}

class ReleaseFailureRepository extends DriftConversationRepository {
  ReleaseFailureRepository() : super(NativeDatabase.memory());
  bool failRelease = true;

  @override
  Future<void> release(String id, String owner) async {
    if (failRelease) throw StateError('storage blocked');
    await super.release(id, owner);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DriftConversationRepository repository;
  late ConversationCoordinator coordinator;
  setUp(
    () => repository = DriftConversationRepository(NativeDatabase.memory()),
  );
  tearDown(() async {
    coordinator.dispose();
    await repository.close();
  });

  test(
    'two histories and drafts remain isolated through switching and deletion',
    () async {
      final requests = <Map<String, dynamic>>[];
      coordinator = ConversationCoordinator(
        repository,
        createRuntime: (id, journal) => DemoController(
          conversationId: id,
          journal: journal,
          recorder: fixture.TestRecorder(),
          client: MockClient((request) async {
            requests.add(jsonDecode(request.body));
            return http.Response('{"assistant_text":"answer"}', 200);
          }),
        ),
      );
      await coordinator.initialize();
      final first = coordinator.current!.conversation;
      coordinator.drafts[first] = 'unfinished draft';
      await coordinator.current!.sendText('first topic');
      await coordinator.create();
      final second = coordinator.current!.conversation;
      expect(second, isNot(first));
      expect(coordinator.current!.messages, isEmpty);
      await coordinator.current!.sendText('second topic');
      await coordinator.open(first);
      expect(coordinator.drafts[first], 'unfinished draft');
      expect(coordinator.current!.messages.first['content'], 'first topic');
      await coordinator.current!.sendText('continue');
      expect(requests.last['history'], [
        {'role': 'user', 'content': 'first topic'},
        {'role': 'assistant', 'content': 'answer'},
      ]);
      final active = coordinator.current;
      await coordinator.delete(second);
      expect(coordinator.current, same(active));
      await coordinator.delete(first);
      expect(coordinator.current, isNull);
      expect(await repository.list(), isEmpty);
    },
  );

  test(
    'failed old cancellation is retryable with its original identity',
    () async {
      final answer = Completer<http.Response>();
      final cancelled = <Map<String, dynamic>>[];
      var allowCancel = false;
      coordinator = ConversationCoordinator(
        repository,
        createRuntime: (id, journal) => DemoController(
          conversationId: id,
          journal: journal,
          recorder: fixture.TestRecorder(),
          client: MockClient((request) async {
            if (request.url.path.endsWith('/cancel')) {
              final body = jsonDecode(request.body) as Map<String, dynamic>;
              cancelled.add(body);
              return allowCancel
                  ? http.Response(jsonEncode({...body, 'cancelled': true}), 200)
                  : http.Response('{"error":{"message":"offline"}}', 503);
            }
            return answer.future;
          }),
        ),
      );
      await coordinator.initialize();
      final oldId = coordinator.current!.conversation;
      final pending = coordinator.current!.sendText('old question');
      await fixture.flush();
      await coordinator.create();
      expect(coordinator.needsCleanup, true);
      expect(coordinator.current!.audioBlocked, true);
      expect(coordinator.current!.conversation, isNot(oldId));
      answer.complete(
        http.Response('{"assistant_text":"late old answer"}', 200),
      );
      await pending;
      expect(coordinator.current!.messages, isEmpty);
      expect(
        (await repository.turns(oldId)).single.status,
        GenerationStatus.cancelled,
      );
      allowCancel = true;
      await coordinator.retryCleanup();
      expect(coordinator.needsCleanup, false);
      expect(coordinator.current!.audioBlocked, false);
      expect(cancelled.map((body) => body['conversation_id']).toSet(), {oldId});
      expect(cancelled.map((body) => body['turn_id']).toSet(), hasLength(1));
    },
  );

  test(
    'retry after a foreign update reloads history and keeps the local question',
    () async {
      await repository.close();
      var now = 1000;
      repository = DriftConversationRepository(
        NativeDatabase.memory(),
        clock: () => now,
      );
      final requests = <Map<String, dynamic>>[];
      coordinator = ConversationCoordinator(
        repository,
        createRuntime: (_, journal) => DemoController(
          journal: journal,
          recorder: fixture.TestRecorder(),
          client: MockClient((request) async {
            requests.add(jsonDecode(request.body));
            return http.Response('{"assistant_text":"new answer"}', 200);
          }),
        ),
      );
      await coordinator.initialize();
      final id = coordinator.current!.conversation;
      now += DriftConversationRepository.leaseMilliseconds;
      expect(await repository.claim(id, 'other-page'), true);
      await repository.saveTurn(
        TurnRecord(
          id: 'other-turn',
          conversationId: id,
          ordinal: 0,
          source: TurnSource.text,
          userText: 'other-page question',
          assistantText: 'other-page answer',
          status: GenerationStatus.completed,
          createdAt: now,
          updatedAt: now,
        ),
        'other-page',
        0,
      );
      await coordinator.current!.sendText('unsaved local question');
      expect(requests, isEmpty);
      expect(coordinator.current!.writable, false);
      expect(coordinator.hasUnsaved(id), true);
      await repository.release(id, 'other-page');

      await coordinator.retryStorage();
      expect(coordinator.current!.writable, true);
      expect(
        coordinator.current!.messages.map((message) => message['content']),
        ['other-page question', 'other-page answer', 'unsaved local question'],
      );
      expect(coordinator.hasUnsaved(id), false);
      await coordinator.current!.sendText('follow-up question');
      expect(requests.single['history'], [
        {'role': 'user', 'content': 'other-page question'},
        {'role': 'assistant', 'content': 'other-page answer'},
      ]);
    },
  );

  test(
    'a conflicting answer remains readable but does not replace stored history',
    () async {
      await repository.close();
      var now = 1000;
      repository = DriftConversationRepository(
        NativeDatabase.memory(),
        clock: () => now,
      );
      final response = Completer<http.Response>();
      final submitted = Completer<void>();
      coordinator = ConversationCoordinator(
        repository,
        createRuntime: (_, journal) => DemoController(
          journal: journal,
          recorder: fixture.TestRecorder(),
          client: MockClient((_) {
            submitted.complete();
            return response.future;
          }),
        ),
      );
      await coordinator.initialize();
      final id = coordinator.current!.conversation;
      final request = coordinator.current!.sendText('submitted question');
      await submitted.future;
      now += DriftConversationRepository.leaseMilliseconds;
      expect(await repository.claim(id, 'other-page'), true);
      response.complete(http.Response('{"assistant_text":"old answer"}', 200));
      await request;
      await repository.release(id, 'other-page');

      await coordinator.retryStorage();
      expect(coordinator.current!.writable, true);
      expect(coordinator.hasUnsaved(id), true);
      expect(coordinator.current!.history, isEmpty);
      expect(
        coordinator.current!.messages.map((message) => message['content']),
        contains('本页未保存副本：old answer'),
      );
      final durable = (await repository.turns(id)).single;
      expect(durable.status, GenerationStatus.interrupted);
      expect(durable.assistantText, isNull);

      await coordinator.create();
      await coordinator.open(id);
      expect(coordinator.hasUnsaved(id), true);
      expect(coordinator.current!.history, isEmpty);
      expect(
        coordinator.current!.messages.map((message) => message['content']),
        contains('本页未保存副本：old answer'),
      );
    },
  );

  test('release failure detaches the closed runtime and allows retrying the switch', () async {
    await repository.close();
    final failing = ReleaseFailureRepository();
    repository = failing;
    coordinator = ConversationCoordinator(
      repository,
      createRuntime: (_, journal) =>
          DemoController(journal: journal, recorder: fixture.TestRecorder()),
    );
    await coordinator.initialize();
    final original = coordinator.current!;
    final target = await repository.create();

    await coordinator.open(target.id);
    expect(coordinator.error, contains('无法打开会话'));
    expect(coordinator.current, isNull);
    expect(original.writable, false);

    failing.failRelease = false;
    await coordinator.open(target.id);
    expect(coordinator.current!.conversation, target.id);
    expect(coordinator.current!.writable, true);
    expect(await repository.claim(original.conversation, 'other-page'), true);
  });

  test('temporary chat becomes durable without repeating generation', () async {
    var calls = 0;
    final temporary = DemoController(
      recorder: fixture.TestRecorder(),
      client: MockClient((_) async {
        calls++;
        return http.Response('{"assistant_text":"temporary answer"}', 200);
      }),
    );
    addTearDown(temporary.dispose);
    await temporary.sendText('temporary question');
    coordinator = ConversationCoordinator(
      repository,
      createRuntime: (id, journal) =>
          DemoController(journal: journal, recorder: fixture.TestRecorder()),
    );
    await coordinator.saveTemporary(temporary);
    await coordinator.saveTemporary(temporary);
    await coordinator.initialize();
    expect(coordinator.current!.conversation, temporary.conversation);
    expect(
      (await repository.turns(temporary.conversation)).single.assistantText,
      'temporary answer',
    );
    expect(calls, 1);
  });

  for (final stage in [
    'permission',
    'synthesis',
    'playback-start',
    'playing',
    'tail',
  ]) {
    test(
      'switch during $stage leaves old hardware and callbacks isolated',
      () async {
        final recorder = fixture.TestRecorder();
        final socket = fixture.TestSocket();
        final players = fixture.TestPlayers();
        final rendering = Completer<http.Response>();
        if (stage == 'permission') recorder.permissionGate = Completer<bool>();
        if (stage == 'playback-start') players.startGate = Completer<void>();
        var runtimeNumber = 0;
        coordinator = ConversationCoordinator(
          repository,
          createRuntime: (id, journal) {
            runtimeNumber++;
            if (runtimeNumber > 1)
              return DemoController(
                journal: journal,
                recorder: fixture.TestRecorder(),
              );
            return DemoController(
              journal: journal,
              recorder: recorder,
              connect: (_) => socket,
              createPlayer: players.create,
              client: MockClient((request) async {
                if (request.url.path.endsWith('/cancel'))
                  return http.Response(
                    jsonEncode({
                      ...jsonDecode(request.body),
                      'cancelled': true,
                    }),
                    200,
                  );
                if (request.url.path.endsWith('/render'))
                  return rendering.future;
                return http.Response('{"assistant_text":"kept"}', 200);
              }),
            );
          },
        );
        await coordinator.initialize();
        final old = coordinator.current!;
        Future<void>? operation;
        if (stage == 'permission') {
          operation = old.toggleVoice();
        } else if (stage == 'synthesis') {
          old.textAutoSpeak = true;
          operation = old.sendText('text');
        } else {
          await old.toggleVoice();
          socket.event(old, 'session.ready');
          await fixture.flush();
          fixture.answer(socket, old);
          await fixture.flush();
          if (stage == 'tail') {
            players.complete.add(null);
            await fixture.flush();
          }
        }
        await fixture.flush();
        final switching = coordinator.create();
        await fixture.flush();
        recorder.permissionGate?.complete(true);
        if (stage == 'playback-start') players.startGate!.complete();
        await switching;
        if (stage == 'synthesis') rendering.complete(http.Response('{}', 200));
        await operation;
        await fixture.flush();
        expect(coordinator.current!.conversation, isNot(old.conversation));
        expect(coordinator.current!.voiceOn, false);
        expect(coordinator.current!.playing, false);
        expect(coordinator.current!.subtitle, isEmpty);
        expect(coordinator.current!.mouth, 0);
        expect(coordinator.needsCleanup, false);
        expect(old.voiceOn, false);
        expect(players.current.active, false);
        if (stage == 'permission') expect(recorder.starts, 0);
      },
    );
  }

  test(
    'pending microphone startup is released before new runtime may use audio',
    () async {
      final recorder = DelayedRecorder();
      final socket = fixture.TestSocket();
      var created = 0;
      coordinator = ConversationCoordinator(
        repository,
        createRuntime: (id, journal) => DemoController(
          journal: journal,
          recorder: ++created == 1 ? recorder : fixture.TestRecorder(),
          connect: (_) => socket,
        ),
      );
      await coordinator.initialize();
      final old = coordinator.current!;
      await old.toggleVoice();
      socket.event(old, 'session.ready');
      await fixture.flush();
      socket.event(old, 'capture.resume');
      await fixture.flush();
      final switching = coordinator.create();
      await fixture.flush();
      expect(created, 1);
      recorder.gate.complete();
      await switching;
      expect(old.voiceOn, false);
      expect(coordinator.current!.voiceOn, false);
      expect(coordinator.needsCleanup, false);
    },
  );

  test(
    'failed hardware cleanup blocks audio until explicit successful retry',
    () async {
      final player = UnreleasedPlayer();
      final socket = fixture.TestSocket();
      var created = 0;
      coordinator = ConversationCoordinator(
        repository,
        createRuntime: (id, journal) => DemoController(
          journal: journal,
          recorder: fixture.TestRecorder(),
          connect: (_) => socket,
          createPlayer: ++created == 1 ? () => player : fixture.TestPlayer.new,
        ),
      );
      await coordinator.initialize();
      final old = coordinator.current!;
      await old.toggleVoice();
      socket.event(old, 'session.ready');
      await fixture.flush();
      fixture.answer(socket, old);
      await fixture.flush();
      expect(old.playing, true);
      await coordinator.create();
      expect(coordinator.needsCleanup, true);
      expect(coordinator.current!.audioBlocked, true);
      player.failStop = false;
      await coordinator.retryCleanup();
      expect(coordinator.needsCleanup, false);
      expect(coordinator.current!.audioBlocked, false);
      expect(player.active, false);
    },
  );

  test(
    'failed deletion preserves history and explicit retry removes it',
    () async {
      await repository.close();
      final failing = DeleteFailureRepository();
      repository = failing;
      coordinator = ConversationCoordinator(
        repository,
        createRuntime: (id, journal) =>
            DemoController(journal: journal, recorder: fixture.TestRecorder()),
      );
      await coordinator.initialize();
      final id = coordinator.current!.conversation;
      await coordinator.delete(id);
      expect(coordinator.error, contains('删除未成功'));
      expect((await repository.list()).single.id, id);
      failing.failDelete = false;
      await coordinator.delete(id);
      expect(await repository.list(), isEmpty);
      expect(coordinator.error, isEmpty);
    },
  );
}
