import 'package:material_ui/material_ui.dart';

import 'source_location.dart';

/// Reading preview uses the opening passage. Parsed mode shows one complete
/// server page with positions suitable for checking a search result.
class LibraryDocumentText extends StatelessWidget {
  const LibraryDocumentText({
    super.key,
    required this.body,
    required this.parsed,
    this.highlightedBlockId,
  });

  final Map<String, dynamic>? body;
  final bool parsed;
  final String? highlightedBlockId;

  @override
  Widget build(BuildContext context) {
    final content = body;
    if (content == null) {
      return const Padding(
        padding: EdgeInsets.all(16),
        child: Text('正文和索引准备完成后可预览；你可以返回聊天，处理会在后台继续。'),
      );
    }
    final items = List<Map<String, dynamic>>.from(content['items'] ?? []);
    final total = content['total'] as int? ?? items.length;
    final offset = content['offset'] as int? ?? 0;
    final blocks = parsed ? items : items.take(6).toList();
    if (!parsed && blocks.length < total) {
      while (blocks.length > 1 && blocks.last['kind'] == 'heading') {
        blocks.removeLast();
      }
    }
    return LayoutBuilder(
      builder: (context, size) {
        final fontSize = size.maxWidth >= 960 ? 17.0 : 16.0;
        final gutter = parsed
            ? (size.maxWidth * .022).clamp(12.0, 26.0)
            : (size.maxWidth * .045).clamp(16.0, 48.0);
        return Padding(
          padding: EdgeInsets.fromLTRB(gutter, parsed ? 0 : 16, gutter, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (content['quality'] == 'partial') const Text('部分解析 · 请核对以下限制'),
              for (final warning in content['warnings'] ?? const [])
                Padding(
                  padding: const EdgeInsets.only(bottom: 5),
                  child: Text('• $warning'),
                ),
              if (blocks.isEmpty) const Text('没有可显示的文字。'),
              for (final (index, block) in blocks.indexed)
                if (parsed)
                  _SourceRow(
                    key: ValueKey(
                      'parsed-block-${block['id'] ?? offset + index}',
                    ),
                    block: block,
                    number: (block['ordinal'] as int? ?? offset + index) + 1,
                    sideBySide:
                        size.maxWidth >= 680 &&
                        MediaQuery.textScalerOf(context).scale(12) <= 16,
                    fontSize: fontSize,
                    highlighted:
                        highlightedBlockId != null &&
                        highlightedBlockId == block['id'],
                  )
                else
                  Padding(
                    padding: EdgeInsets.only(
                      top: index > 0 && block['kind'] == 'heading' ? 6 : 0,
                      bottom: 12,
                    ),
                    child: _BlockText(block: block, fontSize: fontSize),
                  ),
            ],
          ),
        );
      },
    );
  }
}

class _BlockText extends StatelessWidget {
  const _BlockText({required this.block, required this.fontSize});
  final Map<String, dynamic> block;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final heading = block['kind'] == 'heading';
    final code = block['kind'] == 'code';
    final level = block['heading_level'] as int? ?? 2;
    final text = SelectableText(
      block['text'] as String,
      style: TextStyle(
        fontSize: heading ? fontSize + (level <= 1 ? 3 : 2) : fontSize,
        height: heading ? 1.45 : 1.65,
        fontWeight: heading ? FontWeight.w600 : FontWeight.w400,
        fontFamily: code ? 'monospace' : null,
        color: const Color(0xFF172D4D),
      ),
    );
    if (!code) return text;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xFFEDF4FC),
        borderRadius: BorderRadius.circular(6),
      ),
      child: text,
    );
  }
}

class _SourceRow extends StatelessWidget {
  const _SourceRow({
    super.key,
    required this.block,
    required this.number,
    required this.sideBySide,
    required this.fontSize,
    required this.highlighted,
  });
  final Map<String, dynamic> block;
  final int number;
  final bool sideBySide;
  final double fontSize;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final kind = switch (block['kind']) {
      'heading' => '标题',
      'code' => '代码',
      'list' => '列表',
      'table' => '表格',
      _ => '正文',
    };
    final locator = Map<String, dynamic>.from(block['locator'] ?? {});
    final format = switch (locator['kind']) {
      'pdf' => 'PDF',
      'markdown' => 'Markdown',
      'html' => 'HTML',
      'docx' => 'DOCX',
      _ => '',
    };
    final fullLocation = sourceLocation(locator);
    final location = sourceLocation({
      ...locator,
      'block': null,
      'heading_path': null,
    });
    final headings = (locator['heading_path'] as List? ?? const [])
        .whereType<String>()
        .where((heading) => heading.isNotEmpty && heading != block['text']);
    final origin = [
      if (format.isNotEmpty && !location.startsWith(format)) format,
      if (location.isNotEmpty)
        location
      else if (headings.isNotEmpty)
        headings.last,
    ].join(' · ');
    final sourceLabel = Text(
      origin,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    final labels = Wrap(
      spacing: 7,
      runSpacing: 2,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          '第 $number 块',
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        Text(kind),
      ],
    );
    final source = Tooltip(
      message: fullLocation,
      child: DefaultTextStyle(
        style: const TextStyle(
          color: Color(0xFF536984),
          fontSize: 12,
          height: 1.45,
          fontFamily: 'Microsoft YaHei UI',
        ),
        child: sideBySide
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [labels, if (origin.isNotEmpty) sourceLabel],
              )
            : Wrap(
                spacing: 10,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [labels, if (origin.isNotEmpty) sourceLabel],
              ),
      ),
    );
    final text = _BlockText(block: block, fontSize: fontSize);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      decoration: BoxDecoration(
        color: highlighted ? const Color(0xFFE4EEFE) : null,
        border: const Border(bottom: BorderSide(color: Color(0xFFDFE8F4))),
      ),
      child: sideBySide
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(width: 132, child: source),
                const SizedBox(width: 12),
                Expanded(child: text),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [source, const SizedBox(height: 4), text],
            ),
    );
  }
}
