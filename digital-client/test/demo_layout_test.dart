import 'package:digital_companion_demo/main.dart';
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
        expect(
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
        expect(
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

  const scenarios = [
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
}
