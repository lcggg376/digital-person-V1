import 'dart:convert';
import 'dart:async';
import 'dart:typed_data';

import 'package:digital_companion_demo/library/controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test(
    'a citation opens its version and keeps the opening passage available',
    () async {
      String activeVersion = 'v1';
      final controller = LibraryController(
        api: 'http://local',
        client: MockClient((request) async {
          final params = request.url.queryParameters;
          final isContent = request.url.path.endsWith('/content');
          if (isContent) expect(params['parseVersion'], activeVersion);
          final atTarget = params['blockId'] == 'block-42';
          return http.Response(
            jsonEncode(
              isContent
                  ? {
                      'offset': atTarget ? 42 : 0,
                      'items': [
                        {
                          'id': atTarget ? 'block-42' : 'block-0',
                          'parse_version': activeVersion,
                        },
                      ],
                    }
                  : {
                      'id': 'manual',
                      'status': 'ready',
                      'active_parse_version': activeVersion,
                    },
            ),
            200,
          );
        }),
      );
      addTearDown(controller.dispose);
      Future<bool> locate() => controller.locateSource(
        documentId: 'manual',
        parseVersion: 'v1',
        blockId: 'block-42',
      );
      expect(await locate(), isTrue);
      final parsed = controller.content, preview = controller.previewContent;
      expect(parsed?['items'][0]['id'], 'block-42');
      expect(preview?['items'][0]['id'], 'block-0');
      activeVersion = 'v2';
      expect(await locate(), isFalse);
      expect(controller.error, contains('原出处已失效'));
      expect(controller.content, same(parsed));
      expect(controller.previewContent, same(preview));
      controller.back();
      expect(controller.previewContent, isNull);
    },
  );

  test('a newer name filter wins over an in-flight list response', () async {
    final requested = Completer<void>();
    final oldResponse = Completer<http.Response>();
    final queries = <String?>[];
    final publishedNames = <String>[];
    final controller = LibraryController(
      api: 'http://local',
      client: MockClient((request) async {
        if (request.url.path.endsWith('/capabilities')) {
          return http.Response('{}', 200);
        }
        if (request.url.path.endsWith('/documents')) {
          final query = request.url.queryParameters['q'];
          queries.add(query);
          if (query == 'old') {
            requested.complete();
            return oldResponse.future;
          }
          return http.Response(
            jsonEncode({
              'items': [
                {'id': 'new', 'display_name': 'latest', 'status': 'queued'},
              ],
              'total': 1,
            }),
            200,
          );
        }
        return http.Response('{"items":[],"total":0}', 200);
      }),
    );
    addTearDown(controller.dispose);
    controller.addListener(() {
      publishedNames.addAll(
        controller.documents.map((row) => row['display_name'] as String),
      );
    });
    final refreshing = controller.applyFilters({'q': 'old'});
    await requested.future;
    await controller.applyFilters({
      'q': 'latest',
      'learning_status': 'in_progress',
    });
    oldResponse.complete(
      http.Response(
        jsonEncode({
          'items': [
            {'id': 'old', 'display_name': 'stale', 'status': 'queued'},
          ],
          'total': 1,
        }),
        200,
      ),
    );
    await refreshing;
    expect(queries, ['old', 'latest']);
    expect(controller.documents.single['display_name'], 'latest');
    expect(publishedNames, isNot(contains('stale')));
    expect(controller.loading, isFalse);
  });

  test(
    'old polling response cannot overwrite a confirmed metadata save',
    () async {
      final waiting = Completer<void>(), detail = Completer<http.Response>();
      final original = {'id': 'doc', 'display_name': '旧名称', 'status': 'queued'};
      final controller = LibraryController(
        api: 'http://local',
        storage: LibraryPendingStorage(read: () => null, write: (_) {}),
        client: MockClient((request) async {
          if (request.method == 'PATCH')
            return http.Response(
              jsonEncode({...original, 'display_name': '新名称'}),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          if (request.url.path.endsWith('/documents/doc')) {
            waiting.complete();
            return detail.future;
          }
          if (request.url.path.endsWith('/capabilities'))
            return http.Response('{}', 200);
          return http.Response('{"items":[],"total":0}', 200);
        }),
      )..selected = original;
      final refreshing = controller.refresh();
      await waiting.future;
      await controller.saveMetadata({'display_name': '新名称'});
      detail.complete(
        http.Response(
          jsonEncode(original),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      );
      await refreshing;
      expect(controller.selected!['display_name'], '新名称');
      controller.dispose();
    },
  );
  test('unconfirmed deletion survives reopen and is queried without another delete', () async {
    String? saved;
    var deletes = 0;
    final client = MockClient((request) async {
      if (request.method == 'DELETE') {
        deletes++;
        throw http.ClientException('lost response');
      }
      if (request.url.path.endsWith('/deletion'))
        return http.Response('{"deleted":true,"cleanup_pending":true}', 200);
      if (request.url.path.endsWith('/capabilities'))
        return http.Response('{}', 200);
      return http.Response('{"items":[],"total":0}', 200);
    });
    final storage = LibraryPendingStorage(
      read: () => saved,
      write: (value) => saved = value,
    );
    final first = LibraryController(
      api: 'http://local',
      client: client,
      storage: storage,
    );
    await first.deleteDocument('doc');
    expect(first.pendingDeletions, contains('doc'));
    first.dispose();
    final reopened = LibraryController(
      api: 'http://local',
      client: client,
      storage: storage,
    );
    expect(reopened.pendingDeletions, contains('doc'));
    await reopened.queryDeletion('doc');
    expect(reopened.pendingDeletions, isEmpty);
    expect(deletes, 1);
    reopened.dispose();
  });
  test(
    'lost upload response is queried across reopen without reuploading',
    () async {
      String? saved;
      var posts = 0;
      final client = MockClient((request) async {
        if (request.method == 'POST') {
          posts++;
          throw http.ClientException('connection lost');
        }
        if (request.url.path.contains('/imports/'))
          return http.Response('{"id":"document","status":"queued"}', 200);
        if (request.url.path.endsWith('/capabilities'))
          return http.Response(
            '{"limits":{"file_bytes":1000},"status":{"database":true,"worker":true}}',
            200,
          );
        return http.Response('{"items":[],"total":0}', 200);
      });
      final storage = LibraryPendingStorage(
        read: () => saved,
        write: (value) => saved = value,
      );
      final controller = LibraryController(
        api: 'http://localhost',
        client: client,
        storage: storage,
      );
      await controller.upload(
        SelectedDocument('lesson.md', Uint8List.fromList(utf8.encode('# 课程'))),
      );
      expect(controller.pendingUpload, isNotNull);
      await controller.refresh();
      expect(posts, 1);
      controller.dispose();
      final reopened = LibraryController(
        api: 'http://localhost',
        client: client,
        storage: storage,
      );
      expect(reopened.pendingUpload, isNotNull);
      await reopened.queryUpload();
      expect(reopened.pendingUpload, isNull);
      expect(posts, 1);
      reopened.dispose();
    },
  );
  test(
    'failed metadata save retains original name and exposes retryable feedback',
    () async {
      final controller = LibraryController(
        api: 'http://localhost',
        client: MockClient(
          (request) async => http.Response(
            '{"error":{"code":"UNAVAILABLE","message":"保存失败"}}',
            503,
          ),
        ),
        storage: LibraryPendingStorage(read: () => null, write: (_) {}),
      );
      controller.selected = {
        'id': 'doc',
        'display_name': '原名称',
        'status': 'ready',
      };
      await controller.saveMetadata({'display_name': '新名称'});
      expect(controller.selected!['display_name'], '原名称');
      expect(controller.error, contains('保存失败'));
      controller.dispose();
    },
  );
}
