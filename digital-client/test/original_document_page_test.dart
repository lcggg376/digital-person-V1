import 'package:digital_companion_demo/library/controller.dart';
import 'package:digital_companion_demo/library/original_document_page.dart';
import 'package:digital_companion_demo/library/page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  for (final status in ['ready', 'running', 'failed']) {
    testWidgets('opens the complete source before or after parsing: $status', (
      tester,
    ) async {
      final document = {
        'id': 'source-7',
        'display_name': '完整讲义',
        'status': status,
        'active_parse_version': status == 'ready' ? 'version-1' : null,
      };
      final library = LibraryController(
        api: 'http://127.0.0.1:8000',
        storage: LibraryPendingStorage(read: () => null, write: (_) {}),
        client: MockClient((request) async {
          expect(request.url.path, endsWith('/reindex'));
          return http.Response('{"job":null}', 200);
        }),
      )..selected = document;
      addTearDown(library.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LibraryPane(controller: library, onClose: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('阅读原文'));
      await tester.pumpAndSettle();
      final reader = tester.widget<OriginalDocumentPage>(
        find.byType(OriginalDocumentPage),
      );
      expect(
        reader.uri.toString(),
        'http://127.0.0.1:8000/api/v1/knowledge/documents/source-7/reader',
      );
      expect(find.text('原文 · 完整讲义'), findsOneWidget);
      expect(find.byTooltip('在新窗口打开原文'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('original-document-uri')),
        findsOneWidget,
      );
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('阅读原文'), findsOneWidget);
      expect(library.selected, same(document));
      expect(find.text('返回资料列表'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
