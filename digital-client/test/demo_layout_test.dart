import 'dart:convert';

import 'package:digital_companion_demo/main.dart';
import 'package:digital_companion_demo/demo_controller.dart';
import 'package:digital_companion_demo/companion_preferences.dart';
import 'package:digital_companion_demo/conversations/coordinator.dart';
import 'package:digital_companion_demo/conversations/journal.dart';
import 'package:digital_companion_demo/conversations/models.dart';
import 'package:digital_companion_demo/conversations/repository.dart';
import 'package:digital_companion_demo/library/controller.dart';
import 'package:digital_companion_demo/library/page.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    final messenger = binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('com.llfbandit.record/messages'),
      (call) async {
        expectSync(
          call.method,
          isNot(anyOf('start', 'startStream', 'hasPermission')),
        );
        return null;
      },
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('xyz.luan/audioplayers.global'),
      (_) async => null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('xyz.luan/audioplayers.global/events'),
      (_) async => null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('xyz.luan/audioplayers'),
      (call) async {
        expectSync(
          call.method,
          isNot(anyOf('resume', 'setSourceUrl', 'setSourceBytes')),
        );
        if (call.method == 'create') {
          final id = (call.arguments as Map)['playerId'];
          messenger.setMockMethodCallHandler(
            MethodChannel('xyz.luan/audioplayers/events/$id'),
            (_) async => null,
          );
        }
        return null;
      },
    );
  });

  testWidgets('input starts folded and a folded draft survives reopening', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await tester.pumpWidget(const MaterialApp(home: DemoPage()));
    await tester.pump();
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.byTooltip('文字输入'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), '保留我的问题');
    await tester.tap(find.byTooltip('收起输入'));
    await tester.pump();
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.byTooltip('文字输入'));
    await tester.pump();
    expect(find.text('保留我的问题'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  const scenarios = [
    (
      label: 'very short portrait keyboard space',
      size: Size(390, 240),
      insets: FakeViewPadding(),
    ),
    (label: 'small portrait', size: Size(320, 568), insets: FakeViewPadding()),
    (
      label: 'portrait with reduced keyboard space',
      size: Size(390, 440),
      insets: FakeViewPadding(left: 12, top: 44, right: 12, bottom: 34),
    ),
    (
      label: 'portrait',
      size: Size(390, 844),
      insets: FakeViewPadding(left: 12, top: 44, right: 12, bottom: 34),
    ),
    (
      label: 'landscape',
      size: Size(844, 390),
      insets: FakeViewPadding(left: 44, right: 44, bottom: 21),
    ),
    (
      label: 'landscape with reduced keyboard space',
      size: Size(844, 240),
      insets: FakeViewPadding(left: 44, right: 44, bottom: 21),
    ),
  ];

  for (final scenario in scenarios) {
    testWidgets('${scenario.label} keeps input and send within safe area', (
      tester,
    ) async {
      // Exercise the real page layout without a native or WebGL renderer. This
      // platform uses Live2D's unsupported-platform placeholder, not a fake model.
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = scenario.size;
      tester.view.viewPadding = scenario.insets;
      tester.view.padding = scenario.insets;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const MaterialApp(home: DemoPage()));
      await tester.pump();
      expect(find.byTooltip('更多').hitTestable(), findsOneWidget);
      expect(find.byTooltip('知识库').hitTestable(), findsOneWidget);
      expect(
        find.byKey(const ValueKey('workspace-reading-room')),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('文字输入'));
      await tester.pump();

      final safeBounds = Rect.fromLTRB(
        scenario.insets.left,
        scenario.insets.top,
        scenario.size.width - scenario.insets.right,
        scenario.size.height - scenario.insets.bottom,
      );
      void expectUsableControls({bool hasText = true}) {
        expect(tester.takeException(), isNull);
        final input = find.byType(TextField);
        final send = find.widgetWithIcon(IconButton, Icons.send);
        for (final control in [input, send]) {
          expect(control, findsOneWidget);
          expect(control.hitTestable(), findsOneWidget);
          final bounds = tester.getRect(control);
          expect(bounds.width, greaterThan(0));
          expect(bounds.height, greaterThan(0));
          expect(bounds.left, greaterThanOrEqualTo(safeBounds.left));
          expect(bounds.top, greaterThanOrEqualTo(safeBounds.top));
          expect(bounds.right, lessThanOrEqualTo(safeBounds.right));
          expect(bounds.bottom, lessThanOrEqualTo(safeBounds.bottom));
        }
        expect(tester.widget<IconButton>(send).onPressed != null, hasText);
      }

      expectUsableControls(hasText: false);
      await tester.enterText(find.byType(TextField), '安全区内的草稿');
      await tester.tap(find.byTooltip('查看对话'));
      await tester.pump();
      expectUsableControls();
      expect(find.text('安全区内的草稿'), findsOneWidget);
      await tester.tap(find.byTooltip('返回人物'));
      await tester.pump();
      expectUsableControls();
      expect(find.text('安全区内的草稿'), findsOneWidget);

      await tester.enterText(find.byType(TextField), '');
      await tester.pump();
      expectUsableControls(hasText: false);

      // Dispose the real page to cancel its pending renderer attachment timer.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('desktop uses three rails and reports the current turn source', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    final repository = DriftConversationRepository(NativeDatabase.memory());
    final journal = ConversationJournal(
      repository: repository,
      conversationId: 'sample',
      owner: 'test',
      revision: 0,
      learningTopic: '函数练习',
      restored: const [
        TurnRecord(
          id: 'turn',
          conversationId: 'sample',
          ordinal: 0,
          source: TurnSource.text,
          userText: '怎样求和？',
          assistantText: '选择合适的范围。',
          status: GenerationStatus.completed,
          createdAt: 1000,
          updatedAt: 2500,
          citations: [
            {
              'document_id': 'example',
              'display_name': '函数讲义.pdf',
              'locator': {'kind': 'pdf', 'page': 12, 'block': 3},
            },
          ],
        ),
      ],
    );
    final demo = DemoController(journal: journal);
    await tester.pumpWidget(MaterialApp(home: DemoPage(controller: demo)));
    await tester.pump();
    expect(find.byKey(const ValueKey('workspace-context')), findsNothing);
    await tester.tap(find.byTooltip('查看对话'));
    await tester.pump();
    final left = tester.getRect(
      find.byKey(const ValueKey('workspace-learning')),
    );
    final center = tester.getRect(
      find.byKey(const ValueKey('workspace-stage')),
    );
    final right = tester.getRect(
      find.byKey(const ValueKey('workspace-context')),
    );
    expect(left.right, lessThan(center.left));
    expect(center.right, lessThan(right.left));
    expect(center.width, greaterThan(right.width));
    final learningCard = tester.getRect(
      find.byKey(const ValueKey('workspace-learning-card')),
    );
    expect(learningCard.height, lessThan(left.height));
    final backdrop = find.byKey(const ValueKey('workspace-reading-room'));
    expect(tester.widget<Image>(backdrop).fit, BoxFit.cover);
    expect(find.text('主题：函数练习'), findsOneWidget);
    expect(find.text('回答完成'), findsNothing);
    await tester.tap(find.widgetWithText(TextButton, '本轮状态'));
    await tester.pump();
    expect(find.text('回答完成'), findsOneWidget);
    expect(find.text('话轮耗时 1.5 秒'), findsOneWidget);
    expect(find.byKey(const ValueKey('full-conversation')), findsNothing);
    await tester.tap(find.text('出处'));
    await tester.pump();
    expect(find.text('函数讲义.pdf'), findsOneWidget);
    expect(find.text('第 12 页'), findsOneWidget);
    expect(find.byTooltip('更多').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    demo.dispose();
    await tester.runAsync(repository.close);
  });

  testWidgets('desktop history keeps the avatar visible and adapts to mobile', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 720);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: DemoPage()));
    await tester.pump();
    final before = tester.getRect(find.byKey(const ValueKey('avatar-stage')));
    final stageTop = tester
        .getTopLeft(find.byKey(const ValueKey('workspace-stage')))
        .dy;
    expect(
      tester.getBottomLeft(find.text('隐藏对话框')).dy,
      lessThan(stageTop + 72),
    );
    await tester.tap(find.byTooltip('查看对话'));
    await tester.pump();
    final after = tester.getRect(find.byKey(const ValueKey('avatar-stage')));
    expect(after.height, before.height);
    expect(after.center.dx, lessThan(before.center.dx));
    expect(find.byKey(const ValueKey('chat-panel')), findsOneWidget);
    expect(
      after.right,
      lessThanOrEqualTo(
        tester.getRect(find.byKey(const ValueKey('chat-panel'))).left,
      ),
    );
    for (final width in [1024.0, 900.0]) {
      tester.view.physicalSize = Size(width, width == 900 ? 540 : 768);
      await tester.pump();
      expect(find.byKey(const ValueKey('chat-panel')), findsOneWidget);
      expect(find.byKey(const ValueKey('avatar-stage')), findsOneWidget);
      expect(find.byKey(const ValueKey('workspace-learning')), findsNothing);
      expect(find.byTooltip('学习与会话'), findsOneWidget);
    }
    tester.view.physicalSize = const Size(390, 844);
    await tester.pump();
    expect(find.byKey(const ValueKey('chat-view')), findsOneWidget);
    expect(find.byTooltip('返回人物').hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('返回人物'));
    await tester.pump();
    expect(find.byKey(const ValueKey('avatar-stage')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('desktop chat panel can be resized within the available stage', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 720);
    addTearDown(tester.view.reset);
    final demo = DemoController();
    await tester.pumpWidget(MaterialApp(home: DemoPage(controller: demo)));
    await tester.pump();
    final avatar = find.byKey(const ValueKey('avatar-stage'));
    final originalSize = tester.getSize(avatar);
    final frame = find.byKey(const ValueKey('desktop-portrait-frame'));
    final cameraSize = tester.getSize(frame);
    await tester.tap(find.byTooltip('查看对话'));
    await tester.pump();
    final panel = find.byKey(const ValueKey('chat-panel'));
    final handle = find.byKey(const ValueKey('chat-resize-handle'));
    final originalWidth = tester.getSize(panel).width;
    final leftHandle = find.byKey(const ValueKey('learning-resize-handle'));
    final rail = find.byKey(const ValueKey('workspace-learning'));
    final initialRail = tester.getSize(rail).width;
    await tester.drag(leftHandle, const Offset(100, 0));
    await tester.pump();
    expect(tester.getSize(rail).width, greaterThan(initialRail));
    expect(tester.getSize(frame), cameraSize);
    await tester.drag(leftHandle, const Offset(-2000, 0));
    await tester.pump();
    expect(tester.getSize(rail).width, 216);
    await tester.drag(handle, const Offset(-100, 0));
    await tester.pump();
    expect(tester.getSize(panel).width, greaterThan(originalWidth));
    expect(tester.getSize(avatar).height, originalSize.height);
    expect(tester.getSize(frame), cameraSize);
    await tester.drag(handle, const Offset(-2000, 0));
    await tester.pump();
    expect(
      tester.getRect(avatar).right,
      lessThanOrEqualTo(tester.getRect(panel).left),
    );
    expect(tester.getSize(avatar).height, originalSize.height);
    expect(tester.getSize(avatar).width, greaterThan(330));
    final narrowMax = tester.getSize(panel).width;
    expect(narrowMax, greaterThan(520));
    tester.view.physicalSize = const Size(1920, 900);
    await tester.pump();
    await tester.drag(handle, const Offset(-2000, 0));
    await tester.pump();
    expect(tester.getSize(panel).width, greaterThan(narrowMax + 300));
    expect(tester.getSize(avatar).width, greaterThan(330));
    await tester.drag(handle, const Offset(2000, 0));
    await tester.pump();
    expect(tester.getSize(panel).width, 288);
    await tester.tap(handle);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(handle);
    await tester.pump(const Duration(milliseconds: 60));
    expect(tester.getSize(panel).width, originalWidth);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    demo.dispose();
  });

  for (final size in [const Size(1440, 900), const Size(390, 844)]) {
    testWidgets(
      'one material shares the stage and resumes after exit at $size',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        addTearDown(tester.view.reset);
        final repository = DriftConversationRepository(NativeDatabase.memory());
        addTearDown(repository.close);
        const material = {
          'id': 'example',
          'display_name': '表格练习.md',
          'status': 'ready',
          'active_parse_version': 'version',
        };
        const record = {
          'id': 'round',
          'document_id': 'example',
          'document_name': '表格练习.md',
          'parse_version': 'version',
          'rules_version': '2.8',
          'status': 'active',
          'revision': 1,
          'source_available': true,
          'state': {
            'phase': 'study',
            'summary': {'text': '这份资料讲解表格分类。'},
            'plan': {
              'readings': [
                {'title': '核对类别', 'goal': '理解筛选范围'},
              ],
            },
          },
        };
        var opens = 0;
        var asked = 0;
        final client = MockClient((request) async {
          final Object body;
          switch (request.url.path) {
            case '/api/v1/knowledge/documents':
              body = {
                'items': [material],
                'total': 1,
              };
            case '/api/v1/knowledge/scopes/validate':
              body = {
                'documents': [material],
              };
            case '/api/v1/chat/intent':
              final payload = jsonDecode(request.body);
              if (payload['user_text'] != '接着刚才学') {
                return http.Response('', 404);
              }
              expect(payload['paused_record_id'], 'round');
              expect(payload.containsKey('learning'), isFalse);
              body = {
                'route': 'teach',
                'action': 'teach.resume',
                'decision': 'open_entry',
                'entity': {
                  'id': 'round',
                  'record_id': 'round',
                  'document_id': 'example',
                  'label': '表格练习.md',
                  'revision': 1,
                },
              };
            case '/api/v1/learning/whole-documents':
              final payload = jsonDecode(request.body);
              expect(payload['scope']['documents'], [
                {'document_id': 'example', 'parse_version': 'version'},
              ]);
              expect(payload, isNot(contains('round_id')));
              opens++;
              body = {'record': record};
            case '/api/v1/learning/records':
              body = {
                'items': [if (opens > 0) record],
              };
            case '/api/v1/learning/records/round':
              body = record;
            case '/api/v1/learning/records/round/actions':
              final payload = jsonDecode(request.body);
              expect(payload['action'], 'document-ask');
              expect(payload['text'], '筛选前要看什么？');
              asked++;
              body = {
                'record': record,
                'message': {'assistant_text': '先核对要筛选的类别。'},
              };
            default:
              throw StateError('Unexpected request ${request.url.path}');
          }
          return http.Response(
            jsonEncode(body),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        });
        addTearDown(client.close);
        final library = LibraryController(api: 'http://local', client: client);
        addTearDown(library.dispose);
        final manager = ConversationCoordinator(
          repository,
          createRuntime: (id, journal) => DemoController(
            conversationId: id,
            journal: journal,
            client: client,
          ),
        );
        await tester.runAsync(manager.initialize);
        final original = manager.current!.conversation;
        Future<void> settle() async {
          for (var attempt = 0; attempt < 4; attempt++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 300));
          }
        }

        await tester.pumpWidget(
          MaterialApp(
            home: DemoPage(coordinator: manager, library: library),
          ),
        );
        await settle();
        final compact = size.width < 900;
        await tester.tap(compact ? find.byTooltip('开始学习') : find.text('开始学习'));
        await settle();
        expect(find.text('选择一份学习资料'), findsOneWidget);
        await tester.tap(find.widgetWithText(CheckboxListTile, '表格练习.md'));
        await settle();
        await tester.tap(find.text('确认学习'));
        await settle();
        expect(opens, 1);
        final lesson = find.byKey(const ValueKey('learning-stage-pane'));
        final composer = find.byKey(const ValueKey('stage-composer'));
        final stage = find.byKey(const ValueKey('workspace-stage'));
        void expectDesktopOverlayRatio() {
          final stageBounds = tester.getRect(stage);
          final composerBounds = tester.getRect(composer);
          expect(composerBounds.width / stageBounds.width, closeTo(.94, .001));
          expect(
            tester.getRect(lesson).width,
            closeTo(composerBounds.width, .5),
          );
          expect(composerBounds.center.dx, closeTo(stageBounds.center.dx, .5));
        }

        expect(lesson, findsOneWidget);
        expect(tester.widget<Material>(composer).color!.a, compact ? 1 : .88);
        final closedComposerWidth = tester.getSize(composer).width;
        if (!compact) expectDesktopOverlayRatio();
        expect(find.byTooltip('开启连续语音'), findsOneWidget);
        expect(find.byKey(const ValueKey('full-conversation')), findsNothing);
        if (!compact) {
          await tester.tap(find.text('隐藏对话框'));
          await tester.pump();
          expect(lesson, findsNothing);
          expect(find.byTooltip('开启连续语音').hitTestable(), findsOneWidget);
        }
        await tester.enterText(find.byType(TextField), '筛选前要看什么？');
        await tester.pump();
        await tester.tap(find.text('发送'));
        await settle();
        expect(asked, 1);
        final frame = find.byKey(const ValueKey('desktop-portrait-frame'));
        final cameraSize = compact ? null : tester.getSize(frame);
        if (!compact) {
          expect(lesson, findsNothing);
          await tester.enterText(find.byType(TextField), '下一条追问');
          await tester.tap(find.byTooltip('查看对话'));
          await settle();
          expect(
            find.byKey(const ValueKey('full-conversation')),
            findsOneWidget,
          );
          expect(lesson, findsNothing);
          expect(find.text('下一条追问').hitTestable(), findsOneWidget);
          expect(tester.getSize(frame), cameraSize);
          await tester.tap(find.byTooltip('关闭对话记录'));
          await tester.pump();
          await tester.tap(find.text('显示对话框'));
          await tester.pump();
          expect(find.text('下一条追问'), findsOneWidget);
          expect(lesson, findsOneWidget);
        }
        expect(find.text('先核对要筛选的类别。', findRichText: true), findsOneWidget);
        await tester.tap(find.byTooltip('查看对话'));
        await settle();
        expect(find.byKey(const ValueKey('full-conversation')), findsOneWidget);
        if (!compact) {
          expectDesktopOverlayRatio();
          expect(tester.getSize(frame), cameraSize);
          expect(tester.getSize(composer).width, lessThan(closedComposerWidth));
        }
        await tester.tap(find.byTooltip('关闭对话记录'));
        await settle();
        expect(lesson, findsOneWidget);
        if (!compact) {
          expectDesktopOverlayRatio();
          expect(
            tester.getSize(composer).width,
            closeTo(closedComposerWidth, .5),
          );
        }
        await tester.tap(compact ? find.byTooltip('退出学习') : find.text('退出学习'));
        await settle();
        expect(manager.current?.conversation, original);
        expect(lesson, findsNothing);
        expect(
          await tester.runAsync(() => repository.learningSession(original)),
          (mode: LearningConversationMode.paused, recordId: 'round'),
        );
        if (compact) {
          await tester.tap(find.byTooltip('学习与会话'));
          await settle();
        }
        expect(find.text('暂无当前学习计划。'), findsOneWidget);
        expect(find.text('核对类别'), findsNothing);
        if (compact) {
          await tester.tap(find.text('继续学习'));
        } else {
          final closedInput = find.text('也可以打字和小七聊…');
          if (closedInput.evaluate().isNotEmpty) {
            await tester.tap(closedInput);
          }
          await tester.pump();
          await tester.enterText(find.byType(TextField), '接着刚才学');
          await tester.pump();
          await tester.tap(find.text('发送'));
        }
        await settle();
        expect(lesson, findsOneWidget);
        expect(opens, 1);
        final previousConversation = manager.current!.conversation;
        await tester.tap(compact ? find.byTooltip('新建会话') : find.text('新建会话'));
        await settle();
        await tester.tap(compact ? find.byTooltip('开始学习') : find.text('开始学习'));
        await settle();
        await tester.tap(find.widgetWithText(CheckboxListTile, '表格练习.md'));
        await settle();
        await tester.tap(find.text('确认学习'));
        await settle();
        expect(opens, 2);
        expect(manager.current!.conversation, previousConversation);
        expect(
          manager.conversations
              .where((c) => c.isWholeDocumentLearning)
              .map((c) => c.learningRecordId)
              .toList(),
          ['round'],
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        manager.dispose();
      },
    );
  }

  testWidgets('desktop can hide and restore the graded question', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    final repository = DriftConversationRepository(NativeDatabase.memory());
    addTearDown(repository.close);
    await tester.runAsync(
      () => repository.openLearningConversation(
        documentId: 'example',
        recordId: 'round',
        title: '表格练习.md',
      ),
    );
    const record = {
      'id': 'round',
      'document_id': 'example',
      'document_name': '表格练习.md',
      'revision': 3,
      'rules_version': '2.8',
      'source_available': true,
      'state': {
        'phase': 'feedback',
        'assessment': {
          'completed': 1,
          'current_question': {
            'id': 'q1',
            'type': '概念',
            'number': 1,
            'text': '什么是条件区域？',
          },
          'feedback': {'question_id': 'q1', 'rating': '答错', 'answer': '不知道'},
        },
      },
    };
    var loads = 0;
    final client = MockClient((request) async {
      expect(request.method, 'GET');
      final Object body;
      if (request.url.path.endsWith('/records/round')) {
        loads++;
        body = record;
      } else {
        expect(request.url.path, '/api/v1/learning/records');
        body = {
          'items': [record],
        };
      }
      return http.Response(
        jsonEncode(body),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    addTearDown(client.close);
    final library = LibraryController(api: 'http://local', client: client);
    addTearDown(library.dispose);
    final manager = ConversationCoordinator(repository);
    await tester.runAsync(manager.initialize);
    await tester.pumpWidget(
      MaterialApp(
        home: DemoPage(coordinator: manager, library: library),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
    final pane = find.byKey(const ValueKey('learning-stage-pane'));
    final progress = find.descendant(
      of: pane,
      matching: find.text('已评阅 1 / 5'),
    );
    final rating = find.descendant(of: pane, matching: find.text('答错'));
    final next = find.text('选择下一题');
    final initialLoads = loads;
    expect(progress, findsOneWidget);
    expect(rating, findsOneWidget);
    expect(next.hitTestable(), findsOneWidget);
    await tester.tap(find.text('隐藏对话框'));
    await tester.pump();
    expect(pane, findsNothing);
    expect(next, findsNothing);
    expect(find.byType(TextField).hitTestable(), findsOneWidget);
    expect(find.byTooltip('开启连续语音').hitTestable(), findsOneWidget);
    manager.current!.subtitle = '本题讲解';
    manager.current!.changed();
    await tester.pump();
    expect(find.byKey(const ValueKey('stage-caption')), findsOneWidget);
    await tester.tap(find.text('显示对话框'));
    await tester.pump();
    expect(progress, findsOneWidget);
    expect(rating, findsOneWidget);
    expect(next.hitTestable(), findsOneWidget);
    expect(loads, initialLoads);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    manager.dispose();
  });

  testWidgets('recent exchange reserves separate space below the avatar', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    final demo = DemoController();
    await tester.pumpWidget(MaterialApp(home: DemoPage(controller: demo)));
    await tester.pump();
    final stage = find.byKey(const ValueKey('avatar-stage'));
    final before = tester.getRect(stage);
    demo.messages.addAll([
      {'role': 'user', 'content': '你好'},
      {'role': 'assistant', 'content': '你好，我是小七。'},
    ]);
    demo.changed();
    await tester.pump();
    expect(tester.getRect(stage).top, before.top);
    expect(tester.getRect(stage).bottom, lessThan(before.bottom));
    final question = tester.getRect(
      find.byKey(const ValueKey('current-question')),
    );
    final answer = tester.getRect(find.byKey(const ValueKey('current-answer')));
    expect(question.center.dx, greaterThan(answer.center.dx));
    expect(tester.getRect(stage).bottom, lessThanOrEqualTo(answer.top));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    demo.dispose();
  });

  testWidgets('restored messages stay in history until a new exchange', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final demo = DemoController();
    demo.messages.addAll([
      {'role': 'user', 'content': '以前的问题'},
      {'role': 'assistant', 'content': '以前的回答'},
    ]);
    await tester.pumpWidget(MaterialApp(home: DemoPage(controller: demo)));
    await tester.pump();
    expect(find.byKey(const ValueKey('current-exchange-card')), findsNothing);

    await tester.tap(find.byTooltip('查看对话'));
    await tester.pump();
    expect(find.text('以前的问题'), findsOneWidget);
    expect(find.text('以前的回答'), findsOneWidget);
    await tester.tap(find.byTooltip('返回人物'));
    await tester.pump();
    expect(find.byKey(const ValueKey('current-exchange-card')), findsNothing);

    demo.messages.add({'role': 'user', 'content': '现在的问题'});
    demo.changed();
    await tester.pump();
    expect(find.text('你：现在的问题'), findsOneWidget);
    expect(find.text('小七：以前的回答'), findsNothing);
    demo.messages.add({'role': 'assistant', 'content': '现在的回答'});
    demo.changed();
    await tester.pump();
    expect(find.text('小七：现在的回答'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pumpWidget(MaterialApp(home: DemoPage(controller: demo)));
    await tester.pump();
    expect(find.byKey(const ValueKey('current-exchange-card')), findsNothing);
    await tester.tap(find.byTooltip('查看对话'));
    await tester.pump();
    expect(find.text('现在的问题'), findsOneWidget);
    expect(find.text('现在的回答'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    demo.dispose();
  });

  testWidgets('returning from the full-page library preserves the draft', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 720);
    addTearDown(tester.view.reset);
    final demo = DemoController();
    await tester.pumpWidget(MaterialApp(home: DemoPage(controller: demo)));
    await tester.pump();
    await tester.tap(find.byTooltip('文字输入'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), '保留这段草稿');
    await tester.tap(find.byTooltip('知识库'));
    await tester.pump();
    final returnAction = find.byTooltip('返回聊天');
    expect(returnAction.hitTestable(), findsOneWidget);
    final libraryBounds = tester.getRect(find.byType(LibraryPane));
    expect(libraryBounds.width, 1280);
    expect(
      tester.getCenter(returnAction).dx,
      greaterThan(libraryBounds.center.dx),
    );
    await tester.tap(returnAction);
    await tester.pump();
    expect(find.text('保留这段草稿'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    demo.dispose();
  });

  for (final size in [const Size(1440, 900), const Size(390, 844)]) {
    testWidgets(
      'speech hides unread stage text but preserves history at $size',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        addTearDown(tester.view.reset);
        final demo = DemoController();
        await tester.pumpWidget(MaterialApp(home: DemoPage(controller: demo)));
        await tester.pump();
        const answer = '今天我们先复习一下昨天的内容。';
        demo.messages.addAll([
          {'role': 'user', 'content': '今天学什么？'},
          {'role': 'assistant', 'content': answer},
        ]);
        demo.busy = true;
        demo.changed();
        await tester.pump();
        expect(find.textContaining(answer), findsNothing);
        expect(find.byKey(const ValueKey('subtitle')), findsNothing);

        demo.busy = false;
        demo.playing = true;
        demo.changed();
        await tester.pump();
        expect(find.textContaining(answer), findsNothing);
        demo.subtitle = '今天我们';
        demo.changed();
        await tester.pump();
        expect(find.text('今天我们'), findsOneWidget);
        expect(find.textContaining(answer), findsNothing);

        demo.subtitle = '';
        demo.changed();
        await tester.pump();
        expect(find.textContaining(answer), findsNothing);
        await tester.tap(find.byTooltip('查看对话'));
        await tester.pump();
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('full-conversation')),
            matching: find.text(answer),
          ),
          findsOneWidget,
        );
        expect(demo.messages.last['content'], answer);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        demo.dispose();
      },
    );

    testWidgets('caption follows the portrait layout at $size', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      final demo = DemoController();
      await tester.pumpWidget(MaterialApp(home: DemoPage(controller: demo)));
      demo.subtitle = '请看这一行。';
      demo.changed();
      await tester.pump();
      final portrait = find.byKey(const ValueKey('avatar-stage'));
      final caption = find.byKey(const ValueKey('stage-caption'));
      final initialPortrait = tester.getRect(portrait);
      final desktop = size.width >= 900;
      if (!desktop) expect(initialPortrait.bottom, tester.getRect(caption).top);

      demo.subtitle = '${List.filled(18, '这里是实际播报的文字。').join()}最新内容';
      demo.changed();
      await tester.pump();
      final subtitle = find.byKey(const ValueKey('subtitle'));
      final paragraph = tester.renderObject<RenderParagraph>(
        find.descendant(of: subtitle, matching: find.byType(RichText)),
      );
      final tail = paragraph.getBoxesForSelection(
        TextSelection(
          baseOffset: demo.subtitle.length - 4,
          extentOffset: demo.subtitle.length,
        ),
      );
      expect(tail, isNotEmpty);
      final viewport = tester.getRect(
        find.byKey(const ValueKey('speech-subtitle-viewport')),
      );
      for (final box in tail) {
        final rect = box.toRect().shift(paragraph.localToGlobal(Offset.zero));
        expect(rect.top, greaterThanOrEqualTo(viewport.top - 1));
        expect(rect.bottom, lessThanOrEqualTo(viewport.bottom + 1));
      }
      if (desktop) {
        expect(tester.getRect(portrait), initialPortrait);
        await tester.tap(find.text('隐藏对话框'));
        await tester.pump();
        expect(caption, findsNothing);
        await tester.tap(find.text('显示对话框'));
        await tester.pump();
        expect(caption, findsOneWidget);
        expect(tester.getRect(portrait), initialPortrait);
      } else {
        expect(tester.getRect(portrait).bottom, tester.getRect(caption).top);
        expect(
          tester.getSize(portrait).height,
          lessThan(initialPortrait.height),
        );
      }
      expect(find.byTooltip('文字输入').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      demo.dispose();
    });
  }

  testWidgets('settings restore without audio and remain usable on mobile', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    String? saved;
    final storage = PreferenceStorage(
      read: () => saved,
      write: (value) => saved = value,
    );
    final preferences = CompanionPreferences(storage: storage);
    await tester.pumpWidget(
      MaterialApp(home: DemoPage(preferences: preferences)),
    );
    await tester.pump();
    final microphone = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.mic_none),
    );
    expect(microphone.onPressed, isNull);
    expect(find.text('暖白'), findsNothing);
    expect(find.text('混合检索'), findsNothing);
    await tester.tap(find.byTooltip('更多'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('设置'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('资料检索方式'), findsOneWidget);
    await tester.tap(find.text('暖白'));
    await tester.pump();
    await tester.tap(find.byType(SwitchListTile));
    await tester.pump();
    await tester.tap(find.text('完成'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('暖白'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    final reopened = CompanionPreferences(storage: storage);
    final demo = DemoController();
    await tester.pumpWidget(
      MaterialApp(
        home: DemoPage(preferences: reopened, controller: demo),
      ),
    );
    await tester.pump();
    expect(reopened.theme, CompanionTheme.warm);
    expect(demo.textAutoSpeak, isTrue);
    expect(demo.audioAvailable, isFalse);
    expect(demo.voiceOn, isFalse);
    expect(demo.playing, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    demo.dispose();
    preferences.dispose();
    reopened.dispose();
  });

  testWidgets(
    'quiet answer stays readable and busy editing retains the draft',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final demo = DemoController();
      await tester.pumpWidget(MaterialApp(home: DemoPage(controller: demo)));
      await tester.pump();
      demo.messages.addAll([
        {'role': 'user', 'content': '请回答'},
        {'role': 'assistant', 'content': '这是已经完成的答案。'},
      ]);
      demo.changed();
      await tester.pump();
      expect(find.byKey(const ValueKey('current-answer')), findsOneWidget);
      await tester.tap(find.byTooltip('文字输入'));
      await tester.pump();
      demo.busy = true;
      demo.changed();
      await tester.pump();
      await tester.enterText(find.byType(TextField), '下一条问题');
      expect(
        tester
            .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.send))
            .onPressed,
        isNull,
      );
      expect(find.byKey(const ValueKey('current-answer')), findsNothing);
      await tester.tap(find.byTooltip('查看对话'));
      await tester.pump();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('full-conversation')),
          matching: find.text('这是已经完成的答案。'),
        ),
        findsOneWidget,
      );
      expect(find.text('下一条问题'), findsOneWidget);
      demo.busy = false;
      demo.changed();
      await tester.tap(find.byTooltip('返回人物'));
      await tester.pump();
      expect(find.byKey(const ValueKey('current-answer')), findsOneWidget);
      expect(find.text('下一条问题'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      demo.dispose();
    },
  );

  testWidgets(
    'main view keeps a compact current question and answer together',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      final demo = DemoController();
      await tester.pumpWidget(MaterialApp(home: DemoPage(controller: demo)));
      await tester.pump();
      demo.messages.add({'role': 'user', 'content': '你是谁', 'pending': 'true'});
      demo.changed();
      await tester.pump();
      expect(find.text('你：你是谁'), findsOneWidget);
      expect(find.byKey(const ValueKey('current-answer')), findsNothing);
      demo.messages.add({'role': 'assistant', 'content': '我是小七。'});
      demo.changed();
      await tester.pump();
      await tester.tap(find.byTooltip('文字输入'));
      await tester.pump();
      expect(find.text('你：你是谁'), findsOneWidget);
      expect(find.text('小七：我是小七。'), findsOneWidget);
      final answer = tester.getRect(
        find.byKey(const ValueKey('current-answer')),
      );
      final status = tester.getRect(find.text('安静待机'));
      final controls = tester.getRect(find.byTooltip('收起输入'));
      expect(status.top - answer.bottom, lessThan(32));
      expect(controls.top - status.bottom, lessThan(18));
      await tester.tap(find.byTooltip('收起最近对话'));
      await tester.pump();
      demo.subtitle = '正在播放的字幕';
      demo.changed();
      await tester.pump();
      expect(find.byKey(const ValueKey('current-question')), findsNothing);
      expect(find.byKey(const ValueKey('current-answer')), findsNothing);
      expect(find.text('最近对话已收起'), findsNothing);
      expect(find.byKey(const ValueKey('current-exchange-card')), findsNothing);
      tester.view.physicalSize = const Size(320, 568);
      await tester.pump();
      expect(find.byTooltip('显示最近对话').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(find.text('正在播放的字幕'), findsOneWidget);
      expect(demo.messages.length, 2);
      await tester.tap(find.byTooltip('显示最近对话'));
      demo.subtitle = '';
      demo.changed();
      await tester.pump();
      expect(find.text('你：你是谁'), findsOneWidget);
      expect(find.text('小七：我是小七。'), findsOneWidget);

      await tester.enterText(find.byType(TextField), '第一行\n第二行\n第三行');
      await tester.pump();
      expect(tester.takeException(), isNull);
      demo.messages.add({'role': 'user', 'content': '下一问', 'pending': 'true'});
      demo.changed();
      await tester.pump();
      expect(find.text('你：下一问'), findsOneWidget);
      expect(find.byKey(const ValueKey('current-answer')), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      demo.dispose();
    },
  );
}
