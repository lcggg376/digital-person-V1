import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'conversations/repository.dart';

import 'preference_storage_stub.dart'
    if (dart.library.js_interop) 'preference_storage_web.dart'
    as platform;

enum CompanionTheme { neutral, warm, blue, dark }

class PreferenceStorage {
  const PreferenceStorage({required this.read, required this.write});
  final String? Function() read;
  final void Function(String) write;
}

class CompanionPreferences extends ChangeNotifier {
  CompanionPreferences({PreferenceStorage? storage})
    : storage = storage ?? platform.createStorage() {
    try {
      final raw = this.storage.read();
      if (raw != null) {
        final value = jsonDecode(raw);
        if (value is Map && value['version'] == 1) {
          for (final option in CompanionTheme.values) {
            if (value['theme'] == option.name) theme = option;
          }
          textAutoSpeak = value['textAutoSpeak'] == true;
        }
      }
    } catch (_) {
      error = '无法读取偏好，已使用默认设置';
    }
  }

  final PreferenceStorage storage;
  CompanionTheme theme = CompanionTheme.neutral;
  bool textAutoSpeak = false;
  String error = '';
  ConversationRepository? _repository;
  bool _databaseReady = false;
  CompanionTheme? _themeBeforeLoad;
  bool? _speechBeforeLoad;
  String? _unsaved;
  Future<void>? _saving;
  bool _disposed = false;

  Future<void> attach(ConversationRepository repository) async {
    _repository = repository;
    try {
      if (!await repository.preferencesMigrated()) {
        await repository.migratePreferences(storage.read());
      }
      final raw = await repository.preferences();
      if (_unsaved != null || raw != null) {
        final value = jsonDecode(_unsaved ?? raw!);
        theme =
            _themeBeforeLoad ?? CompanionTheme.values.byName(value['theme']);
        textAutoSpeak = _speechBeforeLoad ?? value['textAutoSpeak'] as bool;
      }
      _databaseReady = true;
      error = '';
      if (_themeBeforeLoad != null || _speechBeforeLoad != null) {
        _themeBeforeLoad = null;
        _speechBeforeLoad = null;
        _unsaved = _encode();
      }
    } catch (e) {
      error = '偏好迁移/读取未成功，旧值已保留：$e';
    }
    if (_databaseReady && _unsaved != null) {
      await _savePending();
      return;
    }
    if (!_disposed) notifyListeners();
  }

  Future<void> retrySave() async {
    if (_repository == null) {
      _save();
      return;
    }
    if (!_databaseReady) {
      await attach(_repository!);
      return;
    }
    await _savePending();
  }

  Future<void> _savePending() =>
      _saving ??= _flush().whenComplete(() => _saving = null);

  Future<void> _flush() async {
    while (_unsaved != null) {
      final value = _unsaved!;
      try {
        await _repository!.savePreferences(value);
        if (_unsaved == value) _unsaved = null;
        error = '';
      } catch (e) {
        error = '偏好尚未保存，可重试：$e';
        break;
      }
    }
    if (!_disposed) notifyListeners();
  }

  void setTheme(CompanionTheme value) {
    theme = value;
    if (!_databaseReady) _themeBeforeLoad = value;
    _save();
  }

  void setTextAutoSpeak(bool value) {
    textAutoSpeak = value;
    if (!_databaseReady) _speechBeforeLoad = value;
    _save();
  }

  String _encode() => jsonEncode({
    'version': 1,
    'theme': theme.name,
    'textAutoSpeak': textAutoSpeak,
  });

  void _save() {
    if (_repository != null) {
      if (_databaseReady) {
        _unsaved = _encode();
        retrySave();
      }
      if (!_disposed) notifyListeners();
      return;
    }
    try {
      storage.write(_encode());
      error = '';
    } catch (_) {
      error = '本次无法保存偏好，当前设置仍可使用';
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
