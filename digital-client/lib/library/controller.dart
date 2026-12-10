import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import 'types.dart';
import 'platform_stub.dart'
    if (dart.library.js_interop) 'platform_web.dart'
    as platform;
export 'types.dart';

class LibraryException implements Exception {
  const LibraryException(this.message, this.status);
  final String message;
  final int status;
  @override
  String toString() => message;
}

class LibraryController extends ChangeNotifier {
  LibraryController({
    required this.api,
    http.Client? client,
    LibraryPendingStorage? storage,
  }) : client = client ?? http.Client(),
       _ownsClient = client == null,
       storage = storage ?? platform.pendingStorage() {
    try {
      final saved = this.storage.read();
      if (saved != null) {
        final value = jsonDecode(saved);
        if (value['version'] != 1) throw const FormatException('查询记录版本无法识别');
        pendingUpload = value['upload'];
        if (pendingUpload != null) {
          uploadName = value['uploadName'] as String?;
          _uploadTags = List<String>.from(value['uploadTags'] ?? []);
          _uploadLearningStatus = value['uploadLearningStatus'] as String?;
        }
        pendingDeletions.addAll(List<String>.from(value['deletions'] ?? []));
      }
    } catch (_) {
      storageError = '上次操作查询记录无法读取，原记录已保留';
      _storageReadable = false;
    }
  }
  final String api;
  final http.Client client;
  final bool _ownsClient;
  final LibraryPendingStorage storage;
  Map<String, dynamic> capabilities = {}, filters = {};
  List<Map<String, dynamic>> documents = [], deletions = [];
  Map<String, Map<String, dynamic>> learningSummaries = {};
  Map<String, dynamic>? selected, content;
  Map<String, dynamic>? previewContent;
  String? pendingUpload;
  String? uploadName;
  List<String> _uploadTags = [];
  String? _uploadLearningStatus;
  bool uploading = false;
  final pendingDeletions = <String>{};
  String error = '', storageError = '';
  String? healthError, refreshError;
  int total = 0, offset = 0, cleanupTotal = 0, cleanupOffset = 0;
  bool busy = false,
      loading = false,
      _closed = false,
      _refreshing = false,
      _active = false,
      _storageReadable = true;
  Timer? _poll;
  int _selectionRevision = 0,
      _contentRevision = 0,
      _learningSummaryRevision = 0,
      _listRevision = 0;
  int get maximumBytes =>
      (capabilities['limits']?['file_bytes'] as int? ?? 5 * 1024 * 1024).clamp(
        0,
        5 * 1024 * 1024,
      );
  void changed() {
    if (!_closed) notifyListeners();
  }

  void _savePending() {
    if (!_storageReadable) return;
    try {
      storage.write(
        jsonEncode({
          'version': 1,
          'upload': pendingUpload,
          if (uploadName != null) 'uploadName': uploadName,
          if (pendingUpload != null) 'uploadTags': _uploadTags,
          if (_uploadLearningStatus != null)
            'uploadLearningStatus': _uploadLearningStatus,
          'deletions': pendingDeletions.toList(),
        }),
      );
      storageError = '';
    } catch (_) {
      storageError = '查询记录尚未保存，请保持本页打开并主动查询操作结果';
    }
  }

  Uri uri(
    String route, [
    Map<String, dynamic>? query,
    String area = 'knowledge',
  ]) => Uri.parse('${api.replaceFirst(RegExp(r'/$'), '')}/api/v1/$area/$route')
      .replace(
        queryParameters: query?.map(
          (key, value) => MapEntry(key, value.toString()),
        ),
      );
  Future<Map<String, dynamic>> _decode(http.StreamedResponse response) async {
    final data = await http.Response.fromStream(response);
    if (data.statusCode == 204) return {};
    Map<String, dynamic> value;
    try {
      value = jsonDecode(utf8.decode(data.bodyBytes)) as Map<String, dynamic>;
    } catch (_) {
      throw const LibraryException('本机服务返回了无法识别的结果', 502);
    }
    if (data.statusCode >= 400)
      throw LibraryException(
        value['error']?['message'] ?? '资料操作未成功',
        data.statusCode,
      );
    return value;
  }

  Future<Map<String, dynamic>> request(
    String method,
    String route, {
    Map<String, dynamic>? body,
    Map<String, dynamic>? query,
  }) => _request(method, uri(route, query), body);

  Future<Map<String, dynamic>> learningRequest(
    String method,
    String route, {
    Map<String, dynamic>? body,
    Map<String, dynamic>? query,
  }) => _request(method, uri(route, query, 'learning'), body);

  Future<Map<String, dynamic>> _request(
    String method,
    Uri address,
    Map<String, dynamic>? body,
  ) async {
    final req = http.Request(method, address);
    if (body != null) {
      req.headers['content-type'] = 'application/json';
      req.body = jsonEncode(body);
    }
    return _decode(await client.send(req).timeout(const Duration(seconds: 25)));
  }

  Future<bool> _run(Future<void> Function() action) async {
    if (busy) return false;
    busy = true;
    error = '';
    changed();
    try {
      await action();
      return true;
    } catch (e) {
      error = '$e';
      return false;
    } finally {
      busy = false;
      changed();
    }
  }

  Future<void> open() async {
    _active = true;
    await refresh();
    if (!_active || _closed) return;
    _poll ??= Timer.periodic(
      const Duration(seconds: 3),
      (_) => unawaited(refresh(quiet: true)),
    );
  }

  void pause() {
    _active = false;
    _poll?.cancel();
    _poll = null;
  }

  Future<void> refresh({bool quiet = false}) async {
    if (_refreshing || _closed || quiet && busy) return;
    final revision = _listRevision;
    _refreshing = true;
    loading = !quiet;
    if (!quiet) error = '';
    changed();
    try {
      try {
        capabilities = await request('GET', 'capabilities');
        healthError = null;
      } catch (e) {
        healthError = '$e';
        return;
      } finally {
        changed();
      }
      final list = await request(
        'GET',
        'documents',
        query: {...filters, 'offset': offset, 'limit': 20},
      );
      if (_closed || revision != _listRevision) return;
      documents = List<Map<String, dynamic>>.from(list['items']);
      total = list['total'];
      final cleanup = await request(
        'GET',
        'deletions',
        query: {'offset': cleanupOffset, 'limit': 20},
      );
      if (_closed || revision != _listRevision) return;
      deletions = List<Map<String, dynamic>>.from(cleanup['items']);
      cleanupTotal = cleanup['total'];
      if (selected != null) await _refreshSelected();
      if (!quiet && documents.any((row) => row['status'] == 'ready')) {
        unawaited(refreshLearningSummaries());
      }
      refreshError = null;
    } catch (e) {
      refreshError = '$e';
    } finally {
      loading = false;
      _refreshing = false;
      changed();
      // A newer search or page selection must run after the in-flight refresh.
      if (!_closed && revision != _listRevision) await refresh();
    }
  }

  Future<void> refreshLearningSummaries() async {
    final revision = ++_learningSummaryRevision;
    try {
      final result = await learningRequest(
        'GET',
        'progress',
        query: {'limit': 100},
      );
      if (_closed || revision != _learningSummaryRevision) return;
      learningSummaries = {
        for (final item
            in (result['items'] as List).whereType<Map<String, dynamic>>())
          if (item['document_id'] is String)
            item['document_id'] as String: item,
      };
      changed();
    } catch (_) {
      // The progress summary is supplemental to the document list.
    }
  }

  Future<void> _refreshSelected() async {
    final id = selected!['id'];
    final revision = _selectionRevision;
    Map<String, dynamic> detail;
    try {
      detail = await request('GET', 'documents/$id');
    } on LibraryException catch (e) {
      if (e.status == 404 &&
          selected?['id'] == id &&
          revision == _selectionRevision)
        back();
      rethrow;
    }
    if (selected?['id'] != id || revision != _selectionRevision) return;
    final oldVersion = selected?['active_parse_version'];
    selected = detail;
    if (detail['status'] != 'ready' ||
        oldVersion != detail['active_parse_version']) {
      _contentRevision++;
      previewContent = null;
      content = null;
    }
    if (detail['status'] == 'ready' && content == null) await _content(0);
  }

  Future<void> _content(int pageOffset, {String? blockId}) async {
    final id = selected!['id'];
    final revision = ++_contentRevision;
    final body = await request(
      'GET',
      'documents/$id/content',
      query: {
        'offset': pageOffset,
        'limit': 20,
        if (blockId != null) 'blockId': blockId,
      },
    );
    if (selected?['id'] == id && revision == _contentRevision) {
      content = body;
      if ((body['offset'] ?? pageOffset) == 0) previewContent = body;
    }
  }

  /// Open the exact document revision and start the parsed page at its citation.
  Future<bool> locateSource({
    required String documentId,
    required String parseVersion,
    required String blockId,
  }) async {
    var located = false;
    await _run(() async {
      final revision = _selectionRevision;
      final route = 'documents/$documentId';
      final document = await request('GET', route);
      if (document['status'] != 'ready' ||
          document['active_parse_version'] != parseVersion) {
        throw const LibraryException('原出处已失效，请重新检索', 409);
      }
      final page = await request(
        'GET',
        '$route/content',
        query: {'blockId': blockId, 'parseVersion': parseVersion, 'limit': 20},
      );
      final first = (page['items'] as List).firstOrNull;
      if (first?['id'] != blockId || first?['parse_version'] != parseVersion) {
        throw const LibraryException('原出处已失效，请重新检索', 409);
      }
      var preview =
          selected?['id'] == documentId &&
              selected?['active_parse_version'] == parseVersion
          ? previewContent
          : null;
      if (page['offset'] == 0) preview = page;
      preview ??= await request(
        'GET',
        '$route/content',
        query: {'offset': 0, 'parseVersion': parseVersion, 'limit': 20},
      );
      if (_closed || revision != _selectionRevision) return;
      _selectionRevision++;
      _contentRevision++;
      selected = document;
      previewContent = preview;
      content = page;
      located = true;
    });
    return located;
  }

  Future<void> select(Map<String, dynamic> document) => _run(() async {
    _selectionRevision++;
    _contentRevision++;
    selected = document;
    previewContent = null;
    content = null;
    await _refreshSelected();
  }).then((_) {});
  void back() {
    _selectionRevision++;
    _contentRevision++;
    selected = null;
    previewContent = null;
    content = null;
    changed();
  }

  Future<void> contentPage(int offset, {String? blockId}) =>
      _run(() => _content(offset, blockId: blockId)).then((_) {});
  Future<void> applyFilters(Map<String, dynamic> value) async {
    _listRevision++;
    filters = value;
    offset = 0;
    await refresh();
  }

  Future<void> page(int value) async {
    _listRevision++;
    offset = value;
    await refresh();
  }

  Future<void> cleanupPage(int value) async {
    _listRevision++;
    cleanupOffset = value;
    await refresh();
  }

  Future<SelectedDocument?> chooseDocument() async {
    try {
      return await platform.pickDocument(maximumBytes);
    } catch (e) {
      error = '$e';
      changed();
      return null;
    }
  }

  Future<void> chooseAndUpload({bool resume = false}) async {
    final file = await chooseDocument();
    if (file != null) await upload(file, resume: resume);
  }

  Future<void> upload(
    SelectedDocument file, {
    bool resume = false,
    List<String> tags = const [],
    String? learningStatus,
  }) => _run(() async {
    if (file.bytes.length > maximumBytes)
      throw const LibraryException('文件超过上传大小限制', 413);
    if (pendingUpload != null && !resume)
      throw const LibraryException('请先查询上次上传结果，避免重复提交', 409);
    if (pendingUpload == null) {
      pendingUpload = const Uuid().v4();
      _uploadTags = List.of(tags);
      _uploadLearningStatus = learningStatus;
    }
    uploadName = file.name;
    uploading = true;
    _savePending();
    changed();
    final req = http.MultipartRequest('POST', uri('documents'))
      ..fields['requestId'] = pendingUpload!
      ..fields['tags'] = jsonEncode(_uploadTags)
      ..files.add(
        http.MultipartFile.fromBytes('file', file.bytes, filename: file.name),
      );
    if (_uploadLearningStatus case final status?) {
      req.fields['learning_status'] = status;
    }
    try {
      await _decode(
        await client.send(req).timeout(const Duration(seconds: 120)),
      );
    } catch (e) {
      if (e is LibraryException && [400, 413, 422].contains(e.status)) {
        endUploadQuery();
        rethrow;
      }
      throw LibraryException('上传结果未确认，可查询结果或重试同次上传：$e', 503);
    } finally {
      uploading = false;
    }
    endUploadQuery();
    offset = 0;
    await refresh();
  }).then((_) {});
  Future<void> queryUpload() => _run(() async {
    if (pendingUpload == null) return;
    await request('GET', 'imports/$pendingUpload');
    endUploadQuery();
    await refresh();
  }).then((_) {});
  void endUploadQuery() {
    pendingUpload = null;
    uploadName = null;
    _uploadTags = [];
    _uploadLearningStatus = null;
    _savePending();
    changed();
  }

  Future<void> saveMetadata(Map<String, dynamic> values) => _run(() async {
    _selectionRevision++;
    final id = selected!['id'];
    final updated = await request('PATCH', 'documents/$id', body: values);
    if (selected?['id'] == id) selected = {...selected!, ...updated};
    await refresh();
  }).then((_) {});
  Future<void> retryDocument() => _run(() async {
    await request('POST', 'documents/${selected!['id']}/retry');
    await refresh();
  }).then((_) {});
  Future<void> deleteDocument(String id) => _run(() async {
    pendingDeletions.add(id);
    _savePending();
    await request('DELETE', 'documents/$id');
    pendingDeletions.remove(id);
    _savePending();
    if (selected?['id'] == id) back();
    await refresh();
  }).then((_) {});
  Future<void> queryDeletion(String id) => _run(() async {
    await request('GET', 'documents/$id/deletion');
    pendingDeletions.remove(id);
    _savePending();
    if (selected?['id'] == id) back();
    await refresh();
  }).then((_) {});
  Future<void> cleanup(String id) => _run(() async {
    await request('POST', 'documents/$id/cleanup');
    await refresh();
  }).then((_) {});
  @override
  void dispose() {
    _closed = true;
    pause();
    if (_ownsClient) client.close();
    super.dispose();
  }
}
