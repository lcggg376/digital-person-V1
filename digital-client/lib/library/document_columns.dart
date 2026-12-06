import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'platform_stub.dart'
    if (dart.library.js_interop) 'platform_web.dart'
    as platform;

class LibraryDocumentColumns extends StatelessWidget {
  const LibraryDocumentColumns({
    super.key,
    required this.shares,
    required this.cells,
    this.onResize,
    this.onResizeEnd,
    this.onReset,
  }) : assert(onResize == null || (onResizeEnd != null && onReset != null));

  static const minimumTableWidth = 560.0;
  static const headings = ['资料名称', '格式', '处理状态', '学习状态 / 更新', '操作'];
  static const defaultShares = [.55, .055, .065, .33, 0.0];
  static const _minimumWidths = [64.0, 52.0, 60.0, 76.0, 48.0];
  static const _dividerWidth = 12.0;

  final List<double> shares;
  final List<Widget> cells;
  final ValueChanged<List<double>>? onResize;
  final VoidCallback? onResizeEnd;
  final VoidCallback? onReset;

  static List<double> restoreShares() {
    try {
      final value = platform.readDocumentColumnLayout();
      if (value != null) {
        final shares = (jsonDecode(value) as List).cast<num>();
        if (shares.length == defaultShares.length &&
            shares.every((value) => value.isFinite && value >= 0)) {
          final total = shares.reduce((sum, value) => sum + value);
          if (total.isFinite && total > 0) {
            return shares.map((value) => value / total).toList();
          }
        }
      }
    } catch (_) {
      // The table can use its defaults when browser storage is unavailable.
    }
    return defaultShares;
  }

  static void saveShares(List<double> shares) {
    try {
      platform.writeDocumentColumnLayout(jsonEncode(shares));
    } catch (_) {
      // Column adjustments still apply for the current view.
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final flexibleWidth =
          constraints.maxWidth -
          _dividerWidth * (cells.length - 1) -
          _minimumWidths.reduce((sum, value) => sum + value);
      final widths = [
        for (var index = 0; index < cells.length; index++)
          _minimumWidths[index] + shares[index] * flexibleWidth,
      ];
      return Row(
        children: [
          for (var index = 0; index < widths.length - 1; index++) ...[
            SizedBox(width: widths[index], child: cells[index]),
            SizedBox(
              width: _dividerWidth,
              child: onResize == null
                  ? null
                  : _ColumnDivider(
                      label: '调整${headings[index]}与${headings[index + 1]}列宽',
                      width: widths[index],
                      increaseBy: (shares[index + 1] * flexibleWidth).clamp(
                        0.0,
                        16.0,
                      ),
                      decreaseBy: (shares[index] * flexibleWidth).clamp(
                        0.0,
                        16.0,
                      ),
                      onResize: (delta) {
                        final shift = (delta / flexibleWidth).clamp(
                          -shares[index],
                          shares[index + 1],
                        );
                        if (shift == 0) return;
                        final adjusted = [...shares];
                        adjusted[index] += shift;
                        adjusted[index + 1] -= shift;
                        onResize!(adjusted);
                      },
                      onResizeEnd: onResizeEnd!,
                      onReset: onReset!,
                    ),
            ),
          ],
          Expanded(child: cells.last),
        ],
      );
    },
  );
}

class _ColumnDivider extends StatefulWidget {
  const _ColumnDivider({
    required this.label,
    required this.width,
    required this.increaseBy,
    required this.decreaseBy,
    required this.onResize,
    required this.onResizeEnd,
    required this.onReset,
  });

  final String label;
  final double width, increaseBy, decreaseBy;
  final ValueChanged<double> onResize;
  final VoidCallback onResizeEnd, onReset;

  @override
  State<_ColumnDivider> createState() => _ColumnDividerState();
}

class _ColumnDividerState extends State<_ColumnDivider> {
  bool _hovered = false, _focused = false;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    void step(double delta) {
      widget.onResize(delta);
      widget.onResizeEnd();
    }

    return Semantics(
      label: widget.label,
      value: '${widget.width.round()} 像素',
      increasedValue: widget.increaseBy > 0
          ? '${(widget.width + widget.increaseBy).round()} 像素'
          : null,
      decreasedValue: widget.decreaseBy > 0
          ? '${(widget.width - widget.decreaseBy).round()} 像素'
          : null,
      onIncrease: widget.increaseBy > 0 ? () => step(widget.increaseBy) : null,
      onDecrease: widget.decreaseBy > 0 ? () => step(-widget.decreaseBy) : null,
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
              step(-widget.decreaseBy),
          const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
              step(widget.increaseBy),
          const SingleActivator(LogicalKeyboardKey.home): widget.onReset,
        },
        child: FocusableActionDetector(
          mouseCursor: SystemMouseCursors.resizeLeftRight,
          onShowHoverHighlight: (value) => setState(() => _hovered = value),
          onShowFocusHighlight: (value) => setState(() => _focused = value),
          child: Tooltip(
            message: '拖动调整列宽，双击恢复默认',
            excludeFromSemantics: true,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              onHorizontalDragUpdate: (details) =>
                  widget.onResize(details.delta.dx),
              onHorizontalDragEnd: (_) => widget.onResizeEnd(),
              onHorizontalDragCancel: widget.onResizeEnd,
              onDoubleTap: widget.onReset,
              child: SizedBox(
                height: 20,
                child: Center(
                  child: Container(
                    height: 16,
                    width: _hovered || _focused ? 2 : 1,
                    color: _hovered || _focused
                        ? colors.primary
                        : colors.outlineVariant,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
