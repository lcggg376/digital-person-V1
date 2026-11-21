import 'repository.dart';

Future<ConversationRepository> openConversationRepository() async =>
    throw UnsupportedError('会话存储当前仅支持 Web；测试请注入 Repository');
