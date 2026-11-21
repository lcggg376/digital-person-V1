import 'dart:typed_data';

class SelectedDocument {
  const SelectedDocument(this.name, this.bytes);
  final String name;
  final Uint8List bytes;
}

class LibraryPendingStorage {
  const LibraryPendingStorage({required this.read, required this.write});
  final String? Function() read;
  final void Function(String) write;
}
