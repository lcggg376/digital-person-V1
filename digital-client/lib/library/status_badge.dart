import 'package:material_ui/material_ui.dart';

enum LibraryStatusTone { neutral, success, working, warning, error }

class LibraryStatusBadge extends StatelessWidget {
  const LibraryStatusBadge({
    super.key,
    required this.label,
    required this.icon,
    this.tone = LibraryStatusTone.neutral,
  });

  final String label;
  final IconData icon;
  final LibraryStatusTone tone;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final (background, foreground) = switch (tone) {
      LibraryStatusTone.success =>
        dark
            ? (const Color(0xff244235), const Color(0xffa6dfbb))
            : (const Color(0xffe4f1e7), const Color(0xff245735)),
      LibraryStatusTone.warning =>
        dark
            ? (const Color(0xff483b23), const Color(0xfff4d190))
            : (const Color(0xffffedc8), const Color(0xff725004)),
      LibraryStatusTone.working => (
        colors.primaryContainer,
        colors.onPrimaryContainer,
      ),
      LibraryStatusTone.error => (
        colors.errorContainer,
        colors.onErrorContainer,
      ),
      LibraryStatusTone.neutral => (
        colors.surfaceContainerHigh,
        colors.onSurfaceVariant,
      ),
    };

    return DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: foreground, size: 14),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                label,
                style: theme.textTheme.labelSmall?.copyWith(color: foreground),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
