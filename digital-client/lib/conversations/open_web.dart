import 'package:drift/wasm.dart';

import 'repository.dart';

Future<ConversationRepository> openConversationRepository() async {
  final opened = await WasmDatabase.open(
    databaseName: 'xiaoqi.conversations.v1',
    sqlite3Uri: Uri.parse('sqlite3.wasm'),
    driftWorkerUri: Uri.parse('drift_worker.js'),
  );
  if (opened.chosenImplementation == WasmStorageImplementation.inMemory) {
    await opened.resolvedExecutor.close();
    throw StateError('浏览器未提供持久存储；当前聊天只能临时保留，请使用普通窗口并允许站点存储');
  }
  return DriftConversationRepository(
    opened.resolvedExecutor,
    storageMode: opened.chosenImplementation.name,
    writable:
        opened.chosenImplementation !=
        WasmStorageImplementation.unsafeIndexedDb,
  );
}
