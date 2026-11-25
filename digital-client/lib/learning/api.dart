import 'dart:convert';

import 'package:http/http.dart' as http;

import '../library/controller.dart';

class LearningRequestException implements Exception {
  const LearningRequestException(this.message, this.status, {this.code});
  final String message;
  final int status;
  final String? code;

  @override
  String toString() => message;
}

Map<String, dynamic> learningMap(Object? value) =>
    value is Map ? Map<String, dynamic>.from(value) : {};

List<Map<String, dynamic>> learningItems(Object? value) => value is List
    ? value.whereType<Map>().map(learningMap).toList(growable: false)
    : const [];

class LearningApi {
  const LearningApi(this.library);
  final LibraryController library;

  Future<Map<String, dynamic>> request(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Map<String, String>? query,
  }) async {
    final uri = Uri.parse(
      '${library.api.replaceFirst(RegExp(r'/$'), '')}/api/v1/learning/$path',
    ).replace(queryParameters: query);
    final request = http.Request(method, uri);
    if (body != null) {
      request.headers['content-type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    final response = await library.client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(const Duration(seconds: 195));
    if (response.statusCode == 204) return {};
    Object? data;
    try {
      data = jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException {
      throw LearningRequestException('无法读取学习服务响应', response.statusCode);
    }
    if (response.statusCode >= 400) {
      final payload = learningMap(data);
      final error = learningMap(payload['error']);
      throw LearningRequestException(
        '${error['message'] ?? payload['detail'] ?? '操作失败'}',
        response.statusCode,
        code: error['code'] as String?,
      );
    }
    if (data is List) return {'items': data};
    return learningMap(data);
  }
}
