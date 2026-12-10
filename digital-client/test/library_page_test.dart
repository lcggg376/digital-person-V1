import 'dart:convert';

import 'package:digital_companion_demo/library/controller.dart';
import 'package:digital_companion_demo/library/page.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  for (final size in [const Size(1440, 900), const Size(390, 844)]) {
    testWidgets('library exposes upload and source search at $size', (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final c = LibraryController(api: 'http://local')
        ..documents = [
          {
            'id': 'file',
            'display_name': '桌面与移动共用资料',
            'format': 'docx',
            'status': 'ready',
          },
        ]
        ..total = 1;
      addTearDown(c.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LibraryPane(
              controller: c,
              onClose: () {},
              onAskAboutScope: (_) async {},
            ),
          ),
        ),
      );
      expect(find.text('我的资料'), findsOneWidget);
      expect(find.text('桌面与移动共用资料'), findsOneWidget);
      expect(find.text('上传资料'), findsOneWidget);
      expect(find.text('选择文件').hitTestable(), findsOneWidget);
      expect(find.text('检索原文'), findsOneWidget);
      expect(
        find.widgetWithText(TextField, '输入关键词或问题').hitTestable(),
        findsOneWidget,
      );
      expect(find.text('选择资料范围'), findsOneWidget);
      expect(find.text('到会话中问资料'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('workspace divider resizes and resets the list proportion', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 960);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final c = LibraryController(api: 'http://local')
      ..documents = [
        {
          'id': 'long-file',
          'display_name': '${List.filled(12, '很长的资料文件名称').join()}.md',
          'format': 'markdown',
          'status': 'ready',
        },
      ]
      ..total = 1;
    addTearDown(c.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LibraryPane(controller: c, onClose: () {}),
        ),
      ),
    );
    final divider = find.bySemanticsLabel('调整资料列表与详情宽度');
    final before = tester.getCenter(divider).dx;
    expect(before, closeTo(24 + (1440 - 48 - 20) * .32 + 10, 1));
    await tester.drag(divider, const Offset(110, 0));
    await tester.pumpAndSettle();
    expect(tester.getCenter(divider).dx, greaterThan(before + 80));
    await tester.tap(divider);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(divider);
    await tester.pumpAndSettle();
    expect(tester.getCenter(divider).dx, closeTo(before, 1));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'library name and status filters query all documents and preserve classification',
    (tester) async {
      final queries = <Map<String, String>>[];
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/documents'))
          queries.add(request.url.queryParameters);
        return http.Response('{"items": [], "total": 0}', 200);
      });
      final c = LibraryController(api: 'http://local', client: client)
        ..filters = {'course': '生物'}
        ..offset = 20;
      addTearDown(c.dispose);
      addTearDown(client.close);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LibraryPane(controller: c, onClose: () {}),
          ),
        ),
      );
      await tester.enterText(find.widgetWithText(TextField, '搜索资料名称'), '细胞');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(queries.last['q'], '细胞');
      expect(queries.last['course'], '生物');
      expect(queries.last['offset'], '0');
      await tester.tap(find.text('在学'));
      await tester.pumpAndSettle();
      expect(queries.last['learning_status'], 'in_progress');
      expect(queries.last['q'], '细胞');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'approved light library stays legible under a dark parent theme',
    (tester) async {
      final c = LibraryController(api: 'http://local');
      addTearDown(c.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: LibraryPane(controller: c, onClose: () {}),
          ),
        ),
      );
      final theme = Theme.of(tester.element(find.text('我的资料')));
      expect(theme.brightness, Brightness.light);
      expect(theme.colorScheme.onSurface, const Color(0xFF172D4D));
      expect(
        Theme.of(tester.element(find.text('上传资料'))).brightness,
        Brightness.light,
      );
      expect(tester.takeException(), isNull);
    },
  );

  for (final width in [320.0, 390.0]) {
    testWidgets(
      'mobile retains global history and pending actions in cleanup at $width',
      (tester) async {
        tester.view.physicalSize = Size(width, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final client = MockClient(
          (request) async => http.Response('{"items":[],"total":0}', 200),
        );
        final library = LibraryController(api: 'http://local', client: client)
          ..pendingUpload = 'upload-pending';
        addTearDown(library.dispose);
        addTearDown(client.close);
        var retryAudio = false;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: LibraryPane(
                controller: library,
                onClose: () {},
                audioCleanupPending: true,
                onRetryAudio: () => retryAudio = true,
              ),
            ),
          ),
        );
        await tester.tap(find.text('学习记录'));
        await tester.pumpAndSettle();
        expect(find.text('整份资料历史'), findsOneWidget);
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('待清理 0').hitTestable(),
          100,
          scrollable: find
              .descendant(
                of: find.byKey(
                  const PageStorageKey('library-mobile-workspace'),
                ),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('待清理 0'));
        await tester.pumpAndSettle();
        expect(find.text('查询上传结果'), findsOneWidget);
        await tester.tap(find.text('重试停止'));
        expect(retryAudio, isTrue);
        expect(find.text('没有待清理资料。'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('opening the library from learning results shows progress', (
    tester,
  ) async {
    final client = MockClient((request) async {
      expect(request.url.path, '/api/v1/learning/progress');
      return http.Response('{"items": [], "total": 0}', 200);
    });
    addTearDown(client.close);
    final library = LibraryController(api: 'http://local', client: client);
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LibraryPane(
            controller: library,
            onClose: () {},
            showProgress: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '学习进度'))
          .selected,
      isTrue,
    );
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('知识库'), findsOneWidget);
  });

  testWidgets('original search keeps its query and checks the source version', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final document = {
      'id': 'search-document',
      'display_name': '检索笔记',
      'status': 'ready',
      'format': 'markdown',
      'active_parse_version': 'version-2',
    };
    final scope = {
      'documents': [
        {
          'document_id': 'search-document',
          'parse_version': 'version-2',
          'chapter_id': null,
        },
      ],
    };
    final hit = {
      'display_name': '检索笔记',
      'document_id': 'search-document',
      'parse_version': 'version-2',
      'block_id': 'block-1',
      'quote': '相关原文片段',
      'locator': {'kind': 'markdown', 'paragraph': 2},
      'start_offset': 1,
      'end_offset': 7,
    };
    final sent = <Map<String, dynamic>>[];
    var stale = false;
    final client = MockClient((request) async {
      http.Response reply(Map value, [int status = 200]) => http.Response(
        jsonEncode(value),
        status,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
      if (request.url.path.endsWith('/documents')) {
        return reply({
          'items': [document],
          'total': 1,
        });
      }
      if (request.url.path.endsWith('/documents/search-document')) {
        return reply(document);
      }
      if (request.url.path.endsWith('/scopes/validate')) {
        expect(jsonDecode(request.body), scope);
        return reply({
          'documents': [document],
        });
      }
      if (request.url.path.endsWith('/sources/status')) {
        expect(jsonDecode(request.body)['sources'].single['quote'], '相关原文片段');
        return reply({
          'items': [
            {...hit, 'status': 'available'},
          ],
        });
      }
      if (request.url.path.endsWith('/content')) {
        expect(request.url.queryParameters['blockId'], 'block-1');
        expect(request.url.queryParameters['parseVersion'], 'version-2');
        return reply({
          'total': 1,
          'offset': 0,
          'limit': 20,
          'headings': [],
          'warnings': [],
          'items': [
            {
              'id': 'block-1',
              'ordinal': 0,
              'kind': 'paragraph',
              'locator': {'kind': 'markdown', 'line': 3},
              'parse_version': 'version-2',
              'text': '中相关原文片段及其上下文',
            },
          ],
        });
      }
      expect(request.url.path, endsWith('/knowledge/search'));
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      expect(body['scope'], scope);
      sent.add(body);
      if (stale)
        return reply({
          'error': {'message': '资料已失效'},
        }, 409);
      return reply({
        'items': body['query'] == '命中' ? [hit] : [],
      });
    });
    addTearDown(client.close);
    final library = LibraryController(api: 'http://local', client: client)
      ..documents = [document]
      ..total = 1;
    addTearDown(library.dispose);
    final continued = <Map<String, dynamic>>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LibraryPane(
            controller: library,
            onClose: () {},
            onAskAboutScope: (scope) async => continued.add(scope),
          ),
        ),
      ),
    );
    final search = find.widgetWithText(FilledButton, '检索');
    expect(tester.widget<FilledButton>(search).onPressed, isNull);
    await tester.tap(find.text('选择资料范围'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(CheckboxListTile, '检索笔记'));
    await tester.tap(find.text('确认范围'));
    await tester.pumpAndSettle();
    final input = find.widgetWithText(TextField, '输入关键词或问题');
    await tester.enterText(input, '命中');
    await tester.pumpAndSettle();
    await tester.tap(search);
    await tester.pumpAndSettle();
    expect(find.text('1 条命中'), findsOneWidget);
    expect(find.text('相关原文片段'), findsOneWidget);
    await tester.tap(find.textContaining('定位正文'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('parsed-block-block-1')), findsOneWidget);
    expect(find.text('中相关原文片段及其上下文', findRichText: true), findsOneWidget);
    expect(tester.widget<TextField>(input).controller?.text, '命中');
    await tester.tap(find.text('到会话中问资料'));
    await tester.pumpAndSettle();
    expect(continued, isEmpty);
    await tester.tap(find.text('确认范围'));
    await tester.pumpAndSettle();
    expect(continued, [scope]);
    expect(tester.widget<TextField>(input).controller?.text, '命中');
    await tester.enterText(input, 'miss');
    await tester.pumpAndSettle();
    await tester.tap(search);
    await tester.pumpAndSettle();
    expect(find.text('没有找到匹配的原文'), findsOneWidget);
    stale = true;
    await tester.tap(search);
    await tester.pumpAndSettle();
    expect(find.text('资料范围已失效，请重新选择'), findsOneWidget);
    expect(tester.widget<FilledButton>(search).onPressed, isNull);
    expect(sent.map((body) => body['query']), ['命中', 'miss', 'miss']);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('paging through parsed blocks preserves the opening excerpt', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final document = {
      'id': 'long-doc',
      'display_name': '长文笔记',
      'format': 'markdown',
      'status': 'ready',
      'active_parse_version': 'v1',
    };
    final offsets = <int>[];
    final client = MockClient((request) async {
      var data = <String, dynamic>{...document};
      if (request.url.path.endsWith('/content')) {
        final offset = int.parse(request.url.queryParameters['offset']!);
        offsets.add(offset);
        data = {
          'offset': offset,
          'total': 21,
          'limit': 20,
          'headings': [],
          'warnings': [],
          'items': [
            for (var i = offset; i < offset + 20 && i < 21; i++)
              {
                'id': 'block-$i',
                'ordinal': i,
                'parse_version': 'v1',
                'kind': 'paragraph',
                'text': '笔记段落 ${i + 1}。',
                'locator': {'kind': 'markdown', 'line': i * 2 + 1},
              },
          ],
        };
      }
      return http.Response(
        jsonEncode(data),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    addTearDown(client.close);
    final library = LibraryController(api: 'http://local', client: client);
    addTearDown(library.dispose);
    await library.select(document);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LibraryPane(controller: library, onClose: () {}),
        ),
      ),
    );
    expect(find.text('笔记段落 1。'), findsOneWidget);
    expect(find.text('第 1 块'), findsNothing);
    await tester.tap(find.text('已解析正文'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('parsed-block-block-0')), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '下一段'));
    await tester.pumpAndSettle();
    expect(offsets, [0, 20]);
    expect(find.byKey(const ValueKey('parsed-block-block-20')), findsOneWidget);
    expect(find.text('笔记段落 21。'), findsOneWidget);
    await tester.tap(find.text('正文预览'));
    await tester.pumpAndSettle();
    expect(find.text('笔记段落 1。'), findsOneWidget);
    expect(find.text('笔记段落 21。'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'document detail confirms before applying a versioned scope or studying',
    (tester) async {
      final document = {
        'id': 'document-1',
        'display_name': '细胞结构',
        'status': 'ready',
        'active_parse_version': 'version-2',
      };
      final validated = <dynamic>[];
      final asked = <Map<String, dynamic>>[];
      final studied = <(String, String)>[];
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/reindex')) {
          return http.Response('{"job":null}', 200);
        }
        if (request.url.path.endsWith('/chapters')) {
          return http.Response(
            jsonEncode({
              'items': [
                {'id': 'chapter-1', 'title': '细胞膜', 'available': true},
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        expect(request.url.path, endsWith('/scopes/validate'));
        validated.add(jsonDecode(request.body));
        return http.Response('{}', 200);
      });
      addTearDown(client.close);
      final library = LibraryController(
        api: 'http://local',
        storage: LibraryPendingStorage(read: () => null, write: (_) {}),
        client: client,
      )..selected = document;
      addTearDown(library.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LibraryPane(
              controller: library,
              onClose: () {},
              onAskAboutScope: (scope) async => asked.add(scope),
              onStartWholeDocument: (id, version) async =>
                  studied.add((id, version)),
            ),
          ),
        ),
      );

      final ask = find.text('问小七');
      await tester.tap(ask);
      await tester.pumpAndSettle();
      expect(find.text('确认提问范围'), findsOneWidget);
      expect(asked, isEmpty);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(validated, isEmpty);

      await tester.tap(ask);
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DropdownButton<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('章节').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('细胞膜'));
      await tester.pumpAndSettle();
      expect(asked, isEmpty);
      await tester.tap(find.text('确认范围'));
      await tester.pumpAndSettle();
      final scope = {
        'documents': [
          {
            'document_id': 'document-1',
            'parse_version': 'version-2',
            'chapter_id': 'chapter-1',
          },
        ],
      };
      expect(validated, [scope]);
      expect(asked, [scope]);

      await tester.tap(find.text('带我学习'));
      await tester.pumpAndSettle();
      expect(find.text('开始整份资料学习？'), findsOneWidget);
      expect(studied, isEmpty);
      await tester.tap(find.text('确认学习'));
      await tester.pumpAndSettle();
      expect(studied, [('document-1', 'version-2')]);
    },
  );

  testWidgets('the import entry shows limits published by the server', (
    tester,
  ) async {
    final client = MockClient(
      (request) async => http.Response(
        jsonEncode(
          request.url.path.endsWith('/capabilities')
              ? {
                  'limits': {
                    'file_bytes': 5 * 1024 * 1024,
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

    expect(find.text('单文件大小：5 MiB'), findsOneWidget);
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
                  if (req.url.path.endsWith('/reindex')) {
                    return http.Response('{"job":null}', 200);
                  }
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
        if (size.width < 900) {
          final workspaceScroll = find
              .descendant(
                of: find.byKey(
                  const PageStorageKey('library-mobile-workspace'),
                ),
                matching: find.byType(Scrollable),
              )
              .first;
          await tester.scrollUntilVisible(
            find.text('细胞结构').hitTestable(),
            120,
            scrollable: workspaceScroll,
          );
        } else {
          await tester.ensureVisible(find.text('细胞结构'));
        }
        await tester.pumpAndSettle();
        expect(find.text('细胞结构').hitTestable(), findsOneWidget);
        await tester.tap(find.text('细胞结构'));
        await tester.pumpAndSettle();
        final detailScroll = find
            .descendant(
              of: find
                  .byWidgetPredicate(
                    (widget) =>
                        widget.key is ValueKey<String> &&
                        (widget.key! as ValueKey<String>).value.startsWith(
                          'detail_document-123456_',
                        ),
                  )
                  .first,
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.scrollUntilVisible(
          find.text('细胞膜控制物质进出。'),
          80,
          scrollable: detailScroll,
        );
        expect(find.text('第 1 块'), findsNothing);
        await tester.scrollUntilVisible(
          find.byTooltip('资料操作').hitTestable(),
          -80,
          scrollable: detailScroll,
        );
        await tester.tap(find.byTooltip('资料操作'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('删除资料'));
        await tester.pumpAndSettle();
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
