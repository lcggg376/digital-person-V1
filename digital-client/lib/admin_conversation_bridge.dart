import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'conversations/models.dart';
import 'conversations/open_web.dart';
import 'conversations/repository.dart';

extension type _PageRequest(JSObject _) implements JSObject {
  external JSNumber? get page;
  external JSNumber? get perPage;
}

void main() {
  final bridge = JSObject();
  bridge.setProperty(
    'listConversations'.toJS,
    ((_PageRequest request) {
      return _read((repository) async {
        final result = await repository.readHistoryPage(
          page: request.page?.toDartInt ?? 1,
          perPage: request.perPage?.toDartInt ?? 25,
        );
        return {
          'data': result.records.map(_record).toList(),
          'total': result.total,
        };
      }).toJS;
    }).toJS,
  );
  bridge.setProperty(
    'readConversation'.toJS,
    ((JSString id) {
      return _read((repository) async {
        final result = await repository.readHistory(id.toDart);
        if (result == null) {
          throw const ConversationHistoryError('NOT_FOUND', '会话不存在');
        }
        return {
          ..._record(result.record),
          'turns': result.turns
              .map((turn) => turn.toJson()..remove('historyProof'))
              .toList(),
        };
      }).toJS;
    }).toJS,
  );
  bridge.setProperty(
    'listTurns'.toJS,
    ((_PageRequest request) {
      return _read((repository) async {
        final result = await repository.readHistoryTurnPage(
          page: request.page?.toDartInt ?? 1,
          perPage: request.perPage?.toDartInt ?? 25,
        );
        return {'data': result.records, 'total': result.total};
      }).toJS;
    }).toJS,
  );
  bridge.setProperty(
    'readTurn'.toJS,
    ((JSString id) {
      return _read((repository) async {
        final turn = await repository.readHistoryTurn(id.toDart);
        if (turn == null) {
          throw const ConversationHistoryError('NOT_FOUND', '回合不存在');
        }
        return turn;
      }).toJS;
    }).toJS,
  );
  bridge.setProperty(
    'countTurns'.toJS,
    ((JSNumber since, JSNumber until) {
      return _read(
        (repository) async => {
          'total': await repository.countHistoryTurns(
            since.toDartInt,
            until.toDartInt,
          ),
        },
      ).toJS;
    }).toJS,
  );
  globalContext.setProperty('xiaoqiAdminConversations'.toJS, bridge);
}

Future<JSAny?> _read(
  Future<Map<String, Object?>> Function(DriftConversationRepository) operation,
) async {
  try {
    final repository = await openConversationHistory();
    try {
      return (await operation(repository)).jsify();
    } finally {
      await repository.close();
    }
  } on ConversationHistoryError catch (error) {
    return _error(error);
  } on RangeError {
    return _error(
      const ConversationHistoryError('INVALID_PAGINATION', '页码或每页条数无效'),
    );
  } catch (_) {
    return _error(historyUnavailable);
  }
}

JSAny? _error(ConversationHistoryError error) => {
  'error': {
    'code': error.code,
    'message': error.message,
    'retryable': error.code.startsWith('HISTORY_'),
  },
}.jsify();

Map<String, Object?> _record(ConversationRecord record) => {
  'id': record.id,
  'title': record.title,
  'created_at': record.createdAt,
  'updated_at': record.updatedAt,
  'learning_document_id': record.learningDocumentId,
  'learning_record_id': record.learningRecordId,
  'scope': record.scope,
};
