import 'package:web/web.dart' as web;

const _key = 'xiaoqi.knowledge.workspace-split.v3';
String? readLibrarySplit() => web.window.localStorage.getItem(_key);
void writeLibrarySplit(String value) =>
    web.window.localStorage.setItem(_key, value);
