import 'dart:convert';

import 'package:digital_companion_demo/conversations/models.dart';
import 'package:digital_companion_demo/conversations/repository.dart';
import 'package:digital_companion_demo/runtime_health/page.dart';
import 'package:digital_companion_demo/runtime_health/turn_activity.dart';
import 'package:digital_companion_demo/runtime_health/turn_status_card.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  late DriftConversationRepository repository;

  setUp(() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    repository = DriftConversationRepository(NativeDatabase.memory());
    final conversation = await repository.create(id: 'sample-local-session');
    await repository.claim(conversation.id, 'owner');
    final samples = [
      (GenerationStatus.completed, 100, 1000),
      (GenerationStatus.completed, 300, 2000),
      (GenerationStatus.failed, 100, 3000),
      (GenerationStatus.cancelled, 100, 4000),
      (GenerationStatus.completed, 500, const Duration(days: 9).inMilliseconds),
    ];
    for (final (index, (status, duration, offset)) in samples.indexed) {
      final start = now - offset;
      await repository.saveTurn(
        TurnRecord(
          id: 'turn-$index',
          conversationId: conversation.id,
          ordinal: index,
          source: index.isEven ? TurnSource.text : TurnSource.voice,
          userText: '题目正文只在会话页显示',
          assistantText: status == GenerationStatus.completed ? '两字' : null,
          status: status,
          createdAt: start,
          updatedAt: start + duration,
          citations: index == 0
              ? [
                  {'source': 'sample'},
                ]
              : [],
        ),
        'owner',
        index,
      );
    }
  });

  tearDown(() => repository.close());

  testWidgets('shows seven-day timings and refreshes the read-only checks', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var checks = 0;
    final client = MockClient((request) async {
      expect(request.method, 'GET');
      if (request.url.path.endsWith('/turns')) return http.Response('', 404);
      expect(request.url.path, '/api/v1/runtime-health');
      checks++;
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'services': [
              {'label': '本机后端', 'status': 'ok', 'detail': '第 $checks 次检测'},
            ],
          }),
        ),
        200,
      );
    });
    addTearDown(client.close);
    await tester.pumpWidget(
      MaterialApp(
        home: RuntimeHealthPage(
          api: 'http://127.0.0.1:8000/',
          repository: repository,
          client: client,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(ExpansionTile));
    await tester.pumpAndSettle();
    expect(find.text('第 1 次检测'), findsOneWidget);
    expect(find.text('最新 4 条'), findsOneWidget);
    expect(find.text('200 毫秒'), findsOneWidget);
    expect(find.text('300 毫秒'), findsNWidgets(2));
    expect(find.text('33.3%'), findsOneWidget);
    expect(find.text('题目正文只在会话页显示'), findsNothing);
    await tester.tap(find.byTooltip('刷新体检'));
    await tester.pumpAndSettle();
    expect(find.text('第 2 次检测'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('reports unavailable services and history at mobile width', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = MockClient((_) async => http.Response('', 503));
    addTearDown(client.close);
    await tester.pumpWidget(
      MaterialApp(
        home: RuntimeHealthPage(
          api: 'http://127.0.0.1:8000',
          repository: null,
          client: client,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final services = find.byType(ExpansionTile);
    await tester.ensureVisible(services);
    await tester.tap(services);
    await tester.pumpAndSettle();
    expect(find.text('后端 API'), findsOneWidget);
    expect(find.text('暂时无法读取回合记录。'), findsOneWidget);
    expect(find.widgetWithText(DataTable, '回合数'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('keeps compact record details on narrow screens', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = MockClient((_) async => http.Response('', 503));
    addTearDown(client.close);
    await tester.pumpWidget(
      MaterialApp(
        home: RuntimeHealthPage(
          api: 'http://127.0.0.1:8000',
          repository: repository,
          client: client,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(DataTable), findsNothing);
    expect(find.text('会话 sample'), findsNWidgets(4));
    expect(find.text('生成 100 毫秒'), findsOneWidget);
    expect(find.text('输出 2 字'), findsNWidgets(2));
    expect(find.text('引用 1'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('keeps the desktop table heading when the history is empty', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1100, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = MockClient((_) async => http.Response('', 503));
    addTearDown(client.close);
    await tester.runAsync(
      () => repository.delete('sample-local-session', owner: 'owner'),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: RuntimeHealthPage(
          api: 'http://127.0.0.1:8000',
          repository: repository,
          client: client,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('最新 0 条'), findsOneWidget);
    expect(find.text('最近 7 天暂无回合记录'), findsOneWidget);
    expect(tester.widget<DataTable>(find.byType(DataTable)).rows, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'turn timeline replaces generic processing with matching server steps',
    (tester) async {
      final requests = <String>[];
      final client = MockClient((request) async {
        final id = request.url.pathSegments.last;
        requests.add(id);
        if (requests.length == 1) return http.Response('', 404);
        return http.Response(
          jsonEncode({
            'turn_id': 'matching-turn',
            'steps': [
              {
                'stage': 'tool',
                'name': 'search_material',
                'status': 'ok',
                'elapsed_ms': 42,
              },
              {'stage': 'model', 'status': 'ok', 'elapsed_ms': 135},
              {'stage': 'verify', 'status': 'completed', 'elapsed_ms': 24},
            ],
          }),
          200,
        );
      });
      addTearDown(client.close);
      Widget timeline(
        String turnId, {
        required bool remote,
        bool local = true,
      }) => MaterialApp(
        home: Material(
          child: TurnStatusSteps(
            client: client,
            api: 'http://localhost',
            turnId: turnId,
            loadRemote: remote,
            localSteps: local
                ? const [
                    TurnActivityStep(
                      TurnActivityStage.response,
                      TurnActivityState.completed,
                      244,
                    ),
                    TurnActivityStep(
                      TurnActivityStage.synthesis,
                      TurnActivityState.completed,
                      32,
                    ),
                    TurnActivityStep(
                      TurnActivityStage.playback,
                      TurnActivityState.running,
                      null,
                    ),
                  ]
                : const [],
          ),
        ),
      );
      await tester.pumpWidget(timeline('matching-turn', remote: false));
      expect(requests, isEmpty);
      expect(find.text('处理请求'), findsOneWidget);
      expect(find.text('进行中'), findsOneWidget);

      await tester.pumpWidget(timeline('matching-turn', remote: true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(requests, ['matching-turn', 'matching-turn']);
      expect(find.text('处理请求'), findsNothing);
      expect(find.text('检索材料'), findsOneWidget);
      expect(find.text('组织回答'), findsOneWidget);
      expect(find.text('出处核验'), findsOneWidget);
      expect(find.text('合成语音'), findsOneWidget);
      expect(find.text('播放语音'), findsOneWidget);

      await tester.pumpWidget(
        timeline('another-turn', remote: true, local: false),
      );
      await tester.pumpAndSettle();
      expect(requests.last, 'another-turn');
      expect(find.text('检索材料'), findsNothing);
      expect(find.text('播放语音'), findsNothing);
      expect(find.text('暂无阶段记录'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'shows source-specific metrics and reads the matched turn steps',
    (tester) async {
      tester.view.physicalSize = const Size(960, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final requests = <Uri>[];
      const id = 'c63fdc42-d0ce-4c61-971f-d5cd9dcacef9';
      final row = {
        'turn_id': id,
        'conversation_id': 'one-conversation',
        'mode': 'material',
        'started_at': '2026-11-26T03:11:00Z',
        'status': 'answered',
        'outcome': 'completed',
        'elapsed_ms': 520,
        'tool_calls': 2,
        'tool_failures': 0,
        'model_calls': 2,
        'usage_calls': 1,
        'input_tokens': 22,
        'output_tokens': 9,
      };
      final client = MockClient((request) async {
        requests.add(request.url);
        final path = request.url.path;
        final body = switch (path) {
          '/api/v1/runtime-health/turns/$id' => {
            ...row,
            'steps': [
              {
                'stage': 'tool',
                'name': 'search_material',
                'disposition': 'executed',
                'status': 'empty',
                'elapsed_ms': 42,
              },
            ],
          },
          '/api/v1/runtime-health/turns' => {
            'summary': {
              'turn_count': 1,
              'completed_count': 1,
              'failed_count': 0,
              'tool_calls': 2,
              'tool_finished': 1,
              'tool_failures': 0,
              'model_calls': 2,
              'usage_calls': 1,
              'input_tokens': 22,
              'output_tokens': 9,
              'avg_ms': 520,
              'p95_ms': 520,
            },
            'items': [row],
          },
          _ => {
            'services': [
              {'label': '本机后端', 'status': 'ok', 'detail': '已检查'},
            ],
          },
        };
        return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
      });
      addTearDown(client.close);
      await tester.pumpWidget(
        MaterialApp(
          home: RuntimeHealthPage(
            api: 'http://localhost',
            repository: repository,
            client: client,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('已回传用量 1 / 2 次'), findsOneWidget);
      expect(find.text('失败 0 / 结束 1'), findsOneWidget);
      final rowText = find.text('资料问答').first;
      await tester.ensureVisible(rowText);
      await tester.tap(rowText);
      await tester.pumpAndSettle();
      expect(find.text('检索资料'), findsOneWidget);
      expect(find.text('无命中 · 42 毫秒'), findsOneWidget);
      expect(requests.last.path, '/api/v1/runtime-health/turns/$id');
      expect(tester.takeException(), isNull);
    },
  );
}
