import 'package:web/web.dart' as web;

bool openLocalEntry(Uri uri) {
  web.HTMLAnchorElement()
    ..href = uri.toString()
    ..target = '_blank'
    ..rel = 'noopener noreferrer'
    ..click();
  return true;
}
