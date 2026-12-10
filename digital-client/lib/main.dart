import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:live2d_flutter/live2d_flutter.dart';

import 'companion_idle_expression.dart';
import 'companion_preferences.dart';
import 'demo_controller.dart';
import 'conversations/coordinator.dart';
import 'conversations/models.dart';
import 'conversations/repository.dart';
import 'conversation_intent.dart';
import 'conversations/transcript.dart';
import 'library/controller.dart';
import 'library/page.dart';
import 'library/scope_dialog.dart';
import 'library/source_answer.dart';
import 'learning/api.dart';
import 'learning/page.dart';
import 'learning/suggestion.dart';
import 'learning/whole_document_page.dart';
import 'learning/workspace_overview.dart';
import 'open_local_entry_stub.dart'
    if (dart.library.js_interop) 'open_local_entry_web.dart';
import 'personality_editor.dart';
import 'reading_text.dart';
import 'runtime_health/page.dart';
import 'runtime_health/turn_activity.dart';
import 'runtime_health/turn_status_card.dart';
import 'speech_playback_stub.dart'
    if (dart.library.js_interop) 'speech_playback_web.dart';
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

class _PanelResizeHandle extends StatefulWidget {
  const _PanelResizeHandle({
    required this.leftPanel,
    required this.width,
    required this.minWidth,
    required this.maxWidth,
    required this.onResize,
    required this.onReset,
  });

  final bool leftPanel;
  final double width, minWidth, maxWidth;
  final ValueChanged<double> onResize;
  final VoidCallback onReset;

  @override
  State<_PanelResizeHandle> createState() => _PanelResizeHandleState();
}

class _PanelResizeHandleState extends State<_PanelResizeHandle> {
  bool hovering = false, focused = false, dragging = false;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final active = hovering || focused || dragging;
    const step = 32.0;
    final increased = math.min(widget.width + step, widget.maxWidth);
    final decreased = math.max(widget.width - step, widget.minWidth);
    void increase() => widget.onResize(step);
    void decrease() => widget.onResize(-step);
    return SizedBox(
      width: 16,
      child: Semantics(
        label: widget.leftPanel ? '调整学习栏宽度' : '调整对话区宽度',
        value: '${widget.width.round()} 像素',
        increasedValue: '${increased.round()} 像素',
        decreasedValue: '${decreased.round()} 像素',
        onIncrease: increased > widget.width ? increase : null,
        onDecrease: decreased < widget.width ? decrease : null,
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.arrowLeft):
                widget.leftPanel ? decrease : increase,
            const SingleActivator(LogicalKeyboardKey.arrowRight):
                widget.leftPanel ? increase : decrease,
            const SingleActivator(LogicalKeyboardKey.home): widget.onReset,
          },
          child: FocusableActionDetector(
            mouseCursor: SystemMouseCursors.resizeLeftRight,
            onShowHoverHighlight: (value) => setState(() => hovering = value),
            onShowFocusHighlight: (value) => setState(() => focused = value),
            child: GestureDetector(
              key: ValueKey(
                widget.leftPanel
                    ? 'learning-resize-handle'
                    : 'chat-resize-handle',
              ),
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              onDoubleTap: widget.onReset,
              onHorizontalDragStart: (_) => setState(() => dragging = true),
              onHorizontalDragEnd: (_) => setState(() => dragging = false),
              onHorizontalDragCancel: () => setState(() => dragging = false),
              onHorizontalDragUpdate: (details) => widget.onResize(
                details.delta.dx * (widget.leftPanel ? 1 : -1),
              ),
              child: Center(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: active ? colors.primary : colors.outlineVariant,
                    borderRadius: BorderRadius.circular(2),
                  ),
                  child: const SizedBox(width: 3, height: 36),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

enum _WorkspaceTab { conversation, sources, status }

class _PendingIntent {
  _PendingIntent(this.runtime, this.text, this.result, this.learningRevision)
    : scopeEpoch = runtime.journal?.scopeEpoch;

  final DemoController runtime;
  final String text;
  final ConversationIntent result;
  final Object? learningRevision;
  final int? scopeEpoch;
}

class _DemoPageState extends State<DemoPage> with WidgetsBindingObserver {
  static const _desktopConversationWidthFactor = .94;
  static const LearningConversationSession _freeLearningSession = (
    mode: LearningConversationMode.free,
    recordId: null,
  );
  late DemoController demo;
  late final DemoController placeholder;
  ConversationCoordinator? coordinator;
  ConversationRepository? ownedRepository;
  String storageError = '';
  bool initializing = false;
  late final CompanionPreferences preferences;
  final avatar = Live2DViewController();
  late final idleExpression = CompanionIdleExpression(avatar.setParameter);
  Timer? moodTimer;
  final avatarViewKey = GlobalKey();
  final scaffoldKey = GlobalKey<ScaffoldState>();
  final questionInputKey = GlobalKey();
  final questionFocus = FocusNode();
  var input = TextEditingController();
  String? avatarError;
  bool loaded = false, updatingMouth = false;
  bool chatOpen = false, inputOpen = false;
  bool stageDialogueVisible = true;
  _WorkspaceTab rightTab = _WorkspaceTab.conversation;
  final learningSources = ValueNotifier<List<Map<String, dynamic>>>(const []);
  var learningPaneKey = GlobalKey<WholeDocumentLearningPaneState>();
  final learningTranscript = ValueNotifier<List<Map<String, String>>>(const []);
  bool exchangeCollapsed = false;
  int exchangeStart = 0;
  double? chatPanelWidth, learningRailWidth;
  late final LibraryController library;
  bool libraryOpen = false, libraryProgressOpen = false;
  int scopeStatusRevision = 0;
  int recentLearningRequest = 0;
  int learningReferenceRequest = 0;
  String? learningReferenceConversation;
  List<String> learningReferences = [];
  LearningConversationSession learningSession = _freeLearningSession;
  String? requestedLearningStart;
  bool openingWholeLearning = false, suggesting = false;
  bool leavingLearning = false;
  String? returnConversationId;
  Map<String, dynamic>? recentLearningRecord;
  Map<String, dynamic>? activeLearningRecord;
  Object? _intentRequest;
  _PendingIntent? _pendingIntent;
  bool _choosingIntent = false;

  ConversationRecord? get currentConversation => coordinator?.conversations
      .where((item) => item.id == demo.conversation)
      .firstOrNull;
  ConversationRecord? get wholeConversation =>
      currentConversation?.isWholeDocumentLearning == true
      ? currentConversation
      : null;
  bool get managesConversations =>
      widget.controller == null || widget.coordinator != null;
  bool get canStartLearning =>
      !initializing &&
      !suggesting &&
      !openingWholeLearning &&
      wholeConversation == null &&
      coordinator?.switching != true &&
      demo.writable;
  bool get hasDesktopWorkspace {
    final size = MediaQuery.sizeOf(context);
    return size.width >= 900 &&
        size.height - MediaQuery.viewInsetsOf(context).bottom >= 480;
  }

  BuildContext get surfaceContext => scaffoldKey.currentContext ?? context;
  bool get audioSupported =>
      ![
        TargetPlatform.android,
        TargetPlatform.iOS,
      ].contains(defaultTargetPlatform) ||
      supportsBrowserVoiceCapture();

  @override
  void initState() {
    super.initState();
    demo = widget.controller ?? DemoController();
    exchangeStart = demo.messages.length;
    library = widget.library ?? LibraryController(api: demo.api);
    placeholder = demo;
    preferences = widget.preferences ?? CompanionPreferences();
    demo.audioAvailable = audioSupported;
    demo.textAutoSpeak = preferences.textAutoSpeak;
    preferences.addListener(preferencesChanged);
    WidgetsBinding.instance.addObserver(this);
    demo.addListener(runtimeChanged);
    demo.onLearningRequested = () => unawaited(chooseWholeDocument());
    demo.onLearningExitRequested = () => unawaited(exitWholeLearning());
    bindIntentRuntime(demo);
    demo.onAuthoredReply = refreshAvatarMood;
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
      demo.removeListener(runtimeChanged);
      demo.onLearningRequested = null;
      demo.onLearningExitRequested = null;
      unbindIntentRuntime(demo);
      _intentRequest = null;
      _pendingIntent = null;
      _choosingIntent = false;
      demo.onAuthoredReply = null;
      demo = next;
      final selected = currentConversation;
      if (selected != null && !selected.isWholeDocumentLearning) {
        returnConversationId = selected.id;
      }
      exchangeStart = demo.messages.length;
      exchangeCollapsed = false;
      rightTab = _WorkspaceTab.conversation;
      if (!hasDesktopWorkspace) chatOpen = false;
      learningSources.value = const [];
      learningTranscript.value = const [];
      learningPaneKey = GlobalKey<WholeDocumentLearningPaneState>();
      activeLearningRecord = null;
      unawaited(loadRecentLearning());
      demo.onLearningRequested = () => unawaited(chooseWholeDocument());
      demo.onLearningExitRequested = () => unawaited(exitWholeLearning());
      bindIntentRuntime(demo);
      demo.onAuthoredReply = refreshAvatarMood;
      demo.audioAvailable = audioSupported;
      demo.textAutoSpeak = preferences.textAutoSpeak;
      demo.addListener(runtimeChanged);
      input = TextEditingController(
        text: coordinator?.drafts[demo.conversation] ?? '',
      );
      input.addListener(inputChanged);
      WidgetsBinding.instance.addPostFrameCallback((_) => oldInput.dispose());
      refreshAvatarMood();
    }
    if (learningReferenceConversation != demo.conversation) {
      learningReferenceConversation = demo.conversation;
      learningReferences = [];
      learningSession = _freeLearningSession;
      unawaited(loadLearningReferences(demo));
    }
    runtimeChanged();
    setState(() {});
  }

  void inputChanged() {
    coordinator?.drafts[demo.conversation] = input.text;
    if (mounted) setState(() {});
  }

  bool get avatarIdle =>
      demo.foreground &&
      !libraryOpen &&
      !demo.inLibrary &&
      !demo.voiceOn &&
      coordinator?.switching != true &&
      demo.phase == InteractionPhase.idle &&
      (wholeConversation == null || lesson?.busy == false);

  void syncAvatarMood() => idleExpression.setIdle(avatarIdle);

  void runtimeChanged() {
    syncAvatarMood();
    unawaited(updateAvatar());
  }

  void refreshAvatarMood() {
    if (!loaded || !demo.foreground) return;
    final runtime = demo;
    unawaited(
      idleExpression.refresh(() async {
        final response = await runtime.client
            .get(Uri.parse('${runtime.api}/api/v1/companion/mood'))
            .timeout(const Duration(seconds: 5));
        if (!mounted ||
            !identical(runtime, demo) ||
            response.statusCode != 200) {
          return null;
        }
        return jsonDecode(utf8.decode(response.bodyBytes));
      }),
    );
  }

  Future<void> openLibrary({bool showProgress = false}) async {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      libraryOpen = true;
      libraryProgressOpen = showProgress;
    });
    syncAvatarMood();
    unawaited(library.open());
    await demo.enterLibrary();
  }

  void closeLibrary() {
    library.pause();
    demo.leaveLibrary();
    setState(() {
      libraryOpen = false;
      libraryProgressOpen = false;
      scopeStatusRevision++;
    });
    syncAvatarMood();
    unawaited(loadLearningReferences(demo));
    unawaited(loadRecentLearning());
  }

  Future<void> openRuntimeHealth(ThemeData theme) {
    return Navigator.of(context).push<void>(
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
  }

  void preferencesChanged() {
    demo.textAutoSpeak = preferences.textAutoSpeak;
    if (mounted) setState(() {});
  }

  Future<void> loadAvatar() async {
    if (mounted) {
      setState(() {
        avatarError = null;
        loaded = false;
      });
    }
    idleExpression.detach();
    moodTimer?.cancel();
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
        idleExpression.attach();
        syncAvatarMood();
        refreshAvatarMood();
        moodTimer = Timer.periodic(const Duration(minutes: 1), (_) {
          if (avatarIdle) refreshAvatarMood();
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
      idleExpression.setIdle(false);
      unawaited(demo.interrupt());
    } else {
      demo.foreground = true;
      syncAvatarMood();
      refreshAvatarMood();
    }
  }

  @override
  void dispose() {
    if (widget.library == null) library.dispose();
    WidgetsBinding.instance.removeObserver(this);
    preferences.removeListener(preferencesChanged);
    if (widget.preferences == null) preferences.dispose();
    demo.removeListener(runtimeChanged);
    demo.onLearningRequested = null;
    demo.onLearningExitRequested = null;
    unbindIntentRuntime(demo);
    demo.onAuthoredReply = null;
    coordinator?.removeListener(conversationsChanged);
    if (widget.coordinator == null) coordinator?.dispose();
    if (widget.controller == null) placeholder.dispose();
    unawaited(ownedRepository?.close());
    moodTimer?.cancel();
    idleExpression.detach();
    avatar.dispose();
    learningSources.dispose();
    learningTranscript.dispose();
    input.removeListener(inputChanged);
    questionFocus.dispose();
    input.dispose();
    super.dispose();
  }

  Color get background => switch (preferences.theme) {
    CompanionTheme.neutral => const Color(0xfff6f4ef),
    CompanionTheme.warm => const Color(0xfffff7ec),
    CompanionTheme.blue => const Color(0xffedf4fc),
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
      context: surfaceContext,
      builder: (_) => AnimatedBuilder(
        animation: Listenable.merge([preferences, demo]),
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
                  const Text('资料检索方式'),
                  DropdownButton<String>(
                    isExpanded: true,
                    value: demo.retrievalMode,
                    items: const [
                      DropdownMenuItem(value: 'hybrid', child: Text('混合检索')),
                      DropdownMenuItem(value: 'vector', child: Text('向量检索')),
                      DropdownMenuItem(value: 'keyword', child: Text('关键词检索')),
                    ],
                    onChanged: demo.writable && !demo.busy && !demo.voiceOn
                        ? (value) {
                            if (value == null) return;
                            demo.retrievalMode = value;
                            demo.changed();
                          }
                        : null,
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
                    onPressed: () => Navigator.of(context).push<void>(
                      MaterialPageRoute(
                        builder: (_) => PersonalityEditor(library: library),
                      ),
                    ),
                    icon: const Icon(Icons.edit_outlined),
                    label: const Text('人格设定'),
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
    context: surfaceContext,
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

  WholeDocumentLearningPaneState? get lesson => learningPaneKey.currentState;
  bool get composerCanSend =>
      demo.writable &&
      coordinator?.switching != true &&
      !demo.busy &&
      _intentRequest == null &&
      !_choosingIntent &&
      !leavingLearning &&
      input.text.trim().isNotEmpty &&
      (wholeConversation == null || lesson?.acceptsComposerText == true);

  void send() => unawaited(routeComposer());

  void bindIntentRuntime(DemoController runtime) {
    runtime.learningIntentPhase = () => lesson?.phase;
    runtime.hasPendingIntentChoice = () => currentIntent != null;
    runtime.pausedLearningRecord = () =>
        learningSession.mode == LearningConversationMode.paused
        ? learningSession.recordId
        : null;
    runtime.onIntentResult = (text, result) {
      if (mounted && identical(runtime, demo)) {
        unawaited(dispatchIntent(runtime, text, result));
      }
    };
  }

  void unbindIntentRuntime(DemoController runtime) {
    runtime.learningIntentPhase = null;
    runtime.hasPendingIntentChoice = null;
    runtime.pausedLearningRecord = null;
    runtime.onIntentResult = null;
  }

  Future<void> routeComposer() async {
    if (!composerCanSend) return;
    final text = input.text;
    final runtime = demo;
    void accepted() {
      if (mounted && identical(runtime, demo) && input.text == text)
        input.clear();
    }

    final request = Object();
    final epoch = runtime.epoch;
    final scopeEpoch = runtime.journal?.scopeEpoch;
    final revision = lesson?.record?['revision'];
    final hadChoice = currentIntent != null;
    setState(() => _intentRequest = request);
    ConversationIntent? result;
    var failed = false;
    try {
      result = await runtime.requestIntent(
        text,
        learningPhase: lesson?.phase,
        pendingChoice: hadChoice,
      );
    } catch (_) {
      failed = true;
    }
    if (!mounted || !identical(_intentRequest, request)) return;
    setState(() => _intentRequest = null);
    if (!isIntentContextCurrent(runtime, epoch, scopeEpoch, revision)) return;
    if (failed) {
      showLearningError('暂时无法判断这句话，输入已保留，可重试或使用按钮。');
      return;
    }
    if (result != null) {
      await dispatchIntent(runtime, text, result, accepted: accepted);
      return;
    }
    await legacyComposer(runtime, text, accepted);
  }

  Future<void> legacyComposer(
    DemoController runtime,
    String text,
    VoidCallback accepted,
  ) async {
    final command = text.trim().replaceAll(RegExp(r'[。！!？?\s]+$'), '');
    if (wholeConversation != null) {
      if (const {'退出学习', '结束学习'}.contains(command)) {
        accepted();
        unawaited(exitWholeLearning());
      } else if (lesson?.answering == true) {
        showLearningError('可在题卡填写并提交答案，也可以点「追问资料」。');
      } else {
        await lesson?.submitFromComposer(text, onAccepted: accepted);
      }
      return;
    }
    if (const {
      '带我学习',
      '带我学这一章',
      '带我学这章',
      '带我学习这一章',
      '带我学习这章',
    }.contains(command)) {
      accepted();
      unawaited(chooseWholeDocument());
      return;
    }
    await runtime.sendText(text, onAccepted: accepted);
  }

  _PendingIntent? get currentIntent {
    final current = _pendingIntent;
    return current != null &&
            identical(current.runtime, demo) &&
            current.scopeEpoch == demo.journal?.scopeEpoch &&
            current.learningRevision == lesson?.record?['revision']
        ? current
        : null;
  }

  bool isIntentContextCurrent(
    DemoController runtime,
    int epoch,
    int? scopeEpoch,
    Object? revision,
  ) =>
      mounted &&
      identical(runtime, demo) &&
      runtime.writable &&
      runtime.epoch == epoch &&
      runtime.journal?.scopeEpoch == scopeEpoch &&
      lesson?.record?['revision'] == revision;

  Future<void> dispatchIntent(
    DemoController runtime,
    String text,
    ConversationIntent result, {
    VoidCallback? accepted,
  }) async {
    if (!mounted || !identical(runtime, demo) || !runtime.writable) return;
    if (result.reasonCode == 'confirm_pending') {
      final pending = currentIntent;
      final candidate = pending?.result.candidates.singleOrNull;
      if (pending != null &&
          candidate != null &&
          pending.result.canSelectMaterial &&
          candidate.scope != null) {
        accepted?.call();
        await chooseIntent(pending, candidate);
      } else {
        showLearningError('请先选择要使用的资料，或在相应操作页确认。');
      }
      return;
    }
    if (result.reasonCode == 'cancel_pending') {
      accepted?.call();
      cancelIntent();
      return;
    }
    if (_pendingIntent != null) setState(() => _pendingIntent = null);
    if (const {
      'intent_timeout',
      'catalog_unavailable',
    }.contains(result.reasonCode)) {
      showLearningError(result.message ?? '暂时无法判断，输入已保留。');
      return;
    }
    if (result.decision == IntentDecision.reply) {
      await answerIntent(runtime, text, result, accepted: accepted);
      return;
    }
    if (result.decision == IntentDecision.openEntry) {
      switch (result.action) {
        case 'teach.recommend':
          accepted?.call();
          await recommendLearning();
          return;
        case 'teach.return_to_chat':
          accepted?.call();
          await exitWholeLearning();
          return;
        case 'teach.resume':
          final candidate = result.entity;
          if (candidate?.recordId case final String recordId) {
            if (candidate?.documentId case final String documentId) {
              accepted?.call();
              await resumeWholeLearning(
                documentId,
                recordId,
                expectedRevision: candidate?.revision,
              );
              return;
            }
          }
          break;
        case 'teach.ask':
          await lesson?.submitFromComposer(
            result.replyText ?? text,
            followUpQuestion: true,
            onAccepted: accepted,
          );
          return;
        case 'teach.answer':
          if (result.answerMode == 'submit') {
            showLearningError('请核对题卡里的答案，再点「提交答案」。');
          } else if (lesson?.saveAnswerDraft(result.replyText ?? text) ==
              true) {
            accepted?.call();
            if (result.next?.action == 'teach.ask' &&
                result.next?.replyText != null) {
              await lesson?.submitFromComposer(
                result.next!.replyText!,
                followUpQuestion: true,
              );
            }
          } else {
            showLearningError('未能填入题卡，输入已保留。');
          }
          return;
        case 'teach.assess':
          if (lesson?.phase == 'study') {
            accepted?.call();
            await lesson!.startAssessment();
            return;
          }
          break;
        case 'chat.source':
          accepted?.call();
          openSources(Theme.of(surfaceContext));
          return;
        case 'teach.review':
          if (lesson?.phase == 'feedback' || lesson?.phase == 'results') {
            accepted?.call();
            setState(() => stageDialogueVisible = true);
            return;
          }
          final candidate = result.entity;
          if (candidate?.recordId case final String recordId) {
            if (candidate?.documentId case final String documentId) {
              accepted?.call();
              await resumeWholeLearning(
                documentId,
                recordId,
                expectedRevision: candidate?.revision,
              );
              return;
            }
          }
          if (lesson == null && canStartLearning) {
            accepted?.call();
            await recommendLearning();
            return;
          }
      }
    }
    accepted?.call();
    setState(
      () => _pendingIntent = _PendingIntent(
        runtime,
        text,
        result,
        lesson?.record?['revision'],
      ),
    );
  }

  Future<void> answerIntent(
    DemoController runtime,
    String text,
    ConversationIntent result, {
    VoidCallback? accepted,
    bool scopeChanged = false,
  }) async {
    final activeLesson = lesson;
    final scopeEpoch = runtime.journal?.scopeEpoch;
    final pane = scopeChanged || result.sourceMode == 'general_only'
        ? null
        : activeLesson;
    final answerEpoch = runtime.epoch + 1;
    var answered = false;
    if (pane != null) {
      await pane.submitFromComposer(
        result.replyText ?? text,
        followUpQuestion: true,
        onAccepted: () {
          answered = true;
          accepted?.call();
        },
      );
    } else {
      await runtime.sendText(
        text,
        sourceMode: result.sourceMode,
        replyText: result.replyText,
        onAccepted: accepted,
        onCompleted: () => answered = true,
      );
    }
    if (!mounted ||
        !identical(runtime, demo) ||
        !identical(activeLesson, lesson) ||
        !runtime.writable ||
        !answered ||
        runtime.journal?.scopeEpoch != scopeEpoch ||
        (pane == null && runtime.epoch != answerEpoch)) {
      return;
    }
    if (activeLesson != null && result.sourceMode == 'general_only') {
      final message = runtime.messages
          .where((message) => message['role'] == 'assistant')
          .lastOrNull;
      if (message?['content'] case final String reply) {
        activeLesson.showGeneralReply(reply);
      }
    }
    if (result.next case final next?) {
      if (scopeChanged && next.action == 'task.prepare') {
        await refreshTaskAfterScopeChange(runtime, next);
      } else {
        await dispatchIntent(runtime, text, next);
      }
    }
  }

  Future<void> refreshTaskAfterScopeChange(
    DemoController runtime,
    ConversationIntent next,
  ) async {
    final text = next.replyText?.trim();
    if (next.reasonCode != 'after_scope_selection' ||
        text == null ||
        text.isEmpty) {
      showLearningError('资料范围已更新，请单独发送后续任务指令。');
      return;
    }
    final request = Object();
    final epoch = runtime.epoch;
    final scopeEpoch = runtime.journal?.scopeEpoch;
    final revision = lesson?.record?['revision'];
    setState(() => _intentRequest = request);
    ConversationIntent? result;
    try {
      result = await runtime.requestIntent(text, learningPhase: lesson?.phase);
    } catch (_) {
      // Restore the task text below if the preview cannot be resolved.
    }
    if (!mounted || !identical(_intentRequest, request)) return;
    setState(() => _intentRequest = null);
    if (!isIntentContextCurrent(runtime, epoch, scopeEpoch, revision)) return;
    if (result == null ||
        result.action != next.action ||
        result.reasonCode == 'intent_timeout' ||
        result.reasonCode == 'catalog_unavailable') {
      showLearningError('暂时无法确认后续任务，请重新提交任务指令。');
      restoreTaskInput(text);
      return;
    }
    await dispatchIntent(runtime, text, result);
  }

  void cancelIntent() {
    if (_pendingIntent == null && _intentRequest == null) return;
    setState(() {
      _pendingIntent = null;
      _intentRequest = null;
    });
  }

  Future<void> chooseIntent(
    _PendingIntent pending,
    IntentCandidate candidate,
  ) async {
    if (_choosingIntent || !identical(pending, currentIntent)) return;
    final runtime = pending.runtime;
    final result = pending.result;
    setState(() => _choosingIntent = true);
    try {
      if (candidate.members.isNotEmpty) {
        final confirmed = await confirmIntentCourse(candidate);
        if (!confirmed || !mounted || !identical(pending, currentIntent)) {
          return;
        }
      }
      if (candidate.scope case final Map<String, dynamic> scope
          when result.canSelectMaterial) {
        final valid = await library.request(
          'POST',
          'scopes/validate',
          body: scope,
        );
        if (!mounted || !identical(pending, currentIntent)) return;
        if (valid['valid'] != true) {
          showLearningError('这份资料已不可用，请重新选择。');
          return;
        }
        if (result.action == 'teach.start') {
          final selected = learningItems(scope['documents']).singleOrNull;
          if (selected?['document_id'] is! String ||
              selected?['parse_version'] is! String ||
              selected?['chapter_id'] != null) {
            showLearningError('正式学习需选择一份整份资料。');
            return;
          }
          setState(() => _pendingIntent = null);
          runtime.prepareLearningPlayback();
          await launchWholeLearning(
            runtime,
            selected!['document_id'] as String,
            selected['parse_version'] as String,
          );
          return;
        }
        final expectedEpoch = (pending.scopeEpoch ?? 0) + 1;
        final saved = await changeScope(scope, intent: pending);
        if (!mounted ||
            !identical(runtime, demo) ||
            !identical(_pendingIntent, pending) ||
            lesson?.record?['revision'] != pending.learningRevision ||
            runtime.journal?.scopeEpoch != expectedEpoch ||
            !saved)
          return;
        setState(() => _pendingIntent = null);
        await answerIntent(runtime, pending.text, result, scopeChanged: true);
        return;
      }
      if (result.action == 'teach.resume' &&
          candidate.recordId != null &&
          candidate.documentId != null) {
        setState(() => _pendingIntent = null);
        await resumeWholeLearning(
          candidate.documentId!,
          candidate.recordId!,
          expectedRevision: candidate.revision,
        );
      } else if (result.action == 'teach.progress' ||
          result.action == 'teach.review') {
        await showLearningRecordIntent(pending, candidate);
      } else if (result.action == 'task.status' ||
          result.action == 'task.prepare') {
        openTaskIntent(pending, candidate);
      }
    } catch (_) {
      if (mounted && identical(runtime, demo)) {
        showLearningError('暂时无法打开所选内容，可重试或重新选择。');
      }
    } finally {
      if (mounted && identical(runtime, demo)) {
        setState(() => _choosingIntent = false);
      }
    }
  }

  Future<bool> confirmIntentCourse(IntentCandidate candidate) async =>
      await showDialog<bool>(
        context: surfaceContext,
        builder: (context) => AlertDialog(
          title: Text(candidate.label),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final member in candidate.members)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Text(member),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('确认课程范围'),
            ),
          ],
        ),
      ) ??
      false;

  Future<void> selectIntentScope(_PendingIntent pending) async {
    final scope = await showDialog<Map<String, dynamic>>(
      context: surfaceContext,
      builder: (_) => ScopeDialog(
        library: library,
        singleDocument: pending.result.action == 'teach.start',
      ),
    );
    if (!mounted || scope == null || !identical(pending, currentIntent)) return;
    await chooseIntent(
      pending,
      IntentCandidate(id: 'manual', label: '已选资料', scope: scope),
    );
  }

  Future<void> showLearningRecordIntent(
    _PendingIntent pending,
    IntentCandidate candidate,
  ) async {
    if (pending.result.action == 'teach.review' &&
        candidate.documentId != null &&
        candidate.recordId != null) {
      setState(() => _pendingIntent = null);
      await resumeWholeLearning(
        candidate.documentId!,
        candidate.recordId!,
        expectedRevision: candidate.revision,
      );
      return;
    }
    await showDialog<void>(
      context: surfaceContext,
      builder: (context) => AlertDialog(
        title: Text(candidate.label),
        content: Text(candidate.detail ?? '没有可显示的进度明细'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  void openTaskIntent(_PendingIntent pending, IntentCandidate candidate) {
    if (!identical(pending, currentIntent)) return;
    final result = pending.result;
    if (result.action == 'task.prepare' && result.taskKind == 'ingestion') {
      setState(() => _pendingIntent = null);
      unawaited(openLibrary());
      return;
    }
    final link = candidate.href;
    if (result.action == 'task.status' && link == null) {
      unawaited(showTaskStatus(candidate));
      return;
    }
    final relative = link == null ? null : Uri.tryParse(link);
    if (relative == null ||
        relative.hasScheme ||
        relative.hasAuthority ||
        !relative.path.startsWith('/admin/')) {
      showLearningError('任务后台当前不可用，可以在知识库中查看资料。');
      return;
    }
    final url = Uri.parse(demo.api).resolveUri(relative);
    if (!url.path.startsWith('/admin/') || !openLocalEntry(url)) {
      showLearningError('请在浏览器中打开本机管理后台查看该任务。');
      return;
    }
    setState(() => _pendingIntent = null);
  }

  Future<void> showTaskStatus(IntentCandidate candidate) => showDialog<void>(
    context: surfaceContext,
    builder: (context) => AlertDialog(
      title: Text(candidate.label),
      content: Text(candidate.detail ?? '没有可显示的任务状态'),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    ),
  );

  Widget intentPrompt(ThemeData theme, _PendingIntent pending) {
    final result = pending.result;
    final candidates = result.candidates;
    final choosingMaterial = result.canSelectMaterial;
    final task = result.action == 'task.prepare';
    final missingTarget =
        task &&
        candidates.isEmpty &&
        const {'rebuild', 'organization', 'retry'}.contains(result.taskKind);
    final title = switch (result.taskKind) {
      'ingestion' => '导入资料',
      'organization' => '整理知识',
      'rebuild' => '重建索引',
      'evaluation' => '整体评测',
      'retry' => '重试任务',
      _ => '处理任务',
    };
    final impact = switch (result.taskKind) {
      'ingestion' => '打开知识库后，需要选择本机文件并确认导入。',
      'organization' => '打开资料详情后，可确认整理范围并生成待审核建议。',
      'rebuild' => '打开资料详情后，可确认重建当前资料的检索索引。',
      'evaluation' => '打开评测表单后，可选择评测模块、运行模式并确认执行。',
      'retry' => '打开任务详情后，若任务支持重试，可在详情页确认重试。',
      _ => '需要在相应操作页确认。',
    };
    final targetHint = result.taskKind == 'retry'
        ? '请补充待重试任务的任务号。'
        : '请补充资料的完整名称。';
    final description = missingTarget
        ? '$title · $targetHint'
        : task
        ? '$title · $impact'
        : result.message ?? (choosingMaterial ? '选择本轮使用的资料' : '请选择要查看的内容');
    return Material(
      key: const ValueKey('intent-prompt'),
      color: theme.colorScheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 3),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(liveRegion: true, child: Text(description)),
            if (result.message != null && task && !missingTarget)
              Text(result.message!),
            Wrap(
              spacing: 8,
              children: [
                for (final candidate in candidates)
                  OutlinedButton(
                    onPressed: _choosingIntent
                        ? null
                        : () => unawaited(chooseIntent(pending, candidate)),
                    child: Text(
                      [
                        candidate.label,
                        if (candidate.detail case final String detail
                            when detail.isNotEmpty)
                          detail,
                      ].join(' · '),
                    ),
                  ),
                if (choosingMaterial)
                  TextButton(
                    onPressed: _choosingIntent
                        ? null
                        : () => unawaited(selectIntentScope(pending)),
                    child: Text(candidates.isEmpty ? '选择资料' : '选择其他资料'),
                  ),
                if (choosingMaterial && candidates.isEmpty)
                  TextButton(
                    onPressed: () {
                      cancelIntent();
                      unawaited(openLibrary());
                    },
                    child: const Text('去知识库导入'),
                  ),
                if (missingTarget)
                  OutlinedButton(
                    onPressed: _choosingIntent
                        ? null
                        : () {
                            if (!identical(pending, currentIntent)) return;
                            cancelIntent();
                            restoreTaskInput(pending.text);
                          },
                    child: const Text('补充任务目标'),
                  ),
                if (task &&
                    candidates.isEmpty &&
                    (result.taskKind == 'ingestion' ||
                        result.taskKind == 'evaluation'))
                  OutlinedButton(
                    onPressed: () => openTaskIntent(
                      pending,
                      IntentCandidate(
                        id: result.taskKind!,
                        label: title,
                        href: '/admin/jobs/create?type=overall_evaluation',
                      ),
                    ),
                    child: Text(
                      result.taskKind == 'ingestion' ? '打开知识库' : '打开评测表单',
                    ),
                  ),
                TextButton(
                  onPressed: _choosingIntent ? null : cancelIntent,
                  child: const Text('取消'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  void restoreTaskInput(String original) {
    setState(() => inputOpen = true);
    final text = input.text.trim().isEmpty ? original : input.text;
    input.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    questionFocus.requestFocus();
  }

  Widget action(
    String tooltip,
    IconData icon,
    VoidCallback? onPressed, {
    Color? color,
    double size = 44,
  }) => IconButton(
    tooltip: tooltip,
    iconSize: size < 44 ? 18 : 21,
    constraints: BoxConstraints.tightFor(width: size, height: size),
    padding: EdgeInsets.zero,
    onPressed: onPressed,
    color: color,
    icon: Icon(icon),
  );

  void toggleComposerVoice() {
    final runtime = demo;
    if (wholeConversation == null) {
      unawaited(runtime.toggleVoice());
    } else if (runtime.voiceOn) {
      unawaited(runtime.closeVoice());
    } else {
      unawaited(
        lesson?.startVoice(
          onAnswerTranscript: (text) {
            if (!mounted || !identical(runtime, demo)) return;
            if (lesson?.saveAnswerDraft(text, append: true) == true) {
              setState(() => stageDialogueVisible = true);
            }
          },
        ),
      );
    }
  }

  Widget voiceAction({double size = 44}) => action(
    !demo.audioAvailable
        ? '移动端语音暂不可用'
        : demo.voiceOn
        ? '关闭语音模式'
        : lesson?.answering == true
        ? '语音录入答案'
        : '开启连续语音',
    demo.voiceOn ? Icons.mic : Icons.mic_none,
    demo.writable &&
            !demo.audioBlocked &&
            demo.audioAvailable &&
            (demo.voiceOn ||
                !demo.busy &&
                    (wholeConversation == null ||
                        lesson?.acceptsComposerText == true))
        ? toggleComposerVoice
        : null,
    size: size,
  );

  Widget turnStopAction({double size = 44}) => action(
    demo.playing ? '停止播放' : '取消等待',
    Icons.stop_circle_outlined,
    _intentRequest != null || currentIntent != null
        ? cancelIntent
        : demo.busy
        ? demo.stop
        : null,
    size: size,
  );

  Widget inputToggleAction({double size = 44}) => action(
    inputOpen ? '收起输入' : '文字输入',
    inputOpen ? Icons.keyboard_hide : Icons.keyboard,
    toggleInput,
    size: size,
  );

  Widget historyAction() => action(
    chatOpen ? '返回人物' : '查看对话',
    chatOpen ? Icons.person_outline : Icons.chat_outlined,
    () => setState(() {
      chatOpen = !chatOpen;
      rightTab = _WorkspaceTab.conversation;
    }),
  );

  Widget restoreExchangeAction() => action(
    '显示最近对话',
    Icons.unfold_more,
    () => setState(() => exchangeCollapsed = false),
  );

  Widget questionField(
    double height, {
    Color? desktopFocus,
    bool dense = false,
  }) => TextField(
    key: questionInputKey,
    controller: input,
    focusNode: questionFocus,
    autofocus: desktopFocus != null && wholeConversation == null,
    maxLength: 4000,
    minLines: 1,
    maxLines: height < 300 ? 1 : 3,
    style: TextStyle(fontSize: dense ? 14 : 16),
    textInputAction: TextInputAction.send,
    onTap: wholeConversation == null
        ? () => unawaited(demo.closeVoice())
        : null,
    decoration: InputDecoration(
      hintText: lesson?.answering == true ? '可以追问，答案将在题卡确认…' : '和小七聊聊…',
      counterText: '',
      isDense: true,
      contentPadding: EdgeInsets.symmetric(
        horizontal: 12,
        vertical: dense ? 7 : 10,
      ),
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

  Widget sendAction() =>
      action('发送', Icons.send, composerCanSend ? send : null);

  Widget controls(ThemeData theme, double height) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          voiceAction(),
          inputToggleAction(),
          turnStopAction(),
          historyAction(),
          if (chatOpen)
            TextButton.icon(
              onPressed: () => openSources(theme),
              style: TextButton.styleFrom(minimumSize: const Size(44, 44)),
              icon: const Icon(Icons.bookmark_border, size: 18),
              label: const Text('出处'),
            ),
          if (!chatOpen && exchangeCollapsed && currentExchange.isNotEmpty)
            restoreExchangeAction(),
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
      if (currentIntent case final pending?) intentPrompt(theme, pending),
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
    final status = demo.playing
        ? '正在播报'
        : demo.status == '正在合成语音'
        ? '正在准备语音'
        : demo.status;
    return Semantics(
      liveRegion: true,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 14),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              status,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 14),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> confirmDelete(ConversationRecord conversation) async {
    final confirmed = await showDialog<bool>(
      context: surfaceContext,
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
    final compact = MediaQuery.sizeOf(surfaceContext).height < 320;
    await showDialog<void>(
      context: surfaceContext,
      builder: (context) => AnimatedBuilder(
        animation: manager,
        builder: (context, _) => AlertDialog(
          insetPadding: const EdgeInsets.all(12),
          titlePadding: compact
              ? const EdgeInsets.fromLTRB(16, 12, 16, 4)
              : null,
          contentPadding: compact
              ? const EdgeInsets.symmetric(horizontal: 16)
              : null,
          actionsPadding: compact
              ? const EdgeInsets.fromLTRB(8, 0, 8, 4)
              : null,
          title: const Text('会话'),
          content: SizedBox(
            width: 420,
            height: math.max(
              48,
              math.min(
                400,
                MediaQuery.sizeOf(context).height -
                    MediaQuery.viewInsetsOf(context).bottom -
                    (compact ? 132 : 180),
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
                    dense: compact,
                    title: Text(
                      conversation.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      '${conversation.isWholeDocumentLearning ? '学习会话' : '普通会话'} · '
                      '${DateTime.fromMillisecondsSinceEpoch(conversation.updatedAt).toLocal().toString().substring(0, 16)}${manager.hasUnsaved(conversation.id) ? ' · 有未保存消息' : ''}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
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

  Future<bool> changeScope(
    Map<String, dynamic>? scope, {
    _PendingIntent? intent,
  }) async {
    final runtime = demo;
    final journal = runtime.journal;
    if (journal == null || !runtime.writable) return false;
    if (intent == null) cancelIntent();
    runtime.writable = false;
    try {
      await runtime.closeVoice();
      await runtime.stop();
      await journal.waitForSave();
      if (!mounted ||
          !identical(runtime, demo) ||
          (intent != null && !identical(intent, currentIntent)))
        return false;
      if (runtime.busy || runtime.cleanupError.isNotEmpty) {
        throw StateError('当前话轮尚未完成清理');
      }
      await journal.changeScope(scope);
      return mounted && identical(runtime, demo);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('资料范围未保存：$e')));
      }
      return false;
    } finally {
      if (!journal.conflicted && identical(runtime, demo))
        runtime.writable = true;
      if (mounted) setState(() {});
    }
  }

  Future<void> askAboutScope(Map<String, dynamic> scope) async {
    if (wholeConversation != null) await coordinator?.create();
    if (!mounted || wholeConversation != null || !await changeScope(scope)) {
      return;
    }
    if (!mounted) return;
    closeLibrary();
    setState(() {
      if (!hasDesktopWorkspace) {
        chatOpen = true;
        rightTab = _WorkspaceTab.conversation;
      }
      inputOpen = true;
    });
  }

  Future<void> startLibraryLearning(String documentId, String version) async {
    final runtime = demo;
    if (openingWholeLearning || !runtime.writable) return;
    runtime.prepareLearningPlayback();
    setState(() => openingWholeLearning = true);
    try {
      await launchWholeLearning(runtime, documentId, version);
      if (mounted && libraryOpen && !identical(runtime, demo)) closeLibrary();
    } catch (error) {
      if (identical(runtime, demo)) showLearningError(error);
    } finally {
      if (mounted) setState(() => openingWholeLearning = false);
    }
  }

  Future<void> selectScope() async {
    final runtime = demo;
    final scope = await showDialog<Map<String, dynamic>>(
      context: surfaceContext,
      builder: (_) => ScopeDialog(library: library),
    );
    if (!mounted || scope == null || !identical(runtime, demo)) return;
    await changeScope(scope);
  }

  Future<void> loadLearningReferences(DemoController runtime) async {
    final repository = runtime.journal?.repository;
    if (repository is! LearningConversationStorage) return;
    final sequence = ++learningReferenceRequest;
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
      final currentRecord = session.recordId;
      if (session.mode == LearningConversationMode.teaching &&
          currentRecord != null &&
          !visible.contains(currentRecord) &&
          runtime.journal != null &&
          runtime.writable) {
        await storage.saveLearningSession(
          runtime.conversation,
          runtime.journal!.owner,
          mode: LearningConversationMode.free,
        );
        session = _freeLearningSession;
      }
      if (mounted &&
          identical(runtime, demo) &&
          sequence == learningReferenceRequest)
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
    if (!canStartLearning) return;
    runtime.prepareLearningPlayback();
    setState(() => openingWholeLearning = true);
    try {
      final selected = learningItems(runtime.journal?.scope?['documents']);
      final material = selected.length == 1
          ? selected.single
          : learningItems(
              (await showDialog<Map<String, dynamic>>(
                context: surfaceContext,
                builder: (_) => ScopeDialog(
                  library: library,
                  singleDocument: true,
                  onConfirmed: runtime.prepareLearningPlayback,
                ),
              ))?['documents'],
            ).singleOrNull;
      if (!mounted || !identical(runtime, demo) || material == null) return;
      await launchWholeLearning(
        runtime,
        material['document_id'] as String,
        material['parse_version'] as String,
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
    String version, {
    String? learningTopic,
  }) async {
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
    final record = learningMap(response['record']);
    await showWholeLearning(
      runtime,
      record,
      autoStart: true,
      learningTopic: learningTopic ?? runtime.journal?.learningTopic,
    );
  }

  Future<void> showWholeLearning(
    DemoController runtime,
    Map<String, dynamic> record, {
    bool autoStart = false,
    String? learningTopic,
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
      learningTopic: learningTopic,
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

  Future<void> resumeWholeLearning(
    String documentId,
    String id, {
    int? expectedRevision,
  }) async {
    final runtime = demo;
    if (openingWholeLearning ||
        coordinator?.switching == true ||
        !runtime.writable)
      return;
    setState(() => openingWholeLearning = true);
    try {
      final record = await learningApi.request('GET', 'records/$id');
      if (!mounted || !identical(runtime, demo)) return;
      if (record['document_id'] != documentId)
        throw const FormatException('学习资料不匹配');
      if (expectedRevision != null && record['revision'] != expectedRevision) {
        showLearningError('学习记录已更新，请重新选择。');
        return;
      }
      if (libraryOpen) closeLibrary();
      await showWholeLearning(runtime, record);
    } catch (error) {
      if (identical(runtime, demo)) showLearningError(error);
    } finally {
      if (mounted) setState(() => openingWholeLearning = false);
    }
  }

  Future<void> exitWholeLearning() async {
    final manager = coordinator;
    final runtime = demo;
    final recordId = wholeConversation?.learningRecordId;
    if (manager == null || recordId == null || leavingLearning) return;
    setState(() => leavingLearning = true);
    try {
      await learningPaneKey.currentState?.prepareToLeave();
      if (!mounted || !identical(runtime, demo)) return;
      final ordinary = manager.conversations.where(
        (item) => !item.isWholeDocumentLearning,
      );
      final target =
          ordinary
              .where((item) => item.id == returnConversationId)
              .firstOrNull ??
          ordinary.firstOrNull;
      if (target == null) {
        await manager.create();
      } else {
        await manager.open(target.id);
      }
      if (!mounted ||
          identical(runtime, demo) ||
          wholeConversation != null ||
          (target != null && demo.conversation != target.id)) {
        return;
      }
      final returned = demo;
      final journal = returned.journal;
      final repository = journal?.repository;
      if (journal != null &&
          repository is LearningConversationStorage &&
          returned.writable) {
        await (repository as LearningConversationStorage).saveLearningSession(
          returned.conversation,
          journal.owner,
          mode: LearningConversationMode.paused,
          recordId: recordId,
        );
        await loadLearningReferences(returned);
      }
    } catch (error) {
      showLearningError(error);
    } finally {
      if (mounted) setState(() => leavingLearning = false);
    }
  }

  Future<void> loadRecentLearning() async {
    final runtime = demo;
    if (coordinator == null || wholeConversation != null) return;
    final request = ++recentLearningRequest;
    try {
      final response = await learningApi.request(
        'GET',
        'records',
        query: {
          'workflow': 'whole_document',
          'rules_version': '2.8',
          'recent': 'true',
          'limit': '1',
        },
      );
      if (!mounted ||
          !identical(runtime, demo) ||
          request != recentLearningRequest) {
        return;
      }
      setState(() {
        recentLearningRecord = learningItems(response['items']).firstOrNull;
      });
    } catch (_) {} // Keep the last successful read if the learning service is unavailable.
  }

  Future<Map<String, dynamic>?> suggestionDialog(DemoController runtime) =>
      showDialog<Map<String, dynamic>>(
        context: surfaceContext,
        builder: (_) => LearningSuggestionDialog(
          library: library,
          demo: runtime,
          canStudyCurrentMaterial:
              wholeConversation == null && runtime.journal?.scope != null,
          isCurrent: () => mounted && identical(demo, runtime) && !libraryOpen,
        ),
      );

  Future<void> recommendLearning() async {
    final runtime = demo;
    if (!canStartLearning) return;
    runtime.prepareLearningPlayback();
    setState(() => suggesting = true);
    try {
      await runtime.closeVoice();
      await runtime.stop();
      if (!mounted ||
          !identical(demo, runtime) ||
          runtime.cleanupError.isNotEmpty)
        return;
      final choice = await suggestionDialog(runtime);
      if (!mounted || !identical(demo, runtime)) return;
      await runtime.stop();
      if (!mounted || !identical(demo, runtime) || choice == null) return;
      if (identical(choice, studyCurrentMaterialChoice)) {
        setState(() => suggesting = false);
        await chooseWholeDocument();
        return;
      }
      final suggestion = learningMap(choice['suggestion']);
      if (suggestion['mode'] == 'review') {
        final review = learningMap(choice['review']);
        final resume = await showDialog<String>(
          context: surfaceContext,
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
          learningTopic: suggestion['topic_name'] as String?,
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
    required bool denseDesktop,
  }) => WholeDocumentLearningPane(
    key: learningPaneKey,
    library: library,
    demo: demo,
    recordId: conversation.learningRecordId!,
    writable:
        demo.writable && !leavingLearning && coordinator?.switching != true,
    stageMode: true,
    denseDesktopStage: denseDesktop,
    onStateChanged: () {
      if (mounted && wholeConversation?.id == conversation.id) {
        syncAvatarMood();
        setState(() {});
      }
    },
    onTranscriptChanged: (messages) {
      if (mounted && wholeConversation?.id == conversation.id) {
        setState(() => learningTranscript.value = messages);
      }
    },
    onRecordChanged: (record) {
      if (mounted && wholeConversation?.id == conversation.id) {
        setState(() => activeLearningRecord = record);
      }
    },
    onSourcesChanged: (sources) {
      if (mounted &&
          wholeConversation?.id == conversation.id &&
          !listEquals(learningSources.value, sources)) {
        setState(() => learningSources.value = sources);
      }
    },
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
        mode: LearningConversationMode.teaching,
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
                      mode: LearningConversationMode.teaching,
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
        mode: LearningConversationMode.free,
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
      context: surfaceContext,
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

  List<Widget> learningControls({VoidCallback? dismiss}) {
    final journal = demo.journal;
    if (journal == null || wholeConversation != null) return const [];
    final scope = journal.scope;
    final style = TextButton.styleFrom(
      alignment: Alignment.centerLeft,
      minimumSize: const Size(44, 44),
    );
    VoidCallback fromRail(Future<void> Function() operation) => () {
      dismiss?.call();
      unawaited(operation());
    };
    return [
      if (scope != null)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
          child: Text('当前资料', style: Theme.of(context).textTheme.labelMedium),
        ),
      TextButton.icon(
        style: style,
        onPressed: demo.writable ? fromRail(selectScope) : null,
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
          onPressed: demo.writable ? fromRail(() => changeScope(null)) : null,
          child: const Text('清除范围'),
        ),
      TextButton(
        style: style,
        onPressed: demo.writable ? fromRail(editLearningTopic) : null,
        child: Text(
          journal.learningTopic == null
              ? '学习主题'
              : '主题：${journal.learningTopic}',
          overflow: TextOverflow.ellipsis,
        ),
      ),
      for (final id in learningReferences)
        TextButton(
          style: style,
          onPressed: demo.writable ? fromRail(() => openLearning(id)) : null,
          child: const Text('查看学习记录'),
        ),
    ];
  }

  Widget messageList() => ConversationTranscript(
    key: ValueKey(demo.conversation),
    messages: wholeConversation == null
        ? demo.messages
        : learningTranscript.value,
    records: demo.journal?.records ?? const [],
    library: library,
    scopeStatusRevision: scopeStatusRevision,
    messageStatus: messageStatus,
    showReadAloud: wholeConversation == null,
    audioAvailable: demo.audioAvailable,
    canReadAloud: !demo.busy && !demo.audioBlocked && demo.audioAvailable,
    onReadAloud: (text, turnId) =>
        unawaited(demo.readAnswer(text, turnId: turnId)),
  );

  List<Map<String, String>> get currentExchange {
    final question = demo.messages.lastIndexWhere((m) => m['role'] == 'user');
    if (question < exchangeStart) return [];
    return demo.messages.sublist(question);
  }

  static const exchangeStyle = TextStyle(fontSize: 14, height: 1.4);

  bool get waitingForSpeech => demo.busy || demo.playing;

  Widget speechSubtitle({
    TextStyle? style,
    TextAlign textAlign = TextAlign.start,
    int maxLines = 2,
  }) => Builder(
    builder: (context) {
      final textStyle = DefaultTextStyle.of(context).style.merge(style);
      final lineHeight =
          MediaQuery.textScalerOf(context).scale(textStyle.fontSize ?? 14) *
          (textStyle.height ?? 1.4);
      return ConstrainedBox(
        constraints: BoxConstraints(maxHeight: lineHeight * maxLines),
        child: SingleChildScrollView(
          key: const ValueKey('speech-subtitle-viewport'),
          // Keep the newest spoken words visible as the caption grows.
          reverse: true,
          primary: false,
          physics: const NeverScrollableScrollPhysics(),
          child: Text(
            demo.subtitle,
            key: const ValueKey('subtitle'),
            textAlign: textAlign,
            style: textStyle,
          ),
        ),
      );
    },
  );

  Widget exchangeItem(Map<String, String> message) {
    final assistant = message['role'] == 'assistant';
    final record = assistant
        ? demo.journal?.records
              .where((r) => r.id == message['turn_id'])
              .firstOrNull
        : null;
    final body = record?.speechText ?? message['content'] ?? '';
    return Text(
      '${assistant ? '小七' : '你'}：$body${messageStatus(message, showPending: false)}',
      style: exchangeStyle,
      maxLines: 3,
      overflow: TextOverflow.ellipsis,
      key: ValueKey(assistant ? 'current-answer' : 'current-question'),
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
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 4,
                ),
                child: speechSubtitle(
                  textAlign: TextAlign.center,
                  style: onScene ? const TextStyle(color: Colors.white) : null,
                ),
              ),
            ),
          ),
        if (showExchange &&
            !waitingForSpeech &&
            exchange.isNotEmpty &&
            !exchangeCollapsed)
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
                    () => setState(() {
                      chatOpen = true;
                      rightTab = _WorkspaceTab.conversation;
                    }),
                    color: onScene ? Colors.white : null,
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget avatarStage({bool onScene = false, bool desktopPortrait = false}) =>
      SizedBox(
        key: const ValueKey('avatar-stage'),
        child: Stack(
          children: [
            Positioned.fill(
              child: IgnorePointer(
                child: desktopPortrait
                    ? LayoutBuilder(
                        builder: (_, space) {
                          // Keep the Live2D camera size independent of the side panels.
                          final width = space.maxHeight;
                          return ClipRect(
                            child: OverflowBox(
                              minWidth: width,
                              maxWidth: width,
                              child: SizedBox.expand(
                                key: const ValueKey('desktop-portrait-frame'),
                                child: Live2DView(
                                  key: avatarViewKey,
                                  controller: avatar,
                                ),
                              ),
                            ),
                          );
                        },
                      )
                    : Live2DView(key: avatarViewKey, controller: avatar),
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

  String get interactionLabel => demo.playing
      ? '正在播报'
      : demo.status == '正在合成语音'
      ? '正在准备语音'
      : demo.status;

  Widget desktopComposer(
    ThemeData theme,
    double height, {
    required bool dense,
  }) {
    final colors = theme.colorScheme;
    final learning = wholeConversation != null;
    final controlSize = dense ? 38.0 : 44.0;
    final statusStyle = theme.textTheme.bodySmall?.copyWith(
      fontSize: dense ? 12 : null,
      height: dense ? 1.25 : null,
      color: demo.error.isEmpty ? colors.onSurfaceVariant : colors.error,
    );
    return Padding(
      padding: dense
          ? const EdgeInsets.only(bottom: 9)
          : const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Material(
        key: const ValueKey('stage-composer'),
        color: dense ? colors.surface.withValues(alpha: .88) : colors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(dense ? 12 : 14),
          side: BorderSide(color: colors.outlineVariant),
        ),
        child: Padding(
          padding: dense
              ? const EdgeInsets.fromLTRB(8, 3, 8, 6)
              : const EdgeInsets.fromLTRB(10, 4, 10, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Material(
                    color: dense
                        ? colors.primaryContainer.withValues(alpha: .80)
                        : colors.primaryContainer,
                    borderRadius: BorderRadius.circular(dense ? 9 : 12),
                    child: voiceAction(size: controlSize),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          demo.audioAvailable
                              ? lesson?.answering == true
                                    ? '语音作答'
                                    : '连续语音'
                              : '文字交流',
                          style: theme.textTheme.labelLarge?.copyWith(
                            fontSize: dense ? 13 : null,
                            height: dense ? 1.2 : null,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            _intentRequest != null
                                ? '正在判断需求'
                                : demo.error.isEmpty
                                ? interactionLabel
                                : demo.error,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: statusStyle,
                          ),
                        ),
                      ],
                    ),
                  ),
                  turnStopAction(size: controlSize),
                ],
              ),
              SizedBox(height: dense ? 3 : 4),
              Row(
                children: [
                  Expanded(
                    child: Material(
                      color: dense
                          ? colors.surfaceContainerLow.withValues(alpha: .78)
                          : colors.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(9),
                      child: inputOpen || learning
                          ? questionField(
                              height,
                              desktopFocus: colors.primary,
                              dense: dense,
                            )
                          : Tooltip(
                              message: '文字输入',
                              child: TextButton(
                                onPressed: toggleInput,
                                style: TextButton.styleFrom(
                                  minimumSize: Size(44, controlSize),
                                  tapTargetSize: dense
                                      ? MaterialTapTargetSize.shrinkWrap
                                      : null,
                                  textStyle: dense
                                      ? const TextStyle(fontSize: 13)
                                      : null,
                                  alignment: Alignment.centerLeft,
                                ),
                                child: Text(
                                  input.text.isEmpty
                                      ? '也可以打字和小七聊…'
                                      : input.text,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                    ),
                  ),
                  if (inputOpen && !learning)
                    inputToggleAction(size: controlSize),
                  const SizedBox(width: 8),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      minimumSize: Size(56, controlSize),
                      tapTargetSize: dense
                          ? MaterialTapTargetSize.shrinkWrap
                          : null,
                      textStyle: dense ? const TextStyle(fontSize: 13) : null,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                    ),
                    onPressed: composerCanSend ? send : null,
                    child: const Text('发送'),
                  ),
                ],
              ),
              if (currentIntent case final pending?)
                intentPrompt(theme, pending),
            ],
          ),
        ),
      ),
    );
  }

  Widget stageBackdrop() => Stack(
    fit: StackFit.expand,
    children: [
      const ColoredBox(color: Color(0xffe3effb)),
      Image.asset(
        'assets/workspace/daylight-study.webp',
        key: const ValueKey('workspace-reading-room'),
        fit: BoxFit.cover,
        alignment: const Alignment(0, -.04),
        excludeFromSemantics: true,
        errorBuilder: (_, _, _) => const SizedBox.shrink(),
      ),
    ],
  );

  Widget stageCaption(
    ThemeData theme, {
    bool dense = false,
    String? text,
    String speaker = '小七',
  }) {
    final colors = theme.colorScheme;
    final style = dense
        ? theme.textTheme.bodyMedium?.copyWith(fontSize: 14, height: 1.35)
        : theme.textTheme.bodyMedium;
    return Container(
      key: const ValueKey('stage-caption'),
      width: double.infinity,
      margin: dense
          ? const EdgeInsets.only(bottom: 4)
          : const EdgeInsets.fromLTRB(16, 0, 16, 6),
      padding: dense
          ? const EdgeInsets.symmetric(horizontal: 10, vertical: 4)
          : const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      decoration: BoxDecoration(
        color: dense ? colors.surface.withValues(alpha: .90) : colors.surface,
        border: Border.all(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            speaker,
            style: theme.textTheme.labelMedium?.copyWith(color: colors.primary),
          ),
          if (text == null)
            speechSubtitle(style: style)
          else
            Text(
              text,
              key: const ValueKey('subtitle'),
              style: style,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
        ],
      ),
    );
  }

  Widget stageHeader(
    ThemeData theme, {
    VoidCallback? openHistory,
    bool labelDialogue = false,
  }) {
    final colors = theme.colorScheme;
    final historyVisible = openHistory == null && chatOpen;
    final dialogueLabel = stageDialogueVisible ? '隐藏对话框' : '显示对话框';
    void toggleDialogue() =>
        setState(() => stageDialogueVisible = !stageDialogueVisible);
    final controlStyle = TextButton.styleFrom(
      backgroundColor: colors.surface,
      minimumSize: const Size(44, 44),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
      child: Row(
        children: [
          Material(
            color: colors.surface,
            borderRadius: BorderRadius.circular(12),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(9, 6, 12, 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ClipOval(
                    child: Image.asset(
                      'assets/avatar/avatar.png',
                      width: 32,
                      height: 32,
                      fit: BoxFit.cover,
                      excludeFromSemantics: true,
                      errorBuilder: (_, _, _) =>
                          const Icon(Icons.person_outline, size: 24),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '小七',
                        style: theme.textTheme.labelLarge?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        wholeConversation != null
                            ? '学习会话'
                            : demo.journal?.scope != null &&
                                  demo.phase == InteractionPhase.idle
                            ? '资料问答'
                            : interactionLabel,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const Spacer(),
          if (openHistory != null &&
              exchangeCollapsed &&
              currentExchange.isNotEmpty)
            restoreExchangeAction(),
          if (openHistory == null) ...[
            if (labelDialogue)
              Tooltip(
                message: dialogueLabel,
                excludeFromSemantics: true,
                child: TextButton(
                  style: controlStyle,
                  onPressed: toggleDialogue,
                  child: Text(dialogueLabel),
                ),
              )
            else
              Material(
                color: colors.surface,
                borderRadius: BorderRadius.circular(22),
                child: action(
                  dialogueLabel,
                  stageDialogueVisible
                      ? Icons.subtitles_off_outlined
                      : Icons.subtitles_outlined,
                  toggleDialogue,
                ),
              ),
            const SizedBox(width: 6),
          ],
          Tooltip(
            message: historyVisible ? '返回人物' : '查看对话',
            child: TextButton(
              style: controlStyle,
              onPressed:
                  openHistory ??
                  () => setState(() {
                    chatOpen = !chatOpen;
                    rightTab = _WorkspaceTab.conversation;
                  }),
              child: Text(historyVisible ? '关闭记录' : '对话记录'),
            ),
          ),
        ],
      ),
    );
  }

  Widget desktopStage(ThemeData theme, double height, {bool compact = false}) =>
      Material(
        key: const ValueKey('workspace-stage'),
        color: theme.colorScheme.surface,
        shape: RoundedRectangleBorder(
          side: BorderSide(color: theme.colorScheme.outlineVariant),
          borderRadius: BorderRadius.circular(20),
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          fit: StackFit.expand,
          children: [
            stageBackdrop(),
            if (!compact) ...[
              Positioned(
                top: 52,
                bottom: 85,
                left: 0,
                right: 0,
                child: avatarStage(desktopPortrait: true),
              ),
              desktopDialogue(theme),
              Align(
                alignment: Alignment.topCenter,
                child: LayoutBuilder(
                  builder: (_, space) =>
                      stageHeader(theme, labelDialogue: space.maxWidth >= 480),
                ),
              ),
            ] else
              Column(
                children: [
                  if (height >= 360)
                    stageHeader(
                      theme,
                      openHistory: () => openLearningHistory(theme),
                    ),
                  Expanded(
                    child: switch (wholeConversation) {
                      final learning? => compactLearningStage(learning),
                      null => avatarStage(),
                    },
                  ),
                  if (demo.subtitle.isNotEmpty && height >= 400)
                    stageCaption(theme),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 850),
                    child: desktopComposer(theme, height, dense: false),
                  ),
                ],
              ),
          ],
        ),
      );

  Widget desktopDialogue(ThemeData theme) => LayoutBuilder(
    builder: (_, space) {
      final learning = wholeConversation;
      final message = learning == null ? currentExchange.lastOrNull : null;
      return Align(
        alignment: Alignment.bottomCenter,
        child: FractionallySizedBox(
          widthFactor: _desktopConversationWidthFactor,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (learning != null)
                Visibility(
                  visible: stageDialogueVisible,
                  maintainState: true,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: SizedBox(
                      height: space.maxHeight * .26,
                      child: wholeLearningPane(learning, denseDesktop: true),
                    ),
                  ),
                ),
              if (learning != null || stageDialogueVisible) ...[
                if (demo.subtitle.isNotEmpty)
                  stageCaption(theme, dense: true)
                else if (message != null && !waitingForSpeech)
                  stageCaption(
                    theme,
                    dense: true,
                    text: message['content'],
                    speaker: message['role'] == 'user' ? '你' : '小七',
                  ),
              ],
              desktopComposer(theme, space.maxHeight, dense: true),
            ],
          ),
        ),
      );
    },
  );

  Widget compactLearningStage(ConversationRecord learning) {
    return LayoutBuilder(
      builder: (context, space) => Column(
        children: [
          if (space.maxHeight >= 220) Expanded(flex: 3, child: avatarStage()),
          Expanded(
            flex: 2,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 820),
                  child: wholeLearningPane(learning, denseDesktop: false),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  void openLearningHistory(ThemeData theme) {
    unawaited(
      showModalBottomSheet<void>(
        context: surfaceContext,
        useSafeArea: true,
        isScrollControlled: true,
        builder: (sheet) => FractionallySizedBox(
          heightFactor: .76,
          child: Theme(
            data: theme,
            child: ValueListenableBuilder(
              valueListenable: learningTranscript,
              builder: (_, _, _) => workspacePanel(
                theme,
                compact: true,
                onClose: () => Navigator.pop(sheet),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget workspaceSection(
    ThemeData theme,
    String title,
    List<Widget> children, {
    Key? key,
    Widget? trailing,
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
                Expanded(
                  child: Text(
                    title,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                if (trailing != null) trailing,
              ],
            ),
            if (children.isNotEmpty) const SizedBox(height: 14),
            ...children,
          ],
        ),
      ),
    );
  }

  Widget conversationListButton(VoidCallback? dismiss) => TextButton.icon(
    style: TextButton.styleFrom(
      alignment: Alignment.centerLeft,
      minimumSize: const Size(44, 44),
    ),
    key: const ValueKey('open-conversation-list'),
    onPressed: () {
      dismiss?.call();
      unawaited(openConversations());
    },
    icon: const Icon(Icons.history),
    label: const Text('会话列表'),
  );

  Widget learningRail(ThemeData theme, {VoidCallback? dismiss}) {
    final learning = wholeConversation;
    final record = recentLearningRecord;
    final state = learningMap(record?['state']);
    final canResume =
        record?['source_available'] != false &&
        (record?['status'] == 'active' ||
            (record?['status'] == 'finished' &&
                const ['feedback', 'results'].contains(state['phase']) &&
                state['review'] == null));
    final documentId = record?['document_id'];
    final recordId = record?['id'];
    return ListView(
      key: const ValueKey('workspace-learning'),
      padding: EdgeInsets.zero,
      children: [
        if (managesConversations && dismiss != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
            child: conversationListButton(dismiss),
          ),
        LearningWorkspaceOverview(
          key: const ValueKey('workspace-learning-card'),
          active: learning != null,
          record: activeLearningRecord,
          onStart:
              canStartLearning && (dismiss == null || !managesConversations)
              ? () {
                  dismiss?.call();
                  unawaited(chooseWholeDocument());
                }
              : null,
          onResume:
              canStartLearning &&
                  canResume &&
                  documentId is String &&
                  recordId is String
              ? () {
                  dismiss?.call();
                  unawaited(resumeWholeLearning(documentId, recordId));
                }
              : null,
          onExit: learning == null || leavingLearning || dismiss != null
              ? null
              : () {
                  dismiss?.call();
                  unawaited(exitWholeLearning());
                },
          onOpenConversations: managesConversations && dismiss == null
              ? () => unawaited(openConversations())
              : null,
          conversationActions: learningControls(dismiss: dismiss),
        ),
      ],
    );
  }

  void openLearningRail(ThemeData theme) {
    unawaited(
      showModalBottomSheet<void>(
        context: surfaceContext,
        useSafeArea: true,
        isScrollControlled: true,
        showDragHandle: true,
        sheetAnimationStyle: MediaQuery.disableAnimationsOf(context)
            ? AnimationStyle.noAnimation
            : null,
        builder: (sheetContext) => Theme(
          data: theme,
          child: SafeArea(
            top: false,
            child: FractionallySizedBox(
              heightFactor: .78,
              child: learningRail(
                theme,
                dismiss: () => Navigator.pop(sheetContext),
              ),
            ),
          ),
        ),
      ),
    );
  }

  TurnRecord? get currentTurn {
    final journal = demo.journal;
    return journal?.records
        .where((record) => record.scopeEpoch == journal.scopeEpoch)
        .lastOrNull;
  }

  List<Map<String, dynamic>> get currentSources {
    if (wholeConversation != null) return learningSources.value;
    final turn = currentTurn;
    return turn?.status == GenerationStatus.completed
        ? turn!.citations
        : const [];
  }

  Widget sourcesPanel() {
    final sources = currentSources;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (sources.isEmpty)
          const Text('当前回合暂无出处')
        else
          SourceReferences(
            key: ValueKey((
              demo.conversation,
              currentTurn?.id,
              scopeStatusRevision,
            )),
            library: library,
            sources: sources,
            stacked: true,
          ),
      ],
    );
  }

  void openSources(ThemeData theme) {
    unawaited(
      showModalBottomSheet<void>(
        context: surfaceContext,
        useSafeArea: true,
        isScrollControlled: true,
        showDragHandle: true,
        sheetAnimationStyle: MediaQuery.disableAnimationsOf(context)
            ? AnimationStyle.noAnimation
            : null,
        builder: (_) => Theme(
          data: theme,
          child: SafeArea(
            top: false,
            child: FractionallySizedBox(
              heightFactor: .73,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text('出处', style: theme.textTheme.titleMedium),
                  ),
                  Expanded(
                    child: ListenableBuilder(
                      listenable: Listenable.merge([demo, learningSources]),
                      builder: (_, _) => sourcesPanel(),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget turnStatusCard(ThemeData theme) {
    final saved = currentTurn;
    final observed = demo.turnActivity;
    final activity =
        observed != null &&
            (saved == null ||
                observed.turnId == saved.id ||
                observed.startedAt > saved.createdAt)
        ? observed
        : null;
    final steps = activity?.steps ?? const <TurnActivityStep>[];
    final turnId = activity?.turnId ?? saved?.id;
    final turn = saved?.id == turnId ? saved : null;
    final learning = wholeConversation != null;
    final playing =
        demo.playing &&
        (learning || turnId != null && demo.playingTurnId == turnId);
    final synthesizing =
        demo.status == '正在合成语音' &&
        (learning || turnId != null && demo.synthesizingTurnId == turnId);
    final working =
        demo.busy &&
        !demo.playing &&
        (learning ||
            turn?.status == GenerationStatus.pending ||
            steps.any((step) => step.state == TurnActivityState.running));
    final (status, tone) = switch (turn?.status) {
      _ when playing => ('正在播报', 'progress'),
      GenerationStatus.failed => ('生成失败', 'error'),
      _
          when steps.any((step) => step.state == TurnActivityState.failed) ||
              (learning && demo.error.isNotEmpty) =>
        ('本轮有错误', 'error'),
      _ when synthesizing => ('正在准备语音', 'progress'),
      _ when working || turn?.status == GenerationStatus.pending => (
        '正在处理',
        'progress',
      ),
      GenerationStatus.completed => ('回答完成', 'done'),
      GenerationStatus.cancelled => ('已取消', 'idle'),
      GenerationStatus.interrupted => ('已中断', 'idle'),
      _
          when steps.any(
            (step) =>
                step.stage == TurnActivityStage.response &&
                step.state == TurnActivityState.completed,
          ) =>
        ('回答完成', 'done'),
      _ when demo.voiceOn => ('正在倾听', 'progress'),
      _ => ('待机', 'idle'),
    };
    final colors = theme.colorScheme;
    final (background, foreground) = switch (tone) {
      'progress' => (colors.primaryContainer, colors.onPrimaryContainer),
      'done' => (colors.tertiaryContainer, colors.onTertiaryContainer),
      'error' => (colors.errorContainer, colors.onErrorContainer),
      _ => (colors.surfaceContainerLow, colors.onSurfaceVariant),
    };
    return workspaceSection(
      theme,
      '本轮状态',
      [
        if (turnId != null)
          TurnStatusSteps(
            key: ValueKey(turnId),
            client: library.client,
            api: demo.api,
            turnId: turnId,
            localSteps: steps,
            loadRemote:
                turn != null &&
                (demo.journal?.scope != null || turn.studyRecordId != null) &&
                turn.status != GenerationStatus.pending,
          )
        else
          Text(
            playing || working ? status : '提问后显示处理进度',
            style: theme.textTheme.bodySmall?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
        if (turn?.status == GenerationStatus.completed &&
            turn!.updatedAt > turn.createdAt)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              '话轮耗时 ${((turn.updatedAt - turn.createdAt) / 1000).toStringAsFixed(1)} 秒',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          ),
      ],
      key: const ValueKey('runtime-turn-card'),
      trailing: Semantics(
        liveRegion: true,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: background,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Text(
              status,
              key: const ValueKey('workspace-turn-status'),
              style: theme.textTheme.labelSmall?.copyWith(
                color: foreground,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget turnOverview(ThemeData theme) {
    final turn = currentTurn;
    final sources = currentSources;
    final lastAnswer = currentExchange
        .where((message) => message['role'] == 'assistant')
        .lastOrNull;
    final answer = turn == null
        ? (lastAnswer?['content'])
        : turn.status == GenerationStatus.completed
        ? turn.speechText ?? turn.assistantText
        : null;
    final colors = theme.colorScheme;
    return ListView(
      key: const ValueKey('turn-overview'),
      padding: EdgeInsets.zero,
      children: [
        if (sources.isEmpty)
          workspaceSection(theme, '材料出处', [
            Text('本轮暂无出处', style: theme.textTheme.bodySmall),
          ])
        else
          workspaceSection(theme, '材料出处', [
            SourceReferences(
              key: ValueKey((demo.conversation, turn?.id, scopeStatusRevision)),
              library: library,
              sources: sources,
              stacked: true,
              headerBuilder: (context, count) => count == null
                  ? const SizedBox.shrink()
                  : Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        '$count 处有效出处',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
            ),
          ]),
        const SizedBox(height: 12),
        turnStatusCard(theme),
        if (!waitingForSpeech &&
            demo.subtitle.isEmpty &&
            answer != null &&
            answer.trim().isNotEmpty) ...[
          const SizedBox(height: 12),
          workspaceSection(theme, '本轮摘要', [
            Text(
              answer.trim(),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(height: 1.55),
            ),
            TextButton(
              onPressed: () => setState(() {
                chatOpen = true;
                rightTab = _WorkspaceTab.conversation;
              }),
              child: const Text('查看全文'),
            ),
          ]),
        ],
      ],
    );
  }

  Widget workspacePanel(
    ThemeData theme, {
    required bool compact,
    VoidCallback? onClose,
  }) {
    final learning = wholeConversation;
    final showTabs = !compact && learning == null;
    void close() => setState(() {
      chatOpen = false;
      rightTab = _WorkspaceTab.conversation;
    });
    final selected = showTabs && (!compact || rightTab != _WorkspaceTab.sources)
        ? rightTab
        : _WorkspaceTab.conversation;
    final showingConversation = selected == _WorkspaceTab.conversation;
    final colors = theme.colorScheme;
    Widget tab(_WorkspaceTab value, String title) => DecoratedBox(
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: selected == value ? colors.primary : Colors.transparent,
            width: 2,
          ),
        ),
      ),
      child: TextButton(
        onPressed: () {
          if (compact && value == _WorkspaceTab.sources) {
            openSources(theme);
          } else {
            setState(() => rightTab = value);
          }
        },
        style: TextButton.styleFrom(
          minimumSize: const Size(54, 42),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          foregroundColor: selected == value
              ? colors.primary
              : colors.onSurfaceVariant,
        ),
        child: Semantics(
          selected: selected == value,
          child: Text(
            title,
            style: TextStyle(
              fontWeight: selected == value ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
    return Material(
      key: ValueKey(compact ? 'chat-view' : 'chat-panel'),
      color: colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: colors.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        key: const ValueKey('workspace-context'),
        children: [
          if (learning != null)
            Padding(
              padding: const EdgeInsets.only(left: 14),
              child: Row(
                children: [
                  Expanded(
                    child: Text('对话记录', style: theme.textTheme.titleSmall),
                  ),
                  action('关闭对话记录', Icons.close, onClose ?? close),
                ],
              ),
            ),
          if (showTabs)
            Padding(
              padding: const EdgeInsets.only(left: 8),
              child: Row(
                children: [
                  tab(_WorkspaceTab.conversation, '会话'),
                  tab(_WorkspaceTab.sources, '出处'),
                  tab(_WorkspaceTab.status, '本轮状态'),
                  const Spacer(),
                  if (!compact) action('收起工作区', Icons.last_page, close),
                ],
              ),
            ),
          if (showTabs || learning != null)
            Divider(height: 1, color: colors.outlineVariant),
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                Offstage(
                  offstage: !showingConversation,
                  child: TickerMode(
                    enabled: showingConversation,
                    child: ExcludeFocus(
                      excluding: !showingConversation,
                      child: messageList(),
                    ),
                  ),
                ),
                if (selected == _WorkspaceTab.sources) sourcesPanel(),
                if (selected == _WorkspaceTab.status && (compact || chatOpen))
                  ListView(
                    padding: const EdgeInsets.all(12),
                    children: [turnStatusCard(theme)],
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget desktopWorkspace(
    ThemeData theme,
    double width,
    double height, {
    required bool showRail,
  }) {
    final learning = wholeConversation;
    final showRight = chatOpen || learning == null;
    final usableWidth = width - (showRail ? 64 : 32) - (showRight ? 16 : 0);
    final minStageWidth = math.max(340.0, usableWidth * .26);
    final overviewWidth = (width * .214).clamp(288.0, 320.0);
    final rightReserve = chatOpen
        ? 288.0
        : showRight
        ? overviewWidth
        : 0.0;
    const minLeft = 216.0;
    final maxLeft = usableWidth - rightReserve - minStageWidth;
    final leftWidth = showRail
        ? (learningRailWidth ?? (width * .17).clamp(minLeft, 248.0)).clamp(
            minLeft,
            maxLeft,
          )
        : 0.0;
    final sharedWidth = usableWidth - leftWidth;
    final maxWidth = sharedWidth - minStageWidth;
    final minWidth = math.min(288.0, maxWidth);
    final baseWidth = learning != null ? 426.0 : 352.0;
    final rightWidth = chatOpen
        ? (chatPanelWidth ?? baseWidth).clamp(minWidth, maxWidth)
        : overviewWidth;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        showRail ? 24 : 16,
        16,
        showRail ? 24 : 16,
        20,
      ),
      child: Row(
        key: const ValueKey('desktop-workspace'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (showRail) ...[
            SizedBox(width: leftWidth, child: learningRail(theme)),
            _PanelResizeHandle(
              leftPanel: true,
              width: leftWidth,
              minWidth: minLeft,
              maxWidth: maxLeft,
              onResize: (delta) => setState(
                () => learningRailWidth = (leftWidth + delta).clamp(
                  minLeft,
                  maxLeft,
                ),
              ),
              onReset: () => setState(() => learningRailWidth = null),
            ),
          ],
          Expanded(child: desktopStage(theme, height)),
          if (chatOpen)
            _PanelResizeHandle(
              leftPanel: false,
              width: rightWidth,
              minWidth: minWidth,
              maxWidth: maxWidth,
              onResize: (delta) => setState(
                () => chatPanelWidth = (rightWidth + delta).clamp(
                  minWidth,
                  maxWidth,
                ),
              ),
              onReset: () => setState(() => chatPanelWidth = null),
            )
          else if (learning == null)
            const SizedBox(width: 16),
          if (showRight)
            SizedBox(
              width: rightWidth,
              child: chatOpen
                  ? workspacePanel(theme, compact: false)
                  : turnOverview(theme),
            ),
        ],
      ),
    );
  }

  Widget compactWorkspace(ThemeData theme, double height) {
    if (wholeConversation != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: desktopStage(theme, height, compact: true),
      );
    }
    final studio = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Column(
        children: [
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                Offstage(
                  offstage: chatOpen,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    child: LayoutBuilder(
                      builder: (context, space) {
                        final hasPreview =
                            !exchangeCollapsed && currentExchange.isNotEmpty;
                        return Stack(
                          fit: StackFit.expand,
                          children: [
                            stageBackdrop(),
                            Column(
                              children: [
                                Expanded(child: avatarStage()),
                                if (demo.subtitle.isNotEmpty &&
                                    space.maxHeight >= 134)
                                  stageCaption(theme)
                                else if (hasPreview &&
                                    !waitingForSpeech &&
                                    demo.subtitle.isEmpty &&
                                    space.maxHeight >= 95)
                                  ConstrainedBox(
                                    constraints: BoxConstraints(
                                      maxHeight: math.min(
                                        120.0,
                                        space.maxHeight * .38,
                                      ),
                                    ),
                                    child: feedback(
                                      math.min(120.0, space.maxHeight * .38),
                                      theme.colorScheme,
                                    ),
                                  )
                                else if (demo.subtitle.isNotEmpty)
                                  speechSubtitle(
                                    maxLines: 1,
                                    style: theme.textTheme.labelMedium,
                                  ),
                              ],
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
                if (chatOpen) workspacePanel(theme, compact: true),
              ],
            ),
          ),
          turnStatus(theme),
          controls(theme, height),
        ],
      ),
    );
    final width = MediaQuery.sizeOf(context).width;
    final targetHeight = chatOpen
        ? height
        : math.min(height, width * 1.55 + (inputOpen ? 64 : 0));
    return Align(
      alignment: Alignment.topCenter,
      child: SizedBox(height: targetHeight, child: studio),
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

  PreferredSizeWidget workspaceAppBar(
    ThemeData theme, {
    required bool showRail,
  }) {
    final colors = theme.colorScheme;
    final manager = coordinator;
    final canStart = canStartLearning;
    final width = MediaQuery.sizeOf(context).width;
    final showLabels = width >= 720;
    final title = currentConversation?.title ?? '学习伴侣';
    return AppBar(
      automaticallyImplyLeading: false,
      leadingWidth: 48,
      titleSpacing: showRail ? 16 : 0,
      toolbarHeight: showRail ? 56 : 48,
      leading: !showRail
          ? Center(
              child: action('学习与会话', Icons.menu, () => openLearningRail(theme)),
            )
          : null,
      title: Text.rich(
        TextSpan(
          text: '小七',
          children: [
            TextSpan(
              text: ' · $title',
              style: TextStyle(
                color: colors.onSurfaceVariant,
                fontSize: 14,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.titleLarge?.copyWith(
          fontWeight: FontWeight.w700,
        ),
      ),
      backgroundColor: colors.surface,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      shape: Border(bottom: BorderSide(color: colors.outlineVariant)),
      actions: [
        if (managesConversations && !showRail && wholeConversation == null)
          if (showLabels)
            FilledButton.icon(
              onPressed: canStart ? chooseWholeDocument : null,
              icon: const Icon(Icons.school_outlined, size: 18),
              label: const Text('开始学习'),
            )
          else
            action(
              '开始学习',
              Icons.school_outlined,
              canStart ? chooseWholeDocument : null,
            ),
        if (!showRail && wholeConversation != null)
          action(
            '退出学习',
            Icons.logout,
            leavingLearning ? null : exitWholeLearning,
          ),
        if (managesConversations)
          if (showLabels)
            OutlinedButton.icon(
              onPressed: initializing || manager?.switching == true
                  ? null
                  : manager?.create,
              icon: const Icon(Icons.add_comment_outlined, size: 18),
              label: const Text('新建会话'),
            )
          else
            action(
              '新建会话',
              Icons.add_comment_outlined,
              initializing || manager?.switching == true
                  ? null
                  : manager?.create,
            ),
        if (showLabels)
          Tooltip(
            message: '知识库',
            child: TextButton.icon(
              onPressed: initializing ? null : openLibrary,
              icon: const Icon(Icons.folder_open_outlined, size: 18),
              label: const Text('知识库'),
            ),
          )
        else
          action(
            '知识库',
            Icons.folder_open_outlined,
            initializing ? null : openLibrary,
          ),
        if (width >= 900)
          TextButton.icon(
            onPressed: () => unawaited(openRuntimeHealth(theme)),
            icon: const Icon(Icons.monitor_heart_outlined, size: 18),
            label: const Text('运行体检'),
          ),
        PopupMenuButton<String>(
          tooltip: '更多',
          icon: const Icon(Icons.more_horiz),
          onSelected: (item) {
            switch (item) {
              case 'settings':
                openSettings();
              case 'health':
                unawaited(openRuntimeHealth(theme));
              case 'credits':
                showCredits();
              case 'learning-suggestion':
                unawaited(recommendLearning());
              case 'guided-learning':
                unawaited(
                  openLearning(
                    learningSession.mode == LearningConversationMode.teaching
                        ? learningSession.recordId
                        : null,
                  ),
                );
            }
          },
          itemBuilder: (_) => [
            const PopupMenuItem(value: 'settings', child: Text('设置')),
            if (canStart && managesConversations)
              const PopupMenuItem(
                value: 'learning-suggestion',
                child: Text('主题学习建议'),
              ),
            if (wholeConversation == null &&
                demo.journal?.scope != null &&
                demo.writable)
              const PopupMenuItem(
                value: 'guided-learning',
                child: Text('旧版教学'),
              ),
            if (width < 900)
              const PopupMenuItem(value: 'health', child: Text('运行体检')),
            const PopupMenuItem(value: 'credits', child: Text('模型署名')),
          ],
        ),
        if (showRail) const SizedBox(width: 12),
      ],
      bottom: conversationNotice(),
    );
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: demo,
    builder: (context, _) {
      final dark = preferences.theme == CompanionTheme.dark;
      final window = MediaQuery.sizeOf(context);
      final height = window.height - MediaQuery.viewInsetsOf(context).bottom;
      final showRail = window.width >= 1200 && height >= 620;
      final showSidePane = hasDesktopWorkspace;
      final seeded = ColorScheme.fromSeed(
        seedColor: const Color(0xff2958b8),
        brightness: dark ? Brightness.dark : Brightness.light,
      );
      final colors = dark
          ? seeded
          : preferences.theme == CompanionTheme.blue
          ? seeded.copyWith(
              primary: const Color(0xff2958b8),
              primaryContainer: const Color(0xffdfeafc),
              onPrimaryContainer: const Color(0xff173e89),
              tertiaryContainer: const Color(0xffdcf2ec),
              onTertiaryContainer: const Color(0xff166354),
              surface: const Color(0xfffcfdff),
              surfaceContainerLow: const Color(0xfff1f6fd),
              surfaceContainer: const Color(0xffedf4fc),
              outlineVariant: const Color(0xffd7e3f2),
              onSurface: const Color(0xff172d4d),
              onSurfaceVariant: const Color(0xff536984),
            )
          : seeded.copyWith(
              primary: const Color(0xff4656a5),
              primaryContainer: const Color(0xffe7e9fb),
              onPrimaryContainer: const Color(0xff303b80),
              tertiaryContainer: const Color(0xffe3eee3),
              onTertiaryContainer: const Color(0xff315842),
              surface: preferences.theme == CompanionTheme.warm
                  ? const Color(0xfffffcf2)
                  : const Color(0xfffffdf8),
              surfaceContainerLow: const Color(0xfff6f4ef),
              outlineVariant: const Color(0xffded9ce),
              onSurface: const Color(0xff22263a),
              onSurfaceVariant: const Color(0xff59617a),
            );
      final base = ThemeData(
        colorScheme: colors,
        scaffoldBackgroundColor: background,
        fontFamilyFallback: readingFontFallback,
        dialogTheme: DialogThemeData(
          backgroundColor: colors.surface,
          surfaceTintColor: Colors.transparent,
        ),
      );
      final theme = base.copyWith(
        textTheme: base.textTheme.copyWith(
          titleLarge: base.textTheme.titleLarge?.copyWith(fontSize: 22),
          titleMedium: base.textTheme.titleMedium?.copyWith(fontSize: 18),
          bodyMedium: base.textTheme.bodyMedium?.copyWith(
            fontSize: 16,
            height: 1.55,
          ),
          bodySmall: base.textTheme.bodySmall?.copyWith(fontSize: 14),
        ),
      );
      return Theme(
        data: theme,
        child: Scaffold(
          key: scaffoldKey,
          backgroundColor: background,
          appBar: libraryOpen
              ? null
              : workspaceAppBar(theme, showRail: showRail),
          body: SafeArea(
            child: LayoutBuilder(
              builder: (context, space) => Stack(
                fit: StackFit.expand,
                children: [
                  Offstage(
                    offstage: libraryOpen,
                    child: ExcludeFocus(
                      excluding: libraryOpen,
                      child: showSidePane
                          ? desktopWorkspace(
                              theme,
                              space.maxWidth,
                              space.maxHeight,
                              showRail: showRail,
                            )
                          : compactWorkspace(theme, space.maxHeight),
                    ),
                  ),
                  if (libraryOpen)
                    LibraryPane(
                      feedbackAudio: demo,
                      controller: library,
                      onClose: closeLibrary,
                      onResumeWholeDocument: resumeWholeLearning,
                      onAskAboutScope: askAboutScope,
                      onStartWholeDocument: startLibraryLearning,
                      showProgress: libraryProgressOpen,
                      audioCleanupPending: demo.libraryCleanupPending,
                      onRetryAudio: () => unawaited(demo.enterLibrary()),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}
