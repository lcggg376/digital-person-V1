import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import '../lib/demo_controller.dart';
import '../lib/library/controller.dart';
import '../lib/library/learning_progress.dart';
import '../lib/library/learning_topics.dart';
import 'demo_controller_test.dart' as fixture;

http.Response _json(Object data, [int status = 200]) => http.Response(
  jsonEncode(data),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  testWidgets('learning topics keep id on rename and support deactivation', (
    tester,
  ) async {
    Map<String, dynamic>? saved;
    final library = LibraryController(
      api: 'http://test',
      client: MockClient((request) async {
        expect(request.url.path, contains('/api/v1/learning/topics'));
        switch (request.method) {
          case 'POST':
            final payload = jsonDecode(request.body) as Map<String, dynamic>;
            expect(payload['document_id'], 'document');
            saved = {...payload, 'id': 'stable', 'enabled': true};
          case 'PATCH':
            expect(request.url.path.endsWith('/stable'), isTrue);
            saved!.addAll(jsonDecode(request.body) as Map<String, dynamic>);
          default:
            expect(request.url.queryParameters['document_id'], 'document');
        }
        return _json({
          'items': [if (saved != null) saved],
        });
      }),
    );
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: LearningTopicsPage(
          library: library,
          documentId: 'document',
          documentName: '自编资料',
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('登记主题'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '资料核对');
    await tester.pump();
    await tester.tap(find.text('保存主题'));
    await tester.pumpAndSettle();
    expect(find.text('资料核对'), findsOneWidget);
    await tester.tap(find.text('改名'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '客户资料核对');
    await tester.pump();
    await tester.tap(find.text('保存主题'));
    await tester.pumpAndSettle();
    expect(find.text('客户资料核对'), findsOneWidget);
    await tester.tap(find.text('停用'));
    await tester.pumpAndSettle();
    expect(find.text('已停用'), findsOneWidget);
  });

  testWidgets(
    'progress follows persisted mastery and preserves history controls',
    (tester) async {
      String? mark;
      var historyDeleted = false;
      var summaryReads = 0;
      final library = LibraryController(
        api: 'http://test',
        client: MockClient((request) async {
          switch (request.url.path) {
            case '/api/v1/learning/progress/document/mastery':
              expect(request.method, 'PATCH');
              mark = jsonDecode(request.body)['mark'] as String;
              return _json({'document_id': 'document', 'mark': mark});
            case '/api/v1/learning/progress':
              if (request.url.queryParameters['limit'] == '100') summaryReads++;
              return _json({
                'total': 1,
                'items': [
                  {
                    'document_id': 'document',
                    'document_name': '讲义',
                    'record_id': 'round',
                    'phase': 'completed',
                    'graded_count': 5,
                    'mark': mark,
                    'distribution': {'答对': 2, '部分答对': 2, '答错': 1},
                  },
                ],
              });
            case '/api/v1/learning/records':
              expect(request.url.queryParameters['workflow'], 'whole_document');
              return _json({
                'total': historyDeleted ? 0 : 1,
                'items': [
                  if (!historyDeleted)
                    {
                      'id': 'old',
                      'document_name': '旧版讲义',
                      'source_available': false,
                    },
                ],
              });
            case '/api/v1/learning/records/old':
              if (request.method == 'DELETE') {
                historyDeleted = true;
                return http.Response('', 204);
              }
              expect(request.url.queryParameters['history'], 'true');
              return _json({
                'id': 'old',
                'document_name': '旧版讲义',
                'source_available': false,
                'state': {
                  'assessment': {
                    'questions': [
                      {'id': 'q', 'text': '补齐客户信息要考虑什么？'},
                    ],
                    'results': {
                      'q': {'rating': '答对', 'reference_answer': '核对现有必填项。'},
                    },
                  },
                },
              });
            default:
              throw Exception(
                'Unexpected ${request.method} ${request.url.path}',
              );
          }
        }),
      );
      addTearDown(library.dispose);
      await tester.pumpWidget(
        MaterialApp(home: LearningProgressPage(library: library)),
      );
      await tester.pumpAndSettle();
      expect(find.text('已学完 · 已评阅 5 / 5'), findsOneWidget);
      expect(find.text('待标记'), findsOneWidget);
      await tester.tap(find.text('标记掌握程度'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('部分掌握'));
      await tester.pumpAndSettle();
      expect(find.text('部分掌握'), findsOneWidget);
      expect(library.learningSummaries['document']?['mark'], '部分掌握');
      expect(summaryReads, 1);
      expect(find.text('答对 2 · 部分答对 2 · 答错 1'), findsOneWidget);
      await tester.tap(find.text('整份资料历史'));
      await tester.pumpAndSettle();
      expect(find.text('旧版讲义'), findsOneWidget);
      expect(find.text('来源已失效'), findsOneWidget);
      expect(find.text('旧章节与阶段记录'), findsOneWidget);
      await tester.tap(find.text('旧版讲义'));
      await tester.pumpAndSettle();
      expect(find.text('补齐客户信息要考虑什么？'), findsOneWidget);
      expect(find.text('参考答案：核对现有必填项。'), findsOneWidget);
      await tester.tap(find.text('删除本次学习记录'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认删除'));
      await tester.pumpAndSettle();
      expect(find.text('还没有整份资料学习记录'), findsOneWidget);
      expect(summaryReads, 2);
    },
  );

  testWidgets('completed rounds can reopen unfinished review', (tester) async {
    final resumed = <(String, String)>[];
    final library = LibraryController(
      api: 'http://test',
      client: MockClient((request) async {
        expect(request.method, 'GET');
        if (request.url.path.endsWith('/progress')) {
          return _json({
            'total': 1,
            'items': [
              {
                'document_id': 'document',
                'document_name': '讲义',
                'record_id': 'latest',
                'phase': 'completed',
                'graded_count': 5,
                'can_resume': true,
                'mark': '部分掌握',
              },
            ],
          });
        }
        expect(request.url.path, endsWith('/records'));
        return _json({
          'total': 3,
          'items': [
            for (final (id, available, state) in [
              ('older', true, {'phase': 'results'}),
              (
                'ready',
                true,
                {
                  'phase': 'results',
                  'review': {'text': '回读建议'},
                },
              ),
              ('expired', false, {'phase': 'feedback'}),
            ])
              {
                'document_id': 'document',
                'document_name': '讲义 · $id',
                'id': id,
                'status': 'finished',
                'rules_version': '2.8',
                'source_available': available,
                'state': state,
              },
          ],
        });
      }),
    );
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: LearningProgressPage(
          library: library,
          onResume: (document, record) async => resumed.add((document, record)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('已学完 · 已评阅 5 / 5'), findsOneWidget);
    expect(find.text('部分掌握'), findsOneWidget);
    await tester.tap(find.text('继续复习'));
    await tester.pumpAndSettle();
    expect(resumed, [('document', 'latest')]);
    await tester.tap(find.text('整份资料历史'));
    await tester.pumpAndSettle();
    expect(find.text('继续复习'), findsOneWidget);
    await tester.tap(find.text('继续复习'));
    await tester.pumpAndSettle();
    expect(resumed, [('document', 'latest'), ('document', 'older')]);
  });

  testWidgets(
    'finished history only replays saved feedback by explicit action',
    (tester) async {
      final spoken = <String>[];
      final client = MockClient((request) async {
        switch (request.url.path) {
          case '/api/v1/learning/progress':
            return _json({
              'total': 1,
              'items': [
                {
                  'document_id': 'material',
                  'document_name': '业务讲义',
                  'record_id': 'round',
                  'phase': 'completed',
                  'graded_count': 5,
                  'can_resume': false,
                },
              ],
            });
          case '/api/v1/learning/records/round':
            expect(request.url.queryParameters['history'], 'true');
            return _json({
              'id': 'round',
              'document_name': '业务讲义',
              'source_available': true,
              'status': 'finished',
              'state': {
                'phase': 'results',
                'review': {'text': '已生成复习建议'},
                'assessment': {
                  'questions': [
                    {'id': 'q1', 'text': '为什么人工复核？'},
                  ],
                  'results': {
                    'q1': {
                      'rating': '答对',
                      'reason': '说明风险',
                      'reference_answer': '金额异常需要人工复核。',
                    },
                  },
                },
              },
            });
          case '/api/v1/speech/render':
            spoken.add((jsonDecode(request.body) as Map)['text'] as String);
            return fixture.speechResponse(request);
          default:
            throw StateError(
              'Unexpected ${request.method} ${request.url.path}',
            );
        }
      });
      final players = fixture.TestPlayers();
      final audio = DemoController(
        client: client,
        recorder: fixture.TestRecorder(),
        createPlayer: players.create,
      )..inLibrary = true;
      final library = LibraryController(api: 'http://local', client: client);
      await tester.pumpWidget(
        MaterialApp(
          home: LearningProgressPage(library: library, feedbackAudio: audio),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('继续复习'), findsNothing);
      await tester.tap(find.text('查看本轮'));
      await tester.pumpAndSettle();
      expect(find.text('参考答案：金额异常需要人工复核。'), findsOneWidget);
      expect(spoken, isEmpty);
      await tester.tap(find.text('朗读反馈'));
      await tester.runAsync(fixture.flush);
      await tester.pumpAndSettle();
      expect(spoken, ['评阅结果：答对。理由：说明风险。参考答案：金额异常需要人工复核。']);
      expect(players.plays, 1);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.runAsync(fixture.flush);
      expect(find.text('本轮学习记录'), findsNothing);
      expect(players.current.active, isFalse);
      expect(audio.inLibrary, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      library.dispose();
      audio.dispose();
    },
  );
}
