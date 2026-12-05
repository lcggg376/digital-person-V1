import 'dart:async';
import 'dart:convert';

import 'package:digital_companion_demo/demo_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'demo_controller_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'text cancel waits for matching server acknowledgement before new input',
    () async {
      final oldReply = Completer<http.Response>();
      final cancelReply = Completer<http.Response>();
      final requests = <Map<String, dynamic>>[];
      Map<String, dynamic>? cancellation;
      var recallConfirmations = 0;
      var authoredReplies = 0;
      final demo = DemoController(
        recorder: fixture.TestRecorder(),
        createPlayer: fixture.TestPlayer.new,
        client: MockClient((request) {
          if (request.url.path.contains('/memory/recalls/')) {
            recallConfirmations++;
            return Future.value(http.Response('', 204));
          }
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          if (request.url.path.endsWith('/chat/cancel')) {
            cancellation = body;
            return cancelReply.future;
          }
          requests.add(body);
          return requests.length == 1
              ? oldReply.future
              : Future.value(http.Response('{"assistant_text":"new"}', 200));
        }),
      );
      demo.onAuthoredReply = () => authoredReplies++;
      addTearDown(() async {
        demo.dispose();
        await fixture.flush();
      });
      final old = demo.sendText('old');
      await fixture.flush();
      final cancelling = demo.stop();
      await fixture.flush();
      expect(demo.busy, true);
      expect(cancellation, {
        'conversation_id': demo.conversation,
        'turn_id': requests.first['turn_id'],
      });
      await demo.sendText('too early');
      expect(requests, hasLength(1));
      oldReply.complete(
        http.Response(
          '{"assistant_text":"discard","recall_receipt":"discarded-receipt"}',
          200,
        ),
      );
      await old;
      expect(authoredReplies, 0);
      expect(demo.busy, true);
      cancelReply.complete(
        http.Response(jsonEncode({...cancellation!, 'cancelled': true}), 200),
      );
      await cancelling;
      expect(demo.busy, false);
      await demo.sendText('new');
      expect(requests, hasLength(2));
      expect(
        demo.messages.where((m) => m['role'] == 'assistant').single['content'],
        'new',
      );
      expect(recallConfirmations, 0);
      expect(authoredReplies, 1);
    },
  );

  testWidgets('a recall receipt is sent after the accepted reply frame', (
    tester,
  ) async {
    final confirmations = <String>[];
    final demo = DemoController(
      recorder: fixture.TestRecorder(),
      createPlayer: fixture.TestPlayer.new,
      client: MockClient((request) async {
        if (request.url.path.endsWith('/chat/respond')) {
          return http.Response(
            '{"assistant_text":"I remember","recall_receipt":"receipt"}',
            200,
          );
        }
        confirmations.add(request.url.path);
        return http.Response('', 204);
      }),
    );
    addTearDown(demo.dispose);
    await tester.pumpWidget(
      ListenableBuilder(
        listenable: demo,
        builder: (context, _) => Text(
          demo.messages
                  .where((message) => message['role'] == 'assistant')
                  .lastOrNull?['content'] ??
              '',
          textDirection: TextDirection.ltr,
        ),
      ),
    );
    await demo.sendText('Do you remember?');
    expect(confirmations, isEmpty);
    await tester.pumpAndSettle();
    expect(find.text('I remember'), findsOneWidget);
    expect(confirmations, ['/api/v1/memory/recalls/receipt/confirm']);
    demo.confirmDisplayedRecall('receipt', isVisible: () => true);
    await tester.pumpAndSettle();
    expect(confirmations, hasLength(1));
  });

  for (final fault in ['network', 'mismatched acknowledgement']) {
    test(
      'failed cancel ($fault) keeps retry available without new paid requests',
      () async {
        final oldReply = Completer<http.Response>();
        var cancelCalls = 0, questions = 0;
        final demo = DemoController(
          recorder: fixture.TestRecorder(),
          createPlayer: fixture.TestPlayer.new,
          client: MockClient((request) async {
            if (request.url.path.endsWith('/chat/cancel')) {
              cancelCalls++;
              final body = jsonDecode(request.body) as Map<String, dynamic>;
              if (cancelCalls == 1) {
                if (fault == 'network') throw http.ClientException('offline');
                return http.Response(
                  jsonEncode({...body, 'turn_id': 'wrong', 'cancelled': true}),
                  200,
                );
              }
              return http.Response(
                jsonEncode({...body, 'cancelled': true}),
                200,
              );
            }
            questions++;
            return oldReply.future;
          }),
        );
        addTearDown(() async {
          demo.dispose();
          await fixture.flush();
        });
        final old = demo.sendText('old');
        await fixture.flush();
        await demo.stop();
        expect(demo.busy, true);
        expect(demo.error, contains('取消未确认'));
        await demo.sendText('not yet');
        expect(questions, 1);
        await demo.stop();
        expect(cancelCalls, 2);
        expect(demo.busy, false);
        oldReply.complete(http.Response('{"assistant_text":"discard"}', 200));
        await old;
        expect(demo.messages.where((m) => m['role'] == 'assistant'), isEmpty);
      },
    );
  }

  test('background cancellation deduplicates repeated stop clicks', () async {
    final oldReply = Completer<http.Response>();
    final cancelReply = Completer<http.Response>();
    Map<String, dynamic>? body;
    var cancels = 0;
    final demo = DemoController(
      recorder: fixture.TestRecorder(),
      createPlayer: fixture.TestPlayer.new,
      client: MockClient((request) {
        if (request.url.path.endsWith('/chat/cancel')) {
          cancels++;
          body = jsonDecode(request.body);
          return cancelReply.future;
        }
        return oldReply.future;
      }),
    );
    addTearDown(() async {
      demo.dispose();
      await fixture.flush();
    });
    final old = demo.sendText('old');
    await fixture.flush();
    final background = demo.interrupt();
    await fixture.flush();
    final repeated = demo.stop();
    await fixture.flush();
    expect(cancels, 1);
    expect(demo.busy, true);
    cancelReply.complete(
      http.Response(jsonEncode({...body!, 'cancelled': true}), 200),
    );
    await Future.wait([background, repeated]);
    expect(demo.busy, false);
    expect(demo.voiceOn, false);
    oldReply.complete(http.Response('{"assistant_text":"discard"}', 200));
    await old;
    expect(demo.messages, hasLength(1));
  });
}
