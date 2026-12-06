import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'controller.dart';
import 'platform_stub.dart'
    if (dart.library.js_interop) 'platform_web.dart'
    as platform;

bool get libraryDesktopDrop =>
    kIsWeb &&
    !{
      TargetPlatform.android,
      TargetPlatform.iOS,
    }.contains(defaultTargetPlatform);

class LibraryUploadTarget extends StatefulWidget {
  const LibraryUploadTarget({
    super.key,
    required this.library,
    required this.enabled,
    required this.onPick,
    required this.onSelected,
    required this.child,
  });

  final LibraryController library;
  final bool enabled;
  final VoidCallback onPick;
  final Future<void> Function(SelectedDocument) onSelected;
  final Widget child;

  @override
  State<LibraryUploadTarget> createState() => _LibraryUploadTargetState();
}

class _LibraryUploadTargetState extends State<LibraryUploadTarget> {
  VoidCallback? _stop;
  bool _over = false;

  @override
  void initState() {
    super.initState();
    if (!libraryDesktopDrop) return;
    _stop = platform.listenForFileDrops(
      inside: (x, y) {
        if (!mounted || ModalRoute.of(context)?.isCurrent == false)
          return false;
        final render = context.findRenderObject();
        if (render is! RenderBox || !render.attached || !render.hasSize)
          return false;
        final local = render.globalToLocal(Offset(x.toDouble(), y.toDouble()));
        return (Offset.zero & render.size).contains(local);
      },
      enabled: () => widget.enabled && !widget.library.busy,
      maximumBytes: () => widget.library.maximumBytes,
      hover: (value) {
        if (mounted && value != _over) setState(() => _over = value);
      },
      receive: (file) async {
        final library = widget.library;
        try {
          final selected = await file;
          if (mounted && identical(library, widget.library))
            await widget.onSelected(selected);
        } catch (error) {
          if (mounted && identical(library, widget.library)) {
            library.error = '$error';
            library.changed();
          }
        }
      },
    );
  }

  @override
  void dispose() {
    _stop?.call();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.primary.withValues(alpha: _over ? .12 : .04),
        borderRadius: BorderRadius.circular(12),
      ),
      child: CustomPaint(
        painter: _DashedBorder(_over ? colors.primary : colors.outlineVariant),
        child: InkWell(
          excludeFromSemantics: true,
          borderRadius: BorderRadius.circular(12),
          onTap: widget.enabled ? widget.onPick : null,
          child: widget.child,
        ),
      ),
    );
  }
}

class _DashedBorder extends CustomPainter {
  const _DashedBorder(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final outline = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          (Offset.zero & size).deflate(.5),
          const Radius.circular(12),
        ),
      );
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    for (final metric in outline.computeMetrics()) {
      for (var offset = 0.0; offset < metric.length; offset += 9) {
        canvas.drawPath(metric.extractPath(offset, offset + 5), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DashedBorder oldDelegate) => color != oldDelegate.color;
}
