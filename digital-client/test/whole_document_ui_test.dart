import 'dart:convert';

import 'package:digital_companion_demo/demo_controller.dart';
import 'package:digital_companion_demo/learning/suggestion.dart';
import 'package:digital_companion_demo/learning/whole_document_page.dart';
import 'package:digital_companion_demo/library/controller.dart';
import 'package:digital_companion_demo/library/source_location.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import 'demo_controller_test.dart' as fixture;

http.Response _json(Object data, [int status = 200]) => http.Response(
  jsonEncode(data),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

const _question = {'id': 'third', 'type': '概念', 'number': 3, 'text': '为什么要复核？'};
const _counts = {
  '概念': {'completed': 1, 'total': 1},
  '业务运用': {'completed': 1, 'total': 2},
  '取舍权衡': {'completed': 1, 'total': 1},
  '成本风险': {'completed': 0, 'total': 1},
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
          ),
        ),
      );
      await tester.pumpWidget(pane());
      await _settle(tester);
      expect(requests, isEmpty);
      expect(find.text('已评阅 2 / 5'), findsOneWidget);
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
      expect(requests.single['text'], '避免重计');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(pane());
      await _settle(tester);
      expect(requests, hasLength(1));
      expect(find.text('已提交 · 避免重计'), findsOneWidget);
      await tester.tap(find.text('重试评阅'));
      await _settle(tester);
      expect(requests.last['action'], 'document-retry');
      expect(requests.last['question_id'], 'third');
      expect(requests.last.containsKey('text'), isFalse);
      expect(find.text('本题反馈'), findsOneWidget);
      expect(find.text('参考答案 · 复核可以避免重计'), findsOneWidget);
      expect(find.text('已评阅 3 / 5'), findsOneWidget);
      expect(find.text('选择下一题'), findsOneWidget);
      await tester.tap(find.text('选择下一题'));
      await _settle(tester);
      final finished = find.widgetWithText(OutlinedButton, '概念 1 / 1 · 已完成');
      expect(tester.widget<OutlinedButton>(finished).onPressed, isNull);
      expect(find.text('取舍权衡 1 / 1 · 已完成'), findsOneWidget);
      expect(find.text('成本风险 0 / 1'), findsOneWidget);
      await tester.tap(find.text('业务运用 1 / 2'));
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
      final start = find.widgetWithText(FilledButton, '学完了，开始考核');
      for (final message in messages) {
        expect(tester.widget<FilledButton>(start).onPressed, isNotNull);
        await tester.tap(start);
        await _settle(tester);
        expect(find.text(message), findsOneWidget);
        expect(find.text('学习规划'), findsOneWidget);
      }
      expect(revisions, [1, 1, 2]);
      expect(find.text('来源已失效 · 可回看已保存的记录'), findsOneWidget);
      expect(tester.widget<FilledButton>(start).onPressed, isNull);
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
    await tester.tap(find.text('重试评阅'));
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
    'assessment dictation fills the current field after completion without submitting',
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
      socket.event(demo, 'asr.final', {'text': transcript});
      await _settle(tester);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      socket.event(demo, 'turn.completed');
      await _settle(tester);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        transcript,
      );
      expect(demo.messages, isEmpty);
      expect(actions, isEmpty);
      expect(
        socket.commands.where((command) => command['event'] == 'voice.start'),
        hasLength(1),
      );
      socket.event(demo, 'asr.final', {'text': '迟到转写'}, oldTurn);
      await _settle(tester);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        transcript,
      );
      await tester.enterText(find.byType(TextField), '复核可避免重计');
      final submit = find.text('提交答案');
      await tester.ensureVisible(submit);
      await tester.tap(submit);
      await _settle(tester);
      expect(actions.single['text'], '复核可避免重计');
      expect(actions.single['action'], 'document-answer');
      await tester.pumpWidget(const SizedBox.shrink());
      await socket.incoming.close();
      library.dispose();
      demo.dispose();
    },
  );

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
