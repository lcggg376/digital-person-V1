import 'package:digital_companion_demo/main.dart';
import 'package:digital_companion_demo/demo_controller.dart';
import 'package:digital_companion_demo/companion_preferences.dart';
import 'package:digital_companion_demo/conversations/journal.dart';
import 'package:digital_companion_demo/conversations/models.dart';
import 'package:digital_companion_demo/conversations/repository.dart';
import 'package:digital_companion_demo/library/page.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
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
      expect(find.byTooltip('运行体检').hitTestable(), findsOneWidget);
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
      void expectUsableControls() {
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
        expect(tester.widget<IconButton>(send).onPressed, isNotNull);
      }

      expectUsableControls();
      await tester.enterText(find.byType(TextField), '安全区内的草稿');
      await tester.tap(find.byTooltip('查看对话'));
      await tester.pump();
      expectUsableControls();
      expect(find.text('安全区内的草稿'), findsOneWidget);
      await tester.tap(find.byTooltip('返回人物'));
      await tester.pump();
      expectUsableControls();
      expect(find.text('安全区内的草稿'), findsOneWidget);

      // A blank submission exercises the actual send hit target without an API
      // request; valid text entry and draft retention are checked above.
      await tester.enterText(find.byType(TextField), '');
      await tester.tap(find.widgetWithIcon(IconButton, Icons.send));
      await tester.pump();
      expectUsableControls();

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
    tester.view.physicalSize = const Size(1268, 713);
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
    expect(center.width, greaterThan(left.width + right.width));
    final learningCard = tester.getRect(
      find.byKey(const ValueKey('workspace-learning-card')),
    );
    final statusCard = tester.getRect(
      find.byKey(const ValueKey('workspace-turn-card')),
    );
    expect(learningCard.height, lessThan(left.height));
    expect(statusCard.height, lessThan(right.height));
    final backdrop = find.byKey(const ValueKey('workspace-reading-room'));
    expect(tester.widget<Image>(backdrop).fit, BoxFit.cover);
    expect(find.text('主题：函数练习'), findsOneWidget);
    expect(find.text('回答完成'), findsOneWidget);
    expect(find.text('话轮耗时 1.5 秒'), findsOneWidget);
    expect(find.text('函数讲义.pdf'), findsOneWidget);
    expect(find.text('PDF 第 12 页 · 第 3 块'), findsOneWidget);
    expect(find.byTooltip('运行体检').hitTestable(), findsOneWidget);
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
    await tester.tap(find.byTooltip('查看对话'));
    await tester.pump();
    final panel = find.byKey(const ValueKey('chat-panel'));
    final handle = find.byKey(const ValueKey('chat-resize-handle'));
    final originalWidth = tester.getSize(panel).width;
    await tester.drag(handle, const Offset(-100, 0));
    await tester.pump();
    expect(tester.getSize(panel).width, greaterThan(originalWidth));
    expect(tester.getSize(avatar).height, originalSize.height);
    await tester.drag(handle, const Offset(-2000, 0));
    await tester.pump();
    expect(
      tester.getRect(avatar).right,
      lessThanOrEqualTo(tester.getRect(panel).left),
    );
    expect(tester.getSize(avatar).height, originalSize.height);
    expect(tester.getSize(avatar).width, greaterThan(330));
    await tester.drag(handle, const Offset(2000, 0));
    await tester.pump();
    expect(tester.getSize(panel).width, originalWidth);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    demo.dispose();
  });

  testWidgets(
    'recent exchange overlays the avatar without resizing the stage',
    (tester) async {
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
      expect(tester.getRect(stage), before);
      final question = tester.getRect(
        find.byKey(const ValueKey('current-question')),
      );
      final answer = tester.getRect(
        find.byKey(const ValueKey('current-answer')),
      );
      expect(question.center.dx, greaterThan(answer.center.dx));
      expect(tester.getRect(stage).overlaps(answer), isTrue);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      demo.dispose();
    },
  );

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
    await tester.tap(find.byTooltip('资料库'));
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
    await tester.tap(find.byTooltip('设置'));
    await tester.pump(const Duration(milliseconds: 300));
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
      await tester.tap(find.byTooltip('查看全文'));
      await tester.pump();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('full-conversation')),
          matching: find.text('这是已经完成的答案。'),
        ),
        findsOneWidget,
      );
      expect(find.text('下一条问题'), findsOneWidget);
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
      tester.view.physicalSize = const Size(1280, 900);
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
      demo.subtitle = '正在播放的字幕';
      demo.changed();
      await tester.pump();
      await tester.tap(find.byTooltip('收起最近对话'));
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
      tester.view.physicalSize = const Size(1280, 900);
      await tester.pump();
      expect(find.text('你：你是谁'), findsOneWidget);
      expect(find.text('小七：我是小七。'), findsOneWidget);
      demo.subtitle = '';
      demo.changed();
      await tester.pump();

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
