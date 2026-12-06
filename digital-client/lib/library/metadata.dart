import 'package:material_ui/material_ui.dart';

const learningStates = {
  'not_started': '没学',
  'in_progress': '在学',
  'completed': '已学',
};

List<String> readTags(Object? value) =>
    value is List ? value.whereType<String>().toList() : const [];

List<String> parseTags(String value) => value
    .split(RegExp(r'[,，]'))
    .map((tag) => tag.trim())
    .where((tag) => tag.isNotEmpty)
    .toSet()
    .toList();

String? tagProblem(List<String> tags) {
  if (tags.length > 10) return '最多填写 10 个标签';
  if (tags.any((tag) => tag.runes.length > 40)) return '每个标签最多 40 个字符';
  return null;
}

String learningStatusLabel(Object? value) => learningStates[value] ?? '没学';

class LibraryMetadataFields extends StatelessWidget {
  const LibraryMetadataFields({
    super.key,
    required this.tags,
    required this.status,
    required this.onStatus,
    this.enabled = true,
  });

  final TextEditingController tags;
  final String status;
  final ValueChanged<String> onStatus;
  final bool enabled;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    spacing: 12,
    children: [
      TextField(
        controller: tags,
        enabled: enabled,
        decoration: const InputDecoration(
          labelText: '标签（可选）',
          helperText: '用逗号分隔多个标签',
        ),
      ),
      DropdownButtonFormField<String>(
        initialValue: learningStates.containsKey(status)
            ? status
            : 'not_started',
        decoration: const InputDecoration(labelText: '学习状态'),
        items: [
          for (final entry in learningStates.entries)
            DropdownMenuItem(value: entry.key, child: Text(entry.value)),
        ],
        onChanged: !enabled ? null : (value) => onStatus(value!),
      ),
    ],
  );
}
