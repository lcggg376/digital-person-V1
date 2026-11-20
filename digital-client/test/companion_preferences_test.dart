import 'package:digital_companion_demo/companion_preferences.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a reopened browser restores only theme and text speech preference', () {
    String? stored;
    final storage = PreferenceStorage(
      read: () => stored,
      write: (value) => stored = value,
    );
    final first = CompanionPreferences(storage: storage);
    expect(first.theme, CompanionTheme.neutral);
    expect(first.textAutoSpeak, isFalse);
    first.setTheme(CompanionTheme.warm);
    first.setTextAutoSpeak(true);
    final reopened = CompanionPreferences(storage: storage);
    expect(reopened.theme, CompanionTheme.warm);
    expect(reopened.textAutoSpeak, isTrue);
    expect(reopened.error, isEmpty);
  });

  test(
    'invalid fields fall back without losing the other valid preference',
    () {
      final preferences = CompanionPreferences(
        storage: PreferenceStorage(
          read: () => '{"version":1,"theme":"unknown","textAutoSpeak":true}',
          write: (_) {},
        ),
      );
      expect(preferences.theme, CompanionTheme.neutral);
      expect(preferences.textAutoSpeak, isTrue);
      final corrupt = CompanionPreferences(
        storage: PreferenceStorage(read: () => '{broken', write: (_) {}),
      );
      expect(corrupt.theme, CompanionTheme.neutral);
      expect(corrupt.textAutoSpeak, isFalse);
      expect(corrupt.error, isNotEmpty);
    },
  );

  test(
    'storage failure keeps current settings usable and reports unsaved state',
    () {
      final preferences = CompanionPreferences(
        storage: PreferenceStorage(
          read: () => throw StateError('blocked'),
          write: (_) => throw StateError('quota'),
        ),
      );
      expect(preferences.error, contains('无法读取'));
      preferences.setTheme(CompanionTheme.dark);
      preferences.setTextAutoSpeak(true);
      expect(preferences.theme, CompanionTheme.dark);
      expect(preferences.textAutoSpeak, isTrue);
      expect(preferences.error, contains('无法保存'));
    },
  );
}
