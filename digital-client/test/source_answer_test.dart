import 'dart:convert';

import 'package:digital_companion_demo/conversations/models.dart';
import 'package:digital_companion_demo/conversations/journal.dart';
import 'package:digital_companion_demo/conversations/repository.dart';
import 'package:digital_companion_demo/demo_controller.dart';
import 'package:digital_companion_demo/main.dart';
import 'package:digital_companion_demo/library/controller.dart';
import 'package:digital_companion_demo/library/source_answer.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import 'demo_controller_test.dart' as fixture;

void main() {
  testWidgets(
    'exact references keep independent positions and recheck on open',
    (tester) async {
      var unavailable = false;
      var previewRequests = 0;
      final library = LibraryController(
        api: 'http://localhost',
        client: MockClient((request) async {
          if (request.method == 'GET') {
            expect(request.url.queryParameters['blockId'], 'block');
            expect(request.url.queryParameters['parseVersion'], 'version');
            previewRequests++;
            return http.Response(
              jsonEncode({
                'error': {'message': '版本已失效'},
              }),
              409,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (unavailable) return http.Response('{}', 503);
          final submitted = jsonDecode(request.body)['sources'] as List;
          return http.Response(
            jsonEncode({
              'items': [
                for (final source in submitted)
                  {
                    'document_id': source['document_id'],
                    'parse_version': source['parse_version'],
                    'block_id': source['block_id'],
                    'status': source['start_offset'] == 0
                        ? 'available'
                        : 'invalid_location',
                    'display_name': '新名称',
                  },
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      final sources = [
        for (final offset in [0, 10])
          <String, dynamic>{
            'document_id': 'document',
            'parse_version': 'version',
            'block_id': 'block',
            'start_offset': offset,
            'end_offset': offset + 2,
            'locator': {'paragraph': 2},
          },
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SourceReferences(library: library, sources: sources),
          ),
        ),
      );
      await tester.pumpAndSettle();
      TextButton button(String label) =>
          tester.widget<TextButton>(find.widgetWithText(TextButton, label));
      expect(button('《新名称》 第 2 段').onPressed, isNotNull);
      expect(button('《新名称》 第 2 段 · 原出处已失效').onPressed, isNull);
      unavailable = true;
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(find.textContaining('来源暂不可确认'), findsNWidgets(2));
      unavailable = false;
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      await tester.tap(find.text('《新名称》 第 2 段'));
      await tester.pumpAndSettle();
      expect(find.text('原出处已失效'), findsOneWidget);
      expect(previewRequests, 1);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(find.text('《新名称》 第 2 段'), findsNothing);
      expect(find.text('《新名称》 第 2 段 · 原出处已失效'), findsNWidgets(2));
      await tester.pumpWidget(const SizedBox.shrink());
      library.dispose();
    },
  );

  testWidgets('renaming sources to the same name distinguishes old citations', (
    tester,
  ) async {
    var collision = false;
    var supportsCollisionStatus = true;
    final library = LibraryController(
      api: 'http://localhost',
      client: MockClient((request) async {
        final ids = List<String>.from(jsonDecode(request.body)['document_ids']);
        return http.Response(
          jsonEncode({
            'items': [
              for (final id in ids)
                {
                  'document_id': id,
                  'status': 'available',
                  'display_name': collision || id == 'a' ? '讲义' : '笔记',
                  if (supportsCollisionStatus) 'name_collision': collision,
                },
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    TurnRecord record(String id) => TurnRecord(
      id: id,
      conversationId: 'c',
      ordinal: 0,
      source: TurnSource.text,
      userText: '问题',
      assistantText: '历史回答',
      status: GenerationStatus.completed,
      createdAt: 1,
      updatedAt: 1,
      citations: [
        {
          'document_id': id,
          'identity_hint': 'legacy-$id',
          'locator': {'paragraph': 1},
        },
      ],
      segments: [
        {
          'text': '结论 $id',
          'citations': [0],
          'kind': 'grounded',
        },
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              SourceAnswer(record: record('a'), library: library),
              SourceAnswer(record: record('b'), library: library),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('《讲义》 第 1 段'), findsOneWidget);
    expect(find.textContaining('《笔记》 第 1 段'), findsOneWidget);
    expect(find.textContaining('旧出处待核对'), findsNWidgets(2));
    collision = true;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(find.textContaining('《讲义》 [a] 第 1 段'), findsOneWidget);
    expect(find.textContaining('《讲义》 [b] 第 1 段'), findsOneWidget);
    collision = false;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(find.textContaining('《讲义》 [a]'), findsNothing);
    expect(find.textContaining('《讲义》 第 1 段'), findsOneWidget);
    supportsCollisionStatus = false;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(find.textContaining('《讲义》 [legacy-a] 第 1 段'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    library.dispose();
  });

  testWidgets(
    'unavailable source service retains answer and reports unknown status',
    (tester) async {
      final library = LibraryController(
        api: 'http://localhost',
        client: MockClient(
          (_) async => http.Response(
            '{"error":{"message":"暂不可用"}}',
            503,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        ),
      );
      final record = TurnRecord(
        id: 't',
        conversationId: 'c',
        ordinal: 0,
        source: TurnSource.text,
        userText: '问题',
        assistantText: '原回答',
        status: GenerationStatus.completed,
        createdAt: 1,
        updatedAt: 1,
        citations: [
          {
            'document_id': 'a',
            'locator': {'block': 1},
          },
        ],
        segments: [
          {
            'text': '资料结论',
            'citations': [0],
            'kind': 'grounded',
          },
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SourceAnswer(record: record, library: library),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('资料结论'), findsOneWidget);
      expect(find.textContaining('来源暂不可确认'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      library.dispose();
    },
  );
  testWidgets('mobile opens the PDF source on demand', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'),
          (_) async => null,
        );
    var deleted = false;
    final library = LibraryController(
      api: 'http://localhost',
      client: MockClient(
        (request) async => http.Response(
          jsonEncode({
            'items': [
              {
                'document_id': 'a',
                'status': deleted ? 'deleted' : 'available',
                'display_name': '讲义.pdf',
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      ),
    );
    final repository = DriftConversationRepository(NativeDatabase.memory());
    late ConversationJournal journal;
    await tester.runAsync(() async {
      final conversation = await repository.create();
      await repository.claim(conversation.id, 'owner');
      journal = ConversationJournal(
        repository: repository,
        conversationId: conversation.id,
        owner: 'owner',
        revision: conversation.revision,
        restored: [],
      );
    });
    final controller = DemoController(
      journal: journal,
      recorder: fixture.TestRecorder(),
      client: MockClient(
        (request) async => http.Response(
          jsonEncode({
            'assistant_text': '结论（《旧名称.pdf》第 12 页第 3 段）',
            'citations': [
              {
                'document_id': 'a',
                'locator': {
                  'kind': 'pdf',
                  'page': 12,
                  'paragraph': 3,
                  'block': 4,
                },
              },
            ],
            'segments': [
              {
                'text': '结论',
                'citations': [0],
                'kind': 'grounded',
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: DemoPage(controller: controller, library: library),
      ),
    );
    await tester.runAsync(() => controller.sendText('问题'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    final recent = find.byKey(const ValueKey('current-answer'));
    expect(recent, findsOneWidget);
    expect(
      find.descendant(of: recent, matching: find.textContaining('第 12 页')),
      findsNothing,
    );
    await tester.tap(find.byTooltip('查看全文'));
    await tester.pump();
    expect(
      find.descendant(
        of: find.byType(SourceAnswer),
        matching: find.textContaining('第 12 页'),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('第 3 段'), findsNothing);
    expect(find.byType(BottomSheet), findsNothing);

    await tester.tap(find.text('出处'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final sheet = find.byType(BottomSheet);
    expect(sheet, findsOneWidget);
    expect(
      find.descendant(of: sheet, matching: find.text('第 12 页')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: sheet, matching: find.textContaining('第 3 段')),
      findsNothing,
    );
    deleted = true;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(
      find.descendant(of: sheet, matching: find.text('来源已删除')),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    library.dispose();
    await tester.runAsync(repository.close);
  });

  testWidgets('history shows the current name and deleted source', (
    tester,
  ) async {
    var deleted = false;
    var requests = 0;
    final library = LibraryController(
      api: 'http://localhost',
      client: MockClient((request) async {
        requests++;
        return http.Response(
          jsonEncode({
            'items': [
              {
                'document_id': 'a',
                'status': deleted ? 'deleted' : 'available',
                'display_name': '新名字.pdf',
              },
              {'document_id': 'b', 'status': 'deleted', 'display_name': null},
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    final record = TurnRecord(
      id: 't',
      conversationId: 'c',
      ordinal: 0,
      source: TurnSource.text,
      userText: '问题',
      assistantText: '旧名称',
      status: GenerationStatus.completed,
      createdAt: 1,
      updatedAt: 1,
      citations: [
        {
          'document_id': 'a',
          'locator': {'kind': 'pdf', 'page': 12, 'paragraph': 3, 'block': 4},
        },
        {
          'document_id': 'b',
          'locator': {'block': 1},
        },
      ],
      segments: [
        {
          'text': '结论',
          'citations': [0, 1],
          'kind': 'grounded',
        },
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SourceAnswer(record: record, library: library),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('《新名字.pdf》 第 12 页'), findsOneWidget);
    expect(find.textContaining('第 3 段'), findsNothing);
    expect(find.textContaining('解析文本块'), findsNothing);
    expect(find.textContaining('来源已删除'), findsOneWidget);
    deleted = true;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(find.textContaining('《新名字.pdf》 第 12 页 · 来源已删除'), findsOneWidget);
    expect(find.textContaining('正文块 1 · 来源已删除'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    final requestsAtDispose = requests;
    await tester.pump(const Duration(seconds: 10));
    expect(requests, requestsAtDispose);
    library.dispose();
  });
}
