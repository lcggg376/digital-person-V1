String sourceLocation(Map<String, dynamic> value, {bool detailed = true}) {
  final page = _positivePosition(value['page']);
  final block = _positivePosition(value['block']);
  final paragraph = _positivePosition(value['paragraph']);
  if (value['kind'] == 'pdf' || page != null) {
    final pageParagraph = _positivePosition(value['page_paragraph']);
    if (!detailed || pageParagraph != null) {
      return learningSourceLocation(value);
    }
    return [
      if (page != null) 'PDF 第 $page 页',
      if (block != null) '第 $block 块',
    ].join(' · ');
  }
  if (!detailed) {
    if (paragraph != null) return '第 $paragraph 段';
    return block == null ? '' : '正文块 $block';
  }
  final headings = value['heading_path'];
  final table = _positivePosition(value['table']);
  final row = _positivePosition(value['row']);
  final line = _positivePosition(value['line']);
  return [
    if (headings is List && headings.isNotEmpty) headings.join(' / '),
    if (paragraph != null) '第 $paragraph 段',
    if (table != null && row != null) '表 $table · 第 $row 行',
    if (block != null) '第 $block 块',
    if (line != null) '第 $line 行',
  ].join(' · ');
}

String learningSourceLocation(Map<String, dynamic> locator) {
  final page = _positivePosition(locator['page']);
  // PDF blocks have global IDs and are distinct from reliable page-local paragraphs.
  final paragraph = page != null
      ? _positivePosition(locator['page_paragraph'])
      : locator['kind'] == 'pdf'
      ? null
      : _positivePosition(locator['paragraph']);
  return [
    if (page != null) '第 $page 页',
    if (paragraph != null) '第 $paragraph 段',
  ].join();
}

int? _positivePosition(Object? value) =>
    value is int && value > 0 ? value : null;
