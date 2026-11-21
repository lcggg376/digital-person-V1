import 'dart:convert';

import 'package:digital_companion_demo/library/controller.dart';
import 'package:digital_companion_demo/library/page.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  testWidgets('the import entry shows limits published by the server', (
    tester,
  ) async {
    final client = MockClient(
      (request) async => http.Response(
        jsonEncode(
          request.url.path.endsWith('/capabilities')
              ? {
                  'limits': {
                    'file_bytes': 20 * 1024 * 1024,
                    'pdf_pages': 123,
                    'unpacked_bytes': 48 * 1024 * 1024,
                    'characters': 321000,
                    'parse_seconds': 45,
                    'embedding_seconds': 120,
                  },
                }
              : {'items': [], 'total': 0},
        ),
        200,
      ),
    );
    addTearDown(client.close);
    final controller = LibraryController(
      api: 'http://local',
      storage: LibraryPendingStorage(read: () => null, write: (_) {}),
      client: client,
    );
    addTearDown(controller.dispose);
    await controller.refresh();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LibraryPane(controller: controller, onClose: () {}),
        ),
      ),
    );

    await tester.tap(find.text('查看导入限制'));
    await tester.pumpAndSettle();

    expect(find.text('PDF 页数：123 页'), findsOneWidget);
    expect(find.text('DOCX 总解包量：48 MiB'), findsOneWidget);
    expect(find.text('正文长度：321000 字符'), findsOneWidget);
    expect(find.text('解析耗时：45 秒'), findsOneWidget);
    expect(find.text('向量化耗时：120 秒'), findsOneWidget);
  });

  for (final size in [
    const Size(1280, 720),
    const Size(390, 844),
    const Size(844, 390),
    const Size(320, 568),
    const Size(390, 300),
    const Size(844, 240),
  ]) {
    testWidgets(
      'library preview and cancel deletion fit ${size.width}x${size.height}',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        var deletes = 0, returned = false;
        final doc = {
          'id': 'document-123456',
          'display_name': '细胞结构',
          'format': 'markdown',
          'status': 'ready',
          'subject': '生物',
          'course': '',
          'topic': '',
          'created_at': '2026-11-20T12:00:00Z',
          'active_parse_version': 'version',
        };
        final c =
            LibraryController(
                api: 'http://local',
                storage: LibraryPendingStorage(read: () => null, write: (_) {}),
                client: MockClient((req) async {
                  if (req.method == 'DELETE') deletes++;
                  if (req.url.path.endsWith('/content'))
                    return http.Response(
                      jsonEncode({
                        'items': [
                          {
                            'text': '细胞膜控制物质进出。',
                            'kind': 'paragraph',
                            'locator': {
                              'kind': 'markdown',
                              'block': 1,
                              'heading_path': ['细胞'],
                            },
                          },
                        ],
                        'headings': [],
                        'total': 1,
                        'offset': 0,
                        'limit': 20,
                        'quality': 'reliable',
                        'warnings': [],
                      }),
                      200,
                      headers: {
                        'content-type': 'application/json; charset=utf-8',
                      },
                    );
                  return http.Response(
                    jsonEncode(doc),
                    200,
                    headers: {
                      'content-type': 'application/json; charset=utf-8',
                    },
                  );
                }),
              )
              ..documents = [doc]
              ..total = 1;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: LibraryPane(controller: c, onClose: () => returned = true),
            ),
          ),
        );
        await tester.scrollUntilVisible(
          find.text('细胞结构'),
          80,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.text('细胞结构'));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('细胞膜控制物质进出。'),
          80,
          scrollable: find.byType(Scrollable).first,
        );
        expect(find.textContaining('第 1 块'), findsOneWidget);
        await tester.scrollUntilVisible(
          find.text('删除资料'),
          -80,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.text('删除资料'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(deletes, 0);
        await tester.tap(find.byTooltip('返回聊天'));
        await tester.pumpAndSettle();
        expect(returned, true);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        c.dispose();
      },
    );
  }
}
