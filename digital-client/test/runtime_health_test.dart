import 'dart:convert';

import 'package:digital_companion_demo/conversations/models.dart';
import 'package:digital_companion_demo/conversations/repository.dart';
import 'package:digital_companion_demo/runtime_health/page.dart';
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
}
