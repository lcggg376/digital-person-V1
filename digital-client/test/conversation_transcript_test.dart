import 'package:digital_companion_demo/conversations/transcript.dart';
import 'package:digital_companion_demo/library/controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  late LibraryController library;

  setUp(() => library = LibraryController(api: 'http://localhost'));
  tearDown(() => library.dispose());

  Widget transcript(
    List<Map<String, String>> messages, {
    void Function(String, String?)? onReadAloud,
  }) => MaterialApp(
    home: Scaffold(
      body: Center(
        child: SizedBox(
          key: const ValueKey('pane'),
          width: 340,
          height: 420,
          child: ConversationTranscript(
            messages: messages,
            records: const [],
            library: library,
            scopeStatusRevision: 0,
            messageStatus: (_) => '',
            audioAvailable: true,
            canReadAloud: true,
            onReadAloud: onReadAloud ?? (_, _) {},
          ),
        ),
      ),
    ),
  );

  testWidgets('short histories start at the top with audio in the heading', (
    tester,
  ) async {
    (String, String?)? read;
    await tester.pumpWidget(
      transcript([
        {'role': 'user', 'content': '如何按类别求和？'},
        {'role': 'assistant', 'content': '可以使用 SUMIF。', 'turn_id': 'result'},
      ], onReadAloud: (text, turnId) => read = (text, turnId)),
    );

    final question = tester.getTopLeft(find.text('如何按类别求和？')).dy;
    final panel = tester.getTopLeft(find.byKey(const ValueKey('pane'))).dy;
    expect(question - panel, lessThan(50));
    expect(
      tester.getTopLeft(find.text('可以使用 SUMIF。')).dy,
      greaterThan(question),
    );
    final readButton = find.byTooltip('朗读此回答');
    expect(
      tester.getCenter(readButton).dy,
      closeTo(tester.getCenter(find.text('小七')).dy, 1),
    );
    await tester.tap(readButton);
    expect(read, ('可以使用 SUMIF。', 'result'));
  });

  testWidgets('long histories open at the newest answer and scroll back', (
    tester,
  ) async {
    await tester.pumpWidget(
      transcript([
        for (var index = 0; index < 60; index++)
          {'role': 'assistant', 'content': '测试答案 $index'},
      ]),
    );
    expect(find.text('测试答案 59').hitTestable(), findsOneWidget);
    expect(find.text('测试答案 0'), findsNothing);
    expect(find.text('测试答案 49').hitTestable(), findsNothing);

    await tester.scrollUntilVisible(
      find.text('测试答案 39'),
      210,
      scrollable: find.byType(Scrollable),
    );
    await tester.pumpAndSettle();
    expect(find.text('测试答案 39').hitTestable(), findsOneWidget);
    expect(find.text('测试答案 59').hitTestable(), findsNothing);
  });
}
