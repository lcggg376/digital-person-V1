import 'dart:convert';

import 'package:digital_companion_demo/library/controller.dart';
import 'package:digital_companion_demo/library/page.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  for (final (size, wide) in [
    (const Size(1280, 720), true),
    (const Size(390, 844), false),
  ]) {
    testWidgets('library organizes import, documents and search at $size', (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final controller =
          LibraryController(
              api: 'http://local',
              storage: LibraryPendingStorage(read: () => null, write: (_) {}),
            )
            ..documents = [
              {
                'id': 'file',
                'display_name': '桌面与移动共用资料',
                'format': 'docx',
                'status': 'ready',
              },
            ]
            ..total = 1;
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LibraryPane(controller: controller, onClose: () {}),
          ),
        ),
      );

      final import = tester.getCenter(find.text('上传资料'));
      final document = tester.getCenter(find.text('桌面与移动共用资料'));
      final search = tester.getCenter(find.text('检索资料'));
      if (wide) {
        expect(search.dx, greaterThan(document.dx));
        expect(search.dy, closeTo(import.dy, 8));
        expect(find.text('处理状态'), findsOneWidget);
        expect(find.text('DOCX'), findsOneWidget);
      } else {
        expect(search.dy, greaterThan(document.dy));
        expect(find.text('处理状态'), findsNothing);
        expect(find.text('DOCX · 未分类'), findsOneWidget);
      }
      expect(find.text('可使用'), findsOneWidget);
      expect(tester.widget<TextField>(find.byType(TextField)).enabled, isFalse);
      expect(document.dy, greaterThan(import.dy));
      expect(find.text('导入资料'), findsOneWidget);
      expect(find.text('知识整理'), findsOneWidget);
      expect(find.text('学习记录'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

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
          find.text('细胞结构').hitTestable(),
          80,
          scrollable: find
              .descendant(
                of: find.byKey(const PageStorageKey('library-list')),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        expect(find.text('细胞结构').hitTestable(), findsOneWidget);
        await tester.tap(find.text('细胞结构'));
        await tester.pumpAndSettle();
        final detailScroll = find
            .descendant(
              of: find.byKey(const ValueKey('detail_document-123456_0')),
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.scrollUntilVisible(
          find.text('细胞膜控制物质进出。'),
          80,
          scrollable: detailScroll,
        );
        expect(find.textContaining('第 1 块'), findsOneWidget);
        await tester.scrollUntilVisible(
          find.text('删除资料'),
          -80,
          scrollable: detailScroll,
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
