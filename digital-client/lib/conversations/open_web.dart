import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:drift/wasm.dart';
import 'package:web/web.dart' as web;

import 'repository.dart';

const _databaseName = 'xiaoqi.conversations.v1';

Future<ConversationRepository> openConversationRepository() async {
  final opened = await WasmDatabase.open(
    databaseName: _databaseName,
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

Future<DriftConversationRepository> openConversationHistory() async {
  final probed = await WasmDatabase.probe(
    databaseName: _databaseName,
    sqlite3Uri: Uri.base.resolve('/sqlite3.wasm'),
    driftWorkerUri: Uri.base.resolve('/drift_worker.js'),
  ).timeout(const Duration(seconds: 8));
  final implementations =
      probed.availableStorages
          .where((implementation) => implementation.storageApi != null)
          .toList()
        ..sort((left, right) => left.index.compareTo(right.index));
  final existing = probed.existingDatabases
      .where((database) => database.$2 == _databaseName)
      .toList();
  if (implementations.isEmpty) throw historyUnavailable;
  if (existing.isEmpty) {
    if (probed.missingFeatures.contains(MissingBrowserFeature.workerError)) {
      throw historyUnavailable;
    }
    throw historyNeedsInitialization;
  }
  final chosen = existing
      .map(
        (database) => implementations
            .where((implementation) => implementation.storageApi == database.$1)
            .firstOrNull,
      )
      .nonNulls
      .firstOrNull;
  if (chosen == null) throw historyUnavailable;

  // In the shared worker, the first connection controls the database's migration
  // policy. Inspect only its SQLite header before connecting to an older database.
  final header = switch (chosen.storageApi) {
    WebStorageApi.opfs => await _opfsHeader(),
    WebStorageApi.indexedDb => await _indexedDbHeader(),
    null => throw historyUnavailable,
  };
  if (header.lengthInBytes == 0) throw historyNeedsInitialization;
  if (header.lengthInBytes < 100 ||
      String.fromCharCodes(header.buffer.asUint8List(0, 16)) !=
          'SQLite format 3\u0000') {
    throw historyUnavailable;
  }
  final version = header.getUint32(60);
  if (version == 0) throw historyNeedsInitialization;
  if (version < conversationSchemaVersion) throw historyNeedsMigration;
  if (version > conversationSchemaVersion) throw historyUnavailable;

  final connection = await probed.open(
    chosen,
    _databaseName,
    enableMigrations: false,
  );
  return DriftConversationRepository(
    connection,
    storageMode: chosen.name,
    readExistingOnly: true,
  );
}

// These file locations and IndexedDB block keys are pinned by the project's
// coordinated Drift and sqlite3 browser assets.
Future<ByteData> _opfsHeader() async {
  final root = await web.window.navigator.storage.getDirectory().toDart;
  final drift = await root.getDirectoryHandle('drift_db').toDart;
  final directory = await drift.getDirectoryHandle(_databaseName).toDart;
  final handle = await directory.getFileHandle('database').toDart;
  final file = await handle.getFile().toDart;
  final bytes = await file.slice(0, 100).arrayBuffer().toDart;
  return bytes.toDart.asByteData();
}

Future<ByteData> _indexedDbHeader() async {
  final opening = web.window.indexedDB.open(_databaseName);
  // A database disappearing between probe and open must not be recreated here.
  opening.onupgradeneeded = ((
    web.Event _,
  ) => opening.transaction?.abort()).toJS;
  final database = (await _idbResult(opening)) as web.IDBDatabase;
  try {
    final files = database
        .transaction('files'.toJS, 'readonly')
        .objectStore('files');
    final identity = await _idbResult(
      files.index('fileName').getKey('/database'.toJS),
    );
    if (identity == null) return ByteData(0);
    final blocks = database
        .transaction('blocks'.toJS, 'readonly')
        .objectStore('blocks');
    final block =
        (await _idbResult(blocks.get([identity, 0.toJS].toJS))) as web.Blob?;
    if (block == null) return ByteData(0);
    final bytes = await block.slice(0, 100).arrayBuffer().toDart;
    return bytes.toDart.asByteData();
  } finally {
    database.close();
  }
}

Future<JSAny?> _idbResult(web.IDBRequest request) {
  final completer = Completer<JSAny?>();
  request.onsuccess = ((web.Event _) => completer.complete(
    request.result,
  )).toJS;
  request.onerror = ((web.Event _) => completer.completeError(
    historyUnavailable,
  )).toJS;
  return completer.future.timeout(const Duration(seconds: 8));
}
