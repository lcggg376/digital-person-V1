import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

import 'types.dart';

LibraryPendingStorage pendingStorage() => LibraryPendingStorage(
  read: () => web.window.localStorage.getItem('xiaoqi.knowledge.pending.v1'),
  write: (value) =>
      web.window.localStorage.setItem('xiaoqi.knowledge.pending.v1', value),
);

Future<SelectedDocument?> pickDocument(int maximumBytes) async {
  final input = web.HTMLInputElement()
    ..type = 'file'
    ..accept = '.pdf,.docx,.md,.markdown,.html,.htm';
  input.style.display = 'none';
  web.document.body?.append(input);
  final result = Completer<SelectedDocument?>();
  input.addEventListener(
    'change',
    ((web.Event event) {
      unawaited(() async {
        try {
          final file = input.files?.item(0);
          if (file == null) {
            result.complete(null);
            return;
          }
          if (file.size > maximumBytes)
            throw StateError(
              '文件超过 ${(maximumBytes / 1024 / 1024).floor()} MiB 限制',
            );
          final buffer = await file.arrayBuffer().toDart;
          result.complete(
            SelectedDocument(file.name, buffer.toDart.asUint8List()),
          );
        } catch (e, stack) {
          result.completeError(e, stack);
        }
      }());
    }).toJS,
  );
  input.addEventListener(
    'cancel',
    ((web.Event event) {
      if (!result.isCompleted) result.complete(null);
    }).toJS,
  );
  input.click();
  try {
    return await result.future;
  } finally {
    input.remove();
  }
}
