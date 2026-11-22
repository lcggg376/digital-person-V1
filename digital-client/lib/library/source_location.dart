String sourceLocation(Map<String, dynamic> value) {
  if (value['kind'] == 'pdf') {
    return 'PDF 第 ${value['page']} 页 · 第 ${value['block']} 块';
  }
  final headings = value['heading_path'] as List? ?? [];
  return [
    if (headings.isNotEmpty) headings.join(' / '),
    if (value['paragraph'] != null) '第 ${value['paragraph']} 段',
    if (value['table'] != null) '表 ${value['table']} · 第 ${value['row']} 行',
    if (value['block'] != null) '第 ${value['block']} 块',
    if (value['line'] != null) '第 ${value['line']} 行',
  ].join(' · ');
}
