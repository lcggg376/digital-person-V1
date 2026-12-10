import 'package:material_ui/material_ui.dart';

import '../open_local_entry_stub.dart'
    if (dart.library.js_interop) '../open_local_entry_web.dart';
import 'original_document_frame_stub.dart'
    if (dart.library.js_interop) 'original_document_frame_web.dart';

/// The source reader owns pagination; this route keeps library navigation intact.
class OriginalDocumentPage extends StatelessWidget {
  const OriginalDocumentPage({
    super.key,
    required this.title,
    required this.uri,
  });

  final String title;
  final Uri uri;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      toolbarHeight: 54,
      backgroundColor: Theme.of(context).colorScheme.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: Border(
        bottom: BorderSide(color: Theme.of(context).colorScheme.outlineVariant),
      ),
      title: Text(
        '原文 · $title',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
      ),
      actions: [
        IconButton(
          tooltip: '在新窗口打开原文',
          icon: const Icon(Icons.open_in_new),
          onPressed: () {
            if (!openLocalEntry(uri)) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('请在 Web 浏览器中打开原文链接')),
              );
            }
          },
        ),
      ],
    ),
    body: OriginalDocumentFrame(uri: uri),
  );
}
