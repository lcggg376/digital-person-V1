import 'dart:convert';

import 'package:digital_companion_demo/companion_preferences.dart';
import 'package:digital_companion_demo/conversations/coordinator.dart';
import 'package:digital_companion_demo/conversations/models.dart';
import 'package:digital_companion_demo/conversations/repository.dart';
import 'package:digital_companion_demo/demo_controller.dart';
import 'package:digital_companion_demo/main.dart';
import 'package:digital_companion_demo/library/controller.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import 'demo_controller_test.dart' as fixture;

class _RecoveringRepository extends DriftConversationRepository {
  _RecoveringRepository() : super(NativeDatabase.memory());

  bool unavailable = true;

  @override
  Future<List<ConversationRecord>> list() async {
    if (unavailable) throw StateError('暂时无法读取历史');
    return super.list();
  }
}

class _ScopeSaveRepository extends DriftConversationRepository {
  _ScopeSaveRepository() : super(NativeDatabase.memory());

  bool failNextScope = false;

  @override
  Future<int> updateContext(
    String id,
    String owner,
    int revision, {
    required Map<String, dynamic>? scope,
    required String? learningTopic,
    required int scopeEpoch,
  }) async {
    if (failNextScope) {
      failNextScope = false;
      throw StateError('无法保存资料范围');
    }
    return super.updateContext(
      id,
      owner,
      revision,
      scope: scope,
      learningTopic: learningTopic,
      scopeEpoch: scopeEpoch,
    );
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.llfbandit.record/messages'),
      (_) async => null,
    );
  });

  test('scoped chat persists terminal status and reuses only signed current-scope history', () async {
    final repository = DriftConversationRepository(NativeDatabase.memory());
    final requests = <Map<String, dynamic>>[];
    final client = MockClient((request) async {
      Object result = {'valid': true};
      if (request.url.path.endsWith('/chat/respond')) {
        requests.add(
          Map<String, dynamic>.from(jsonDecode(request.body) as Map),
        );
        result = {
          'assistant_text': '材料支持第一步，第二步需要核实。',
          'speech_text': '材料支持第一步，第二步需要核实。',
          'citations': [],
          'answer_status': 'partial',
          'history_proof': 'proof-${requests.length}',
        };
      }
      return http.Response(
        jsonEncode(result),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final manager = ConversationCoordinator(
      repository,
      createRuntime: (id, journal) => DemoController(
        conversationId: id,
        journal: journal,
        client: client,
        recorder: fixture.TestRecorder(),
      ),
    );
    addTearDown(() async {
      manager.dispose();
      await repository.close();
    });
    await manager.initialize();
    final demo = manager.current!;
    await demo.journal!.changeScope({
      'documents': [
        {'document_id': 'material', 'parse_version': 'version-a'},
      ],
    });
    await demo.sendText('为什么要先核对？');
    await demo.sendText('第二步需要什么？');
    expect(requests.first['retrieval_mode_explicit'], false);
    expect(requests[1]['harness_history'], [
      {
        'question': '为什么要先核对？',
        'answer': '材料支持第一步，第二步需要核实。',
        'proof': 'proof-1',
      },
    ]);
    expect(demo.messages.last['answer_status'], 'partial');
    final saved = await repository.turns(demo.conversation);
    expect(saved.first.answerStatus, AnswerStatus.partial);
    expect(saved.first.historyProof, 'proof-1');
    await demo.journal!.changeScope({
      'documents': [
        {'document_id': 'material', 'parse_version': 'version-b'},
      ],
    });
    demo.retrievalMode = 'keyword';
    await demo.sendText('新版本怎么看？');
    expect(requests.last['retrieval_mode'], 'keyword');
    expect(requests.last['retrieval_mode_explicit'], true);
    expect(requests.last.containsKey('harness_history'), false);
  });

  testWidgets('confirmed material switches range and answers only once', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(1024, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repository = _ScopeSaveRepository();
    final replyRequests = <Map<String, dynamic>>[];
    var firstIntent = true;
    const oldMaterial = {
      'documents': [
        {'document_id': 'previous', 'parse_version': 'previous-version'},
      ],
    };
    const selectedMaterial = {
      'documents': [
        {'document_id': 'product', 'parse_version': 'product-version'},
      ],
    };
    const question = '仅按产品设计总结回答';
    final client = MockClient((request) async {
      final Object body;
      switch (request.url.path) {
        case '/api/v1/chat/intent':
          final requestBody = jsonDecode(request.body);
          expect(requestBody['scope'], oldMaterial);
          expect(requestBody['user_text'], question);
          if (firstIntent) {
            firstIntent = false;
            body = {
              'route': 'chat',
              'action': 'chat.ask_material',
              'decision': 'ask',
              'reason_code': 'intent_timeout',
              'message': '暂时无法判断，请重试。',
            };
            break;
          }
          body = {
            'route': 'chat',
            'action': 'chat.ask_material',
            'decision': 'show_candidates',
            'constraints': {'source_mode': 'material_only'},
            'options': [
              {'id': 'product', 'label': '产品设计总结', 'scope': selectedMaterial},
            ],
          };
        case '/api/v1/chat/respond':
          replyRequests.add(
            Map<String, dynamic>.from(jsonDecode(request.body) as Map),
          );
          body = {
            'assistant_text': '总结中有两项依据。',
            'speech_text': '总结中有两项依据。',
            'citations': [],
          };
        case '/api/v1/knowledge/scopes/validate':
          expect(jsonDecode(request.body), selectedMaterial);
          body = {'valid': true};
        default:
          body = {'items': []};
      }
      return http.Response(
        jsonEncode(body),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final manager = ConversationCoordinator(
      repository,
      createRuntime: (id, journal) => DemoController(
        conversationId: id,
        journal: journal,
        client: client,
        recorder: fixture.TestRecorder(),
      ),
    );
    final library = LibraryController(api: 'http://local', client: client);
    addTearDown(() async {
      manager.dispose();
      library.dispose();
      await repository.close();
    });

    Future<void> settle() async {
      for (var attempt = 0; attempt < 5; attempt++) {
        await tester.runAsync(fixture.flush);
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    await tester.runAsync(() async {
      await manager.initialize();
      await manager.current!.journal!.changeScope(oldMaterial);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: DemoPage(coordinator: manager, library: library),
      ),
    );
    await settle();
    await tester.tap(find.text('也可以打字和小七聊…'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), question);
    await tester.pump();
    await tester.tap(find.text('发送'));
    await settle();
    expect(replyRequests, isEmpty);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller?.text,
      question,
    );
    await tester.tap(find.text('发送'));
    await settle();
    final choose = find.widgetWithText(OutlinedButton, '产品设计总结');
    repository.failNextScope = true;
    await tester.tap(choose);
    await settle();
    expect(manager.current!.journal!.scope, oldMaterial);
    expect(replyRequests, isEmpty);
    await tester.tap(choose);
    await tester.tap(choose);
    await settle();
    expect(manager.current!.journal!.scope, selectedMaterial);
    expect(replyRequests.single['user_text'], question);
    expect(replyRequests.single['scope'], selectedMaterial);
    expect(replyRequests.single['source_mode'], 'material_only');
    expect(find.byKey(const ValueKey('intent-prompt')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final legacy in [false, true]) {
    testWidgets(
      'task after changing scope never uses the old target (legacy=$legacy)',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.physicalSize = const Size(1024, 760);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        const scopeA = {
          'documents': [
            {'document_id': 'a', 'parse_version': 'version-a'},
          ],
        };
        const scopeB = {
          'documents': [
            {'document_id': 'b', 'parse_version': 'version-b'},
          ],
        };
        const first = '按新手册做对照表';
        const second = '重建这份资料的索引';
        const requestText = '先$first，再$second';
        final calls = <String>[];
        final repository = DriftConversationRepository(NativeDatabase.memory());
        final client = MockClient((request) async {
          final Object body;
          switch (request.url.path) {
            case '/api/v1/chat/intent':
              final sent = jsonDecode(request.body) as Map;
              if (sent['user_text'] == requestText) {
                calls.add('select');
                expect(sent['scope'], scopeA);
                body = {
                  'action': 'task.deliver',
                  'decision': 'show_candidates',
                  'reply_text': first,
                  'options': [
                    {'id': 'b', 'label': '新手册', 'scope': scopeB},
                  ],
                  'next': {
                    'action': 'task.prepare',
                    'decision': legacy ? 'preview' : 'ask',
                    'constraints': {'task_kind': 'rebuild'},
                    if (legacy)
                      'options': [
                        {
                          'id': 'a',
                          'label': '旧手册',
                          'href': '/admin/documents/a/show',
                        },
                      ]
                    else ...{
                      'reason_code': 'after_scope_selection',
                      'reply_text': second,
                    },
                  },
                };
              } else {
                calls.add('preview');
                expect(sent['user_text'], second);
                expect(sent['scope'], scopeB);
                body = {
                  'action': 'task.prepare',
                  'decision': 'preview',
                  'constraints': {'task_kind': 'rebuild'},
                  'options': [
                    {
                      'id': 'b',
                      'label': '新手册的索引',
                      'href': '/admin/documents/b/show',
                    },
                  ],
                };
              }
            case '/api/v1/chat/respond':
              calls.add('answer');
              final sent = jsonDecode(request.body) as Map;
              expect(sent['user_text'], first);
              expect(sent['scope'], scopeB);
              body = {
                'assistant_text': '新手册对照表',
                'speech_text': '新手册对照表',
                'citations': [],
              };
            case '/api/v1/knowledge/scopes/validate':
              body = {'valid': true};
            default:
              body = {'items': []};
          }
          return http.Response(
            jsonEncode(body),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        });
        final manager = ConversationCoordinator(
          repository,
          createRuntime: (id, journal) => DemoController(
            conversationId: id,
            journal: journal,
            client: client,
            recorder: fixture.TestRecorder(),
          ),
        );
        final library = LibraryController(api: 'http://local', client: client);
        addTearDown(() async {
          manager.dispose();
          library.dispose();
          await repository.close();
        });
        await tester.runAsync(() async {
          await manager.initialize();
          await manager.current!.journal!.changeScope(scopeA);
        });
        Future<void> settle() async {
          for (var attempt = 0; attempt < 5; attempt++) {
            await tester.runAsync(fixture.flush);
            await tester.pump(const Duration(milliseconds: 200));
          }
        }

        await tester.pumpWidget(
          MaterialApp(
            home: DemoPage(coordinator: manager, library: library),
          ),
        );
        await settle();
        await tester.tap(find.text('也可以打字和小七聊…'));
        await tester.pump();
        await tester.enterText(find.byType(TextField), requestText);
        await tester.pump();
        await tester.tap(find.text('发送'));
        await settle();
        await tester.tap(find.widgetWithText(OutlinedButton, '新手册'));
        await settle();
        expect(find.widgetWithText(OutlinedButton, '旧手册'), findsNothing);
        expect(calls, ['select', 'answer', if (!legacy) 'preview']);
        expect(
          find.widgetWithText(OutlinedButton, '新手册的索引'),
          legacy ? findsNothing : findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('unmatched task target can be edited and resubmitted', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(1024, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const original = '重建《旧名字》的索引';
    const corrected = '重建《新手册》的索引';
    final submitted = <String>[];
    final client = MockClient((request) async {
      final Object body;
      if (request.url.path == '/api/v1/chat/intent') {
        final text = (jsonDecode(request.body) as Map)['user_text'] as String;
        submitted.add(text);
        body = {
          'action': 'task.prepare',
          'decision': 'preview',
          'constraints': {'task_kind': 'rebuild'},
          'options': [
            if (text == corrected)
              {
                'id': 'new',
                'label': '新手册',
                'href': '/admin/documents/new/show',
              },
          ],
        };
      } else {
        body = {'items': []};
      }
      return http.Response(
        jsonEncode(body),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final demo = DemoController(
      client: client,
      recorder: fixture.TestRecorder(),
    );
    final library = LibraryController(api: 'http://local', client: client);
    addTearDown(demo.dispose);
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: DemoPage(controller: demo, library: library),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('也可以打字和小七聊…'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), original);
    await tester.pump();
    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('补充任务目标'));
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller?.text,
      original,
    );
    expect(find.byKey(const ValueKey('intent-prompt')), findsNothing);
    expect(submitted, [original]);
    await tester.enterText(find.byType(TextField), corrected);
    await tester.pump();
    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();
    expect(submitted, [original, corrected]);
    expect(find.widgetWithText(OutlinedButton, '新手册'), findsOneWidget);
  });

  testWidgets('原聊天与资料已删除后资料库仍能回看失效来源', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final repository = DriftConversationRepository(NativeDatabase.memory());
    final manager = ConversationCoordinator(
      repository,
      createRuntime: (id, journal) => DemoController(
        conversationId: id,
        journal: journal,
        recorder: fixture.TestRecorder(),
      ),
    );
    final preferences = CompanionPreferences(
      storage: PreferenceStorage(read: () => null, write: (_) {}),
    );
    final source = {
      'document_id': 'deleted-document',
      'block_id': 'deleted-block',
      'locator': {'kind': 'markdown', 'paragraph': 1},
    };
    final preserved = {
      'id': 'record',
      'document_id': 'deleted-document',
      'document_name': '已删除资料',
      'status': 'finished',
      'revision': 3,
      'source_available': false,
      'state': {
        'title': '保留的学习记录',
        'phase': 'ended',
        'started': true,
        'current_stage_id': 'stage',
        'stages': [
          {
            'id': 'stage',
            'title': '学习阶段',
            'goal': '练习',
            'started': true,
            'readings': [],
            'points': [],
            'assessment': {
              'position': 1,
              'questions': [
                {'id': 'q1', 'text': '保存的考题', 'source': source},
              ],
              'results': {
                'q1': {
                  'status': 'answered',
                  'answer': '保存的回答',
                  'rating': '答对',
                  'feedback': '反馈',
                  'source': source,
                },
              },
            },
          },
        ],
        'summary': {
          'assistant_text': '保存的总结',
          'citations': [source],
        },
      },
    };
    final requests = <String>[];
    final client = MockClient((request) async {
      final path = request.url.path;
      requests.add(path);
      Object value;
      if (path.endsWith('/learning/records')) {
        value = {
          'items': [preserved],
          'total': 1,
        };
      } else if (path.endsWith('/learning/records/record')) {
        value = preserved;
      } else if (path.endsWith('/knowledge/documents') ||
          path.endsWith('/knowledge/deletions')) {
        value = {'items': [], 'total': 0};
      } else {
        value = {};
      }
      return http.Response(
        jsonEncode(value),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final library = LibraryController(api: 'http://local', client: client);
    late String deletedChat;
    await tester.runAsync(() async {
      await manager.initialize();
      deletedChat = manager.current!.conversation;
      final journal = manager.current!.journal!;
      await repository.addLearningReference(
        deletedChat,
        journal.owner,
        'record',
      );
      await manager.create();
      await manager.delete(deletedChat);
    });
    Future<void> settle() async {
      await tester.runAsync(fixture.flush);
      await tester.pump(const Duration(milliseconds: 300));
    }

    await tester.pumpWidget(
      MaterialApp(
        home: DemoPage(
          coordinator: manager,
          preferences: preferences,
          library: library,
        ),
      ),
    );
    await settle();
    await settle();
    expect(
      await tester.runAsync(() => repository.learningReferences(deletedChat)),
      isEmpty,
    );
    await tester.tap(find.byTooltip('知识库'));
    await settle();
    await settle();
    await tester.scrollUntilVisible(
      find.text('学习记录'),
      120,
      scrollable: find.descendant(
        of: find.byKey(const PageStorageKey('library-list')),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('学习记录'));
    await settle();
    await settle();
    await tester.tap(find.text('旧章节与阶段记录'));
    await settle();
    await settle();
    await tester.tap(find.text('保留的学习记录'));
    await settle();
    await settle();
    expect(find.text('保存的总结'), findsOneWidget);
    expect(find.text('保存的考题'), findsNothing);
    expect(find.textContaining('保存的考题'), findsOneWidget);
    final sourceButtons = tester
        .widgetList<TextButton>(
          find.widgetWithText(TextButton, '第 1 段 · 来源已失效'),
        )
        .toList();
    expect(sourceButtons, isNotEmpty);
    expect(sourceButtons.every((button) => button.onPressed == null), isTrue);
    expect(
      requests.any(
        (path) =>
            path.contains('/knowledge/documents/deleted-document/content'),
      ),
      isFalse,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    manager.dispose();
    preferences.dispose();
    library.dispose();
    await tester.runAsync(repository.close);
  });
  testWidgets('删除原聊天后在新聊天续学原题且普通消息不复活', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final repository = DriftConversationRepository(NativeDatabase.memory());
    final sharedRecord = {
      'id': 'record',
      'document_id': 'document',
      'parse_version': 'version',
      'chapter_id': null,
      'status': 'active',
      'revision': 2,
      'source_available': true,
      'state': {
        'title': '保存的学习规划',
        'phase': 'assessment',
        'started': true,
        'current_stage_id': 'stage',
        'stages': [
          {
            'id': 'stage',
            'title': '第一阶段',
            'started': true,
            'goal': '复习',
            'readings': [],
            'points': [],
            'assessment': {
              'position': 2,
              'questions': [
                {'id': 'q1', 'text': '原第一题'},
                {'id': 'q2', 'text': '原第二题'},
                {'id': 'q3', 'text': '原第三题'},
              ],
              'results': {
                'q1': {'status': 'answered', 'answer': '第一题答案', 'rating': '答对'},
                'q2': {'status': 'skipped'},
              },
            },
          },
        ],
      },
    };
    final scope = {
      'documents': [
        {
          'document_id': 'document',
          'parse_version': 'version',
          'chapter_id': null,
        },
      ],
    };
    final client = MockClient((request) async {
      final path = request.url.path;
      Object value;
      if (path.endsWith('/chat/respond')) {
        value = {'assistant_text': '原普通回答'};
      } else if (path.endsWith('/learning/prepare')) {
        value = {'active_record': sharedRecord, 'prompt': '你现在会什么？'};
      } else if (path.endsWith('/learning/records/record')) {
        value = sharedRecord;
      } else if (path.endsWith('/knowledge/scopes/validate')) {
        value = {};
      } else {
        value = {};
      }
      return http.Response(
        jsonEncode(value),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final manager = ConversationCoordinator(
      repository,
      createRuntime: (id, journal) => DemoController(
        conversationId: id,
        journal: journal,
        recorder: fixture.TestRecorder(),
        client: client,
      ),
    );
    final preferences = CompanionPreferences(
      storage: PreferenceStorage(read: () => null, write: (_) {}),
    );
    final library = LibraryController(api: 'http://local', client: client);
    late String first;
    await tester.runAsync(() async {
      await manager.initialize();
      first = manager.current!.conversation;
      await manager.current!.sendText('原普通聊天问题');
      final oldJournal = manager.current!.journal!;
      await oldJournal.changeScope(scope);
      await repository.addLearningReference(first, oldJournal.owner, 'record');
      await manager.create();
      await manager.current!.journal!.changeScope(scope);
      await manager.delete(first);
    });
    Future<void> settle() async {
      await tester.runAsync(fixture.flush);
      await tester.pump(const Duration(milliseconds: 300));
    }

    await tester.pumpWidget(
      MaterialApp(
        home: DemoPage(
          coordinator: manager,
          preferences: preferences,
          library: library,
        ),
      ),
    );
    await settle();
    await settle();
    await tester.tap(find.byTooltip('查看对话'));
    await settle();
    expect(find.text('原普通聊天问题'), findsNothing);
    expect(find.text('原普通回答'), findsNothing);
    await tester.tap(find.byTooltip('更多'));
    await tester.pump();
    await settle();
    await tester.ensureVisible(find.text('旧版教学'));
    await tester.pump();
    await tester.tap(find.text('旧版教学'));
    await settle();
    await settle();
    await tester.tap(find.text('继续上次学习'));
    await settle();
    await settle();
    await tester.ensureVisible(find.text('原第三题'));
    expect(find.text('原第三题'), findsOneWidget);
    expect(find.text('第 3 题 / 5'), findsOneWidget);
    expect(find.text('原普通聊天问题'), findsNothing);
    expect(await tester.runAsync(() => repository.turns(first)), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    manager.dispose();
    preferences.dispose();
    library.dispose();
    await tester.runAsync(repository.close);
  });
  testWidgets('删除学习记录后聊天重新查询并移除相应入口', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final repository = DriftConversationRepository(NativeDatabase.memory());
    final manager = ConversationCoordinator(
      repository,
      createRuntime: (id, journal) => DemoController(
        conversationId: id,
        journal: journal,
        recorder: fixture.TestRecorder(),
      ),
    );
    final preferences = CompanionPreferences(
      storage: PreferenceStorage(read: () => null, write: (_) {}),
    );
    final records = <String, Map<String, dynamic>>{
      'first': {
        'id': 'first',
        'document_name': '资料甲',
        'state': {'title': '第一次学习'},
        'source_available': true,
      },
      'second': {
        'id': 'second',
        'document_name': '资料甲',
        'state': {'title': '第二次学习'},
        'source_available': true,
      },
    };
    final requests = <String>[];
    final client = MockClient((request) async {
      final path = request.url.path;
      requests.add('${request.method} $path');
      if (request.method == 'DELETE' &&
          path.endsWith('/learning/records/first')) {
        records.remove('first');
        return http.Response('', 204);
      }
      if (path.endsWith('/learning/records'))
        return http.Response(
          jsonEncode({
            'items': records.values.toList(),
            'total': records.length,
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      if (path.contains('/learning/records/')) {
        final item = records[request.url.pathSegments.last];
        return http.Response(
          jsonEncode(
            item ??
                {
                  'error': {'message': '已删除'},
                },
          ),
          item == null ? 404 : 200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      if (path.endsWith('/capabilities')) return http.Response('{}', 200);
      if (path.endsWith('/documents') || path.endsWith('/deletions'))
        return http.Response('{"items":[],"total":0}', 200);
      return http.Response('{}', 404);
    });
    final library = LibraryController(api: 'http://local', client: client);
    await tester.runAsync(() async {
      await manager.initialize();
      final journal = manager.current!.journal!;
      await repository.addLearningReference(
        journal.conversationId,
        journal.owner,
        'first',
      );
      await repository.addLearningReference(
        journal.conversationId,
        journal.owner,
        'second',
      );
    });
    Future<void> settle() async {
      await tester.runAsync(fixture.flush);
      await tester.pump(const Duration(milliseconds: 300));
    }

    await tester.pumpWidget(
      MaterialApp(
        home: DemoPage(
          coordinator: manager,
          preferences: preferences,
          library: library,
        ),
      ),
    );
    await settle();
    await settle();
    await tester.tap(find.byTooltip('学习与会话'));
    await settle();
    expect(find.text('查看学习记录'), findsNWidgets(2));
    Navigator.of(tester.element(find.text('查看学习记录').first)).pop();
    await settle();
    await tester.tap(find.byTooltip('知识库'));
    await settle();
    await settle();
    await tester.scrollUntilVisible(
      find.text('学习记录'),
      120,
      scrollable: find.descendant(
        of: find.byKey(const PageStorageKey('library-list')),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('学习记录'));
    await settle();
    await settle();
    await tester.tap(find.text('旧章节与阶段记录'));
    await settle();
    await settle();
    expect(
      find.byTooltip('删除本次记录'),
      findsNWidgets(2),
      reason:
          '$requests | ${tester.widgetList<Text>(find.byType(Text)).map((widget) => widget.data).join(' / ')}',
    );
    await tester.tap(find.byTooltip('删除本次记录').first);
    await settle();
    await tester.tap(find.text('取消'));
    await settle();
    expect(records.length, 2);
    await tester.tap(find.byTooltip('删除本次记录').first);
    await settle();
    await tester.tap(find.text('确认删除'));
    await settle();
    expect(records.keys, ['second']);
    Navigator.of(tester.element(find.byTooltip('删除本次记录'))).pop();
    await settle();
    await settle();
    Navigator.of(tester.element(find.text('旧章节与阶段记录'))).pop();
    await settle();
    await settle();
    await tester.tap(find.byTooltip('返回聊天'));
    await settle();
    await settle();
    await tester.tap(find.byTooltip('学习与会话'));
    await settle();
    expect(find.text('查看学习记录'), findsOneWidget);
    expect(
      await tester.runAsync(
        () => repository.learningReferences(manager.current!.conversation),
      ),
      ['second'],
    );
    expect(
      requests
          .where((path) => path == 'DELETE /api/v1/learning/records/first')
          .length,
      1,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    manager.dispose();
    preferences.dispose();
    library.dispose();
    await tester.runAsync(repository.close);
  });
  testWidgets(
    'recovering storage retires a temporary runtime before any transcript',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final repository = _RecoveringRepository();
      final recorder = fixture.TestRecorder();
      final socket = fixture.TestSocket();
      final temporary = DemoController(
        recorder: recorder,
        connect: (_) => socket,
      );
      final manager = ConversationCoordinator(
        repository,
        createRuntime: (id, journal) => DemoController(
          conversationId: id,
          journal: journal,
          recorder: fixture.TestRecorder(),
        ),
      );
      final preferences = CompanionPreferences(
        storage: PreferenceStorage(read: () => null, write: (_) {}),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: DemoPage(
            controller: temporary,
            coordinator: manager,
            preferences: preferences,
          ),
        ),
      );
      Future<void> settle() async {
        await tester.runAsync(fixture.flush);
        await tester.pump();
      }

      await settle();
      expect(find.textContaining('历史读取/保存不可用'), findsOneWidget);
      await tester.tap(find.byTooltip('开启连续语音'));
      await settle();
      socket.event(temporary, 'session.ready');
      await settle();
      socket.event(temporary, 'capture.resume');
      await settle();
      expect(recorder.frames.hasListener, isTrue);
      expect(temporary.messages, isEmpty);

      repository.unavailable = false;
      await tester.tap(find.text('重试'));
      await settle();
      await settle();

      expect(manager.current, isNotNull);
      expect(recorder.frames.hasListener, isFalse);
      expect(socket.sink.closed, isTrue);
      expect(manager.current!.voiceOn, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      manager.dispose();
      preferences.dispose();
      temporary.dispose();
      await tester.runAsync(repository.close);
    },
  );
  for (final size in [
    const Size(1280, 720),
    const Size(390, 844),
    const Size(844, 390),
    const Size(320, 568),
    const Size(390, 440),
    const Size(844, 240),
  ]) {
    testWidgets('conversation draft, cancel-delete and return at $size', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        tester.view.reset();
      });
      final repository = DriftConversationRepository(NativeDatabase.memory());
      final manager = ConversationCoordinator(
        repository,
        createRuntime: (id, journal) => DemoController(
          conversationId: id,
          journal: journal,
          recorder: fixture.TestRecorder(),
          client: MockClient(
            (_) async => http.Response('{"assistant_text":"answer"}', 200),
          ),
        ),
      );
      final preferences = CompanionPreferences(
        storage: PreferenceStorage(read: () => null, write: (_) {}),
      );
      await tester.runAsync(() async {
        await manager.initialize();
        await manager.current!.sendText('物理课');
      });
      final first = manager.current!.conversation;
      Future<void> settle() async {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 60)),
        );
        await tester.pump(const Duration(milliseconds: 300));
      }

      Future<void> openList() async {
        final trigger = find.byTooltip('学习与会话');
        if (trigger.evaluate().isNotEmpty) {
          await tester.tap(trigger);
          await tester.pump();
          await settle();
        }
        final list = find.byKey(const ValueKey('open-conversation-list'));
        final railScroll = find
            .descendant(
              of: find.byKey(const ValueKey('workspace-learning')),
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.scrollUntilVisible(list, 48, scrollable: railScroll);
        await tester.tap(list);
        await settle();
      }

      await tester.pumpWidget(
        MaterialApp(
          home: DemoPage(coordinator: manager, preferences: preferences),
        ),
      );
      await settle();
      await settle();
      await tester.tap(find.byTooltip('文字输入'));
      await settle();
      await tester.enterText(find.byType(TextField), '物理草稿');
      await settle();
      expect(manager.drafts[first], '物理草稿');
      await openList();
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('新建会话'),
        ),
      );
      await settle();
      await settle();
      final second = manager.current!.conversation;
      expect(second, isNot(first));
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      await openList();
      await tester.scrollUntilVisible(
        find.text('物理课'),
        60,
        scrollable: find
            .descendant(
              of: find.byType(AlertDialog),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pump();
      await tester.tap(find.widgetWithText(ListTile, '物理课').hitTestable());
      await settle();
      await settle();
      expect(manager.current!.conversation, first);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '物理草稿',
      );
      final active = manager.current;
      await openList();
      await tester.tap(find.byTooltip('删除会话').first);
      await settle();
      await tester.tap(find.text('取消'));
      await settle();
      expect(manager.current, same(active));
      await tester.tap(find.text('返回'));
      await settle();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await settle();
      manager.dispose();
      preferences.dispose();
      await tester.runAsync(repository.close);
    });
  }
}
