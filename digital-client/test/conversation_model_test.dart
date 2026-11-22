import 'dart:convert';

import 'package:digital_companion_demo/conversations/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TurnRecord turn(String id, String conversation, GenerationStatus status) =>
      TurnRecord(
        id: id,
        conversationId: conversation,
        ordinal: 0,
        source: TurnSource.text,
        userText: '问题$id',
        assistantText: '答案$id',
        status: status,
        error: status == GenerationStatus.failed ? '服务中断' : null,
        createdAt: 100,
        updatedAt: 200,
      );

  test(
    'terminal state and text survive serialization without runtime objects',
    () {
      for (final status in GenerationStatus.values) {
        final record = turn('one', 'a', status);
        final json =
            jsonDecode(jsonEncode(record.toJson())) as Map<String, dynamic>;
        final restored = TurnRecord.fromJson(json);
        expect(restored.status, status);
        expect(
          restored.error,
          status == GenerationStatus.failed ? '服务中断' : null,
        );
        expect(restored.userText, '问题one');
        expect(
          json.keys,
          unorderedEquals([
            'id',
            'conversationId',
            'ordinal',
            'source',
            'userText',
            'assistantText',
            'status',
            'error',
            'createdAt',
            'updatedAt',
            'scopeEpoch',
            'citations',
            'segments',
            'speechText',
          ]),
        );
      }
    },
  );

  test('context excludes other conversations and every incomplete status', () {
    final records = [
      turn('one', 'a', GenerationStatus.completed),
      turn('other', 'b', GenerationStatus.completed),
      for (final status in GenerationStatus.values.where(
        (s) => s != GenerationStatus.completed,
      ))
        turn(status.name, 'a', status),
    ];
    expect(validContext(records, 'a'), [
      {'role': 'user', 'content': '问题one'},
      {'role': 'assistant', 'content': '答案one'},
    ]);
    expect(records, hasLength(6));
  });

  test('capacity removes complete oldest pairs without deleting history', () {
    final records = List.generate(
      12,
      (i) => turn('$i', 'a', GenerationStatus.completed),
    );
    expect(validContext(records, 'a').first['content'], '问题2');
    expect(validContext(records, 'a', maxCharacters: 6), isEmpty);
    expect(records, hasLength(12));
  });

  test('unknown persisted state is rejected instead of silently completed', () {
    final json = turn('one', 'a', GenerationStatus.completed).toJson();
    json['status'] = 'future-state';
    expect(() => TurnRecord.fromJson(json), throwsFormatException);
  });
}
