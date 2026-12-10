import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'workspace_storage_stub.dart'
    if (dart.library.js_interop) 'workspace_storage_web.dart'
    as storage;

class LibraryWorkspaceSplit extends StatefulWidget {
  const LibraryWorkspaceSplit({
    super.key,
    required this.list,
    required this.detail,
    this.listTools,
    this.detailTools,
  });
  final Widget list, detail;
  final Widget? listTools, detailTools;
  @override
  State<LibraryWorkspaceSplit> createState() => _LibraryWorkspaceSplitState();
}

class _LibraryWorkspaceSplitState extends State<LibraryWorkspaceSplit> {
  double _ratio = .32;
  bool _highlight = false;

  @override
  void initState() {
    super.initState();
    try {
      final saved = double.tryParse(storage.readLibrarySplit() ?? '');
      if (saved != null && saved.isFinite) _ratio = saved.clamp(.24, .46);
    } catch (_) {
      /* Browser storage may be unavailable. */
    }
  }

  void _save() {
    try {
      storage.writeLibrarySplit('$_ratio');
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, size) {
      final available = size.maxWidth - 20;
      final minimum = (300 / available).clamp(.24, .46);
      final maximum = (1 - 480 / available).clamp(minimum, .46);
      final ratio = _ratio.clamp(minimum, maximum);
      void change(double delta) => setState(
        () => _ratio = (ratio + delta / available).clamp(minimum, maximum),
      );
      void step(double delta) {
        change(delta);
        _save();
      }

      void reset() {
        setState(() => _ratio = .32);
        _save();
      }

      final panes = Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(width: available * ratio, child: widget.list),
          Semantics(
            label: '调整资料列表与详情宽度',
            value: '${(ratio * 100).round()}%',
            increasedValue:
                '${((ratio + 24 / available).clamp(minimum, maximum) * 100).round()}%',
            decreasedValue:
                '${((ratio - 24 / available).clamp(minimum, maximum) * 100).round()}%',
            onIncrease: () => step(24),
            onDecrease: () => step(-24),
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
                    step(-24),
                const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
                    step(24),
                const SingleActivator(LogicalKeyboardKey.home): reset,
              },
              child: FocusableActionDetector(
                mouseCursor: SystemMouseCursors.resizeLeftRight,
                onShowFocusHighlight: (v) => setState(() => _highlight = v),
                onShowHoverHighlight: (v) => setState(() => _highlight = v),
                child: Tooltip(
                  message: '拖动调整宽度，双击恢复默认；方向键微调',
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onHorizontalDragUpdate: (d) => change(d.delta.dx),
                    onHorizontalDragEnd: (_) => _save(),
                    onHorizontalDragCancel: _save,
                    onDoubleTap: reset,
                    child: SizedBox(
                      width: 20,
                      child: Center(
                        child: Container(
                          width: 18,
                          height: 48,
                          decoration: BoxDecoration(
                            color: _highlight
                                ? const Color(0xFFDFEAFC)
                                : const Color(0xFFFCFDFF),
                            border: Border.all(color: const Color(0xFFBDD0EE)),
                            borderRadius: BorderRadius.circular(7),
                          ),
                          child: const Icon(
                            Icons.drag_indicator,
                            size: 14,
                            color: Color(0xFF2958B8),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Expanded(child: widget.detail),
        ],
      );
      if (widget.listTools == null || widget.detailTools == null) return panes;
      return Column(
        children: [
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(width: available * ratio, child: widget.listTools),
                const SizedBox(width: 20),
                Expanded(child: widget.detailTools!),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Expanded(child: panes),
        ],
      );
    },
  );
}
