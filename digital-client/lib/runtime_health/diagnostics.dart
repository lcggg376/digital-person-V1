import 'dart:convert';

import 'package:http/http.dart' as http;

class RuntimeDiagnostics {
  const RuntimeDiagnostics(this.base, this.client);

  final String base;
  final http.Client client;

  Future<Map<String, dynamic>?> _read(
    String path, [
    Map<String, String>? query,
  ]) async {
    try {
      final origin = base.replaceFirst(RegExp(r'/+$'), '');
      final uri = Uri.parse('$origin/api/v1/runtime-health/turns$path')
          .replace(queryParameters: query);
      final response = await client
          .get(uri)
          .timeout(const Duration(seconds: 6));
      if (response.statusCode != 200) return null;
      final body = jsonDecode(utf8.decode(response.bodyBytes));
      return body is Map<String, dynamic> ? body : null;
    } catch (_) {
      return null;
    }
  }

  Future<DiagnosticWindow?> read({String? mode, String? outcome}) async {
    final body = await _read('', {
      if (mode != null) 'mode': mode,
      if (outcome != null) 'outcome': outcome,
    });
    if (body == null) return null;
    final summary = body['summary'];
    final items = body['items'];
    if (summary is! Map<String, dynamic> ||
        summary['turn_count'] is! int ||
        items is! List) {
      return null;
    }
    return DiagnosticWindow(
      summary,
      items.whereType<Map<String, dynamic>>().map(DiagnosticTurn.new).toList(),
      _mapList(body['models']),
    );
  }

  Future<DiagnosticTurn?> detail(String id) async {
    final body = await _read('/${Uri.encodeComponent(id)}');
    return body != null && body['turn_id'] == id ? DiagnosticTurn(body) : null;
  }
}

class DiagnosticWindow {
  const DiagnosticWindow(this.summary, this.turns, [this.models = const []]);
  final Map<String, dynamic> summary;
  final List<DiagnosticTurn> turns;
  final List<Map<String, dynamic>> models;

  int? number(String key) => summary[key] is int ? summary[key] as int : null;
}

class DiagnosticTurn {
  const DiagnosticTurn(this.data);
  final Map<String, dynamic> data;

  int? number(String key) => data[key] is int ? data[key] as int : null;
  String? value(String key) => data[key] is String ? data[key] as String : null;
  List<Map<String, dynamic>> get steps => _mapList(data['steps']);

  String get mode => switch (value('mode')) {
    'material' => '资料问答',
    'study' => '资料学习',
    _ => '未采集',
  };

  String get status => switch (value('status')) {
    'answered' => '已完成',
    'partial' => '部分回答',
    'clarification' => '请用户澄清',
    'insufficient_evidence' => '资料依据不足',
    'cancelled' => '已取消',
    null => '未采集',
    _ => '失败',
  };
}

List<Map<String, dynamic>> _mapList(Object? value) =>
    value is List ? value.whereType<Map<String, dynamic>>().toList() : const [];
