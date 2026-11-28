import 'dart:convert';
import 'dart:async';

import 'package:digital_companion_demo/learning/page.dart';
import 'package:digital_companion_demo/library/controller.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  testWidgets('后续阶段结果页明确提醒前序未完成，已完成阶段不提醒', (tester) async {
    final earlier = <String, dynamic>{
      'id': 'first',
      'title': '基础',
      'goal': '学习基础',
      'readings': [],
      'points': [],
      'assessment': {'position': 1, 'questions': [], 'results': {}},
    };
    final saved = {
      'id': 'record',
      'status': 'active',
      'revision': 1,
      'source_available': true,
      'state': {
        'title': '学习规划',
        'phase': 'results',
        'started': true,
        'current_stage_id': 'second',
        'stages': [
          earlier,
          {
            'id': 'second',
            'title': '进阶',
            'goal': '学习进阶',
            'readings': [],
            'points': [],
          },
        ],
      },
    };
    final client = MockClient(
      (request) async => http.Response(
        jsonEncode(saved),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      ),
    );
    final library = LibraryController(api: 'http://local', client: client);
    addTearDown(library.dispose);
    Future<void> openRecord() async {
      await tester.pumpWidget(
        MaterialApp(
          home: LearningPage(
            key: UniqueKey(),
            library: library,
            initialRecordId: 'record',
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    await openRecord();
    expect(find.textContaining('尚未完成：第 1 阶段：基础'), findsOneWidget);
    expect(find.text('已掌握这一阶段'), findsOneWidget);
    expect(find.text('稍后学习'), findsOneWidget);
    earlier['assessment'] = {'position': 5, 'questions': [], 'results': {}};
    await openRecord();
    expect(find.textContaining('尚未完成：'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('删除单次记录先取消再确认，其他记录保留', (tester) async {
    final entries = <Map<String, dynamic>>[
      {
        'id': 'first',
        'document_name': '资料甲',
        'state': {'title': '第一次学习'},
        'source_available': true,
      },
      {
        'id': 'second',
        'document_name': '资料甲',
        'state': {'title': '第二次学习'},
        'source_available': true,
      },
    ];
    final deletes = <String>[];
    final client = MockClient((request) async {
      if (request.method == 'DELETE') {
        deletes.add(request.url.pathSegments.last);
        entries.removeWhere(
          (item) => item['id'] == request.url.pathSegments.last,
        );
        return http.Response('', 204);
      }
      return http.Response(
        jsonEncode({'items': entries, 'total': entries.length}),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final library = LibraryController(api: 'http://local', client: client);
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(home: LearningPage(library: library, recordsOnly: true)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('第一次学习'), findsOneWidget);
    expect(find.text('第二次学习'), findsOneWidget);
    await tester.tap(find.byTooltip('删除本次记录').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(deletes, isEmpty);
    expect(find.text('第一次学习'), findsOneWidget);
    await tester.tap(find.byTooltip('删除本次记录').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认删除'));
    await tester.pumpAndSettle();
    expect(deletes, ['first']);
    expect(find.text('第一次学习'), findsNothing);
    expect(find.text('第二次学习'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('失效资料的学习记录保持只读', (tester) async {
    final saved = {
      'id': 'record',
      'status': 'active',
      'revision': 1,
      'source_available': false,
      'state': {
        'title': '历史记录',
        'phase': 'study',
        'started': true,
        'current_stage_id': 'stage',
        'stages': [
          {
            'id': 'stage',
            'title': '第一阶段',
            'goal': '学习',
            'started': true,
            'readings': [],
            'points': [],
          },
        ],
      },
    };
    final client = MockClient(
      (request) async => http.Response(
        jsonEncode(saved),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      ),
    );
    final library = LibraryController(api: 'http://local', client: client);
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: LearningPage(library: library, initialRecordId: 'record'),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('资料来源已失效'), findsOneWidget);
    expect(
      tester
          .widgetList<AbsorbPointer>(find.byType(AbsorbPointer))
          .any((widget) => widget.absorbing),
      isTrue,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('移动视口完成规划、作答、跳题、复习、查看原文和续学', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    final source = {
      'document_id': 'document',
      'parse_version': 'version',
      'block_id': 'block',
      'locator': {'kind': 'markdown', 'paragraph': 1},
    };
    final stage = <String, dynamic>{
      'id': 'stage',
      'title': '分类汇总',
      'goal': '理解分类求和',
      'started': false,
      'readings': [],
      'points': [
        {'id': 'point', 'title': '分类求和'},
      ],
      'point_ratings': {},
    };
    final state = <String, dynamic>{
      'title': 'Excel 学习',
      'phase': 'planned',
      'started': false,
      'stages': [stage],
    };
    final record = <String, dynamic>{
      'id': 'record',
      'document_id': 'document',
      'status': 'active',
      'revision': 1,
      'source_available': true,
      'state': state,
    };
    final client = MockClient((request) async {
      Object result;
      if (request.url.path.endsWith('/prepare')) {
        result = {'active_record': null, 'prompt': '你现在会什么？'};
      } else if (request.url.path.endsWith('/plan')) {
        result = {
          'id': 'draft',
          'stages': [stage],
        };
      } else if (request.url.path.endsWith('/confirm') ||
          request.url.path.endsWith('/records/record')) {
        result = record;
      } else if (request.url.path.endsWith('/sources/status')) {
        final sources = jsonDecode(request.body)['sources'] as List;
        result = {
          'items': [
            for (final source in sources)
              {...source as Map, 'status': 'available'},
          ],
        };
      } else if (request.url.path.endsWith('/content')) {
        expect(request.url.queryParameters['parseVersion'], 'version');
        result = {
          'items': [
            {'id': 'block', 'parse_version': 'version', 'text': '原文：使用分类条件求和。'},
          ],
        };
      } else if (request.url.path.endsWith('/actions')) {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final action = body['action'];
        final message = <String, dynamic>{};
        if (action == 'start') {
          state.addAll({
            'started': true,
            'phase': 'study',
            'current_stage_id': 'stage',
          });
          stage['started'] = true;
        } else if (action == 'assessment') {
          state['phase'] = 'assessment';
          stage['assessment'] = {
            'position': 0,
            'questions': [
              for (var i = 0; i < 5; i++)
                {
                  'id': 'q$i',
                  'text': '问题 ${i + 1}',
                  'basis': 'document',
                  'source': source,
                },
            ],
            'results': <String, dynamic>{},
          };
        } else if (action == 'answer' || action == 'skip') {
          final assessment = stage['assessment'] as Map<String, dynamic>;
          final position = assessment['position'] as int;
          (assessment['results']
              as Map<String, dynamic>)['q$position'] = action == 'answer'
              ? {
                  'status': 'answered',
                  'answer': body['text'],
                  'rating': '答对',
                  'feedback': '回答正确',
                  'source': source,
                }
              : {'status': 'skipped'};
          assessment['position'] = position + 1;
          if (position == 4) state['phase'] = 'results';
        } else if (action == 'review') {
          message.addAll({
            'assistant_text': '回顾分类求和',
            'citations': [source],
          });
        }
        record['revision'] = (record['revision'] as int) + 1;
        result = {'record': record, if (message.isNotEmpty) 'message': message};
      } else {
        result = {};
      }
      return http.Response(
        jsonEncode(result),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final library = LibraryController(api: 'http://local', client: client);
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: LearningPage(
          library: library,
          scope: {'documents': []},
          statusInterval: const Duration(hours: 1),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.enterText(find.byType(TextField), '我会求和');
    await tester.tap(find.text('生成规划'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('接受规划'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('开始学习'));
    await tester.tap(find.text('开始学习'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('考核这一阶段'));
    await tester.tap(find.text('考核这一阶段'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byType(TextField));
    await tester.enterText(find.byType(TextField), '按类别求和');
    await tester.ensureVisible(find.text('提交答案'));
    await tester.tap(find.text('提交答案'));
    await tester.pumpAndSettle();
    for (var i = 0; i < 4; i++) {
      await tester.drag(find.byType(ListView).first, const Offset(0, -500));
      await tester.pumpAndSettle();
      await tester.tap(find.text('跳过'));
      await tester.pumpAndSettle();
    }
    await tester.ensureVisible(find.text('复习'));
    await tester.tap(find.text('复习'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('回顾分类求和'));
    expect(find.text('回顾分类求和'), findsOneWidget);
    await tester.ensureVisible(find.text('第 1 段').first);
    await tester.tap(find.text('第 1 段').first);
    await tester.pumpAndSettle();
    expect(find.text('原文：使用分类条件求和。'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      MaterialApp(
        home: LearningPage(
          library: library,
          initialRecordId: 'record',
          statusInterval: const Duration(hours: 1),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Excel 学习'), findsOneWidget);
    expect(find.text('作答：按类别求和'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('续学清除开课提示并隐藏空先修建议', (tester) async {
    final current = {
      'id': 'record',
      'status': 'active',
      'revision': 1,
      'source_available': true,
      'state': {
        'title': '已有规划',
        'phase': 'study',
        'started': true,
        'current_stage_id': 'stage',
        'stages': [
          {
            'id': 'stage',
            'title': '第一阶段',
            'goal': '理解概念',
            'readings': [],
            'points': [],
            'prerequisite': '  ',
          },
        ],
      },
    };
    final client = MockClient((request) async {
      final value = request.url.path.endsWith('/prepare')
          ? {'prompt': '你现在会什么？', 'active_record': current}
          : current;
      return http.Response(
        jsonEncode(value),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final library = LibraryController(api: 'http://local', client: client);
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: LearningPage(library: library, scope: {'documents': []}),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text('继续上次学习'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('已有规划'), findsOneWidget);
    expect(find.text('你现在会什么？'), findsNothing);
    expect(find.textContaining('先修建议：'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('拒绝规划后可以重新说明基础并生成新规划', (tester) async {
    final plans = <Map<String, dynamic>>[];
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/prepare')) {
        return http.Response(
          jsonEncode({'prompt': '你现在会什么？', 'active_record': null}),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      if (request.url.path.endsWith('/plan')) {
        plans.add(jsonDecode(request.body));
        if (plans.last.containsKey('draft_id') &&
            !plans.last.containsKey('instruction')) {
          return http.Response(
            jsonEncode({'detail': '请说明调整要求'}),
            422,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response(
          jsonEncode({
            'id': 'draft',
            'stages': [
              {'id': 'stage', 'title': '基础', 'goal': '理解概念', 'readings': []},
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response('{}', 404);
    });
    final library = LibraryController(api: 'http://local', client: client);
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: LearningPage(library: library, scope: {'documents': []}),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();
    expect(
      find.byType(TextField),
      findsOneWidget,
      reason: tester
          .widgetList<Text>(find.byType(Text))
          .map((text) => text.data)
          .join(' | '),
    );
    await tester.enterText(find.byType(TextField), '我了解基础');
    await tester.tap(find.text('生成规划'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('拒绝并调整'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '我想换个学习目标');
    await tester.tap(find.text('生成规划'));
    await tester.pumpAndSettle();
    expect(plans, hasLength(2));
    expect(plans.last.containsKey('draft_id'), isFalse);
    expect(find.text('接受规划'), findsOneWidget);
  });

  testWidgets('其他页面删除记录时取消旧操作并隔离迟到结果', (tester) async {
    var deleted = false;
    var cancelled = false;
    final response = Completer<http.Response>();
    final current = {
      'id': 'record',
      'status': 'active',
      'revision': 1,
      'source_available': true,
      'state': {
        'title': '原规划',
        'phase': 'planned',
        'started': false,
        'stages': [],
      },
    };
    http.Response json(Object value, [int status = 200]) => http.Response(
      jsonEncode(value),
      status,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/actions')) return response.future;
      if (request.url.path.endsWith('/cancel')) {
        cancelled = true;
        return http.Response('', 204);
      }
      if (request.url.path.endsWith('/records/record')) {
        return deleted ? json({'detail': '已删除'}, 404) : json(current);
      }
      return json({'detail': '不存在'}, 404);
    });
    final library = LibraryController(api: 'http://local', client: client);
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: LearningPage(
          library: library,
          initialRecordId: 'record',
          statusInterval: const Duration(seconds: 1),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text('开始学习'));
    await tester.pump();
    deleted = true;
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.textContaining('本次学习记录已删除'), findsOneWidget);
    expect(cancelled, isTrue);
    response.complete(
      json({
        'record': {
          ...current,
          'revision': 2,
          'state': {'title': '迟到结果', 'phase': 'study', 'stages': []},
        },
        'message': {'assistant_text': '迟到回答'},
      }),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('迟到结果'), findsNothing);
    expect(find.text('迟到回答'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('暂时断网不误报删除，资料失效时停止学习', (tester) async {
    var mode = 'ok';
    final current = {
      'id': 'record',
      'status': 'active',
      'revision': 1,
      'source_available': true,
      'state': {
        'title': '原规划',
        'phase': 'planned',
        'started': false,
        'stages': [],
      },
    };
    final client = MockClient((request) async {
      if (mode == 'offline') throw http.ClientException('断网');
      return http.Response(
        jsonEncode({
          ...current,
          if (mode == 'invalid') 'source_available': false,
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final library = LibraryController(api: 'http://local', client: client);
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: LearningPage(
          library: library,
          initialRecordId: 'record',
          statusInterval: const Duration(seconds: 1),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    mode = 'offline';
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.textContaining('来源已失效'), findsNothing);
    mode = 'invalid';
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.textContaining('资料来源已失效'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
