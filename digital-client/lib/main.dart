import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:live2d_flutter/live2d_flutter.dart';

import 'companion_preferences.dart';
import 'demo_controller.dart';
import 'conversations/coordinator.dart';
import 'conversations/models.dart';
import 'conversations/repository.dart';
import 'library/controller.dart';
import 'library/page.dart';
import 'library/scope_dialog.dart';
import 'library/source_answer.dart';
import 'learning/api.dart';
import 'learning/page.dart';
import 'learning/suggestion.dart';
import 'learning/whole_document_page.dart';
import 'runtime_health/page.dart';
import 'conversations/open_stub.dart'
    if (dart.library.js_interop) 'conversations/open_web.dart'
    as storage;

void main() => runApp(
  const MaterialApp(
    title: '小七 · 学习伴侣',
    debugShowCheckedModeBanner: false,
    home: DemoPage(),
  ),
);

class DemoPage extends StatefulWidget {
  const DemoPage({
    super.key,
    this.controller,
    this.preferences,
    this.coordinator,
    this.library,
  });
  final DemoController? controller;
  final CompanionPreferences? preferences;
  final ConversationCoordinator? coordinator;
  final LibraryController? library;

  @override
  State<DemoPage> createState() => _DemoPageState();
}

class _DemoPageState extends State<DemoPage> with WidgetsBindingObserver {
  late DemoController demo;
  late final DemoController placeholder;
  ConversationCoordinator? coordinator;
  ConversationRepository? ownedRepository;
  String storageError = '';
  bool initializing = false;
  late final CompanionPreferences preferences;
  final avatar = Live2DViewController();
  final avatarViewKey = GlobalKey();
  var input = TextEditingController();
  String? avatarError;
  bool loaded = false, updatingMouth = false;
  bool chatOpen = false, inputOpen = false;
  bool exchangeCollapsed = false;
  int exchangeStart = 0;
  double chatPanelWidth = 320;
  late final LibraryController library;
  bool libraryOpen = false;
  int scopeStatusRevision = 0;
  String? learningReferenceConversation;
  List<String> learningReferences = [];
  Map<String, String?> learningSession = {'mode': 'free', 'record_id': null};
  String? requestedLearningStart;
  bool openingWholeLearning = false, suggesting = false;

  ConversationRecord? get wholeConversation => coordinator?.conversations
      .where(
        (item) => item.id == demo.conversation && item.isWholeDocumentLearning,
      )
      .firstOrNull;
  bool get managesConversations =>
      widget.controller == null || widget.coordinator != null;

  @override
  void initState() {
    super.initState();
    demo = widget.controller ?? DemoController();
    exchangeStart = demo.messages.length;
    library = widget.library ?? LibraryController(api: demo.api);
    placeholder = demo;
    preferences = widget.preferences ?? CompanionPreferences();
    demo.audioAvailable = ![
      TargetPlatform.android,
      TargetPlatform.iOS,
    ].contains(defaultTargetPlatform);
    demo.textAutoSpeak = preferences.textAutoSpeak;
    preferences.addListener(preferencesChanged);
    WidgetsBinding.instance.addObserver(this);
    demo.addListener(updateAvatar);
    demo.onLearningRequested = () => unawaited(chooseWholeDocument());
    input.addListener(inputChanged);
    unawaited(loadAvatar());
    if (managesConversations) {
      demo.writable = false;
      unawaited(initializeConversations());
    }
  }

  Future<void> initializeConversations() async {
    if (initializing) return;
    initializing = true;
    try {
      if (coordinator == null) {
        coordinator = widget.coordinator;
        if (coordinator == null) {
          ownedRepository = await storage.openConversationRepository();
          coordinator = ConversationCoordinator(ownedRepository!);
        }
        if (!mounted) {
          coordinator?.dispose();
          await ownedRepository?.close();
          return;
        }
        coordinator!.addListener(conversationsChanged);
      }
      final manager = coordinator!;
      if (identical(demo, placeholder) &&
          (placeholder.writable ||
              placeholder.cleanupError.isNotEmpty ||
              placeholder.messages.isNotEmpty)) {
        if (!await placeholder.retire())
          throw StateError(placeholder.cleanupError);
        if (!mounted) return;
        if (placeholder.messages.isNotEmpty) {
          await manager.saveTemporary(placeholder);
        }
      }
      await preferences.attach(manager.repository);
      if (!mounted) return;
      await manager.initialize();
      if (manager.current == null) throw StateError(manager.error);
      storageError = '';
      conversationsChanged();
    } catch (e) {
      storageError = '历史读取/保存不可用：$e。临时消息仅保留在本页面。';
      placeholder.writable = placeholder.cleanupError.isEmpty;
      placeholder.foreground = true;
    } finally {
      initializing = false;
      if (mounted) setState(() {});
    }
  }

  void conversationsChanged() {
    if (!mounted) return;
    final next = coordinator?.current ?? placeholder;
    if (!identical(next, demo)) {
      final oldInput = input;
      oldInput.removeListener(inputChanged);
      demo.removeListener(updateAvatar);
      demo.onLearningRequested = null;
      demo = next;
      exchangeStart = demo.messages.length;
      exchangeCollapsed = false;
      demo.onLearningRequested = () => unawaited(chooseWholeDocument());
      demo.audioAvailable = ![
        TargetPlatform.android,
        TargetPlatform.iOS,
      ].contains(defaultTargetPlatform);
      demo.textAutoSpeak = preferences.textAutoSpeak;
      demo.addListener(updateAvatar);
      input = TextEditingController(
        text: coordinator?.drafts[demo.conversation] ?? '',
      );
      input.addListener(inputChanged);
      WidgetsBinding.instance.addPostFrameCallback((_) => oldInput.dispose());
      unawaited(updateAvatar());
    }
    if (learningReferenceConversation != demo.conversation) {
      learningReferenceConversation = demo.conversation;
      learningReferences = [];
      learningSession = {'mode': 'free', 'record_id': null};
      unawaited(loadLearningReferences(demo));
    }
    setState(() {});
  }

  void inputChanged() {
    coordinator?.drafts[demo.conversation] = input.text;
    if (mounted) setState(() {});
  }

  Future<void> openLibrary() async {
    setState(() => libraryOpen = true);
    unawaited(library.open());
    await demo.enterLibrary();
  }

  void closeLibrary() {
    library.pause();
    demo.leaveLibrary();
    setState(() {
      libraryOpen = false;
      scopeStatusRevision++;
    });
    unawaited(loadLearningReferences(demo));
  }

  Future<void> openRuntimeHealth(ThemeData theme) =>
      Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => Theme(
            data: theme,
            child: RuntimeHealthPage(
              api: demo.api,
              repository: coordinator?.repository,
            ),
          ),
        ),
      );

  void preferencesChanged() {
    demo.textAutoSpeak = preferences.textAutoSpeak;
    if (mounted) setState(() {});
  }

  Future<void> loadAvatar() async {
    if (mounted) setState(() => avatarError = null);
    try {
      await avatar.whenAttached.timeout(const Duration(seconds: 30));
      if (!mounted) return;
      final success = await avatar.loadModel(
        modelDir: 'assets/avatar/',
        modelFileName: 'avatar.model3.json',
      );
      if (!success) throw Exception('Live2D 加载失败，请检查资源及 WebGL2');
      await avatar.setParameter('ParamMouthOpenY', 0);
      if (mounted) {
        setState(() {
          loaded = true;
          avatarError = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => avatarError = '$e');
    }
  }

  Future<void> updateAvatar() async {
    if (!loaded || updatingMouth) return;
    updatingMouth = true;
    try {
      double applied;
      do {
        applied = demo.mouth;
        await avatar.setParameter('ParamMouthOpenY', applied);
      } while (mounted && applied != demo.mouth);
    } catch (e) {
      if (mounted) setState(() => avatarError = '嘴部参数更新失败：$e');
    } finally {
      updatingMouth = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      unawaited(demo.interrupt());
    } else {
      demo.foreground = true;
    }
  }

  @override
  void dispose() {
    if (widget.library == null) library.dispose();
    WidgetsBinding.instance.removeObserver(this);
    preferences.removeListener(preferencesChanged);
    if (widget.preferences == null) preferences.dispose();
    demo.removeListener(updateAvatar);
    demo.onLearningRequested = null;
    coordinator?.removeListener(conversationsChanged);
    if (widget.coordinator == null) coordinator?.dispose();
    if (widget.controller == null) placeholder.dispose();
    unawaited(ownedRepository?.close());
    avatar.dispose();
    input.removeListener(inputChanged);
    input.dispose();
    super.dispose();
  }

  Color get background => switch (preferences.theme) {
    CompanionTheme.neutral => const Color(0xfff7f3ec),
    CompanionTheme.warm => const Color(0xfffff7ec),
    CompanionTheme.blue => const Color(0xffeaf4fb),
    CompanionTheme.dark => const Color(0xff263545),
  };

  String themeLabel(CompanionTheme theme) => switch (theme) {
    CompanionTheme.neutral => '中性灰白',
    CompanionTheme.warm => '暖白',
    CompanionTheme.blue => '浅蓝',
    CompanionTheme.dark => '深蓝灰',
  };

  void openSettings() {
    showDialog<void>(
      context: context,
      builder: (_) => AnimatedBuilder(
        animation: preferences,
        builder: (context, _) => AlertDialog(
          title: const Text('设置'),
          content: SizedBox(
            width: 340,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('背景主题'),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: CompanionTheme.values
                        .map(
                          (theme) => ChoiceChip(
                            label: Text(themeLabel(theme)),
                            selected: preferences.theme == theme,
                            onSelected: (_) => preferences.setTheme(theme),
                          ),
                        )
                        .toList(),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('文字回答自动播报'),
                    subtitle: const Text('仅影响新提交的文字问题'),
                    value: preferences.textAutoSpeak,
                    onChanged: preferences.setTextAutoSpeak,
                  ),
                  if (!demo.audioAvailable)
                    const Text('移动端本轮支持文字交流，录音与朗读暂不可用。设置会保留。'),
                  if (preferences.error.isNotEmpty)
                    Column(
                      children: [
                        Text(
                          preferences.error,
                          style: const TextStyle(color: Colors.red),
                        ),
                        TextButton(
                          onPressed: preferences.retrySave,
                          child: const Text('重试保存偏好'),
                        ),
                      ],
                    ),
                  TextButton.icon(
                    onPressed: showCredits,
                    icon: const Icon(Icons.info_outline),
                    label: const Text('模型署名'),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('完成'),
            ),
          ],
        ),
      ),
    );
  }

  void showCredits() => showDialog<void>(
    context: context,
    builder: (_) => AlertDialog(
      title: const Text('模型署名'),
      content: const Text(
        'DeepSeek-chan（大肥鱼）\n原画及拆分：神宫凉子\nLive2D 建模：霓虹猫_NeonNeko\n来源：神宫凉子免费配布模型\n仅用于个人本地测试。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    ),
  );

  void toggleInput() {
    if (!inputOpen) unawaited(demo.closeVoice());
    setState(() => inputOpen = !inputOpen);
  }

  void send() {
    if (!demo.writable ||
        coordinator?.switching == true ||
        demo.busy ||
        input.text.trim().isEmpty)
      return;
    final text = input.text;
    final runtime = demo;
    final command = text.trim().replaceAll(RegExp(r'[。！!？?\s]+$'), '');
    if (const {
      '带我学习',
      '带我学这一章',
      '带我学这章',
      '带我学习这一章',
      '带我学习这章',
    }.contains(command)) {
      input.clear();
      unawaited(chooseWholeDocument());
      return;
    }
    unawaited(
      runtime.sendText(
        text,
        onAccepted: () {
          if (mounted && identical(runtime, demo) && input.text == text)
            input.clear();
        },
      ),
    );
  }

  Widget action(
    String tooltip,
    IconData icon,
    VoidCallback? onPressed, {
    Color? color,
  }) => IconButton(
    tooltip: tooltip,
    iconSize: 21,
    constraints: const BoxConstraints.tightFor(width: 44, height: 44),
    padding: EdgeInsets.zero,
    onPressed: onPressed,
    color: color,
    icon: Icon(icon),
  );

  Widget voiceAction() => action(
    !demo.audioAvailable
        ? '移动端语音暂不可用'
        : demo.voiceOn
        ? '关闭语音模式'
        : '开启连续语音',
    demo.voiceOn ? Icons.mic : Icons.mic_none,
    demo.writable &&
            !demo.audioBlocked &&
            demo.audioAvailable &&
            (demo.voiceOn || !demo.busy)
        ? demo.toggleVoice
        : null,
  );

  Widget turnStopAction() => action(
    demo.playing ? '停止播放' : '取消等待',
    Icons.stop_circle_outlined,
    demo.busy ? demo.stop : null,
  );

  Widget inputToggleAction() => action(
    inputOpen ? '收起输入' : '文字输入',
    inputOpen ? Icons.keyboard_hide : Icons.keyboard,
    toggleInput,
  );

  Widget historyAction() => action(
    chatOpen ? '返回人物' : '查看对话',
    chatOpen ? Icons.person_outline : Icons.chat_outlined,
    () => setState(() => chatOpen = !chatOpen),
  );

  Widget restoreExchangeAction() => action(
    '显示最近对话',
    Icons.unfold_more,
    () => setState(() => exchangeCollapsed = false),
  );

  Widget questionField(double height, {Color? desktopFocus}) => TextField(
    key: ValueKey('question-input-${demo.conversation}'),
    controller: input,
    autofocus: desktopFocus != null,
    maxLength: 4000,
    minLines: 1,
    maxLines: height < 300 ? 1 : 3,
    style: const TextStyle(fontSize: 16),
    textInputAction: TextInputAction.send,
    onTap: () => unawaited(demo.closeVoice()),
    decoration: InputDecoration(
      hintText: '和小七聊聊…',
      counterText: '',
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      border: desktopFocus == null
          ? const OutlineInputBorder()
          : InputBorder.none,
      focusedBorder: desktopFocus != null
          ? OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: desktopFocus),
            )
          : null,
    ),
    onSubmitted: (_) => send(),
  );

  Widget sendAction() => action(
    '发送',
    Icons.send,
    demo.busy || !demo.writable || coordinator?.switching == true ? null : send,
  );

  Widget controls(double height) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          voiceAction(),
          inputToggleAction(),
          turnStopAction(),
          historyAction(),
          if (exchangeCollapsed && currentExchange.isNotEmpty)
            restoreExchangeAction(),
          action('设置', Icons.settings_outlined, openSettings),
        ],
      ),
      if (inputOpen)
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 2, 8, 4),
          child: Row(
            children: [
              Expanded(child: questionField(height)),
              sendAction(),
            ],
          ),
        ),
    ],
  );

  Widget statusLine() {
    final icon = switch (demo.phase) {
      InteractionPhase.idle => Icons.circle_outlined,
      InteractionPhase.listening => Icons.hearing,
      InteractionPhase.processing => Icons.hourglass_top,
      InteractionPhase.speaking => Icons.volume_up_outlined,
      InteractionPhase.error => Icons.error_outline,
    };
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(icon, size: 14),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            '${demo.voiceOn ? "语音模式已开启 · " : ""}${demo.status}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12),
          ),
        ),
      ],
    );
  }

  Future<void> confirmDelete(ConversationRecord conversation) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除会话？'),
        content: Text('删除“${conversation.title}”及其消息。上传资料和学习记录会保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (confirmed == true) await coordinator?.delete(conversation.id);
  }

  Future<void> openConversations() async {
    final manager = coordinator;
    if (manager == null) {
      await initializeConversations();
      return;
    }
    try {
      await manager.refresh();
    } catch (e) {
      manager.error = '无法读取列表：$e';
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AnimatedBuilder(
        animation: manager,
        builder: (context, _) => AlertDialog(
          insetPadding: const EdgeInsets.all(12),
          title: const Text('会话'),
          content: SizedBox(
            width: 420,
            height: math.max(
              48,
              math.min(
                400,
                MediaQuery.sizeOf(context).height -
                    MediaQuery.viewInsetsOf(context).bottom -
                    180,
              ),
            ),
            child: ListView(
              children: [
                if (manager.error.isNotEmpty)
                  Text(
                    manager.error,
                    style: const TextStyle(color: Colors.red),
                  ),
                if (manager.conversations.isEmpty) const Text('暂无会话，点击新建开始'),
                ...manager.conversations.map(
                  (conversation) => ListTile(
                    title: Text(
                      conversation.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      '${conversation.isWholeDocumentLearning ? '学习会话' : '普通会话'} · '
                      '${DateTime.fromMillisecondsSinceEpoch(conversation.updatedAt).toLocal().toString().substring(0, 16)}${manager.hasUnsaved(conversation.id) ? ' · 有未保存消息' : ''}',
                    ),
                    selected: manager.current?.conversation == conversation.id,
                    onTap: manager.switching
                        ? null
                        : () async {
                            await manager.open(conversation.id);
                            if (context.mounted &&
                                manager.current?.conversation ==
                                    conversation.id)
                              Navigator.pop(context);
                          },
                    trailing: IconButton(
                      tooltip: '删除会话',
                      icon: const Icon(Icons.delete_outline),
                      onPressed: manager.switching
                          ? null
                          : () => confirmDelete(conversation),
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: manager.switching
                  ? null
                  : () async {
                      await manager.create();
                      if (context.mounted) Navigator.pop(context);
                    },
              child: const Text('新建会话'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('返回'),
            ),
          ],
        ),
      ),
    );
  }

  String messageStatus(Map<String, String> message, {bool showPending = true}) {
    if (message['role'] != 'user') return '';
    final status =
        demo.journal?.records
            .where((r) => r.id == message['turn_id'])
            .firstOrNull
            ?.status
            .name ??
        message['generation_status'];
    return switch (status) {
      'failed' => '（生成失败）',
      'cancelled' => '（已取消）',
      'interrupted' => '（已中断）',
      'completed' => '',
      _ => showPending && message['pending'] == 'true' ? '（尚未完成）' : '',
    };
  }

  Future<void> changeScope(Map<String, dynamic>? scope) async {
    final runtime = demo;
    final journal = runtime.journal;
    if (journal == null || !runtime.writable) return;
    runtime.writable = false;
    try {
      await runtime.closeVoice();
      await runtime.stop();
      await journal.waitForSave();
      if (runtime.busy || runtime.cleanupError.isNotEmpty) {
        throw StateError('当前话轮尚未完成清理');
      }
      await journal.changeScope(scope);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('资料范围未保存：$e')));
      }
    } finally {
      if (!journal.conflicted && identical(runtime, demo))
        runtime.writable = true;
      if (mounted) setState(() {});
    }
  }

  Future<void> selectScope() async {
    final runtime = demo;
    final scope = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => ScopeDialog(library: library),
    );
    if (!mounted || scope == null || !identical(runtime, demo)) return;
    await changeScope(scope);
  }

  Future<void> loadLearningReferences(DemoController runtime) async {
    final repository = runtime.journal?.repository;
    if (repository is! LearningConversationStorage) return;
    try {
      final storage = repository as LearningConversationStorage;
      final references = await storage.learningReferences(runtime.conversation);
      var session = await storage.learningSession(runtime.conversation);
      final visible = <String>[];
      for (final id in references) {
        try {
          final response = await library.client
              .get(
                Uri.parse(
                  '${library.api.replaceFirst(RegExp(r'/$'), '')}/api/v1/learning/records/$id',
                ),
              )
              .timeout(const Duration(seconds: 10));
          if (response.statusCode == 404 &&
              runtime.journal != null &&
              runtime.writable) {
            await storage.removeLearningReference(
              runtime.conversation,
              runtime.journal!.owner,
              id,
            );
            continue;
          }
        } catch (_) {
          // Keep the entry available when the local service is temporarily unreachable.
        }
        visible.add(id);
      }
      final currentRecord = session['record_id'];
      if (currentRecord != null &&
          !visible.contains(currentRecord) &&
          runtime.journal != null &&
          runtime.writable) {
        await storage.saveLearningSession(
          runtime.conversation,
          runtime.journal!.owner,
          teaching: false,
        );
        session = {'mode': 'free', 'record_id': null};
      }
      if (mounted && identical(runtime, demo))
        setState(() {
          learningReferences = visible;
          learningSession = session;
        });
    } catch (_) {
      if (mounted && identical(runtime, demo)) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('学习记录入口暂时无法读取')));
      }
    }
  }

  LearningApi get learningApi => LearningApi(library);

  void showLearningError(Object error) {
    if (mounted)
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('$error')));
  }

  Future<void> chooseWholeDocument() async {
    final runtime = demo;
    if (openingWholeLearning || !runtime.writable || wholeConversation != null)
      return;
    setState(() => openingWholeLearning = true);
    try {
      var scope = runtime.journal?.scope;
      scope ??= await showDialog<Map<String, dynamic>>(
        context: context,
        builder: (_) => ScopeDialog(library: library),
      );
      if (!mounted || !identical(runtime, demo) || scope == null) return;
      final result = await library.request(
        'POST',
        'scopes/validate',
        body: scope,
      );
      if (!mounted || !identical(runtime, demo)) return;
      final documents = learningItems(result['documents']);
      if (documents.isEmpty) throw const FormatException('请选择一份可用资料');
      final selected = await showDialog<Map<String, dynamic>>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('选择整份学习资料'),
          content: SizedBox(
            width: 450,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final document in documents)
                    ListTile(
                      title: Text('${document['display_name']}'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => Navigator.pop(dialog, document),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('取消'),
            ),
          ],
        ),
      );
      if (!mounted || !identical(runtime, demo) || selected == null) return;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('开始整份学习'),
          content: Text('学习《${selected['display_name']}》的整份资料。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('确认学习'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted || !identical(runtime, demo)) return;
      final matchingScope = learningItems(scope['documents'])
          .firstWhere((item) => item['document_id'] == selected['id']);
      await launchWholeLearning(
        runtime,
        selected['id'] as String,
        matchingScope['parse_version'] as String,
      );
    } catch (error) {
      if (identical(runtime, demo)) showLearningError(error);
    } finally {
      if (mounted) setState(() => openingWholeLearning = false);
    }
  }

  Future<void> launchWholeLearning(
    DemoController runtime,
    String documentId,
    String version,
  ) async {
    final response = await learningApi.request(
      'POST',
      'whole-documents',
      body: {
        'rules_version': '2.8',
        'scope': {
          'documents': [
            {'document_id': documentId, 'parse_version': version},
          ],
        },
      },
    );
    if (!mounted || !identical(runtime, demo)) return;
    await showWholeLearning(
      runtime,
      learningMap(response['record']),
      autoStart: true,
    );
  }

  Future<void> showWholeLearning(
    DemoController runtime,
    Map<String, dynamic> record, {
    bool autoStart = false,
  }) async {
    final id = record['id'] as String;
    if (record['rules_version'] != '2.8')
      throw const FormatException('此记录采用旧学习流程，请从学习记录查看');
    if (!mounted || !identical(runtime, demo)) return;
    final opened = await coordinator?.openLearningConversation(
      documentId: record['document_id'] as String,
      recordId: id,
      documentName: record['document_name'] as String,
      parseVersion: record['parse_version'] as String,
    );
    if (!mounted) return;
    if (opened != true) {
      if (identical(runtime, demo)) showLearningError('无法打开学习会话，请重试');
      return;
    }
    if (autoStart && wholeConversation?.learningRecordId == id) {
      setState(() => requestedLearningStart = id);
    }
  }

  Future<void> resumeWholeLearning(String documentId, String id) async {
    final runtime = demo;
    try {
      final record = await learningApi.request('GET', 'records/$id');
      if (!mounted || !identical(runtime, demo)) return;
      if (record['document_id'] != documentId)
        throw const FormatException('学习资料不匹配');
      if (libraryOpen) closeLibrary();
      await showWholeLearning(runtime, record);
    } catch (error) {
      if (identical(runtime, demo)) showLearningError(error);
    }
  }

  Future<void> recommendLearning() async {
    final runtime = demo;
    if (suggesting || openingWholeLearning || !runtime.writable) return;
    runtime.prepareLearningPlayback();
    setState(() => suggesting = true);
    try {
      await runtime.closeVoice();
      await runtime.stop();
      if (!mounted ||
          !identical(demo, runtime) ||
          runtime.cleanupError.isNotEmpty)
        return;
      final choice = await showDialog<Map<String, dynamic>>(
        context: context,
        builder: (_) => LearningSuggestionDialog(
          library: library,
          demo: runtime,
          isCurrent: () => mounted && identical(demo, runtime) && !libraryOpen,
        ),
      );
      if (!mounted || !identical(demo, runtime)) return;
      await runtime.stop();
      if (!mounted || !identical(demo, runtime) || choice == null) return;
      final suggestion = learningMap(choice['suggestion']);
      if (suggestion['mode'] == 'review') {
        final review = learningMap(choice['review']);
        final resume = await showDialog<String>(
          context: context,
          builder: (_) => LearningTopicReview(
            library: library,
            suggestion: suggestion,
            review: review,
          ),
        );
        if (resume != null && mounted && identical(demo, runtime)) {
          await resumeWholeLearning(
            suggestion['document_id'] as String,
            resume,
          );
        }
      } else {
        await launchWholeLearning(
          runtime,
          suggestion['document_id'] as String,
          suggestion['parse_version'] as String,
        );
      }
    } catch (error) {
      if (identical(runtime, demo)) showLearningError(error);
    } finally {
      if (mounted) setState(() => suggesting = false);
    }
  }

  Widget wholeLearningPane(
    ConversationRecord conversation, {
    bool inlineSubtitle = false,
  }) => WholeDocumentLearningPane(
    key: ValueKey(conversation.id),
    library: library,
    demo: demo,
    recordId: conversation.learningRecordId!,
    writable: demo.writable && coordinator?.switching != true,
    inlineSubtitle: inlineSubtitle,
    startRequested: requestedLearningStart == conversation.learningRecordId,
    onStartConsumed: () {
      if (requestedLearningStart == conversation.learningRecordId) {
        setState(() => requestedLearningStart = null);
      }
    },
  );

  Future<void> openLearning([String? recordId]) async {
    final runtime = demo;
    if (recordId == null && runtime.journal?.scope == null) {
      await selectScope();
      if (!mounted ||
          !identical(runtime, demo) ||
          runtime.journal?.scope == null)
        return;
    }
    await runtime.closeVoice();
    await runtime.stop();
    if (!mounted ||
        !identical(runtime, demo) ||
        runtime.cleanupError.isNotEmpty)
      return;
    final journal = runtime.journal;
    final sessionStorage = journal?.repository;
    if (journal != null && sessionStorage is LearningConversationStorage) {
      await (sessionStorage as LearningConversationStorage).saveLearningSession(
        runtime.conversation,
        journal.owner,
        teaching: true,
        recordId: recordId,
      );
    }
    await Navigator.of(context).push<void>(
      PageRouteBuilder<void>(
        opaque: false,
        pageBuilder: (context, animation, secondaryAnimation) {
          final page = LearningPage(
            library: library,
            scope: runtime.journal?.scope,
            conversationId: runtime.conversation,
            initialRecordId: recordId,
            demo: runtime,
            onRecordSelected: (id) async {
              final journal = runtime.journal;
              final repository = journal?.repository;
              if (journal != null &&
                  repository is LearningConversationStorage) {
                await (repository as LearningConversationStorage)
                    .addLearningReference(
                      runtime.conversation,
                      journal.owner,
                      id,
                    );
                await (repository as LearningConversationStorage)
                    .saveLearningSession(
                      runtime.conversation,
                      journal.owner,
                      teaching: true,
                      recordId: id,
                    );
              }
            },
          );
          return LayoutBuilder(
            builder: (context, constraints) {
              if (constraints.maxWidth < 900) return page;
              return Align(
                alignment: Alignment.centerRight,
                child: SizedBox(
                  width: 460,
                  height: constraints.maxHeight,
                  child: page,
                ),
              );
            },
          );
        },
      ),
    );
    if (journal != null &&
        sessionStorage is LearningConversationStorage &&
        identical(runtime, demo)) {
      await (sessionStorage as LearningConversationStorage).saveLearningSession(
        runtime.conversation,
        journal.owner,
        teaching: false,
      );
    }
    if (mounted && identical(runtime, demo))
      await loadLearningReferences(runtime);
  }

  Future<void> editLearningTopic() async {
    final runtime = demo;
    final journal = runtime.journal;
    if (journal == null || !runtime.writable) return;
    final controller = TextEditingController(text: journal.learningTopic ?? '');
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('学习主题'),
        content: TextField(
          controller: controller,
          maxLength: 200,
          decoration: const InputDecoration(hintText: '可选'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (!mounted || result == null || !identical(runtime, demo)) return;
    try {
      await journal.setLearningTopic(
        result.trim().isEmpty ? null : result.trim(),
      );
    } catch (e) {
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('学习主题未保存：$e')));
    }
    if (mounted) setState(() {});
  }

  List<Widget> learningControls({bool sidebar = false}) {
    final journal = demo.journal;
    if (journal == null || wholeConversation != null) return const [];
    final scope = journal.scope;
    final teaching = learningSession['mode'] == 'teaching';
    final style = sidebar
        ? TextButton.styleFrom(alignment: Alignment.centerLeft)
        : null;
    return [
      TextButton.icon(
        style: style,
        onPressed: demo.writable ? selectScope : null,
        icon: const Icon(Icons.library_books_outlined),
        label: scope == null
            ? const Text('选择资料')
            : ScopeSummary(
                key: ValueKey(
                  '${demo.conversation}-${journal.scopeEpoch}-$scopeStatusRevision',
                ),
                library: library,
                scope: scope,
              ),
      ),
      if (scope != null)
        TextButton(
          style: style,
          onPressed: demo.writable ? () => changeScope(null) : null,
          child: const Text('清除范围'),
        ),
      if (scope != null)
        DropdownButton<String>(
          isExpanded: sidebar,
          value: demo.retrievalMode,
          items: const [
            DropdownMenuItem(value: 'hybrid', child: Text('混合检索')),
            DropdownMenuItem(value: 'vector', child: Text('向量检索')),
            DropdownMenuItem(value: 'keyword', child: Text('关键词检索')),
          ],
          onChanged: demo.writable && !demo.busy && !demo.voiceOn
              ? (value) {
                  if (value != null) setState(() => demo.retrievalMode = value);
                }
              : null,
        ),
      TextButton(
        style: style,
        onPressed: demo.writable ? editLearningTopic : null,
        child: Text(
          journal.learningTopic == null
              ? '学习主题'
              : '主题：${journal.learningTopic}',
          overflow: TextOverflow.ellipsis,
        ),
      ),
      TextButton.icon(
        style: style,
        onPressed: demo.writable && !openingWholeLearning
            ? chooseWholeDocument
            : null,
        icon: const Icon(Icons.school_outlined),
        label: const Text('带我学习'),
      ),
      if (scope != null)
        TextButton(
          style: style,
          onPressed: demo.writable
              ? () =>
                    openLearning(teaching ? learningSession['record_id'] : null)
              : null,
          child: const Text('旧版教学'),
        ),
      for (final id in learningReferences)
        TextButton(
          style: style,
          onPressed: demo.writable ? () => openLearning(id) : null,
          child: const Text('查看学习记录'),
        ),
    ];
  }

  Widget messages() => LayoutBuilder(
    builder: (context, constraints) => Column(
      children: [
        if (managesConversations && constraints.maxHeight >= 100)
          Row(
            children: [
              Expanded(
                child: TextButton.icon(
                  onPressed: openConversations,
                  icon: const Icon(Icons.history),
                  label: const Text('会话列表'),
                ),
              ),
              IconButton(
                tooltip: '新建会话',
                onPressed: coordinator?.switching == true
                    ? null
                    : coordinator?.create,
                icon: const Icon(Icons.add_comment_outlined),
              ),
            ],
          ),
        if (demo.journal != null && constraints.maxHeight >= 180)
          Wrap(alignment: WrapAlignment.center, children: learningControls()),
        Expanded(child: messageList()),
      ],
    ),
  );

  Widget messageList() => demo.messages.isEmpty
      ? const Center(child: Text('和小七聊聊，消息会显示在这里'))
      : ListView.builder(
          key: const ValueKey('full-conversation'),
          reverse: true,
          padding: const EdgeInsets.all(8),
          itemCount: demo.messages.length,
          itemBuilder: (_, index) {
            final message = demo.messages[demo.messages.length - 1 - index];
            final assistant = message['role'] == 'assistant';
            final record = assistant
                ? demo.journal?.records
                      .where((r) => r.id == message['turn_id'])
                      .firstOrNull
                : null;
            return Card(
              margin: const EdgeInsets.symmetric(vertical: 4),
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      assistant ? '小七' : '你',
                      style: const TextStyle(fontSize: 12),
                    ),
                    const SizedBox(height: 4),
                    if (AnswerStatus.fromWire(message['answer_status'])?.label
                        case final String label)
                      Text(
                        label,
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                    if (record != null &&
                        (record.segments.isNotEmpty ||
                            record.citations.isNotEmpty))
                      SourceAnswer(
                        key: ValueKey('${record.id}-$scopeStatusRevision'),
                        record: record,
                        library: library,
                      )
                    else
                      SelectableText(
                        '${message['content']}${messageStatus(message)}',
                        semanticsLabel:
                            '${message['content']}${messageStatus(message)}',
                      ),
                    if (assistant)
                      Align(
                        alignment: Alignment.centerRight,
                        child: action(
                          demo.audioAvailable ? '朗读此回答' : '移动端朗读暂不可用',
                          Icons.volume_up_outlined,
                          demo.busy || demo.audioBlocked || !demo.audioAvailable
                              ? null
                              : () => demo.readAnswer(
                                  record?.speechText ?? message['content']!,
                                ),
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        );

  List<Map<String, String>> get currentExchange {
    final question = demo.messages.lastIndexWhere((m) => m['role'] == 'user');
    if (question < exchangeStart) return [];
    return demo.messages.sublist(question);
  }

  double textHeight(String text, double width, TextStyle style) {
    final painter = TextPainter(
      text: TextSpan(text: text.isEmpty ? ' ' : text, style: style),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout(maxWidth: math.max(1, width));
    final height = painter.height;
    painter.dispose();
    return height;
  }

  static const exchangeStyle = TextStyle(fontSize: 14, height: 1.4);

  String exchangeText(Map<String, String> message) => [
    if (AnswerStatus.fromWire(message['answer_status'])?.label
        case final String label)
      label,
    '${message['role'] == 'user' ? '你' : '小七'}：${message['content']}${messageStatus(message, showPending: false)}',
  ].join('\n');

  Widget exchangeItem(Map<String, String> message) {
    final record = message['role'] == 'assistant'
        ? demo.journal?.records
              .where((r) => r.id == message['turn_id'])
              .firstOrNull
        : null;
    if (record != null &&
        (record.segments.isNotEmpty || record.citations.isNotEmpty)) {
      return Column(
        key: const ValueKey('current-answer'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('小七：', style: exchangeStyle),
          if (record.answerStatus?.label case final String label)
            Text(label, style: const TextStyle(fontSize: 12)),
          SourceAnswer(record: record, library: library),
        ],
      );
    }
    return Text(
      exchangeText(message),
      style: exchangeStyle,
      key: ValueKey(
        message['role'] == 'user' ? 'current-question' : 'current-answer',
      ),
    );
  }

  Widget feedback(
    double maxHeight,
    ColorScheme colors, {
    bool showExchange = true,
    bool onScene = false,
  }) {
    final exchange = currentExchange;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (demo.subtitle.isNotEmpty)
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: math.min(
                52,
                exchangeCollapsed ? maxHeight : maxHeight * .35,
              ),
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: onScene ? const Color(0xe6232036) : Colors.transparent,
                borderRadius: BorderRadius.circular(10),
              ),
              child: SingleChildScrollView(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 4,
                  ),
                  child: Text(
                    demo.subtitle,
                    key: const ValueKey('subtitle'),
                    textAlign: TextAlign.center,
                    style: onScene
                        ? const TextStyle(color: Colors.white)
                        : null,
                  ),
                ),
              ),
            ),
          ),
        if (showExchange && exchange.isNotEmpty && !exchangeCollapsed)
          Flexible(
            child: Material(
              key: const ValueKey('current-exchange-card'),
              color: Colors.transparent,
              child: Row(
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (var i = 0; i < exchange.length; i++) ...[
                              if (i > 0) const SizedBox(height: 6),
                              Align(
                                alignment: exchange[i]['role'] == 'user'
                                    ? Alignment.centerRight
                                    : Alignment.centerLeft,
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(
                                    maxWidth: 540,
                                  ),
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      color: exchange[i]['role'] == 'user'
                                          ? colors.primaryContainer
                                          : colors.surface,
                                      borderRadius: BorderRadius.circular(14),
                                    ),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                        vertical: 8,
                                      ),
                                      child: exchangeItem(exchange[i]),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                  action(
                    '收起最近对话',
                    Icons.expand_less,
                    () =>
                        setState(() => exchangeCollapsed = !exchangeCollapsed),
                    color: onScene ? Colors.white : null,
                  ),
                  action(
                    '查看全文',
                    Icons.open_in_new,
                    () => setState(() => chatOpen = true),
                    color: onScene ? Colors.white : null,
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget avatarStage({bool onScene = false}) => SizedBox(
    key: const ValueKey('avatar-stage'),
    child: Stack(
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: Live2DView(key: avatarViewKey, controller: avatar),
          ),
        ),
        if (!loaded)
          Center(
            child: avatarError == null
                ? CircularProgressIndicator(
                    color: onScene ? Colors.white70 : null,
                  )
                : SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          avatarError!,
                          textAlign: TextAlign.center,
                          style: onScene
                              ? const TextStyle(color: Colors.white)
                              : null,
                        ),
                        TextButton(
                          onPressed: loadAvatar,
                          style: onScene
                              ? TextButton.styleFrom(
                                  foregroundColor: Colors.white,
                                )
                              : null,
                          child: const Text('重新加载人物'),
                        ),
                      ],
                    ),
                  ),
          ),
      ],
    ),
  );

  Widget turnStatus(ThemeData theme) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      statusLine(),
      if (demo.error.isNotEmpty || preferences.error.isNotEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Text(
            demo.error.isNotEmpty ? demo.error : preferences.error,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12, color: theme.colorScheme.error),
          ),
        ),
    ],
  );

  Widget desktopComposer(double height, ColorScheme colors) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        border: Border.all(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        child: Row(
          children: [
            Material(
              color: colors.primaryContainer,
              shape: const CircleBorder(),
              child: IconButtonTheme(
                data: IconButtonThemeData(
                  style: IconButton.styleFrom(
                    foregroundColor: colors.onPrimaryContainer,
                  ),
                ),
                child: voiceAction(),
              ),
            ),
            const SizedBox(width: 4),
            Expanded(
              child: inputOpen
                  ? questionField(height, desktopFocus: colors.primary)
                  : Tooltip(
                      message: '文字输入',
                      child: TextButton(
                        onPressed: toggleInput,
                        style: TextButton.styleFrom(
                          alignment: Alignment.centerLeft,
                          foregroundColor: colors.onSurfaceVariant,
                        ),
                        child: const Text('和小七聊聊…'),
                      ),
                    ),
            ),
            if (inputOpen) ...[sendAction(), inputToggleAction()],
            turnStopAction(),
            action('设置', Icons.settings_outlined, openSettings),
          ],
        ),
      ),
    ),
  );

  Widget stageBackdrop() => Stack(
    fit: StackFit.expand,
    children: [
      const ColoredBox(color: Color(0xff252542)),
      Image.asset(
        'assets/workspace/reading-room.webp',
        key: const ValueKey('workspace-reading-room'),
        fit: BoxFit.cover,
        excludeFromSemantics: true,
        errorBuilder: (_, _, _) => const SizedBox.shrink(),
      ),
      const DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0x13201938), Color(0x00201938), Color(0x57221932)],
            stops: [0, .54, 1],
          ),
        ),
      ),
    ],
  );

  Widget desktopStage(ThemeData theme, double height) {
    final colors = theme.colorScheme;
    return DecoratedBox(
      key: const ValueKey('workspace-stage'),
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border.all(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(22),
        boxShadow: const [
          BoxShadow(
            color: Color(0x151b1740),
            blurRadius: 20,
            offset: Offset(0, 8),
          ),
        ],
      ),
      child: Column(
        children: [
          Expanded(
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: LayoutBuilder(
                  builder: (context, space) {
                    final feedbackHeight = math.min(
                      168.0,
                      space.maxHeight * .42,
                    );
                    return Stack(
                      fit: StackFit.expand,
                      children: [
                        stageBackdrop(),
                        Positioned.fill(
                          child: Center(
                            child: SizedBox(
                              width: math.min(space.maxWidth, space.maxHeight),
                              height: space.maxHeight,
                              child: avatarStage(onScene: true),
                            ),
                          ),
                        ),
                        if (demo.subtitle.isNotEmpty ||
                            (!chatOpen &&
                                !exchangeCollapsed &&
                                currentExchange.isNotEmpty))
                          Positioned(
                            left: 8,
                            right: 8,
                            bottom: 6,
                            height: feedbackHeight,
                            child: Align(
                              alignment: Alignment.bottomCenter,
                              child: feedback(
                                feedbackHeight,
                                colors,
                                showExchange: !chatOpen,
                                onScene: true,
                              ),
                            ),
                          ),
                        Positioned(
                          top: 12,
                          left: 12,
                          child: Material(
                            color: const Color(0xc929243e),
                            borderRadius: BorderRadius.circular(18),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 7,
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    demo.voiceOn
                                        ? Icons.graphic_eq
                                        : Icons.circle,
                                    size: demo.voiceOn ? 15 : 7,
                                    color: const Color(0xffb8c8f8),
                                  ),
                                  const SizedBox(width: 7),
                                  const Text(
                                    '小七',
                                    style: TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        Positioned(
                          top: 10,
                          right: 10,
                          child: Material(
                            color: colors.surface.withValues(alpha: .94),
                            borderRadius: BorderRadius.circular(12),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (exchangeCollapsed &&
                                    currentExchange.isNotEmpty)
                                  restoreExchangeAction(),
                                if (wholeConversation == null) historyAction(),
                              ],
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
          turnStatus(theme),
          if (wholeConversation == null) desktopComposer(height, colors),
        ],
      ),
    );
  }

  Widget workspaceSection(
    ThemeData theme,
    IconData icon,
    String title,
    List<Widget> children, {
    Key? key,
  }) {
    final colors = theme.colorScheme;
    return Material(
      key: key,
      color: colors.surface,
      shape: RoundedRectangleBorder(
        side: BorderSide(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(icon, color: colors.primary, size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            if (children.isNotEmpty) const SizedBox(height: 14),
            ...children,
          ],
        ),
      ),
    );
  }

  Widget learningRail(ThemeData theme) {
    final current = coordinator?.conversations
        .where((entry) => entry.id == demo.conversation)
        .firstOrNull;
    return ListView(
      key: const ValueKey('workspace-learning'),
      padding: EdgeInsets.zero,
      children: [
        workspaceSection(theme, Icons.school_outlined, '学习区', [
          if (current != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                current.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium,
              ),
            ),
          ...learningControls(sidebar: true),
        ], key: const ValueKey('workspace-learning-card')),
      ],
    );
  }

  Widget contextRail(ThemeData theme) {
    final journal = demo.journal;
    final turn = journal == null
        ? null
        : journal.records
              .where((record) => record.scopeEpoch == journal.scopeEpoch)
              .lastOrNull;
    final lastMessage = journal == null ? demo.messages.lastOrNull : null;
    final status = switch (turn?.status.name ??
        lastMessage?['generation_status']) {
      'pending' => '正在生成',
      'completed' => '回答完成',
      'failed' => '生成失败',
      'cancelled' => '已取消',
      'interrupted' => '已中断',
      _ when demo.busy => '正在处理',
      _ when lastMessage?['role'] == 'assistant' => '回答完成',
      _ => '等待提问',
    };
    final citations = turn?.citations ?? const <Map<String, dynamic>>[];
    return ListView(
      key: const ValueKey('workspace-context'),
      padding: EdgeInsets.zero,
      children: [
        workspaceSection(theme, Icons.graphic_eq, '对话状态', [
          Align(
            alignment: Alignment.centerLeft,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: theme.colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(20),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                child: Text(
                  status,
                  key: const ValueKey('workspace-turn-status'),
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.onPrimaryContainer,
                  ),
                ),
              ),
            ),
          ),
          if (turn != null) ...[
            const SizedBox(height: 10),
            Text(turn.source == TurnSource.voice ? '语音提问' : '文字提问'),
            if (turn.status == GenerationStatus.completed &&
                turn.updatedAt > turn.createdAt)
              Text(
                '话轮耗时 ${((turn.updatedAt - turn.createdAt) / 1000).toStringAsFixed(1)} 秒',
                style: theme.textTheme.bodySmall,
              ),
          ],
        ], key: const ValueKey('workspace-turn-card')),
        const SizedBox(height: 12),
        workspaceSection(theme, Icons.bookmark_border, '资料出处', [
          if (citations.isEmpty)
            Text(
              '本轮暂无资料出处',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          if (citations.isNotEmpty)
            SourceReferences(
              library: library,
              sources: citations,
              stacked: true,
            ),
        ]),
      ],
    );
  }

  Widget desktopWorkspace(ThemeData theme, double width, double height) {
    final learning = wholeConversation;
    final leftWidth = (width * .185).clamp(190.0, 240.0);
    final baseRightWidth = (width * .236).clamp(250.0, 316.0);
    final minChatWidth = math.max(320.0, baseRightWidth);
    final maxRightWidth = math.min(480.0, width - leftWidth - 432);
    final rightWidth = learning != null
        ? width * .38
        : chatOpen
        ? chatPanelWidth.clamp(minChatWidth, maxRightWidth)
        : baseRightWidth;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
      child: Row(
        key: const ValueKey('desktop-workspace'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(width: leftWidth, child: learningRail(theme)),
          const SizedBox(width: 12),
          Expanded(child: desktopStage(theme, height)),
          const SizedBox(width: 12),
          SizedBox(
            width: rightWidth,
            child: learning != null
                ? wholeLearningPane(learning)
                : chatOpen
                ? Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Positioned.fill(
                        child: Material(
                          key: const ValueKey('chat-panel'),
                          color: theme.colorScheme.surface,
                          borderRadius: BorderRadius.circular(18),
                          child: Padding(
                            padding: const EdgeInsets.all(8),
                            child: Column(
                              children: [
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    8,
                                    6,
                                    8,
                                    0,
                                  ),
                                  child: Align(
                                    alignment: Alignment.centerLeft,
                                    child: Text(
                                      '对话记录',
                                      style: theme.textTheme.titleMedium,
                                    ),
                                  ),
                                ),
                                Expanded(child: messageList()),
                              ],
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        top: 0,
                        bottom: 0,
                        left: 0,
                        width: 12,
                        child: MouseRegion(
                          cursor: SystemMouseCursors.resizeLeftRight,
                          child: GestureDetector(
                            key: const ValueKey('chat-resize-handle'),
                            behavior: HitTestBehavior.translucent,
                            onHorizontalDragUpdate: (details) => setState(() {
                              chatPanelWidth = (rightWidth - details.delta.dx)
                                  .clamp(minChatWidth, maxRightWidth);
                            }),
                            child: const Center(
                              child: VerticalDivider(width: 1),
                            ),
                          ),
                        ),
                      ),
                    ],
                  )
                : contextRail(theme),
          ),
        ],
      ),
    );
  }

  PreferredSizeWidget? conversationNotice() {
    final manager = coordinator;
    final unsaved = manager?.unsaved ?? [];
    final message = storageError.isNotEmpty
        ? storageError
        : manager?.needsCleanup == true
        ? '旧会话清理未确认，语音暂不可用；可重试清理'
        : unsaved.isNotEmpty
        ? unsaved.first.error.isEmpty
              ? '正在保存消息…'
              : unsaved.first.error
        : manager?.error ?? '';
    if (message.isEmpty && !initializing) return null;
    return PreferredSize(
      preferredSize: const Size.fromHeight(48),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          children: [
            Expanded(
              child: Text(
                initializing ? '正在恢复会话…' : message,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12),
              ),
            ),
            if (!initializing)
              TextButton(
                onPressed: () async {
                  if (storageError.isNotEmpty) {
                    await initializeConversations();
                  } else if (manager?.needsCleanup == true) {
                    await manager!.retryCleanup();
                  } else if (unsaved.isNotEmpty) {
                    await manager?.retryStorage();
                  } else if (manager?.current != null) {
                    await manager!.open(manager.current!.conversation);
                  } else {
                    await openConversations();
                  }
                },
                child: const Text('重试'),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: demo,
    builder: (context, _) {
      final dark = preferences.theme == CompanionTheme.dark;
      final window = MediaQuery.sizeOf(context);
      final desktop = window.width >= 1040 && window.height >= 540;
      final canvas = background;
      final seeded = ColorScheme.fromSeed(
        seedColor: const Color(0xff4553a5),
        brightness: dark ? Brightness.dark : Brightness.light,
      );
      final colors = !dark && preferences.theme != CompanionTheme.blue
          ? seeded.copyWith(
              primary: const Color(0xff4553a5),
              primaryContainer: const Color(0xffe7e9fb),
              onPrimaryContainer: const Color(0xff303b80),
              tertiaryContainer: const Color(0xffe3eee3),
              onTertiaryContainer: const Color(0xff315842),
              surface: const Color(0xfffffcf7),
              surfaceContainerLow: const Color(0xfff9f5ef),
              outlineVariant: const Color(0xffe6ddd1),
              onSurface: const Color(0xff252239),
              onSurfaceVariant: const Color(0xff5f5b70),
            )
          : seeded;
      final theme = ThemeData(
        colorScheme: colors,
        scaffoldBackgroundColor: canvas,
      );
      const title = Text(
        '小七 · 学习伴侣',
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
      );
      return Theme(
        data: theme,
        child: Scaffold(
          backgroundColor: canvas,
          appBar: libraryOpen
              ? null
              : AppBar(
                  toolbarHeight: desktop ? 56 : 40,
                  title: desktop
                      ? Row(
                          children: [
                            DecoratedBox(
                              decoration: BoxDecoration(
                                color: colors.primaryContainer,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.all(8),
                                child: Icon(
                                  Icons.auto_stories_outlined,
                                  size: 18,
                                  color: colors.onPrimaryContainer,
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            const Flexible(child: title),
                            const SizedBox(width: 12),
                            DecoratedBox(
                              decoration: BoxDecoration(
                                color: colors.surfaceContainerLow,
                                borderRadius: BorderRadius.circular(14),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 9,
                                  vertical: 4,
                                ),
                                child: Text(
                                  wholeConversation != null
                                      ? '学习会话'
                                      : demo.voiceOn
                                      ? '连续语音'
                                      : learningSession['mode'] == 'teaching'
                                      ? '教学会话'
                                      : demo.journal?.scope != null
                                      ? '资料问答'
                                      : '自由对话',
                                  style: TextStyle(
                                    color: colors.onSurfaceVariant,
                                    fontSize: 12,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        )
                      : title,
                  backgroundColor: desktop ? colors.surface : canvas,
                  elevation: 0,
                  surfaceTintColor: Colors.transparent,
                  shape: desktop
                      ? Border(bottom: BorderSide(color: colors.outlineVariant))
                      : null,
                  actions: [
                    if (managesConversations && desktop)
                      TextButton(
                        onPressed:
                            initializing ||
                                suggesting ||
                                openingWholeLearning ||
                                coordinator?.switching == true ||
                                !demo.writable
                            ? null
                            : recommendLearning,
                        child: const Text('开始学习'),
                      ),
                    if (managesConversations && !desktop)
                      action(
                        '开始学习',
                        Icons.school_outlined,
                        initializing ||
                                suggesting ||
                                openingWholeLearning ||
                                coordinator?.switching == true ||
                                !demo.writable
                            ? null
                            : recommendLearning,
                      ),
                    if (desktop && managesConversations)
                      action(
                        '新建会话',
                        Icons.add_comment_outlined,
                        initializing || coordinator?.switching == true
                            ? null
                            : coordinator?.create,
                      ),
                    if (managesConversations)
                      IconButton(
                        tooltip: '管理会话',
                        onPressed: initializing || libraryOpen
                            ? null
                            : openConversations,
                        icon: const Icon(Icons.history),
                      ),
                    if (desktop)
                      Tooltip(
                        message: '资料库',
                        child: TextButton.icon(
                          onPressed: initializing ? null : openLibrary,
                          icon: const Icon(
                            Icons.folder_open_outlined,
                            size: 18,
                          ),
                          label: const Text('资料库'),
                        ),
                      )
                    else
                      IconButton(
                        tooltip: '资料库',
                        onPressed: initializing ? null : openLibrary,
                        icon: const Icon(Icons.folder_open),
                      ),
                    if (desktop) const SizedBox(width: 4),
                    Tooltip(
                      message: '运行体检',
                      child: TextButton.icon(
                        onPressed: () => openRuntimeHealth(theme),
                        style: desktop
                            ? TextButton.styleFrom(
                                side: BorderSide(color: colors.outlineVariant),
                                backgroundColor: colors.surfaceContainerLow,
                              )
                            : null,
                        icon: const Icon(
                          Icons.monitor_heart_outlined,
                          size: 18,
                        ),
                        label: const Text('运行体检'),
                      ),
                    ),
                    SizedBox(width: desktop ? 16 : 6),
                  ],
                  bottom: conversationNotice(),
                ),
          body: SafeArea(
            child: LayoutBuilder(
              builder: (context, space) {
                final width = space.maxWidth;
                final height = space.maxHeight;
                if (!libraryOpen && desktop) {
                  return desktopWorkspace(theme, width, height);
                }
                final learning = wholeConversation;
                if (!libraryOpen && learning != null)
                  return wholeLearningPane(learning, inlineSubtitle: true);
                final lowWide =
                    height < 320 && width >= 600 && width > height * 1.4;
                // Keep the same reading width with the desktop panel open or closed.
                final readingWidth = math.min(
                  760.0,
                  lowWide
                      ? width * .56
                      : width >= 800
                      ? width - 332
                      : width,
                );
                final inputHeight = textHeight(
                  input.text,
                  readingWidth - 60,
                  const TextStyle(fontSize: 16, height: 1.5),
                ).clamp(24.0, height < 300 ? 24.0 : 72.0);
                final footerHeight = math.min(
                  height,
                  inputOpen ? 74.0 + inputHeight : 48.0,
                );
                final statusHeight =
                    demo.error.isNotEmpty || preferences.error.isNotEmpty
                    ? 42.0
                    : 22.0;
                final hasFeedback =
                    demo.subtitle.isNotEmpty ||
                    (!exchangeCollapsed && currentExchange.isNotEmpty);
                final exchange = currentExchange;
                final exchangeHeight = exchange.isEmpty || exchangeCollapsed
                    ? 0.0
                    : math.max(
                        50.0,
                        26 +
                            (exchange.length - 1) * 6 +
                            exchange.fold<double>(
                              0,
                              (sum, message) =>
                                  sum +
                                  textHeight(
                                    exchangeText(message),
                                    readingWidth - 124,
                                    exchangeStyle,
                                  ),
                            ),
                      );
                final feedbackHeight = hasFeedback
                    ? math.min(
                        math.min(150.0, height * .24),
                        exchangeHeight + (demo.subtitle.isEmpty ? 0 : 52),
                      )
                    : 0.0;
                final stageHeight = lowWide
                    ? height
                    : math.max(1.0, height - footerHeight - statusHeight);
                final viewportWidth = math.min(
                  lowWide ? width * .42 : width,
                  stageHeight,
                );
                final maxPanelWidth = math.max(
                  320.0,
                  width - viewportWidth - 24,
                );
                final panelWidth = chatPanelWidth.clamp(320.0, maxPanelWidth);
                final widePanel =
                    !lowWide &&
                    width >= viewportWidth + panelWidth + 24 &&
                    width >= 800;
                final separateChat = chatOpen && !widePanel;
                final contentWidth = chatOpen && widePanel
                    ? width - panelWidth - 12
                    : width;
                final controlsLeft = lowWide && !chatOpen ? width * .44 : 0.0;
                final controlsWidth = lowWide && !chatOpen
                    ? width * .56
                    : contentWidth;
                final left = lowWide
                    ? (width * .42 - viewportWidth) / 2
                    : (contentWidth - viewportWidth) / 2;
                return Stack(
                  children: [
                    Positioned(
                      left: left,
                      top: 0,
                      width: viewportWidth,
                      height: stageHeight,
                      child: Offstage(
                        offstage: separateChat,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(14),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              stageBackdrop(),
                              avatarStage(onScene: true),
                            ],
                          ),
                        ),
                      ),
                    ),
                    if (chatOpen)
                      Positioned(
                        key: ValueKey(widePanel ? 'chat-panel' : 'chat-view'),
                        top: 0,
                        right: 0,
                        width: widePanel ? panelWidth : width,
                        bottom: widePanel ? 0 : footerHeight + statusHeight,
                        child: Material(
                          color: theme.colorScheme.surface,
                          borderRadius: BorderRadius.circular(12),
                          child: messages(),
                        ),
                      ),
                    if (chatOpen && widePanel)
                      Positioned(
                        top: 0,
                        bottom: 0,
                        right: panelWidth - 6,
                        width: 12,
                        child: MouseRegion(
                          cursor: SystemMouseCursors.resizeLeftRight,
                          child: GestureDetector(
                            key: const ValueKey('chat-resize-handle'),
                            behavior: HitTestBehavior.translucent,
                            onHorizontalDragUpdate: (details) => setState(() {
                              chatPanelWidth = (panelWidth - details.delta.dx)
                                  .clamp(320.0, maxPanelWidth);
                            }),
                            child: const Center(
                              child: VerticalDivider(width: 1),
                            ),
                          ),
                        ),
                      ),
                    if (!separateChat &&
                        (demo.subtitle.isNotEmpty ||
                            (!chatOpen && hasFeedback)))
                      Positioned(
                        left: controlsLeft,
                        width: controlsWidth,
                        bottom: footerHeight + statusHeight,
                        height: lowWide
                            ? math.max(0, height - footerHeight - statusHeight)
                            : feedbackHeight,
                        child: Align(
                          alignment: Alignment.bottomCenter,
                          child: SizedBox(
                            width: readingWidth,
                            child: feedback(
                              feedbackHeight,
                              theme.colorScheme,
                              showExchange: !chatOpen,
                              onScene: !lowWide,
                            ),
                          ),
                        ),
                      ),
                    Positioned(
                      left: controlsLeft,
                      width: controlsWidth,
                      bottom: footerHeight,
                      height: statusHeight,
                      child: turnStatus(theme),
                    ),
                    Positioned(
                      left: controlsLeft,
                      width: controlsWidth,
                      bottom: 0,
                      height: footerHeight,
                      child: Align(
                        alignment: Alignment.bottomCenter,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 760),
                          child: controls(height),
                        ),
                      ),
                    ),
                    if (libraryOpen) ...[
                      Positioned.fill(
                        child: LibraryPane(
                          feedbackAudio: demo,
                          controller: library,
                          onClose: closeLibrary,
                          onResumeWholeDocument: resumeWholeLearning,
                          audioCleanupPending: demo.libraryCleanupPending,
                          onRetryAudio: () => unawaited(demo.enterLibrary()),
                        ),
                      ),
                    ],
                  ],
                );
              },
            ),
          ),
        ),
      );
    },
  );
}
