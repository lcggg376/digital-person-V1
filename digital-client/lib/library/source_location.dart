String sourceLocation(Map<String, dynamic> value, {bool detailed = true}) {
  final page = value['page'];
  final block = value['block'];
  final paragraph = value['paragraph'];
  if (value['kind'] == 'pdf' || page != null) {
    return [
      if (page != null) '${detailed ? 'PDF ' : ''}第 $page 页',
      if (block != null) detailed ? '第 $block 块' : '解析文本块 $block',
    ].join(detailed ? ' · ' : ' ');
  }
  if (!detailed) {
    if (paragraph != null) return '第 $paragraph 段';
    return block == null ? '' : '正文块 $block';
  }
  final headings = value['heading_path'] as List? ?? [];
  return [
    if (headings.isNotEmpty) headings.join(' / '),
    if (paragraph != null) '第 $paragraph 段',
    if (value['table'] != null) '表 ${value['table']} · 第 ${value['row']} 行',
    if (block != null) '第 $block 块',
    if (value['line'] != null) '第 ${value['line']} 行',
  ].join(' · ');
}

String learningSourceLocation(Map<String, dynamic> locator) {
  final page = locator['page'];
  // PDF blocks have global IDs and are distinct from reliable page-local paragraphs.
  final paragraph = locator['kind'] == 'pdf' || page != null
      ? locator['page_paragraph']
      : locator['paragraph'];
  return [
    if (page is int && page > 0) '第 $page 页',
    if (paragraph is int && paragraph > 0) '第 $paragraph 段',
  ].join();
}
