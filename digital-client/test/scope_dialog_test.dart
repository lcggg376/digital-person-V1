import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:digital_companion_demo/library/controller.dart';
import 'package:digital_companion_demo/library/scope_dialog.dart';

void main() {
  testWidgets('duplicate chapter names show distinct positions', (
    tester,
  ) async {
    Map<String, dynamic>? submitted;
    final client = MockClient((request) async {
      Object response;
      if (request.url.path.endsWith('/chapters')) {
        response = {
          'items': [
            {'id': 'c1', 'title': '相同标题', 'available': true},
            {'id': 'c2', 'title': '相同标题', 'available': true},
            {'id': 'c3', 'title': '不可靠章节', 'available': false},
          ],
        };
      } else if (request.url.path.endsWith('/documents')) {
        response = {
          'items': [
            {
              'id': 'd',
              'display_name': '讲义',
              'status': 'ready',
              'active_parse_version': 'v',
              'subject': '',
              'course': '',
            },
          ],
          'total': 1,
        };
      } else {
        submitted = jsonDecode(request.body) as Map<String, dynamic>;
        response = {'valid': true};
      }
      return http.Response(
        jsonEncode(response),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final library = LibraryController(api: 'http://localhost', client: client);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDialog(
                context: context,
                builder: (_) => ScopeDialog(library: library),
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('资料').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('章节').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownButton<String>).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('讲义').last);
    await tester.pumpAndSettle();
    expect(find.text('相同标题（第 1 处）'), findsOneWidget);
    expect(find.text('相同标题（第 2 处）'), findsOneWidget);
    expect(find.text('章节边界无法确认'), findsOneWidget);
    await tester.tap(find.text('相同标题（第 2 处）'));
    await tester.tap(find.text('确认范围'));
    await tester.pumpAndSettle();
    expect((submitted!['documents'] as List).single['chapter_id'], 'c2');
    library.dispose();
    client.close();
  });

  testWidgets('scope summary refreshes and stops when disposed', (
    tester,
  ) async {
    var name = '旧名称';
    var requests = 0;
    final library = LibraryController(
      api: 'http://localhost',
      client: MockClient((request) async {
        requests++;
        return http.Response(
          jsonEncode({
            'valid': true,
            'documents': [
              {'id': 'a', 'display_name': name},
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    final scope = <String, dynamic>{
      'documents': [
        {'document_id': 'a', 'parse_version': 'v', 'chapter_id': null},
      ],
    };
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ScopeSummary(library: library, scope: scope),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('旧名称'), findsOneWidget);
    name = '新名称';
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(find.text('新名称'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    final requestsAtDispose = requests;
    await tester.pump(const Duration(seconds: 10));
    expect(requests, requestsAtDispose);
    library.dispose();
  });

  testWidgets(
    'course selection includes every loaded page and validates snapshot',
    (tester) async {
      Map<String, dynamic>? submitted;
      var changed = false;
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/documents')) {
          final offset = int.parse(request.url.queryParameters['offset']!);
          final items = offset == 0
              ? List.generate(
                  100,
                  (i) => {
                    'id': 'doc-$i',
                    'display_name': '资料 $i',
                    'status': 'ready',
                    'active_parse_version': 'v$i',
                    'subject': '计算机',
                    'course': changed && i == 0 ? '其他课程' : '算法',
                  },
                )
              : [
                  {
                    'id': 'last',
                    'display_name': '最后一份',
                    'status': 'ready',
                    'active_parse_version': 'last-version',
                    'subject': '计算机',
                    'course': '算法',
                  },
                  {
                    'id': 'other-subject',
                    'display_name': '不同学科',
                    'status': 'ready',
                    'active_parse_version': 'other-version',
                    'subject': '数学',
                    'course': '算法',
                  },
                  {
                    'id': 'pending',
                    'display_name': '正在处理',
                    'status': 'running',
                    'active_parse_version': null,
                    'subject': '计算机',
                    'course': '算法',
                  },
                  if (changed)
                    {
                      'id': 'new',
                      'display_name': '新导入',
                      'status': 'ready',
                      'active_parse_version': 'new-version',
                      'subject': '计算机',
                      'course': '算法',
                    },
                ];
          return http.Response(
            jsonEncode({'items': items, 'total': changed ? 104 : 103}),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        submitted = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(jsonEncode({'valid': true, 'documents': []}), 200);
      });
      final library = LibraryController(
        api: 'http://localhost',
        client: client,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showDialog(
                  context: context,
                  builder: (_) => ScopeDialog(library: library),
                ),
                child: const Text('选择'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('选择'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('资料').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('课程').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DropdownButton<String>).last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('计算机 / 算法').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认范围'));
      await tester.pumpAndSettle();
      expect((submitted!['documents'] as List).length, 101);
      expect((submitted!['documents'] as List).last['document_id'], 'last');
      final originalSnapshot = submitted!;
      changed = true;
      expect(
        (originalSnapshot['documents'] as List).first['document_id'],
        'doc-0',
      );
      await tester.tap(find.text('选择'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('资料').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('课程').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DropdownButton<String>).last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('计算机 / 算法').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认范围'));
      await tester.pumpAndSettle();
      final updatedIds = (submitted!['documents'] as List).map(
        (item) => item['document_id'],
      );
      expect(updatedIds, contains('new'));
      expect(updatedIds, isNot(contains('doc-0')));
      expect(
        (originalSnapshot['documents'] as List).first['document_id'],
        'doc-0',
      );
      library.dispose();
      client.close();
    },
  );
}
