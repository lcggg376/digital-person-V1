import 'dart:convert';

import 'package:digital_companion_demo/library/controller.dart';
import 'package:digital_companion_demo/personality_editor.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('新增说话方式可以只用于自学追问', (tester) async {
    final entries = <Map<String, dynamic>>[];
    Map<String, dynamic>? submitted;
    final client = MockClient((request) async {
      expect(request.url.path, '/api/v1/personality');
      if (request.method == 'PUT') {
        submitted = jsonDecode(request.body) as Map<String, dynamic>;
        entries.add({
          ...submitted!,
          'id': 'added-speech',
          'title': '自定义',
          'preset': false,
        });
      }
      return http.Response(
        jsonEncode({
          'name': '小七',
          'version': entries.length + 1,
          'entries': entries,
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final library = LibraryController(api: 'http://localhost', client: client);
    addTearDown(library.dispose);
    addTearDown(client.close);

    await tester.pumpWidget(
      MaterialApp(home: PersonalityEditor(library: library)),
    );
    await tester.pumpAndSettle();
    expect(find.text('小七'), findsOneWidget);
    await tester.tap(find.text('说话方式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新增条目'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '她喜欢用做饭解释抽象概念。');
    for (final scene in ['普通聊天', '资料问答', '学习说明', '考后复习']) {
      await tester.ensureVisible(find.text(scene));
      await tester.tap(find.text(scene));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(submitted?['category'], 'speech');
    expect(submitted?['scenes'], ['self_study']);
    expect(submitted?['version'], 1);
    expect(find.text('她喜欢用做饭解释抽象概念。'), findsOneWidget);
    expect(find.text('自学追问'), findsOneWidget);
  });

  testWidgets('禁说边界保留全场景，可以登记具体用语并关掉条目', (tester) async {
    var version = 1;
    var boundary = <String, dynamic>{
      'id': 'boundary-respect',
      'category': 'boundary',
      'title': '给人留体面',
      'body': '她只说哪一步卡住了。',
      'enabled': true,
      'scenes': ['chat', 'document_qa', 'self_study', 'study_intro', 'review'],
      'banned_phrases': <String>[],
      'preset': true,
    };
    final client = MockClient((request) async {
      if (request.method == 'PUT') {
        final change = jsonDecode(request.body) as Map<String, dynamic>;
        expect(change['version'], version);
        boundary = {...boundary, ...change};
        version++;
      }
      return http.Response(
        jsonEncode({
          'name': '小七',
          'version': version,
          'entries': [boundary],
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final library = LibraryController(api: 'http://localhost', client: client);
    addTearDown(library.dispose);
    addTearDown(client.close);
    await tester.pumpWidget(
      MaterialApp(home: PersonalityEditor(library: library)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('禁说边界'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('给人留体面'));
    await tester.pumpAndSettle();
    expect(find.byType(FilterChip), findsNothing);
    await tester.enterText(find.byType(TextFormField).last, '太菜了\n没救了');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(boundary['banned_phrases'], ['太菜了', '没救了']);
    expect(find.text('所有对外表达'), findsOneWidget);

    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    expect(boundary['enabled'], false);
    expect(boundary['banned_phrases'], ['太菜了', '没救了']);
  });
}
