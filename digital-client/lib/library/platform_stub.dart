import 'types.dart';

LibraryPendingStorage pendingStorage() =>
    LibraryPendingStorage(read: () => null, write: (_) {});
Future<SelectedDocument?> pickDocument(int maximumBytes) async =>
    throw UnsupportedError('请在 Web 浏览器选择本地资料');
