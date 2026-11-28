import 'dart:convert';

import 'package:digital_companion_demo/demo_controller.dart';
import 'package:digital_companion_demo/learning/suggestion.dart';
import 'package:digital_companion_demo/learning/workspace_overview.dart';
import 'package:digital_companion_demo/library/controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import 'demo_controller_test.dart' as fixture;

void main() {
  testWidgets('assessment ring follows saved counts and review readiness', (
    tester,
  ) async {
    var exits = 0;
    var opens = 0;
    Future<void> show(Map<String, dynamic> state) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(
              width: 216,
              child: LearningWorkspaceOverview(
                record: {
                  'id': 'round',
                  'document_name': '例行采购与供应商风险控制',
                  'updated_at': '2026-11-26T10:10:00',
                  'state': {
                    'plan': {
                      'readings': [
                        {'title': '梳理采购节点', 'goal': '了解采购流程'},
                        {'title': '识别供应商变化'},
                      ],
                    },
                    ...state,
                  },
                },
                onExit: () => exits++,
                onOpenConversations: () => opens++,
              ),
            ),
          ),
        ),
      ),
    );

    await show({'phase': 'study'});
    expect(find.text('学习中'), findsOneWidget);
    expect(find.text('0/5'), findsNothing);
    expect(find.text('梳理采购节点'), findsOneWidget);
    expect(find.text('识别供应商变化'), findsOneWidget);
    expect(find.text('了解采购流程'), findsOneWidget);
    expect(find.text('2 项'), findsOneWidget);
    expect(find.text('计划条目'), findsNothing);
    expect(find.text('11月26日'), findsOneWidget);
    expect(find.byTooltip('2026年11月26日 10:10'), findsOneWidget);
    await tester.tap(find.text('退出学习'));
    expect(exits, 1);
    await tester.tap(find.byKey(const ValueKey('open-conversation-list')));
    expect(opens, 1);

    await show({
      'phase': 'types',
      'assessment': {'completed': 0},
    });
    expect(find.text('0/5'), findsOneWidget);
    await show({
      'phase': 'pending_review',
      'assessment': {
        'completed': 2,
        'current_question': {'topic': '采购风险'},
        'pending_answer': {'answer': '已提交答案'},
      },
    });
    expect(find.text('2/5'), findsOneWidget);
    expect(find.text('已评阅 · 采购风险'), findsOneWidget);
    expect(find.text('3 题'), findsOneWidget);
    expect(find.text('2 项'), findsOneWidget);
    expect(find.text('3 项'), findsNothing);

    await show({
      'phase': 'feedback',
      'assessment': {'completed': 5},
    });
    expect(find.text('5/5'), findsOneWidget);
    expect(find.text('待生成复习建议'), findsOneWidget);
    expect(find.text('2 项'), findsOneWidget);
    await show({
      'phase': 'results',
      'assessment': {'completed': 5},
      'review': {'summary': '下一轮可练习控制点'},
    });
    expect(find.text('5/5'), findsOneWidget);
    expect(find.text('待生成复习建议'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('empty workspace has start and conversation navigation', (
    tester,
  ) async {
    var starts = 0;
    var opens = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LearningWorkspaceOverview(
            onStart: () => starts++,
            onOpenConversations: () => opens++,
          ),
        ),
      ),
    );

    expect(find.text('今日学习'), findsOneWidget);
    expect(find.text('学习计划'), findsOneWidget);
    expect(find.text('暂无当前学习计划。'), findsOneWidget);
    expect(find.text('0/5'), findsNothing);
    await tester.tap(find.text('开始学习'));
    await tester.tap(find.byKey(const ValueKey('open-conversation-list')));
    expect(starts, 1);
    expect(opens, 1);
  });

  testWidgets('exiting hides saved details until the user resumes the round', (
    tester,
  ) async {
    var resumed = 0;
    Future<void> show({required bool active}) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LearningWorkspaceOverview(
            active: active,
            onResume: () => resumed++,
            record: const {
              'id': 'current',
              'document_name': '库存核对资料',
              'updated_at': '2026-11-26T10:10:00',
              'state': {
                'phase': 'question',
                'assessment': {'completed': 2},
                'plan': {
                  'readings': [
                    {'title': '核对库存记录', 'goal': '识别差异'},
                  ],
                },
              },
            },
          ),
        ),
      ),
    );
    await show(active: true);
    expect(find.text('库存核对资料'), findsOneWidget);
    expect(find.text('核对库存记录'), findsOneWidget);
    expect(find.text('作答中'), findsOneWidget);
    expect(find.text('继续学习'), findsNothing);
    await show(active: false);
    expect(find.text('今日学习'), findsOneWidget);
    expect(find.text('学习计划'), findsOneWidget);
    expect(find.text('库存核对资料'), findsNothing);
    expect(find.text('核对库存记录'), findsNothing);
    expect(find.text('作答中'), findsNothing);
    expect(find.text('2/5'), findsNothing);
    expect(find.text('最近学习'), findsNothing);
    await tester.tap(find.text('继续学习'));
    expect(resumed, 1);
    await show(active: true);
    expect(find.text('库存核对资料'), findsOneWidget);
    expect(find.text('2/5'), findsOneWidget);
  });

  testWidgets(
    'inline suggestion restores a theme and returns through callback',
    (tester) async {
      const suggestion = {
        'topic_id': 'supplier-risk',
        'topic_name': '采购风险',
        'document_name': '供应商指南',
        'mode': 'study',
        'description': '复习已经登记的采购主题',
      };
      http.Response response(Object body) => http.Response(
        jsonEncode(body),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
      final client = MockClient((request) async {
        if (request.method == 'GET') {
          expect(request.url.queryParameters['topic_id'], 'supplier-risk');
        } else {
          expect(jsonDecode(request.body), {
            'topic_id': 'supplier-risk',
            'mode': 'study',
          });
        }
        return response({'suggestion': suggestion});
      });
      final library = LibraryController(api: 'http://local', client: client);
      final demo = DemoController(recorder: fixture.TestRecorder());
      Map<String, dynamic>? result;
      String? selected;
      var dismissed = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 216,
              child: LearningSuggestionDialog(
                library: library,
                demo: demo,
                isCurrent: () => true,
                initialTopicId: 'supplier-risk',
                onTopicChanged: (topic) => selected = topic,
                onConfirmed: (value) => result = value,
                onDismiss: () => dismissed = true,
              ),
            ),
          ),
        ),
      );
      await tester.runAsync(fixture.flush);
      await tester.pumpAndSettle();
      expect(selected, 'supplier-risk');
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('供应商指南'), findsOneWidget);
      await tester.tap(find.text('确认'));
      await tester.runAsync(fixture.flush);
      await tester.pumpAndSettle();
      expect(result?['suggestion'], suggestion);
      await tester.tap(find.text('关闭'));
      expect(dismissed, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      demo.dispose();
      library.dispose();
    },
  );
}
