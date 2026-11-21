import 'dart:async';

import 'package:digital_companion_demo/companion_preferences.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:digital_companion_demo/conversations/repository.dart';
import 'package:drift/native.dart';

class FailingPreferencesRepository extends DriftConversationRepository {
  FailingPreferencesRepository() : super(NativeDatabase.memory());
  bool fail = true;
  @override
  Future<void> savePreferences(String json) async {
    if (fail) throw StateError('quota');
    await super.savePreferences(json);
  }
}

class LoadingPreferencesRepository extends DriftConversationRepository {
  LoadingPreferencesRepository() : super(NativeDatabase.memory());
  final loading = Completer<void>();
  final ready = Completer<void>();

  @override
  Future<String?> preferences() async {
    if (!loading.isCompleted) loading.complete();
    await ready.future;
    return super.preferences();
  }
}

void main() {
  test('preferences changed while attaching are restored on reopen', () async {
    final repository = LoadingPreferencesRepository();
    addTearDown(repository.close);
    await repository.migratePreferences(null);
    await repository.savePreferences(
      '{"version":1,"theme":"warm","textAutoSpeak":true}',
    );
    final storage = PreferenceStorage(read: () => null, write: (_) {});
    final preferences = CompanionPreferences(storage: storage);
    addTearDown(preferences.dispose);
    final attaching = preferences.attach(repository);
    await repository.loading.future;
    preferences.setTheme(CompanionTheme.blue);
    repository.ready.complete();
    await attaching;

    final reopened = CompanionPreferences(storage: storage);
    addTearDown(reopened.dispose);
    await reopened.attach(repository);
    expect(reopened.theme, CompanionTheme.blue);
    expect(reopened.textAutoSpeak, true);
  });

  test('failed migration preserves legacy and retries current preference without overwriting it', () async {
    final repository = FailingPreferencesRepository();
    addTearDown(repository.close);
    const legacy = '{"version":1,"theme":"warm","textAutoSpeak":true}';
    var legacyWrites = 0;
    final preferences = CompanionPreferences(
      storage: PreferenceStorage(
        read: () => legacy,
        write: (_) => legacyWrites++,
      ),
    );
    addTearDown(preferences.dispose);
    await preferences.attach(repository);
    expect(preferences.error, isNotEmpty);
    expect(await repository.preferences(), isNull);
    preferences.setTheme(CompanionTheme.dark);
    repository.fail = false;
    await preferences.retrySave();
    expect(preferences.theme, CompanionTheme.dark);
    expect(await repository.preferences(), contains('dark'));
    expect(legacyWrites, 0);
    final restored = CompanionPreferences(
      storage: PreferenceStorage(read: () => legacy, write: (_) {}),
    );
    addTearDown(restored.dispose);
    await restored.attach(repository);
    expect(restored.theme, CompanionTheme.dark);
    expect(restored.textAutoSpeak, true);
  });
  test('a reopened browser restores only theme and text speech preference', () {
    // The synchronous adapter remains available for injected legacy-only tests.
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

  test('migrated database remains authoritative when legacy storage becomes unreadable', () async {
    final repository = DriftConversationRepository(NativeDatabase.memory());
    addTearDown(repository.close);
    await repository.migratePreferences(
      '{"version":1,"theme":"blue","textAutoSpeak":true}',
    );
    final preferences = CompanionPreferences(
      storage: PreferenceStorage(
        read: () => throw StateError('legacy blocked'),
        write: (_) => throw StateError('legacy blocked'),
      ),
    );
    addTearDown(preferences.dispose);
    await preferences.attach(repository);
    expect(preferences.theme, CompanionTheme.blue);
    expect(preferences.textAutoSpeak, true);
    expect(preferences.error, isEmpty);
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
