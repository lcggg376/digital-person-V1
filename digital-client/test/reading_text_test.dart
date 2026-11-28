import 'package:digital_companion_demo/library/source_location.dart';
import 'package:digital_companion_demo/reading_text.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _reader(Widget child) => MaterialApp(
  home: Scaffold(
    body: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(width: 240, child: child),
    ),
  ),
);

void main() {
  testWidgets('reads and selects full Chinese and formula text', (
    tester,
  ) async {
    String? selected;
    await tester.pumpWidget(
      _reader(
        SelectionArea(
          onSelectionChanged: (content) => selected = content?.plainText,
          child: const ReadingText(
            '中文《理由》，生僻字𠮷，数学符号 Ω ∑ ✓。\n\n'
            r'- **定义**：\(\alpha + β\) 与 $D$2'
            '\n- 第二项',
          ),
        ),
      ),
    );

    final area = find.byType(SelectionArea);
    expect(area, findsOneWidget);
    tester.state<SelectionAreaState>(area).selectableRegion.selectAll();
    await tester.pump();
    expect(selected, contains('中文《理由》，生僻字𠮷，数学符号 Ω ∑ ✓。'));
    expect(selected, contains(r'•  定义：\alpha + β 与 $D$2'));
    expect(selected, contains('•  第二项'));

    final paragraph = tester.widget<Text>(find.textContaining('定义'));
    final bold = (paragraph.textSpan! as TextSpan).children!
        .whereType<TextSpan>()
        .singleWhere((span) => span.text == '定义');
    expect(bold.style?.fontWeight, FontWeight.w700);
  });

  testWidgets('only an explicitly supported HTTPS link is interactive', (
    tester,
  ) async {
    final opened = <Uri>[];
    await tester.pumpWidget(
      _reader(
        ReadingText(
          '[站点](https://example.org)\n'
          '<a href="https://example.org">HTML</a>\n'
          '[危险](javascript:alert) [凭据](https://user@example.org)',
          onLink: opened.add,
        ),
      ),
    );

    final rendered = tester.widget<Text>(find.textContaining('站点'));
    final spans = (rendered.textSpan! as TextSpan).children!
        .whereType<TextSpan>();
    expect(
      rendered.textSpan!.toPlainText(),
      contains('<a href="https://example.org">HTML</a>'),
    );
    expect(
      rendered.textSpan!.toPlainText(),
      contains('[危险](javascript:alert) [凭据](https://user@example.org)'),
    );
    final link = spans.singleWhere((span) => span.recognizer != null);
    expect(link.text, '站点');
    (link.recognizer as TapGestureRecognizer).onTap!();
    expect(opened, [Uri.parse('https://example.org')]);
  });

  testWidgets('wide tables, code and formulas scroll inside the reader', (
    tester,
  ) async {
    final line = 'long_value_' * 14;
    await tester.pumpWidget(
      _reader(
        ReadingText(
          '| 项目 | 值 |\n| --- | --- |\n| 样例 | $line |\n\n'
          '~~~dart\n$line\n~~~\n\n'
          '\$\$$line\$\$',
        ),
      ),
    );

    expect(find.byType(Table), findsOneWidget);
    expect(find.text(line), findsNWidgets(3));
    final scrolling = find.byType(SingleChildScrollView);
    expect(scrolling, findsNWidgets(3));
    for (var index = 0; index < 3; index++) {
      final viewport = scrolling.at(index);
      final scroll = tester.widget<SingleChildScrollView>(viewport);
      expect(scroll.scrollDirection, Axis.horizontal);
      expect(scroll.controller!.position.maxScrollExtent, greaterThan(0));
      expect(tester.getSize(viewport).width, 240);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('unformatted messages keep wording, whitespace and markup', (
    tester,
  ) async {
    const raw = '  **用户原文**\n\n<em>示例</em>  ';
    await tester.pumpWidget(_reader(const ReadingText(raw, formatted: false)));
    expect(find.text(raw), findsOneWidget);
  });

  test('citation text uses page-local paragraphs only for PDFs', () {
    expect(
      learningSourceLocation({
        'kind': 'pdf',
        'page': 4,
        'page_paragraph': 2,
        'paragraph': 99,
        'block': 30,
      }),
      '第 4 页第 2 段',
    );
    expect(
      learningSourceLocation({'kind': 'pdf', 'page': 4, 'block': 2}),
      '第 4 页',
    );
    expect(
      learningSourceLocation({'kind': 'pdf', 'page': 0, 'page_paragraph': 2}),
      isEmpty,
    );
    expect(learningSourceLocation({'paragraph': 2}), '第 2 段');
  });
}
