import 'companion_preferences.dart';

PreferenceStorage createStorage() => PreferenceStorage(
  read: () => null,
  write: (_) => throw UnsupportedError('Browser storage is unavailable'),
);
