import 'package:web/web.dart' as web;

import 'companion_preferences.dart';

const _key = 'xiaoqi.preferences.v1';

PreferenceStorage createStorage() => PreferenceStorage(
  read: () => web.window.localStorage.getItem(_key),
  write: (value) => web.window.localStorage.setItem(_key, value),
);
