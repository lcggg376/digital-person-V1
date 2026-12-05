import 'package:digital_companion_demo/demo_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'demo_controller_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'teaching voice updates its record without adding ordinary chat history',
    () async {
      final socket = fixture.TestSocket();
      final demo = DemoController(
        recorder: fixture.TestRecorder(),
        connect: (_) => socket,
      );
      addTearDown(demo.dispose);
      Map<String, dynamic>? record;
      Map<String, dynamic>? spoken;
      var exited = false;
      var authoredReplies = 0;
      const previous = [
        {
          'turn_id': 'previous',
          'user_text': '前一问',
          'assistant_text': '前一回答',
          'history_proof': 'signed-proof',
        },
      ];
      const scope = {
        'documents': [
          {'document_id': 'material', 'parse_version': 'version'},
        ],
      };
      demo.learningVoiceContext = () => {
        'record_id': 'record',
        'revision': 4,
        'scope': scope,
        'harness_history': previous,
      };
      demo.onLearningVoiceRecord = (value) => record = value;
      demo.onLearningVoiceMessage = (value) => spoken = value;
      demo.onLearningExitRequested = () => exited = true;
      demo.onAuthoredReply = () => authoredReplies++;

      await demo.toggleVoice();
      socket.event(demo, 'session.ready', {
        'capabilities': ['sentence_cues', 'guided_learning', 'document_qa'],
      });
      await fixture.flush();
      expect(socket.commands.last['event'], 'voice.start');
      expect(socket.commands.last['payload']['learning'], {
        'record_id': 'record',
        'revision': 4,
      });
      expect(socket.commands.last['payload']['harness_history'], previous);
      expect(socket.commands.last['payload']['scope'], scope);
      socket.event(demo, 'asr.final', {'text': '第 2 阶段学完了'});
      socket.event(demo, 'llm.done', {
        'text': '开始第二阶段',
        'speech_text': '开始第二阶段',
        'citations': [],
        'learning_record': {'id': 'record', 'revision': 5},
      });
      await fixture.flush();
      expect(record?['revision'], 5);
      expect(spoken?['text'], '开始第二阶段');
      expect(authoredReplies, 1);
      expect(demo.messages, isEmpty);
      expect(demo.history, isEmpty);
      socket.event(demo, 'learning.exit_requested', {'text': '回到自由问答'});
      await fixture.flush();
      expect(exited, isTrue);
      expect(authoredReplies, 1);
    },
  );

  test(
    'explicit voice request opens learning without adding a chat turn',
    () async {
      final socket = fixture.TestSocket();
      final demo = DemoController(
        recorder: fixture.TestRecorder(),
        connect: (_) => socket,
      );
      addTearDown(demo.dispose);
      var requested = false;
      demo.onLearningRequested = () => requested = true;

      await demo.toggleVoice();
      socket.event(demo, 'session.ready', {
        'capabilities': ['sentence_cues', 'guided_learning'],
      });
      await fixture.flush();
      socket.event(demo, 'learning.requested', {'text': '带我学这一章'});
      await fixture.flush();
      expect(requested, isTrue);
      expect(demo.messages, isEmpty);
    },
  );
}
