import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

import 'types.dart';

const _documentColumnsKey = 'xiaoqi.knowledge.document-columns.v1';

String? readDocumentColumnLayout() =>
    web.window.localStorage.getItem(_documentColumnsKey);
void writeDocumentColumnLayout(String value) =>
    web.window.localStorage.setItem(_documentColumnsKey, value);

LibraryPendingStorage pendingStorage() => LibraryPendingStorage(
  read: () => web.window.localStorage.getItem('xiaoqi.knowledge.pending.v1'),
  write: (value) =>
      web.window.localStorage.setItem('xiaoqi.knowledge.pending.v1', value),
);

Future<SelectedDocument> _readFile(web.File file, int maximumBytes) async {
  if (file.size > maximumBytes) {
    throw StateError('文件超过 ${(maximumBytes / 1024 / 1024).floor()} MiB 限制');
  }
  final buffer = await file.arrayBuffer().toDart;
  return SelectedDocument(file.name, buffer.toDart.asUint8List());
}

void Function() listenForFileDrops({
  required bool Function(int, int) inside,
  required bool Function() enabled,
  required int Function() maximumBytes,
  required void Function(bool) hover,
  required void Function(Future<SelectedDocument>) receive,
}) {
  final drag = ((web.DragEvent event) {
    final data = event.dataTransfer;
    if (data == null ||
        !data.types.toDart.any((value) => value.toDart == 'Files')) {
      return;
    }
    final hit = inside(event.clientX, event.clientY);
    hover(hit && enabled());
    if (!hit) return;
    event.preventDefault();
    data.dropEffect = enabled() ? 'copy' : 'none';
  }).toJS;
  final leave = ((web.DragEvent event) => hover(false)).toJS;
  final drop = ((web.DragEvent event) {
    hover(false);
    final files = event.dataTransfer?.files;
    if (files == null ||
        files.length == 0 ||
        !inside(event.clientX, event.clientY))
      return;
    event.preventDefault();
    if (!enabled()) return;
    if (files.length != 1) {
      receive(Future.error(StateError('每次请选择一份资料')));
      return;
    }
    if (files.item(0) case final file?)
      receive(_readFile(file, maximumBytes()));
  }).toJS;
  web.document.addEventListener('dragover', drag);
  web.document.addEventListener('dragleave', leave);
  web.document.addEventListener('drop', drop);
  return () {
    web.document.removeEventListener('dragover', drag);
    web.document.removeEventListener('dragleave', leave);
    web.document.removeEventListener('drop', drop);
  };
}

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
          result.complete(await _readFile(file, maximumBytes));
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
