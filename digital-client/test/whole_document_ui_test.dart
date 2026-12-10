import 'dart:async';
import 'dart:convert';

import 'package:digital_companion_demo/conversations/journal.dart';
import 'package:digital_companion_demo/conversations/repository.dart';
import 'package:digital_companion_demo/demo_controller.dart';
import 'package:digital_companion_demo/learning/suggestion.dart';
import 'package:digital_companion_demo/learning/whole_document_page.dart';
import 'package:digital_companion_demo/library/controller.dart';
import 'package:digital_companion_demo/library/source_answer.dart';
import 'package:digital_companion_demo/library/source_location.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import 'demo_controller_test.dart' as fixture;

class _OpeningRepository extends Fake
    implements ConversationRepository, WholeDocumentOpeningStorage {
  String? receipt = 'first';

  @override
  Future<String?> displayedOpening(String recordId) async => receipt;

  @override
  Future<void> saveDisplayedOpening(String recordId, String openingId) async {
    receipt = openingId;
  }

  @override
  Future<void> clearDisplayedOpening(String recordId, String openingId) async {
    if (receipt == openingId) receipt = null;
  }
}

http.Response _json(Object data, [int status = 200]) => http.Response(
  jsonEncode(data),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

const _question = {'id': 'third', 'type': '概念', 'number': 3, 'text': '为什么要复核？'};
const _counts = {
  '概念': {'completed': 1, 'total': 1},
  '业务运用': {'completed': 1, 'total': 3},
  '取舍权衡': {'completed': 1, 'total': 1},
  '成本风险': {'completed': 0, 'total': 0},
};

Map<String, dynamic> _record(
  String phase,
  int rev, {
  Map<String, dynamic> exam = const {},
}) => {
  'id': 'round',
  'document_id': 'material',
  'document_name': '汇总示例',
  'parse_version': 'version',
  'rules_version': '2.8',
  'source_available': true,
  'revision': rev,
  'state': {
    'phase': phase,
    'assessment': {'current_question': _question, 'completed': 2, ...exam},
  },
};

Future<void> _settle(WidgetTester tester) async {
  await tester.runAsync(fixture.flush);
  await tester.pumpAndSettle();
}

void main() {
  test('learning references show only reliable page and paragraph data', () {
    expect(
      learningSourceLocation({'kind': 'pdf', 'page': 4, 'block': 17}),
      '第 4 页',
    );
    expect(
      learningSourceLocation({
        'kind': 'pdf',
        'page': 4,
        'block': 17,
        'page_paragraph': 2,
      }),
      '第 4 页第 2 段',
    );
    expect(learningSourceLocation({'paragraph': 2, 'block': 17}), '第 2 段');
    expect(learningSourceLocation({'block': 17}), isEmpty);
  });

  testWidgets(
    'restored question submits explicitly and retries the original saved answer',
    (tester) async {
      tester.view.physicalSize = const Size(390, 750);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final requests = <Map<String, dynamic>>[];
      final players = fixture.TestPlayers();
      final spoken = <String>[];
      final snapshots = <Map<String, dynamic>?>[];
      var record = _record('question', 1);
      final client = MockClient((request) async {
        if (request.method == 'GET') return _json(record);
        final body = Map<String, dynamic>.from(jsonDecode(request.body) as Map);
        if (request.url.path.contains('/speech/')) {
          if (request.url.path.endsWith('/render'))
            spoken.add('${body['text']}');
          return fixture.speechResponse(request);
        }
        requests.add(body);
        if (body['action'] == 'document-continue') {
          record = _record(
            'types',
            4,
            exam: {
              'current_question': null,
              'completed': 3,
              'type_counts': _counts,
            },
          );
          return _json({'record': record});
        }
        if (body['action'] == 'document-select') {
          record = _record(
            'question',
            5,
            exam: {
              'completed': 3,
              'current_question': {
                'id': 'fourth',
                'type': body['question_type'],
                'number': 4,
                'text': '在哪一步应用复核？',
              },
            },
          );
          return _json({'record': record});
        }
        if (body['action'] == 'document-answer') {
          record = _record(
            'pending_review',
            2,
            exam: {
              'pending_answer': {
                'question_id': 'third',
                'answer': body['text'],
              },
            },
          );
          return _json({
            'error': {'code': 'UPSTREAM_TIMEOUT', 'message': '评阅超时'},
          }, 504);
        }
        record = _record(
          'feedback',
          3,
          exam: {
            'completed': 3,
            'feedback': {
              'question_id': 'third',
              'answer': '避免重计',
              'rating': '答对',
              'reason': '指出关键风险',
              'reference_answer': '复核可以避免重计',
            },
          },
        );
        return _json({'record': record});
      });
      final library = LibraryController(api: 'http://local', client: client);
      final demo = DemoController(
        recorder: fixture.TestRecorder(),
        createPlayer: players.create,
        client: client,
      )..audioAvailable = false;
      Widget pane() => MaterialApp(
        home: Scaffold(
          body: WholeDocumentLearningPane(
            library: library,
            demo: demo,
            recordId: 'round',
            writable: true,
            inlineSubtitle: true,
            onRecordChanged: snapshots.add,
          ),
        ),
      );
      await tester.pumpWidget(pane());
      await _settle(tester);
      expect(requests, isEmpty);
      expect(find.text('已评阅 2 / 5'), findsOneWidget);
      expect(snapshots.last?['revision'], 1);
      expect(find.text('为什么要复核？'), findsOneWidget);
      expect(find.text('参考答案 · 复核可以避免重计'), findsNothing);
      await tester.tap(find.text('朗读题目'));
      await _settle(tester);
      expect(spoken, [_question['text']]);
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('learning-question-subtitle')),
            )
            .data,
        '为',
      );
      players.positions.add(const Duration(milliseconds: 950));
      await _settle(tester);
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('learning-question-subtitle')),
            )
            .data,
        _question['text'],
      );
      players.complete.add(null);
      await _settle(tester);
      expect(
        find.byKey(const ValueKey('learning-question-subtitle')),
        findsNothing,
      );
      expect(requests, isEmpty);
      await tester.enterText(find.byType(TextField), '避免重计');
      await tester.tap(find.text('提交答案'));
      await _settle(tester);
      expect(find.text('评阅超时'), findsOneWidget);
      expect(find.text('已提交 · 避免重计'), findsOneWidget);
      expect(snapshots.last?['state']['phase'], 'pending_review');
      expect(snapshots.last?['state']['assessment']['completed'], 2);
      expect(requests.single['text'], '避免重计');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(pane());
      await _settle(tester);
      expect(requests, hasLength(1));
      expect(find.text('已提交 · 避免重计'), findsOneWidget);
      await tester.tap(find.text('重试反馈'));
      await _settle(tester);
      expect(requests.last['action'], 'document-retry');
      expect(requests.last['question_id'], 'third');
      expect(requests.last.containsKey('text'), isFalse);
      expect(find.text('本题反馈'), findsOneWidget);
      expect(find.text('参考答案 · 复核可以避免重计'), findsOneWidget);
      expect(find.text('已评阅 3 / 5'), findsOneWidget);
      expect(snapshots.last?['state']['assessment']['completed'], 3);
      expect(find.text('选择下一题'), findsOneWidget);
      await tester.tap(find.text('选择下一题'));
      await _settle(tester);
      final finished = find.widgetWithText(OutlinedButton, '概念 1 / 1 · 已完成');
      expect(tester.widget<OutlinedButton>(finished).onPressed, isNull);
      expect(find.text('取舍权衡 1 / 1 · 已完成'), findsOneWidget);
      final unavailable = find.widgetWithText(OutlinedButton, '成本风险 · 本轮无题');
      expect(tester.widget<OutlinedButton>(unavailable).onPressed, isNull);
      await tester.tap(find.text('业务运用 1 / 3'));
      await _settle(tester);
      expect(requests.last['question_type'], '业务运用');
      expect(find.text('在哪一步应用复核？'), findsOneWidget);
      expect(find.text('为什么要复核？'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      library.dispose();
      demo.dispose();
    },
  );

  testWidgets(
    'assessment keeps missing evidence, revision conflicts and source invalidation distinct',
    (tester) async {
      const messages = ['原文依据不足，无法生成完整考核', '学习进度已更新，请刷新后重试', '学习资料已失效'];
      final revisions = <int>[];
      var record = _record('study', 1);
      final client = MockClient((request) async {
        if (request.method == 'GET') return _json(record);
        final body = jsonDecode(request.body) as Map;
        expect(body['action'], 'document-assessment');
        final attempt = revisions.length;
        revisions.add(body['revision'] as int);
        if (attempt == 1) record = _record('study', 2);
        if (attempt == 2) record = {...record, 'source_available': false};
        return _json({
          'error': {'message': messages[attempt]},
        }, attempt == 0 ? 422 : 409);
      });
      final library = LibraryController(api: 'http://local', client: client);
      final demo = DemoController(recorder: fixture.TestRecorder());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WholeDocumentLearningPane(
              library: library,
              demo: demo,
              recordId: 'round',
              writable: true,
            ),
          ),
        ),
      );
      await _settle(tester);
      var start = find.widgetWithText(FilledButton, '学完了，开始考核');
      for (final message in messages) {
        expect(tester.widget<FilledButton>(start).onPressed, isNotNull);
        await tester.tap(start);
        await _settle(tester);
        expect(find.text(message), findsOneWidget);
        expect(find.text('学习规划'), findsOneWidget);
        start = find.widgetWithText(FilledButton, '重试出题');
      }
      expect(revisions, [1, 1, 2]);
      expect(find.text('来源已失效 · 可回看已保存的记录'), findsOneWidget);
      expect(tester.widget<FilledButton>(start).onPressed, isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      library.dispose();
      demo.dispose();
    },
  );

  for (final (width, height, keyboardHeight, textScale) in [
    (844.0, 490.0, 240.0, 1.0),
    (320.0, 568.0, 240.0, 2.0),
    (390.0, 644.0, 440.0, 1.0),
  ]) {
    testWidgets(
      'focused answer and submit fit $width × $keyboardHeight at scale $textScale',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = Size(width, height);
        addTearDown(tester.view.reset);
        final actions = <Map<String, dynamic>>[];
        final client = MockClient((request) async {
          if (request.method == 'GET') return _json(_record('question', 1));
          actions.add(jsonDecode(request.body) as Map<String, dynamic>);
          return _json({'record': _record('feedback', 2)});
        });
        final library = LibraryController(api: 'http://local', client: client);
        final demo = DemoController(
          recorder: fixture.TestRecorder(),
          client: client,
        )..audioAvailable = true;
        await tester.pumpWidget(
          MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(textScale)),
              child: child!,
            ),
            home: Scaffold(
              body: Column(
                children: [
                  const SizedBox(height: 100), // App bar and workspace tabs.
                  Expanded(
                    child: WholeDocumentLearningPane(
                      library: library,
                      demo: demo,
                      recordId: 'round',
                      writable: true,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await _settle(tester);
        final field = find.byType(TextField);
        final editable = find.byType(EditableText);
        await tester.ensureVisible(field);
        await tester.pumpAndSettle();
        await tester.tap(field);
        await tester.pumpAndSettle();
        expect(
          tester.widget<EditableText>(editable).focusNode.hasFocus,
          isTrue,
        );

        tester.view.viewInsets = FakeViewPadding(
          bottom: height - keyboardHeight,
        );
        await tester.pumpAndSettle();
        expect(
          tester.widget<EditableText>(editable).focusNode.hasFocus,
          isTrue,
        );
        const draft = '先查明复核范围\n比较两次汇总结果\n记录差异避免重计';
        await tester.enterText(field, draft);
        await tester.pumpAndSettle();

        final submit = find.widgetWithText(FilledButton, '提交答案');
        expect(submit.hitTestable(), findsOneWidget);
        expect(tester.getSize(submit).height, greaterThanOrEqualTo(44));
        expect(
          tester.getRect(submit).bottom,
          lessThanOrEqualTo(keyboardHeight),
        );
        expect(tester.takeException(), isNull);
        await tester.tap(submit);
        await _settle(tester);
        expect(actions.single['text'], draft);
        expect(actions.single['question_id'], 'third');
        await tester.pumpWidget(const SizedBox.shrink());
        library.dispose();
        demo.dispose();
      },
    );
  }

  testWidgets(
    'assessment can stop and entering a question clears visible citations',
    (tester) async {
      final source = {'document_id': 'material', 'document_name': '汇总示例'};
      final notifications = <List<Map<String, dynamic>>>[];
      final stopped = <String>[];
      var record = _record('study', 1);
      late String operation;
      final inFlight = Completer<http.Response>();
      var attempts = 0;
      final client = MockClient((request) async {
        if (request.method == 'GET') return _json(record);
        final body = jsonDecode(request.body) as Map;
        if (request.url.path.endsWith('/cancel')) {
          stopped.add(body['operation_id'] as String);
          return _json({});
        }
        switch (body['action']) {
          case 'document-ask':
            return _json({
              'record': record,
              'message': {
                'assistant_text': '先检查是否重复。',
                'citations': [source],
              },
            });
          case 'document-assessment':
            if (attempts++ == 0) {
              operation = body['operation_id'] as String;
              return inFlight.future;
            }
            record = _record('question', 2);
            return _json({'record': record});
          default:
            return _json({});
        }
      });
      final library = LibraryController(api: 'http://local', client: client);
      final demo = DemoController(recorder: fixture.TestRecorder());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WholeDocumentLearningPane(
              library: library,
              demo: demo,
              recordId: 'round',
              writable: true,
              onSourcesChanged: notifications.add,
            ),
          ),
        ),
      );
      await _settle(tester);
      await tester.enterText(find.byType(TextField), '先做什么？');
      await tester.tap(find.text('提问'));
      await _settle(tester);
      expect(notifications.last, [source]);
      final start = find.text('学完了，开始考核');
      await tester.tap(start);
      await _settle(tester);
      expect(find.text('正在根据《汇总示例》出题'), findsOneWidget);
      expect(notifications.last, isEmpty);
      await tester.tap(find.text('停止出题'));
      await _settle(tester);
      expect(stopped, [operation]);
      expect(notifications.last, [source]);
      inFlight.complete(_json({'record': _record('types', 2)}));
      await _settle(tester);
      expect(find.text('学习规划'), findsOneWidget);
      await tester.tap(start);
      await _settle(tester);
      expect(find.text('考核作答'), findsOneWidget);
      expect(notifications.last, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      library.dispose();
      demo.dispose();
    },
  );

  testWidgets('stable retry plays only the first saved feedback', (
    tester,
  ) async {
    final requests = <Map<String, dynamic>>[];
    final spoken = <String>[];
    var record = _record(
      'pending_review',
      2,
      exam: {
        'pending_answer': {
          'question_id': 'third',
          'answer': '避免重计',
          'operation_id': 'original-op',
        },
      },
    );
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/speech/render')) {
        spoken.add((jsonDecode(request.body) as Map)['text'] as String);
        return fixture.speechResponse(request);
      }
      if (request.method == 'GET') return _json(record);
      final body = Map<String, dynamic>.from(jsonDecode(request.body) as Map);
      requests.add(body);
      record = _record(
        'feedback',
        3,
        exam: {
          'completed': 3,
          'feedback': {
            'question_id': 'third',
            'feedback_id': 'feedback-id',
            'rating': '答对',
            'reason': '指出关键风险',
            'reference_answer': '复核可以避免重计',
          },
        },
      );
      return _json({
        'record': record,
        'assessment_receipt': {
          'status': 'saved',
          'auto_play': true,
          'operation_id': 'original-op',
          'question_id': 'third',
          'feedback_id': 'feedback-id',
        },
      });
    });
    final players = fixture.TestPlayers();
    final demo = DemoController(
      client: client,
      recorder: fixture.TestRecorder(),
      createPlayer: players.create,
    );
    final library = LibraryController(api: 'http://local', client: client);
    Widget pane() => MaterialApp(
      home: WholeDocumentLearningPane(
        library: library,
        demo: demo,
        recordId: 'round',
        writable: true,
      ),
    );
    await tester.pumpWidget(pane());
    await _settle(tester);
    expect(spoken, isEmpty);
    await tester.tap(find.text('重试反馈'));
    await _settle(tester);
    expect(requests.single, {
      'revision': 2,
      'operation_id': 'original-op',
      'action': 'document-answer',
      'question_id': 'third',
      'text': '避免重计',
      'retry_pending': true,
    });
    expect(spoken, ['评阅结果：答对。理由：指出关键风险。参考答案：复核可以避免重计']);
    expect(players.plays, 1);
    players.complete.add(null);
    await _settle(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(pane());
    await _settle(tester);
    expect(spoken, hasLength(1));
    expect(find.text('参考答案 · 复核可以避免重计'), findsOneWidget);
    await tester.tap(find.text('朗读反馈'));
    await _settle(tester);
    expect(spoken, hasLength(2));
    expect(spoken.last, spoken.first);
    players.complete.add(null);
    await _settle(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    library.dispose();
    demo.dispose();
  });

  testWidgets(
    'assessment dictation fills the shared stage field without submitting',
    (tester) async {
      final socket = fixture.TestSocket();
      final actions = <Map<String, dynamic>>[];
      final client = MockClient((request) async {
        if (request.method == 'GET') return _json(_record('question', 2));
        actions.add(Map<String, dynamic>.from(jsonDecode(request.body) as Map));
        return _json({'record': _record('question', 2)});
      });
      final library = LibraryController(api: 'http://local', client: client);
      final demo = DemoController(
        recorder: fixture.TestRecorder(),
        connect: (_) => socket,
      );
      final stage = GlobalKey<WholeDocumentLearningPaneState>();
      final input = TextEditingController();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                Expanded(
                  child: WholeDocumentLearningPane(
                    key: stage,
                    library: library,
                    demo: demo,
                    recordId: 'round',
                    writable: true,
                    stageMode: true,
                  ),
                ),
                TextField(
                  key: const ValueKey('free-composer'),
                  controller: input,
                ),
                TextButton(
                  onPressed: () => stage.currentState!.startVoice(
                    onAnswerTranscript: (text) => input.text = text,
                  ),
                  child: const Text('语音填入作答'),
                ),
                TextButton(
                  onPressed: () =>
                      stage.currentState!.submitFromComposer(input.text),
                  child: const Text('发送'),
                ),
              ],
            ),
          ),
        ),
      );
      await _settle(tester);
      final voice = find.text('语音填入作答');
      await tester.ensureVisible(voice);
      await tester.tap(voice);
      await _settle(tester);
      socket.event(demo, 'session.ready', {
        'capabilities': [
          'sentence_cues',
          'document_qa',
          'assessment_dictation',
        ],
      });
      await _settle(tester);
      final start = socket.commands.last;
      expect(start['event'], 'voice.start');
      expect(start['payload']['dictation'], {
        'record_id': 'round',
        'revision': 2,
        'question_id': 'third',
      });
      expect(start['payload']['history'], isNull);
      final oldTurn = demo.turn;
      const transcript = '这题什么意思？';
      final composer = find.byKey(const ValueKey('free-composer'));
      socket.event(demo, 'asr.final', {'text': transcript});
      await _settle(tester);
      expect(tester.widget<TextField>(composer).controller!.text, isEmpty);
      socket.event(demo, 'turn.completed');
      await _settle(tester);
      expect(tester.widget<TextField>(composer).controller!.text, transcript);
      expect(demo.messages, isEmpty);
      expect(actions, isEmpty);
      expect(
        socket.commands.where((command) => command['event'] == 'voice.start'),
        hasLength(1),
      );
      socket.event(demo, 'asr.final', {'text': '迟到转写'}, oldTurn);
      await _settle(tester);
      expect(tester.widget<TextField>(composer).controller!.text, transcript);
      await tester.enterText(composer, '复核可避免重计');
      await tester.tap(find.text('发送'));
      await _settle(tester);
      expect(actions, isEmpty);
      final submit = find.text('提交答案');
      await tester.ensureVisible(submit);
      await tester.tap(submit);
      await _settle(tester);
      expect(actions.single['text'], '复核可避免重计');
      expect(actions.single['action'], 'document-answer');
      await tester.pumpWidget(const SizedBox.shrink());
      await socket.incoming.close();
      input.dispose();
      library.dispose();
      demo.dispose();
    },
  );

  testWidgets('stage asks, grades and saves mastery through the same session', (
    tester,
  ) async {
    final stage = GlobalKey<WholeDocumentLearningPaneState>();
    final transcripts = <List<Map<String, String>>>[];
    final actions = <String>[];
    var accepted = 0, attempts = 0;
    const explanation = '将汇总结果与明细对照，可以发现重复计入的项目。';
    const explanationLabel = '知识点解释 · $explanation';
    const feedback = {
      'question_id': 'third',
      'rating': '答对',
      'answer': '为了避免重计',
      'reference_answer': '复核能发现重复记录',
      'review_advice': '下次练习独立核对汇总表',
      'material_explanation': explanation,
      'sources': [],
    };
    var record = _record(
      'question',
      1,
      exam: {
        'completed': 4,
        'current_question': {..._question, 'material_explanation': explanation},
      },
    );
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/progress')) {
        return _json({
          'items': [
            {'mark': '部分掌握'},
          ],
        });
      }
      if (request.method == 'GET') return _json(record);
      final body = jsonDecode(request.body) as Map;
      if (request.method == 'PATCH') {
        expect(request.url.path, endsWith('/progress/material/mastery'));
        expect(body, {'mark': '已掌握', 'record_id': 'round'});
        return _json({'mark': '已掌握'});
      }
      actions.add(body['action'] as String);
      switch (body['action']) {
        case 'document-ask':
          if (++attempts == 1) {
            return _json({
              'error': {'message': '请求没有确认'},
            }, 503);
          }
          return _json({
            'record': record,
            'message': {'assistant_text': '请看汇总步骤。'},
          });
        case 'document-answer':
          record = _record(
            'feedback',
            2,
            exam: {'completed': 5, 'feedback': feedback},
          );
          return _json({'record': record});
        case 'document-results':
          record = _record(
            'results',
            3,
            exam: {'completed': 5, 'feedback': feedback},
          );
          return _json({'record': record});
        default:
          throw StateError('Unexpected learning action');
      }
    });
    final library = LibraryController(api: 'http://local', client: client);
    final demo = DemoController(recorder: fixture.TestRecorder());
    await tester.pumpWidget(
      MaterialApp(
        home: WholeDocumentLearningPane(
          key: stage,
          library: library,
          demo: demo,
          recordId: 'round',
          writable: true,
          stageMode: true,
          denseDesktopStage: true,
          onTranscriptChanged: transcripts.add,
        ),
      ),
    );
    await _settle(tester);
    final pane = find.byKey(const ValueKey('learning-stage-pane'));
    expect(tester.widget<Material>(pane).color!.a, closeTo(.88, .001));
    expect(Theme.of(tester.element(pane)).textTheme.bodyMedium?.fontSize, 14);
    expect(find.byType(TextField), findsOneWidget);
    expect(stage.currentState!.answering, true);
    expect(find.text(explanationLabel), findsNothing);
    expect(
      transcripts.last.any(
        (message) => message['content']!.contains(explanation),
      ),
      isFalse,
    );
    await tester.tap(find.text('追问资料'));
    await _settle(tester);
    expect(stage.currentState!.answering, false);
    unawaited(
      stage.currentState!.submitFromComposer(
        '如何复核？',
        onAccepted: () => accepted++,
      ),
    );
    await _settle(tester);
    expect(find.text('请求没有确认'), findsOneWidget);
    expect(accepted, 0);
    unawaited(stage.currentState!.submitFromComposer('如何复核？'));
    await _settle(tester);
    expect(find.text('请看汇总步骤。'), findsOneWidget);
    await tester.tap(find.text('返回作答'));
    await _settle(tester);
    unawaited(
      stage.currentState!.submitFromComposer(
        '为了避免重计',
        onAccepted: () => accepted++,
      ),
    );
    await _settle(tester);
    expect(actions, ['document-ask', 'document-ask']);
    final submit = find.text('提交答案');
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await _settle(tester);
    expect(find.text('复习建议 · 下次练习独立核对汇总表'), findsOneWidget);
    expect(find.text(explanationLabel), findsOneWidget);
    expect(find.byType(SourceReferences), findsNothing);
    expect(accepted, 1);
    final history = transcripts.last.map((message) => message['content']);
    expect(history.any((text) => text!.contains('复习建议 · 下次练习独立核对汇总表')), true);
    expect(history.any((text) => text!.contains(explanationLabel)), isTrue);
    await tester.tap(find.text('查看结果'));
    await _settle(tester);
    expect(
      tester
          .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '部分掌握'))
          .selected,
      true,
    );
    await tester.tap(find.widgetWithText(ChoiceChip, '已掌握'));
    await _settle(tester);
    expect(
      tester
          .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '已掌握'))
          .selected,
      true,
    );
    expect(actions, [
      'document-ask',
      'document-ask',
      'document-answer',
      'document-results',
    ]);
    await tester.pumpWidget(const SizedBox.shrink());
    library.dispose();
    demo.dispose();
  });

  testWidgets('opening a completed material shows its saved results', (
    tester,
  ) async {
    final record = _record('results', 16, exam: {'completed': 5});
    record['status'] = 'finished';
    record['state']['review'] = {'text': '已保存的复习建议'};
    final calls = <String>[];
    final client = MockClient((request) async {
      calls.add('${request.method} ${request.url.path}');
      if (request.url.path.endsWith('/progress')) return _json({'items': []});
      return _json(record);
    });
    final library = LibraryController(api: 'http://local', client: client);
    final demo = DemoController(recorder: fixture.TestRecorder());
    await tester.pumpWidget(
      MaterialApp(
        home: WholeDocumentLearningPane(
          library: library,
          demo: demo,
          recordId: 'round',
          writable: true,
          startRequested: true,
          stageMode: true,
        ),
      ),
    );
    await _settle(tester);
    expect(find.text('已保存的复习建议', findRichText: true), findsOneWidget);
    expect(calls, contains('GET /api/v1/learning/records/round'));
    expect(calls.every((call) => call.startsWith('GET ')), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    library.dispose();
    demo.dispose();
  });

  for (final (phase, stageMode) in [
    ('types', true),
    ('feedback', true),
    ('results', true),
    ('feedback', false),
  ]) {
    testWidgets(
      'recall in $phase is confirmed only when rendered ($stageMode)',
      (tester) async {
        final pane = GlobalKey<WholeDocumentLearningPaneState>();
        final record = _record(phase, 2);
        const text = '我记得你之前说想练习分类汇总。';
        final confirmations = <bool>[];
        final client = MockClient((request) async {
          if (request.method == 'GET') return _json(record);
          if (request.url.path == '/api/v1/memory/recalls/recalled/confirm') {
            confirmations.add(
              find.text(text, findRichText: true).evaluate().isNotEmpty,
            );
            return http.Response('', 204);
          }
          expect((jsonDecode(request.body) as Map)['action'], 'document-ask');
          return _json({
            'record': record,
            'message': {'assistant_text': text, 'recall_receipt': 'recalled'},
          });
        });
        final library = LibraryController(api: 'http://local', client: client);
        final demo = DemoController(
          apiUrl: 'http://local',
          client: client,
          recorder: fixture.TestRecorder(),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: WholeDocumentLearningPane(
              key: pane,
              library: library,
              demo: demo,
              recordId: 'round',
              writable: true,
              stageMode: stageMode,
            ),
          ),
        );
        await _settle(tester);
        await pane.currentState!.submitFromComposer('还记得我的练习计划吗？');
        expect(confirmations, isEmpty);
        await tester.pumpAndSettle();
        expect(
          find.text(text, findRichText: true),
          stageMode ? findsOneWidget : findsNothing,
        );
        expect(confirmations, stageMode ? [true] : isEmpty);
        await tester.pumpWidget(const SizedBox.shrink());
        library.dispose();
        demo.dispose();
      },
    );
  }

  testWidgets('stage narrates the material summary before reading the plan', (
    tester,
  ) async {
    final spoken = <String>[];
    final actions = <String>[];
    final receipts = <String>[];
    final players = fixture.TestPlayers();
    final record = _record('summary', 0);
    final state = record['state'] as Map<String, dynamic>;
    final client = MockClient((request) async {
      if (request.url.path.contains('/speech/')) {
        if (request.url.path.endsWith('/render')) {
          spoken.add((jsonDecode(request.body) as Map)['text'] as String);
        }
        return fixture.speechResponse(request);
      }
      if (request.method == 'GET') return _json(record);
      if (request.url.path.endsWith('/opening/first/confirm')) {
        receipts.add('first');
        record.remove('opening_pending');
        return http.Response('', 204);
      }
      final body = jsonDecode(request.body) as Map;
      final action = body['action'] as String;
      actions.add(action);
      if (action == 'document-summary') {
        expect(body['text'], '练习分类汇总');
        record['revision'] = 1;
        record['opening_pending'] = true;
        state['phase'] = 'plan';
        state['summary'] = {'text': '资料介绍了月度汇总和复核的方法。'};
        return _json({
          'record': record,
          'opening': {
            'id': 'first',
            'daily_material': '今早窗边的光落在那页讲义上。',
            'personalization': '我记得你之前提到过：想先听例子。',
          },
        });
      } else if (action == 'document-plan') {
        expect(body.containsKey('text'), isFalse);
        record['revision'] = 2;
        state['phase'] = 'study';
        state['plan'] = {
          'readings': [
            {'title': '梳理汇总步骤', 'text': '先看原始记录。'},
            {'title': '练习独立复核', 'text': '检查是否重计。'},
          ],
        };
      }
      return _json({'record': record});
    });
    final library = LibraryController(api: 'http://local', client: client);
    final demo = DemoController(
      apiUrl: 'http://local',
      client: client,
      recorder: fixture.TestRecorder(),
      createPlayer: players.create,
      journal: ConversationJournal(
        repository: _OpeningRepository()..receipt = null,
        conversationId: 'learning',
        owner: 'page',
        revision: 0,
        restored: const [],
        learningTopic: ' 练习分类汇总 ',
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: WholeDocumentLearningPane(
          library: library,
          demo: demo,
          recordId: 'round',
          writable: true,
          startRequested: true,
          stageMode: true,
        ),
      ),
    );
    await _settle(tester);
    expect(actions, ['document-summary', 'document-plan']);
    expect(receipts, ['first']);
    expect(find.text('今早窗边的光落在那页讲义上。', findRichText: true), findsOneWidget);
    const opener = '今早窗边的光落在那页讲义上。\n我记得你之前提到过：想先听例子。\n资料介绍了月度汇总和复核的方法。';
    expect(spoken, [opener]);
    expect(find.text('学完了，开始考核').hitTestable(), findsOneWidget);
    players.complete.add(null);
    await _settle(tester);
    expect(spoken, [opener, '学习计划共 2 项。梳理汇总步骤。练习独立复核。']);
    players.complete.add(null);
    await _settle(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    library.dispose();
    demo.dispose();
  });

  testWidgets('only an explicit continuation recovers the pending opening', (
    tester,
  ) async {
    final record = _record('plan', 1);
    final state = record['state'] as Map<String, dynamic>;
    state['summary'] = {'text': '已经保存的资料摘要。'};
    record['opening_pending'] = true;
    const daily = '今天在阅读室找到一张旧便签。';
    final calls = <String>[];
    final client = MockClient((request) async {
      if (request.method == 'GET') return _json(record);
      if (request.url.path.endsWith('/opening/resume')) {
        calls.add('resume');
        return _json({
          'opening': {'id': 'first', 'daily_material': daily},
        });
      }
      if (request.url.path.endsWith('/opening/first/confirm')) {
        calls.add('confirm');
        record.remove('opening_pending');
        return http.Response('', 204);
      }
      calls.add((jsonDecode(request.body) as Map)['action'] as String);
      state['phase'] = 'study';
      record['revision'] = 2;
      return _json({'record': record});
    });
    final library = LibraryController(api: 'http://local', client: client);
    final demo = DemoController(
      apiUrl: 'http://local',
      client: client,
      recorder: fixture.TestRecorder(),
      createPlayer: fixture.TestPlayers().create,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: WholeDocumentLearningPane(
          library: library,
          demo: demo,
          recordId: 'round',
          writable: true,
        ),
      ),
    );
    await _settle(tester);
    expect(calls, isEmpty);
    expect(find.text(daily, findRichText: true), findsNothing);
    await tester.tap(find.text('继续首次开场'));
    await _settle(tester);
    expect(calls, ['resume', 'confirm', 'document-plan']);
    expect(find.text(daily, findRichText: true), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    library.dispose();
    demo.dispose();
  });

  testWidgets('reloaded study pane confirms an opening already displayed', (
    tester,
  ) async {
    final record = _record('study', 2)..['opening_pending'] = true;
    final repository = _OpeningRepository();
    final requests = <String>[];
    final client = MockClient((request) async {
      if (request.method == 'GET') return _json(record);
      requests.add(request.url.path);
      if (request.url.path.endsWith('/opening/first/confirm')) {
        record.remove('opening_pending');
        return http.Response('', 204);
      }
      return _json({}, 404);
    });
    final library = LibraryController(api: 'http://local', client: client);
    final demo = DemoController(
      apiUrl: 'http://local',
      client: client,
      journal: ConversationJournal(
        repository: repository,
        conversationId: 'conversation',
        owner: 'owner',
        revision: 1,
        restored: [],
      ),
      recorder: fixture.TestRecorder(),
      createPlayer: fixture.TestPlayers().create,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: WholeDocumentLearningPane(
          library: library,
          demo: demo,
          recordId: 'round',
          writable: true,
        ),
      ),
    );
    await _settle(tester);
    expect(requests, ['/api/v1/learning/records/round/opening/first/confirm']);
    expect(repository.receipt, isNull);
    expect(find.text('继续首次开场'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    library.dispose();
    demo.dispose();
  });

  testWidgets(
    'mobile recommendation click plays matching first sentence and retains controls on failure',
    (tester) async {
      final spoken = <String>[];
      const first = '今天建议先复习「匹配条件」。';
      final client = MockClient((request) async {
        if (request.url.path.endsWith('speech/render')) {
          spoken.add(jsonDecode(request.body)['text'] as String);
          return _json({
            'error': {'message': '音频失败'},
          }, 503);
        }
        if (request.url.path.endsWith('speech/cancel')) {
          return _json({
            ...Map<String, dynamic>.from(jsonDecode(request.body) as Map),
            'cancelled': true,
          });
        }
        return _json({
          'suggestion': {
            'topic_id': 'topic',
            'topic_name': '匹配条件',
            'document_name': '汇总示例',
            'mode': 'review',
            'speech_text': first,
          },
        });
      });
      final library = LibraryController(api: 'http://local', client: client);
      final demo = DemoController(
        recorder: fixture.TestRecorder(),
        client: client,
      )..audioAvailable = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => LearningSuggestionDialog(
                    library: library,
                    demo: demo,
                    isCurrent: () => true,
                  ),
                ),
                child: const Text('开始学习'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('开始学习'));
      await _settle(tester);
      expect(spoken, [first]);
      expect(find.text(first), findsOneWidget);
      expect(find.text('建议播报未完成，可主动重播。'), findsOneWidget);
      expect(find.text('更换'), findsOneWidget);
      expect(find.text('确认'), findsOneWidget);
      await tester.tap(find.text('重播建议'));
      await _settle(tester);
      expect(spoken, [first, first]);
      await tester.pumpWidget(const SizedBox.shrink());
      library.dispose();
      demo.dispose();
    },
  );
}
