import 'package:material_ui/material_ui.dart';

import '../library/controller.dart';
import '../library/source_answer.dart';
import '../reading_text.dart';
import 'models.dart';

class ConversationTranscript extends StatelessWidget {
  const ConversationTranscript({
    super.key,
    required this.messages,
    required this.records,
    required this.library,
    required this.scopeStatusRevision,
    required this.messageStatus,
    required this.audioAvailable,
    required this.canReadAloud,
    required this.onReadAloud,
    this.showReadAloud = true,
  });

  final List<Map<String, String>> messages;
  final Iterable<TurnRecord> records;
  final LibraryController library;
  final int scopeStatusRevision;
  final String Function(Map<String, String>) messageStatus;
  final bool audioAvailable, canReadAloud;
  final bool showReadAloud;
  final void Function(String text, String? turnId) onReadAloud;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    if (messages.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 24, 16, 0),
        child: Align(
          alignment: Alignment.topCenter,
          child: Text(
            '和小七聊聊，消息会显示在这里',
            style: theme.textTheme.bodySmall?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    final byTurn = {for (final record in records) record.id: record};
    final bodyStyle = TextStyle(
      fontSize: 14.5,
      height: 1.5,
      color: colors.onSurface,
    );
    return Align(
      alignment: Alignment.topCenter,
      child: ListView.builder(
        key: const ValueKey('full-conversation'),
        // Short histories start at the top. Long histories still open at
        // the latest exchange and older messages stay accessible by scrolling.
        shrinkWrap: true,
        reverse: true,
        primary: false,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        itemCount: messages.length,
        itemBuilder: (context, index) {
          final message = messages[messages.length - 1 - index];
          final assistant = message['role'] == 'assistant';
          final turnId = message['turn_id'];
          final record = assistant ? byTurn[turnId] : null;
          final content = message['content'] ?? '';
          final answerLabel = AnswerStatus.fromWire(message['answer_status'])
              ?.label;
          final roleStyle = theme.textTheme.labelMedium?.copyWith(
            color: assistant ? colors.primary : colors.onSurfaceVariant,
            fontWeight: FontWeight.w700,
          );
          final entry = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (assistant)
                Row(
                  children: [
                    Expanded(
                      child: Wrap(
                        spacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text('小七', style: roleStyle),
                          if (answerLabel != null)
                            Text(
                              answerLabel,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (showReadAloud)
                      IconButton(
                        tooltip: audioAvailable ? '朗读此回答' : '移动端朗读暂不可用',
                        onPressed: canReadAloud
                            ? () => onReadAloud(
                                record?.speechText ?? content,
                                turnId,
                              )
                            : null,
                        color: colors.onSurfaceVariant,
                        iconSize: 18,
                        constraints: const BoxConstraints.tightFor(
                          width: 36,
                          height: 32,
                        ),
                        padding: EdgeInsets.zero,
                        icon: const Icon(Icons.volume_up_outlined),
                      ),
                  ],
                )
              else ...[
                Text('你', style: roleStyle),
                const SizedBox(height: 2),
              ],
              if (record != null &&
                  (record.segments.isNotEmpty || record.citations.isNotEmpty))
                SourceAnswer(
                  key: ValueKey((record.id, scopeStatusRevision)),
                  record: record,
                  library: library,
                  style: bodyStyle,
                )
              else
                ReadingText(
                  '$content${messageStatus(message)}',
                  formatted: assistant,
                  style: bodyStyle,
                ),
            ],
          );
          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: Padding(
                padding: const EdgeInsets.only(top: 4, bottom: 4),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: assistant
                        ? null
                        : Color.alphaBlend(
                            colors.primary.withValues(alpha: .08),
                            colors.surface,
                          ),
                    borderRadius: const BorderRadius.all(Radius.circular(8)),
                  ),
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(12, assistant ? 0 : 8, 12, 8),
                    child: entry,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
