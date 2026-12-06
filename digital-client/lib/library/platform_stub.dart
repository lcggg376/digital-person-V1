import 'types.dart';

LibraryPendingStorage pendingStorage() =>
    LibraryPendingStorage(read: () => null, write: (_) {});
String? readDocumentColumnLayout() => null;
void writeDocumentColumnLayout(String value) {}

Future<SelectedDocument?> pickDocument(int maximumBytes) async =>
    throw UnsupportedError('请在 Web 浏览器选择本地资料');

void Function() listenForFileDrops({
  required bool Function(int, int) inside,
  required bool Function() enabled,
  required int Function() maximumBytes,
  required void Function(bool) hover,
  required void Function(Future<SelectedDocument>) receive,
}) => () {};
