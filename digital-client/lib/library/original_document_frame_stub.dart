import 'package:material_ui/material_ui.dart';

class OriginalDocumentFrame extends StatelessWidget {
  const OriginalDocumentFrame({super.key, required this.uri});

  final Uri uri;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('请在 Web 浏览器中打开完整原文。'),
          const SizedBox(height: 12),
          SelectableText(
            uri.toString(),
            key: const ValueKey('original-document-uri'),
          ),
        ],
      ),
    ),
  );
}
