import 'dart:convert';

import 'package:flutter/foundation.dart';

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

  void setTheme(CompanionTheme value) {
    theme = value;
    _save();
  }

  void setTextAutoSpeak(bool value) {
    textAutoSpeak = value;
    _save();
  }

  void _save() {
    try {
      storage.write(
        jsonEncode({
          'version': 1,
          'theme': theme.name,
          'textAutoSpeak': textAutoSpeak,
        }),
      );
      error = '';
    } catch (_) {
      error = '本次无法保存偏好，当前设置仍可使用';
    }
    notifyListeners();
  }
}
