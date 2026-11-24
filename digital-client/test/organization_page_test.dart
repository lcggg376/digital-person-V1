import 'dart:async';
import 'dart:convert';

import 'package:digital_companion_demo/library/controller.dart';
import 'package:digital_companion_demo/library/organization_page.dart';
import 'package:digital_companion_demo/library/page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

const _document = {
  'id': 'document-1',
  'display_name': '优化讲义',
  'deleted': false,
  'status': 'ready',
  'format': 'markdown',
};
const _source = {
  'block_id': 'b1',
  'available': true,
  'supports_content': true,
  'locator': {'kind': 'markdown', 'block': 1},
};
const _incompleteBatch = {
  'number': 10,
  'chapter_number': 2,
  'chapter_title': '第 3 章 检索',
  'status': 'incomplete',
  'stage': '生成建议',
  'reason': '引用了 13 个事实，上限为 12 个',
  'sources': [
    {..._source, 'start_offset': 2, 'end_offset': 7},
  ],
};

http.Response _json(Object value, [int status = 200]) => http.Response(
  jsonEncode(value),
  status,
  headers: {'content-type': 'application/json'},
);

LibraryController _library(
  Future<http.Response> Function(http.Request) handler,
) => LibraryController(
  api: 'http://local',
  storage: LibraryPendingStorage(read: () => null, write: (_) {}),
  client: MockClient(handler),
);

Map<String, dynamic> _detail({
  Map<String, Object> document = _document,
  List<Map<String, Object?>> chapters = const [],
  List<Map<String, Object?>> jobs = const [],
  List<Map<String, Object?>> suggestions = const [],
}) => {
  'document': document,
  'chapters': chapters,
  'jobs': jobs,
  'suggestions': suggestions,
};

Map<String, Object?> _suggestion(
  String id,
  String title, {
  String kind = 'point',
  String status = 'pending',
  String? chapterId,
  Map<String, Object?>? relation,
  List<Map<String, Object>> sources = const [_source],
}) => {
  'id': id,
  'kind': kind,
  'title': title,
  'body': '按梯度更新参数',
  'status': status,
  'chapter_id': chapterId,
  'relation': relation,
  'sources': sources,
};

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  for (final status in ['queued', 'running']) {
    testWidgets('stops a $status job and keeps old suggestions', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final pendingStop = Completer<http.Response>();
      final pendingPoll = Completer<http.Response>();
      var stopped = false;
      var stopRequests = 0;
      var pollRequests = 0;
      var startRequests = 0;
      final activeJob = {
        'id': 'j1',
        'chapter_id': null,
        'status': status,
        if (status == 'running') ...{
          'total_batches': 3,
          'completed_batches': 1,
          'incomplete_batches': 0,
        },
      };
      final stoppedJob = {
        ...activeJob,
        'status': 'stopped',
        'message': '整理已停止',
      };
      final library = _library((req) async {
        if (req.method == 'POST' && req.url.path.endsWith('/jobs/j1/stop')) {
          stopRequests++;
          return pendingStop.future;
        }
        if (req.method == 'GET' && req.url.path.endsWith('/jobs/j1')) {
          pollRequests++;
          return pendingPoll.future;
        }
        if (req.method == 'POST' && req.url.path.endsWith('/jobs')) {
          startRequests++;
          expect(jsonDecode(req.body)['request_id'], isA<String>());
          return _json({'id': 'j2', 'chapter_id': null, 'status': 'queued'});
        }
        return _json(
          _detail(
            jobs: [stopped ? stoppedJob : activeJob],
            suggestions: [_suggestion('old', '以前的整理建议')],
          ),
        );
      });
      addTearDown(library.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: OrganizationPage(library: library, documentId: 'document-1'),
        ),
      );
      await tester.pumpAndSettle();
      if (status == 'running') {
        await tester.pump(const Duration(seconds: 2));
        expect(pollRequests, 1);
      }

      await tester.tap(find.text('停止整理'));
      await tester.pump();
      final stopping = find.widgetWithText(OutlinedButton, '正在停止…');
      expect(tester.widget<OutlinedButton>(stopping).onPressed, isNull);
      await tester.tap(stopping);
      await tester.pump(const Duration(seconds: 3));
      expect(stopRequests, 1);
      expect(pollRequests, status == 'running' ? 1 : 0);

      stopped = true;
      pendingStop.complete(_json(stoppedJob));
      await tester.pumpAndSettle();
      if (status == 'running') {
        pendingPoll.complete(_json(activeJob));
        await tester.pumpAndSettle();
        expect(find.text('全文 3 批，完成 1 批，0 批未完成'), findsOneWidget);
      }
      expect(find.text('整理已停止'), findsOneWidget);
      expect(find.text('停止整理'), findsNothing);
      expect(find.text('以前的整理建议'), findsOneWidget);
      expect(startRequests, 0);
      await _tap(tester, find.text('开始整理'));
      expect(startRequests, 1);
      expect(find.text('等待整理'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('stop leaves a job that already succeeded readable', (
    tester,
  ) async {
    const activeJob = {'id': 'j1', 'chapter_id': null, 'status': 'running'};
    final completedJob = {
      ...activeJob,
      'status': 'succeeded',
      'verified_count': 1,
      'candidate_count': 1,
      'total_batches': 1,
      'completed_batches': 1,
      'incomplete_batches': 0,
    };
    var completed = false;
    final library = _library((req) async {
      if (req.method == 'POST' && req.url.path.endsWith('/jobs/j1/stop')) {
        completed = true;
        return _json(completedJob);
      }
      return _json(
        _detail(
          jobs: [completed ? completedJob : activeJob],
          suggestions: [if (completed) _suggestion('j1-p1', '本轮整理建议')],
        ),
      );
    });
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: OrganizationPage(library: library, documentId: 'document-1'),
      ),
    );
    await tester.pumpAndSettle();
    await _tap(tester, find.text('停止整理'));
    expect(completed, isTrue);
    expect(find.text('整理已停止'), findsNothing);
    expect(find.text('全文 1 批，完成 1 批，0 批未完成'), findsOneWidget);
    expect(find.text('共 1 条建议，核对通过 1 条（100%），待核对 0 条'), findsOneWidget);
    expect(find.text('本轮整理建议'), findsOneWidget);
  });

  testWidgets('stopping an active chapter job displays its terminal status', (
    tester,
  ) async {
    const activeJob = {'id': 'j1', 'chapter_id': 'c1', 'status': 'running'};
    final stoppedJob = {...activeJob, 'status': 'stopped'};
    var stopped = false;
    final library = _library((req) async {
      if (req.method == 'POST' && req.url.path.endsWith('/jobs/j1/stop')) {
        stopped = true;
        return _json(stoppedJob);
      }
      return _json(
        _detail(
          chapters: [
            {'id': 'c1', 'title': '第一章', 'available': true},
          ],
          jobs: [stopped ? stoppedJob : activeJob],
        ),
      );
    });
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: OrganizationPage(library: library, documentId: 'document-1'),
      ),
    );
    await tester.pumpAndSettle();
    await _tap(tester, find.text('停止整理'));
    expect(find.text('整理已停止'), findsOneWidget);
    expect(
      tester
          .widget<DropdownButton<String>>(
            find.byType(DropdownButton<String>).first,
          )
          .value,
      'c1',
    );
  });

  testWidgets('unverified relation sources do not claim a supported relation', (
    tester,
  ) async {
    final library = _library(
      (req) async => _json(
        _detail(
          suggestions: [
            {
              ..._suggestion(
                'r1',
                '未经验证的关系',
                kind: 'relation',
                relation: {'type': 'related', 'from': 'p1', 'to': 'p2'},
                sources: [
                  {..._source, 'context_type': 'relation_endpoint'},
                ],
              ),
              'verification_status': 'unverified',
            },
          ],
        ),
      ),
    );
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: OrganizationPage(library: library, documentId: 'document-1'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('以下为关联知识点的原文，不代表已证实它们之间的关系。'), findsOneWidget);
    expect(find.textContaining('待核对出处'), findsOneWidget);
    expect(find.text('未经验证的关系'), findsNothing);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '接受'))
          .onPressed,
      isNull,
    );
  });

  testWidgets('desktop shows actual 70 percent and opens failed batch source', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var contentRequests = 0;
    final library = _library((req) async {
      if (req.url.path.endsWith('/content')) {
        contentRequests++;
        expect(req.url.queryParameters['blockId'], 'b1');
        return _json({
          'items': [
            {'id': 'b1', 'text': '失败批次的原始正文'},
          ],
        });
      }
      return _json(
        _detail(
          jobs: [
            {
              'id': 'j1',
              'status': 'succeeded',
              'chapter_id': null,
              'verified_count': 21,
              'candidate_count': 30,
              'total_batches': 18,
              'completed_batches': 17,
              'incomplete_batches': 1,
              'batches': [_incompleteBatch],
            },
          ],
        ),
      );
    });
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: OrganizationPage(library: library, documentId: 'document-1'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('全文 18 批，完成 17 批，1 批未完成'), findsOneWidget);
    expect(find.text('共 30 条建议，核对通过 21 条（70%），待核对 9 条'), findsOneWidget);
    expect(find.text('第 3 章 检索 · 第 2 批（全文第 10 批）'), findsOneWidget);
    expect(find.text('生成建议 · 引用了 13 个事实，上限为 12 个'), findsOneWidget);
    await _tap(tester, find.text('批次原文 · 第 1 块 · 第 3–7 字符'));
    expect(contentRequests, 1);
    expect(find.text('失败批次的原始正文'), findsOneWidget);
  });

  testWidgets('mobile refresh distinguishes 0 percent from zero suggestions', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var candidates = 2;
    final library = _library(
      (req) async => _json(
        _detail(
          jobs: [
            {
              'id': 'j1',
              'status': 'succeeded',
              'chapter_id': null,
              'verified_count': 0,
              'candidate_count': candidates,
              'total_batches': 10,
              'completed_batches': 9,
              'incomplete_batches': 1,
              'batches': [_incompleteBatch],
            },
          ],
        ),
      ),
    );
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: OrganizationPage(library: library, documentId: 'document-1'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('共 2 条建议，核对通过 0 条（0%），待核对 2 条'), findsOneWidget);
    candidates = 0;
    await _tap(tester, find.byTooltip('刷新整理结果'));
    expect(find.text('共 0 条建议，无建议可核对'), findsOneWidget);
    expect(find.textContaining('（0%）'), findsNothing);
    expect(find.text('全文 10 批，完成 9 批，1 批未完成'), findsOneWidget);
    expect(find.text('生成建议 · 引用了 13 个事实，上限为 12 个'), findsOneWidget);
  });

  testWidgets(
    'running whole-document job updates batch coverage while polling',
    (tester) async {
      const runningJob = {
        'id': 'j1',
        'status': 'running',
        'chapter_id': null,
        'total_batches': 18,
        'completed_batches': 9,
        'incomplete_batches': 0,
      };
      final library = _library((req) async {
        if (req.url.path.endsWith('/jobs/j1')) {
          return _json({
            ...runningJob,
            'incomplete_batches': 1,
            'batches': [_incompleteBatch],
          });
        }
        return _json(_detail(jobs: [runningJob]));
      });
      addTearDown(library.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: OrganizationPage(library: library, documentId: 'document-1'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('全文 18 批，完成 9 批，0 批未完成'), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(find.text('全文 18 批，完成 9 批，1 批未完成'), findsOneWidget);
      expect(find.text('生成建议 · 引用了 13 个事实，上限为 12 个'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('deleted batch history keeps its reason without a source link', (
    tester,
  ) async {
    final library = _library(
      (req) async => _json(
        _detail(
          document: {..._document, 'deleted': true},
          jobs: [
            {
              'id': 'j1',
              'status': 'succeeded',
              'chapter_id': null,
              'verified_count': 0,
              'candidate_count': 0,
              'total_batches': 10,
              'completed_batches': 9,
              'incomplete_batches': 1,
              'batches': [_incompleteBatch],
            },
          ],
        ),
      ),
    );
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: OrganizationPage(library: library, documentId: 'document-1'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('生成建议 · 引用了 13 个事实，上限为 12 个'), findsOneWidget);
    const source = '来源已失效 · 第 1 块 · 第 3–7 字符';
    expect(find.text(source), findsOneWidget);
    expect(find.widgetWithText(TextButton, source), findsNothing);
  });

  testWidgets('unverified deleted source cannot be opened', (tester) async {
    var contentRequests = 0;
    final library = _library((req) async {
      if (req.url.path.endsWith('/content')) contentRequests++;
      return _json(
        _detail(
          suggestions: [
            {
              ..._suggestion(
                'u3',
                '不能确认的内容',
                sources: [
                  {..._source, 'available': false},
                ],
              ),
              'verification_status': 'unverified',
            },
          ],
        ),
      );
    });
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: OrganizationPage(library: library, documentId: 'document-1'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('来源已失效'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '来源已失效'), findsNothing);
    expect(contentRequests, 0);
  });

  testWidgets('unknown verification status cannot be accepted', (tester) async {
    final library = _library(
      (req) async => _json(
        _detail(
          suggestions: [
            {
              ..._suggestion('u2', '未识别的内容'),
              'verification_status': 'future-status',
            },
          ],
        ),
      ),
    );
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: OrganizationPage(library: library, documentId: 'document-1'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('待核对原文'), findsOneWidget);
    expect(find.text('未识别的内容'), findsNothing);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '接受'))
          .onPressed,
      isNull,
    );
  });

  testWidgets(
    'shows per-job verification counts only for complete valid summaries',
    (tester) async {
      var includeCounts = true;
      final library = _library(
        (req) async => _json(
          _detail(
            jobs: [
              {
                'id': 'j1',
                'status': 'succeeded',
                'chapter_id': null,
                if (includeCounts) ...{
                  'verified_count': 8,
                  'candidate_count': 10,
                },
              },
            ],
          ),
        ),
      );
      addTearDown(library.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: OrganizationPage(library: library, documentId: 'document-1'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('建议核对：已通过 8/10，待核对 2'), findsOneWidget);
      includeCounts = false;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(
        MaterialApp(
          home: OrganizationPage(library: library, documentId: 'document-1'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('建议核对：'), findsNothing);
    },
  );

  testWidgets(
    'unverified suggestion only exposes source and cannot be accepted',
    (tester) async {
      var contentRequests = 0;
      final library = _library((req) async {
        if (req.url.path.endsWith('/content')) {
          contentRequests++;
          expect(req.url.queryParameters['blockId'], 'b1');
          return _json({
            'items': [
              {'id': 'b1', 'text': '原文中的事实'},
            ],
          });
        }
        return _json(
          _detail(
            suggestions: [
              {
                ..._suggestion('u1', '不能确认的标题'),
                'body': '不能确认的模型表述',
                'verification_status': 'unverified',
              },
            ],
          ),
        );
      });
      addTearDown(library.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: OrganizationPage(library: library, documentId: 'document-1'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('待核对原文'), findsOneWidget);
      expect(find.textContaining('该建议尚未通过原文核对'), findsOneWidget);
      expect(find.text('不能确认的标题'), findsNothing);
      expect(find.text('不能确认的模型表述'), findsNothing);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '接受'))
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<OutlinedButton>(
              find.widgetWithText(OutlinedButton, '修改后确认'),
            )
            .onPressed,
        isNull,
      );
      await _tap(tester, find.textContaining('待核对出处'));
      expect(contentRequests, 1);
      expect(find.text('原文中的事实'), findsOneWidget);
    },
  );

  testWidgets(
    'library entry uses manual generation and AI chapters for browsing',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var started = false, completed = false, reviewed = false;
      var failDetailOnce = false;
      var detailReads = 0, jobReads = 0;
      final library = _library((req) async {
        if (req.url.path.endsWith('/organization')) {
          return _json({
            'items': [_document],
          });
        }
        if (req.method == 'POST') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          expect(body['chapter_id'], isNull);
          expect(body['request_id'], isA<String>());
          started = true;
          return _json({'id': 'j1', 'status': 'queued', 'chapter_id': null});
        }
        if (req.method == 'PATCH') {
          expect(req.url.path, endsWith('/suggestions/c1'));
          expect(jsonDecode(req.body), {'action': 'accept'});
          reviewed = true;
          return _json({});
        }
        if (!req.url.path.contains('/organization/')) {
          return _json({'items': [], 'total': 0});
        }
        if (req.url.path.endsWith('/jobs/j1')) {
          jobReads++;
          return _json({
            'id': 'j1',
            'status': completed ? 'succeeded' : 'running',
            'chapter_id': null,
          });
        }
        detailReads++;
        if (failDetailOnce) {
          failDetailOnce = false;
          return _json({
            'error': {'message': '整理详情暂时无法读取'},
          }, 503);
        }
        return _json(
          _detail(
            jobs: [
              if (started)
                {
                  'id': 'j1',
                  'status': completed ? 'succeeded' : 'running',
                  'chapter_id': null,
                },
            ],
            suggestions: [
              if (completed) ...[
                _suggestion(
                  'c1',
                  '优化方法',
                  kind: 'chapter',
                  status: reviewed ? 'accepted' : 'pending',
                ),
                _suggestion('p1', '梯度下降', chapterId: 'c1'),
              ],
            ],
          ),
        );
      });
      addTearDown(library.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LibraryPane(controller: library, onClose: () {}),
          ),
        ),
      );
      await _tap(tester, find.text('知识整理'));
      await _tap(tester, find.text('优化讲义'));
      expect(started, isFalse);
      expect(find.textContaining('没有可识别的原文章节'), findsOneWidget);
      await _tap(tester, find.text('开始整理'));
      expect(started, isTrue);
      expect(find.text('等待整理'), findsOneWidget);
      final readsBeforePoll = detailReads;
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(detailReads, readsBeforePoll);
      expect(jobReads, 1);
      expect(find.textContaining('正在整理'), findsOneWidget);
      completed = true;
      failDetailOnce = true;
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(jobReads, 2);
      expect(detailReads, readsBeforePoll + 1);
      expect(find.text('正在同步整理结果…'), findsOneWidget);
      expect(find.text('整理详情暂时无法读取'), findsOneWidget);
      expect(find.text('暂无待审核的建议。'), findsNothing);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '开始整理'))
            .onPressed,
        isNull,
      );
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(jobReads, 2);
      expect(detailReads, readsBeforePoll + 2);
      expect(find.text('优化方法'), findsOneWidget);
      final chapterCard = find.byKey(const ValueKey('c1'));
      await _tap(
        tester,
        find.descendant(of: chapterCard, matching: find.text('接受')),
      );
      expect(reviewed, isTrue);
      await _tap(tester, find.text('已确认'));
      expect(find.text('优化方法'), findsOneWidget);
      expect(find.text('按章节查看'), findsOneWidget);
      final readsAfterCompletion = detailReads;
      await tester.pump(const Duration(seconds: 5));
      expect(detailReads, readsAfterCompletion);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'original chapter selection and evidence edits work at desktop width',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      Map<String, dynamic>? selection, review;
      String? openedBlock;
      final library = _library((req) async {
        if (req.method == 'POST') {
          selection = jsonDecode(req.body) as Map<String, dynamic>;
          return _json({
            'id': 'j1',
            'status': 'failed',
            'chapter_id': 'chapter-2',
            'message': '受控失败',
          });
        }
        if (req.method == 'PATCH') {
          review = jsonDecode(req.body) as Map<String, dynamic>;
          return _json({});
        }
        if (req.url.path.endsWith('/content')) {
          openedBlock = req.url.queryParameters['blockId'];
          return _json({
            'items': [
              {'id': 'b1', 'text': '原文：每一步沿负梯度更新参数。'},
            ],
          });
        }
        return _json(
          _detail(
            chapters: [
              {
                'id': 'chapter-1',
                'title': '边界不明',
                'level': 1,
                'available': false,
              },
              {
                'id': 'chapter-2',
                'title': '梯度下降',
                'level': 1,
                'available': true,
              },
            ],
            jobs: [
              if (selection != null)
                {
                  'id': 'j1',
                  'status': 'failed',
                  'chapter_id': 'chapter-2',
                  'message': '受控失败',
                },
            ],
            suggestions: [
              _suggestion(
                'p1',
                '更新规则',
                chapterId: 'chapter-2',
                status: review == null ? 'pending' : 'accepted',
              ),
              _suggestion('p2', '梯度', status: 'accepted'),
              _suggestion(
                'r1',
                '理解顺序',
                kind: 'relation',
                relation: {
                  'type': 'prerequisite',
                  'from': 'p2',
                  'to': 'p1',
                  'from_title': '梯度',
                  'to_title': '更新规则',
                },
              ),
            ],
          ),
        );
      });
      addTearDown(library.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: OrganizationPage(library: library, documentId: 'document-1'),
        ),
      );
      await tester.pumpAndSettle();
      expect(selection, isNull);
      expect(find.text('原文目录'), findsOneWidget);
      expect(find.textContaining('部分章节边界无法确认'), findsOneWidget);
      expect(find.byKey(const ValueKey('r1')), findsOneWidget);
      final relationship = find.byKey(const ValueKey('r1'));
      final acceptRelation = find.descendant(
        of: relationship,
        matching: find.widgetWithText(FilledButton, '接受'),
      );
      expect(tester.widget<FilledButton>(acceptRelation).onPressed, isNull);

      await _tap(tester, find.text('整份资料'));
      await _tap(tester, find.text('梯度下降').last);
      await _tap(tester, find.text('开始整理'));
      expect(selection?['chapter_id'], 'chapter-2');
      expect(find.text('受控失败'), findsOneWidget);

      final point = find.byKey(const ValueKey('p1'));
      await _tap(
        tester,
        find.descendant(of: point, matching: find.text('修改后确认')),
      );
      await _tap(tester, find.byType(Checkbox));
      expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isTrue);
      await tester.enterText(find.widgetWithText(TextField, '内容'), '沿负梯度更新');
      await tester.pump();
      expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isFalse);
      await tester.enterText(
        find.widgetWithText(TextField, '个人补充'),
        '我可以用小样本验证',
      );
      await _tap(tester, find.text('查看原文'));
      expect(openedBlock, 'b1');
      expect(find.text('原文：每一步沿负梯度更新参数。'), findsOneWidget);
      await _tap(tester, find.text('返回审核'));
      expect(find.text('沿负梯度更新'), findsOneWidget);
      await _tap(tester, find.byType(Checkbox));
      await _tap(tester, find.text('确认修改'));
      expect(review, {
        'action': 'edit',
        'title': '更新规则',
        'body': '沿负梯度更新',
        'personal_note': '我可以用小样本验证',
        'evidence_ids': ['b1'],
      });
      expect(tester.widget<FilledButton>(acceptRelation).onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'deleted results are discoverable and their sources cannot open',
    (tester) async {
      final deletedDocument = {..._document, 'deleted': true};
      var contentRequests = 0;
      final library = _library((req) async {
        if (req.url.path.endsWith('/organization'))
          return _json({
            'items': [deletedDocument],
          });
        if (req.url.path.endsWith('/content')) contentRequests++;
        return _json(
          _detail(
            document: deletedDocument,
            suggestions: [
              _suggestion(
                'p1',
                '仍可回看的知识点',
                status: 'accepted',
                sources: [
                  {..._source, 'available': false},
                ],
              ),
            ],
          ),
        );
      });
      addTearDown(library.dispose);
      await tester.pumpWidget(
        MaterialApp(home: OrganizationPage(library: library)),
      );
      await tester.pumpAndSettle();
      await _tap(tester, find.text('优化讲义'));
      expect(find.text('仍可回看的知识点'), findsOneWidget);
      expect(find.textContaining('来源已失效'), findsOneWidget);
      expect(find.text('开始整理'), findsNothing);
      expect(contentRequests, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('partial classification edit keeps untouched current fields', (
    tester,
  ) async {
    Map<String, dynamic>? review;
    final library = _library((req) async {
      if (req.method == 'PATCH') {
        review = jsonDecode(req.body) as Map<String, dynamic>;
        return _json({});
      }
      return _json(
        _detail(
          document: {
            ..._document,
            'subject': '旧学科',
            'course': '当前课程',
            'topic': '当前主题',
          },
          suggestions: [
            if (review == null)
              {
                ..._suggestion(
                  'classification-1',
                  '更新分类',
                  kind: 'classification',
                ),
                'classification': {'subject': '数学'},
              },
          ],
        ),
      );
    });
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: OrganizationPage(library: library, documentId: 'document-1'),
      ),
    );
    await tester.pumpAndSettle();
    await _tap(tester, find.text('修改后确认'));
    expect(find.text('数学'), findsOneWidget);
    expect(find.text('当前课程'), findsOneWidget);
    expect(find.text('当前主题'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, '主题'), '');
    await _tap(tester, find.text('确认修改'));
    expect(review, {
      'action': 'edit',
      'classification': {'subject': '数学', 'topic': ''},
    });
  });

  testWidgets(
    'evidence links appear beside their claims and all chapter memberships are filterable',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final library = _library(
        (req) async => _json(
          _detail(
            chapters: [
              {
                'id': 'chapter-1',
                'title': '第一章',
                'level': 1,
                'available': true,
              },
              {
                'id': 'chapter-2',
                'title': '第二章',
                'level': 1,
                'available': true,
              },
            ],
            suggestions: [
              {
                ..._suggestion(
                  'p1',
                  '归并后的条目',
                  chapterId: 'chapter-1',
                  sources: [
                    {
                      ..._source,
                      'claim_indices': [0],
                    },
                    {
                      ..._source,
                      'block_id': 'b2',
                      'locator': {'kind': 'markdown', 'block': 2},
                      'claim_indices': [1],
                    },
                  ],
                ),
                'body': '第一项内容\n第二项内容',
                'chapter_ids': ['chapter-1', 'chapter-2'],
              },
            ],
          ),
        ),
      );
      addTearDown(library.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: OrganizationPage(library: library, documentId: 'document-1'),
        ),
      );
      await tester.pumpAndSettle();
      await _tap(tester, find.text('全部章节'));
      await _tap(tester, find.text('第二章').last);
      final firstClaim = find.text('第一项内容');
      final secondClaim = find.text('第二项内容');
      final firstSource = find.text('原文依据 · 第 1 块');
      final secondSource = find.text('原文依据 · 第 2 块');
      expect(find.text('知识点 · 第一章 · 第二章'), findsOneWidget);
      expect(
        tester.getTopLeft(firstSource).dy,
        greaterThan(tester.getTopLeft(firstClaim).dy),
      );
      expect(
        tester.getTopLeft(firstSource).dy,
        lessThan(tester.getTopLeft(secondClaim).dy),
      );
      expect(
        tester.getTopLeft(secondSource).dy,
        greaterThan(tester.getTopLeft(secondClaim).dy),
      );
    },
  );

  testWidgets(
    'relation edit supports changing type and independently selecting or swapping endpoints',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      Map<String, dynamic>? review;
      final library = _library((req) async {
        if (req.method == 'PATCH') {
          review = jsonDecode(req.body) as Map<String, dynamic>;
          return _json({});
        }
        return _json(
          _detail(
            suggestions: [
              _suggestion('p1', '梯度', status: 'accepted'),
              _suggestion('p2', '学习率', status: 'accepted'),
              _suggestion('p3', '更新规则', status: 'pending'),
              if (review == null)
                _suggestion(
                  'r1',
                  '联系',
                  kind: 'relation',
                  relation: {
                    'type': 'prerequisite',
                    'from': 'p1',
                    'to': 'p3',
                    'from_title': '梯度',
                    'to_title': '更新规则',
                  },
                ),
            ],
          ),
        );
      });
      addTearDown(library.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: OrganizationPage(library: library, documentId: 'document-1'),
        ),
      );
      await tester.pumpAndSettle();
      final relation = find.byKey(const ValueKey('r1'));
      final accept = find.descendant(
        of: relation,
        matching: find.widgetWithText(FilledButton, '接受'),
      );
      expect(tester.widget<FilledButton>(accept).onPressed, isNull);
      await _tap(
        tester,
        find.descendant(of: relation, matching: find.text('修改后确认')),
      );
      final titleField = tester.widget<TextField>(
        find.widgetWithText(TextField, '标题'),
      );
      expect(titleField.maxLength, 240);
      await _tap(tester, find.text('前置于').last);
      await _tap(tester, find.text('包含').last);
      await _tap(
        tester,
        find.ancestor(
          of: find.text('请选择'),
          matching: find.byType(DropdownButton<String>),
        ),
      );
      await _tap(tester, find.text('学习率').last);
      await _tap(tester, find.byType(Checkbox));
      await _tap(tester, find.text('交换两端'));
      await _tap(tester, find.text('确认修改'));
      expect(review, isNull);
      expect(find.text('请更新或清空旧说明，使它与修改后的关系一致。'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, '内容'), '已核对新关系说明');
      await _tap(tester, find.text('确认修改'));
      expect(review?['relation'], {
        'type': 'contains',
        'from': 'p2',
        'to': 'p1',
      });
      expect(review?['body'], '已核对新关系说明');
      expect(review?['evidence_ids'], isEmpty);
    },
  );

  testWidgets('a personal-note-only edit retains existing evidence', (
    tester,
  ) async {
    Map<String, dynamic>? review;
    final library = _library((req) async {
      if (req.method == 'PATCH') {
        review = jsonDecode(req.body) as Map<String, dynamic>;
        return _json({});
      }
      return _json(
        _detail(
          suggestions: [
            _suggestion(
              'p1',
              '知识要点',
              status: review == null ? 'pending' : 'accepted',
            ),
          ],
        ),
      );
    });
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: OrganizationPage(library: library, documentId: 'document-1'),
      ),
    );
    await tester.pumpAndSettle();
    await _tap(tester, find.text('修改后确认'));
    await tester.enterText(find.widgetWithText(TextField, '个人补充'), '笔记');
    await _tap(tester, find.text('确认修改'));
    expect(review?['personal_note'], '笔记');
    expect(review?.containsKey('evidence_ids'), isFalse);
    await _tap(tester, find.text('已确认'));
    expect(find.text('原文依据 · 第 1 块'), findsOneWidget);
  });
}
