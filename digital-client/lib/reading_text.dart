import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

const readingFontFallback = [
  'Microsoft YaHei UI',
  'Microsoft YaHei',
  'PingFang SC',
  'Hiragino Sans GB',
  'Noto Sans CJK SC',
  'WenQuanYi Micro Hei',
  'SimSun-ExtB',
  'Noto Sans Math',
  'Cambria Math',
  'STIX Two Math',
];

/// Selectable text with a controlled subset of Markdown.
class ReadingText extends StatefulWidget {
  const ReadingText(
    this.text, {
    super.key,
    this.style,
    this.formatted = true,
    this.onLink,
    this.trailing,
  });

  final String text;
  final TextStyle? style;
  final bool formatted;
  final ValueChanged<Uri>? onLink;
  final InlineSpan? trailing;

  @override
  State<ReadingText> createState() => _ReadingTextState();
}

class _ReadingTextState extends State<ReadingText> {
  final links = <Uri, TapGestureRecognizer>{};

  static final _inline = RegExp(
    r'(?<html><[^>\n]*>)|(?<code>`[^`\n]+`)|(?<bold>\*\*[^\n]+?\*\*|__[^\n]+?__)'
    r'|\[(?<label>[^\]\n]+)\]\((?<url>[^\s()]+)\)'
    r'|(?<formula>\$[^$\n]+\$(?![\d$])|\\\([^\n]+?\\\))',
  );
  static final _listItem = RegExp(
    r'^(\s*)(?:[-*+]\s+|([0-9]{1,5})[.)]\s+)(.*)$',
  );
  static final _fence = RegExp(r'^(`{3,}|~{3,})([^`~]*)$');
  static final _displayFormula = RegExp(r'^\$\$(.+)\$\$$|^\\\[(.+)\\\]$');
  static final _tableDivider = RegExp(r'^:?-{3,}:?$');

  static const _codeStyle = TextStyle(
    fontFamily: 'monospace',
    fontFamilyFallback: readingFontFallback,
  );

  @override
  void didUpdateWidget(ReadingText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text ||
        oldWidget.formatted != widget.formatted ||
        widget.onLink == null) {
      _clearLinks();
    }
  }

  void _clearLinks() {
    for (final link in links.values) {
      link.dispose();
    }
    links.clear();
  }

  @override
  void dispose() {
    _clearLinks();
    super.dispose();
  }

  List<InlineSpan> _inlineSpans(String text, ColorScheme colors) {
    final spans = <InlineSpan>[];
    var last = 0;
    for (final match in _inline.allMatches(text)) {
      if (match.start > last) {
        spans.add(TextSpan(text: text.substring(last, match.start)));
      }
      last = match.end;
      if (match.namedGroup('bold') case final bold?) {
        spans.add(
          TextSpan(
            text: bold.substring(2, bold.length - 2),
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
        );
      } else if (match.namedGroup('code') case final code?) {
        spans.add(
          TextSpan(
            text: code.substring(1, code.length - 1),
            style: _codeStyle.copyWith(
              backgroundColor: colors.surfaceContainerHighest,
            ),
          ),
        );
      } else if (match.namedGroup('formula') case final formula?) {
        final delimiter = formula.startsWith(r'\(') ? 2 : 1;
        spans.add(
          TextSpan(
            text: formula.substring(delimiter, formula.length - delimiter),
            style: _codeStyle,
          ),
        );
      } else if (match.namedGroup('url') case final url?) {
        final uri = Uri.tryParse(url);
        if (uri != null &&
            uri.scheme == 'https' &&
            uri.host.isNotEmpty &&
            uri.userInfo.isEmpty) {
          final label = match.namedGroup('label')!;
          final recognizer = widget.onLink == null
              ? null
              : (links[uri] ??= TapGestureRecognizer());
          recognizer?.onTap = () => widget.onLink?.call(uri);
          spans.add(
            TextSpan(
              text: recognizer == null ? '$label ($url)' : label,
              recognizer: recognizer,
              style: recognizer == null
                  ? null
                  : TextStyle(
                      color: colors.primary,
                      decoration: TextDecoration.underline,
                    ),
            ),
          );
        } else {
          spans.add(TextSpan(text: match.group(0)));
        }
      } else {
        spans.add(TextSpan(text: match.group(0)));
      }
    }
    if (last < text.length) spans.add(TextSpan(text: text.substring(last)));
    return spans;
  }

  static List<String> _cells(String line) {
    if (!line.contains('|')) return const [];
    final split = line.trim().split('|');
    if (split.first.isEmpty) split.removeAt(0);
    if (split.isNotEmpty && split.last.isEmpty) split.removeLast();
    return split.map((value) => value.trim()).toList();
  }

  Widget _table(List<List<String>> rows, ColorScheme colors) =>
      _ReadingOverflow(
        child: Table(
          defaultColumnWidth: const IntrinsicColumnWidth(),
          border: TableBorder.all(color: colors.outlineVariant),
          children: [
            for (final (index, cells) in rows.indexed)
              TableRow(
                decoration: index == 0
                    ? BoxDecoration(color: colors.surfaceContainerLow)
                    : null,
                children: [
                  for (final cell in cells)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      child: Text.rich(
                        TextSpan(children: _inlineSpans(cell, colors)),
                        style: index == 0
                            ? const TextStyle(fontWeight: FontWeight.w700)
                            : null,
                      ),
                    ),
                ],
              ),
          ],
        ),
      );

  Widget _code(String code, ColorScheme colors) => DecoratedBox(
    decoration: BoxDecoration(
      color: colors.surfaceContainerLow,
      border: Border.all(color: colors.outlineVariant),
      borderRadius: BorderRadius.circular(8),
    ),
    child: _ReadingOverflow(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Text(code, style: _codeStyle, softWrap: false),
      ),
    ),
  );

  List<Widget> _blocks(ColorScheme colors) {
    final lines = widget.text.split(RegExp(r'\r?\n'));
    final blocks = <Widget>[];
    final paragraph = <InlineSpan>[];
    void flush() {
      if (paragraph.isEmpty) return;
      blocks.add(Text.rich(TextSpan(children: List.of(paragraph))));
      paragraph.clear();
    }

    for (var line = 0; line < lines.length; line++) {
      final raw = lines[line];
      final trimmed = raw.trim();
      final fence = _fence.firstMatch(trimmed)?.group(1);
      if (_displayFormula.firstMatch(trimmed) case final formula?) {
        flush();
        blocks.add(_code(formula.group(1) ?? formula.group(2)!, colors));
        continue;
      }
      if (fence != null || trimmed == r'$$' || trimmed == r'\[') {
        final marker = fence ?? (trimmed == r'\[' ? r'\]' : r'$$');
        var end = line + 1;
        while (end < lines.length && lines[end].trim() != marker) {
          end++;
        }
        if (end < lines.length) {
          flush();
          blocks.add(_code(lines.sublist(line + 1, end).join('\n'), colors));
          line = end;
          continue;
        }
      }

      if (line + 1 < lines.length) {
        final header = _cells(raw);
        if (header.length > 1) {
          final dividers = _cells(lines[line + 1]);
          if (dividers.length == header.length &&
              dividers.every(_tableDivider.hasMatch)) {
            flush();
            final rows = [header];
            line++;
            while (line + 1 < lines.length) {
              final cells = _cells(lines[line + 1]);
              if (cells.length != header.length) break;
              rows.add(cells);
              line++;
            }
            blocks.add(_table(rows, colors));
            continue;
          }
        }
      }

      if (trimmed.isEmpty) {
        flush();
        continue;
      }
      if (paragraph.isNotEmpty) paragraph.add(const TextSpan(text: '\n'));
      if (_listItem.firstMatch(raw) case final item?) {
        final number = item.group(2);
        paragraph
          ..add(
            TextSpan(
              text: '${item.group(1)}${number == null ? '•' : '$number.'}  ',
            ),
          )
          ..addAll(_inlineSpans(item.group(3)!, colors));
      } else {
        paragraph.addAll(_inlineSpans(raw, colors));
      }
    }
    if (widget.trailing case final trailing?) paragraph.add(trailing);
    flush();
    return blocks;
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final blocks = widget.formatted
        ? _blocks(colors)
        : [
            Text.rich(
              TextSpan(
                text: widget.text,
                children: [if (widget.trailing case final trailing?) trailing],
              ),
            ),
          ];
    final content = DefaultTextStyle.merge(
      style: const TextStyle(
        fontSize: 16,
        height: 1.55,
        fontFamilyFallback: readingFontFallback,
      ).merge(widget.style),
      child: blocks.length == 1
          ? blocks.single
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8,
              children: blocks,
            ),
    );
    return SelectionContainer.maybeOf(context) == null
        ? SelectionArea(child: content)
        : content;
  }
}

class _ReadingOverflow extends StatefulWidget {
  const _ReadingOverflow({required this.child});

  final Widget child;

  @override
  State<_ReadingOverflow> createState() => _ReadingOverflowState();
}

class _ReadingOverflowState extends State<_ReadingOverflow> {
  final controller = ScrollController();

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scrollbar(
    controller: controller,
    thumbVisibility: true,
    child: SingleChildScrollView(
      controller: controller,
      primary: false,
      scrollDirection: Axis.horizontal,
      child: widget.child,
    ),
  );
}
