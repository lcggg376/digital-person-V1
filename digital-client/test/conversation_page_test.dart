import 'package:digital_companion_demo/companion_preferences.dart';
import 'package:digital_companion_demo/conversations/coordinator.dart';
import 'package:digital_companion_demo/conversations/models.dart';
import 'package:digital_companion_demo/conversations/repository.dart';
import 'package:digital_companion_demo/demo_controller.dart';
import 'package:digital_companion_demo/main.dart';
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

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.llfbandit.record/messages'),
      (_) async => null,
    );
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
      await tester.tap(find.byTooltip('管理会话'));
      await settle();
      await tester.tap(find.text('新建会话'));
      await settle();
      await settle();
      final second = manager.current!.conversation;
      expect(second, isNot(first));
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      await tester.tap(find.byTooltip('管理会话'));
      await settle();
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
      await tester.tap(find.text('物理课'));
      await settle();
      await settle();
      expect(manager.current!.conversation, first);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '物理草稿',
      );
      final active = manager.current;
      await tester.tap(find.byTooltip('管理会话'));
      await settle();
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
