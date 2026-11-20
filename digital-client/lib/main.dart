import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:live2d_flutter/live2d_flutter.dart';

import 'companion_preferences.dart';
import 'demo_controller.dart';

void main() => runApp(
  const MaterialApp(
    title: '小七 · 学习伴侣',
    debugShowCheckedModeBanner: false,
    home: DemoPage(),
  ),
);

class DemoPage extends StatefulWidget {
  const DemoPage({super.key, this.controller, this.preferences});
  final DemoController? controller;
  final CompanionPreferences? preferences;

  @override
  State<DemoPage> createState() => _DemoPageState();
}

class _DemoPageState extends State<DemoPage> with WidgetsBindingObserver {
  late final DemoController demo;
  late final CompanionPreferences preferences;
  final avatar = Live2DViewController();
  final avatarViewKey = GlobalKey();
  final input = TextEditingController();
  String? avatarError;
  bool loaded = false, updatingMouth = false;
  bool chatOpen = false, inputOpen = false;
  bool exchangeCollapsed = false;

  @override
  void initState() {
    super.initState();
    demo = widget.controller ?? DemoController();
    preferences = widget.preferences ?? CompanionPreferences();
    demo.audioAvailable = ![
      TargetPlatform.android,
      TargetPlatform.iOS,
    ].contains(defaultTargetPlatform);
    demo.textAutoSpeak = preferences.textAutoSpeak;
    preferences.addListener(preferencesChanged);
    WidgetsBinding.instance.addObserver(this);
    demo.addListener(updateAvatar);
    input.addListener(inputChanged);
    unawaited(loadAvatar());
  }

  void inputChanged() {
    if (mounted) setState(() {});
  }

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
    WidgetsBinding.instance.removeObserver(this);
    preferences.removeListener(preferencesChanged);
    if (widget.preferences == null) preferences.dispose();
    demo.removeListener(updateAvatar);
    if (widget.controller == null) demo.dispose();
    avatar.dispose();
    input.removeListener(inputChanged);
    input.dispose();
    super.dispose();
  }

  Color get background => switch (preferences.theme) {
    CompanionTheme.neutral => const Color(0xfff2f4f5),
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
                    Text(
                      preferences.error,
                      style: const TextStyle(color: Colors.red),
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
    if (demo.busy || input.text.trim().isEmpty) return;
    final text = input.text;
    input.clear();
    unawaited(demo.sendText(text));
  }

  Widget action(String tooltip, IconData icon, VoidCallback? onPressed) =>
      IconButton(
        tooltip: tooltip,
        iconSize: 21,
        constraints: const BoxConstraints.tightFor(width: 44, height: 44),
        padding: EdgeInsets.zero,
        onPressed: onPressed,
        icon: Icon(icon),
      );

  Widget controls(double height) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          action(
            !demo.audioAvailable
                ? '移动端语音暂不可用'
                : demo.voiceOn
                ? '关闭语音模式'
                : '开启连续语音',
            demo.voiceOn ? Icons.mic : Icons.mic_none,
            demo.audioAvailable && (demo.voiceOn || !demo.busy)
                ? demo.toggleVoice
                : null,
          ),
          action(
            inputOpen ? '收起输入' : '文字输入',
            inputOpen ? Icons.keyboard_hide : Icons.keyboard,
            toggleInput,
          ),
          action(
            demo.playing ? '停止播放' : '取消等待',
            Icons.stop_circle_outlined,
            demo.busy ? demo.stop : null,
          ),
          action(
            chatOpen ? '返回人物' : '查看对话',
            chatOpen ? Icons.person_outline : Icons.chat_outlined,
            () => setState(() => chatOpen = !chatOpen),
          ),
          if (exchangeCollapsed && currentExchange.isNotEmpty)
            action(
              '显示最近对话',
              Icons.unfold_more,
              () => setState(() => exchangeCollapsed = false),
            ),
          action('设置', Icons.settings_outlined, openSettings),
        ],
      ),
      if (inputOpen)
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 2, 8, 4),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('question-input'),
                  controller: input,
                  maxLength: 4000,
                  minLines: 1,
                  maxLines: height < 300 ? 1 : 3,
                  style: const TextStyle(fontSize: 16),
                  textInputAction: TextInputAction.send,
                  onTap: () {
                    unawaited(demo.closeVoice());
                  },
                  decoration: const InputDecoration(
                    hintText: '和小七聊聊…',
                    counterText: '',
                    isDense: true,
                    contentPadding: EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    border: OutlineInputBorder(),
                  ),
                  onSubmitted: (_) => send(),
                ),
              ),
              action('发送', Icons.send, demo.busy ? null : send),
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

  Widget messages() => demo.messages.isEmpty
      ? const Center(child: Text('和小七聊聊，消息会显示在这里'))
      : ListView.builder(
          key: const ValueKey('full-conversation'),
          reverse: true,
          padding: const EdgeInsets.all(8),
          itemCount: demo.messages.length,
          itemBuilder: (_, index) {
            final message = demo.messages[demo.messages.length - 1 - index];
            final assistant = message['role'] == 'assistant';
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
                    SelectableText(
                      '${message['content']}${message['pending'] == 'true' ? '（尚未完成）' : ''}',
                    ),
                    if (assistant)
                      Align(
                        alignment: Alignment.centerRight,
                        child: action(
                          demo.audioAvailable ? '朗读此回答' : '移动端朗读暂不可用',
                          Icons.volume_up_outlined,
                          demo.busy || !demo.audioAvailable
                              ? null
                              : () => demo.readAnswer(message['content']!),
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
    return question < 0
        ? demo.messages.isEmpty
              ? []
              : [demo.messages.last]
        : demo.messages.sublist(question);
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

  String exchangeText(Map<String, String> message) =>
      '${message['role'] == 'user' ? '你' : '小七'}：${message['content']}';

  Widget feedback(double maxHeight) {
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
                ),
              ),
            ),
          ),
        if (exchange.isNotEmpty && !exchangeCollapsed)
          Flexible(
            child: Card(
              key: const ValueKey('current-exchange-card'),
              margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              child: Row(
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      child: Padding(
                        padding: const EdgeInsets.all(10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (var i = 0; i < exchange.length; i++) ...[
                              if (i > 0) const SizedBox(height: 6),
                              Text(
                                exchangeText(exchange[i]),
                                style: exchangeStyle,
                                key: ValueKey(
                                  exchange[i]['role'] == 'user'
                                      ? 'current-question'
                                      : 'current-answer',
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
                  ),
                  action(
                    '查看全文',
                    Icons.open_in_new,
                    () => setState(() => chatOpen = true),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: demo,
    builder: (context, _) {
      final dark = preferences.theme == CompanionTheme.dark;
      final theme = ThemeData(
        brightness: dark ? Brightness.dark : Brightness.light,
        colorSchemeSeed: const Color(0xff527b90),
        scaffoldBackgroundColor: background,
      );
      return Theme(
        data: theme,
        child: Scaffold(
          backgroundColor: background,
          appBar: AppBar(
            toolbarHeight: 40,
            title: const Text('小七 · 学习伴侣', style: TextStyle(fontSize: 17)),
            backgroundColor: background,
            elevation: 0,
          ),
          body: SafeArea(
            child: LayoutBuilder(
              builder: (context, space) {
                final width = space.maxWidth;
                final height = space.maxHeight;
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
                    : math.max(
                        1.0,
                        height - footerHeight - statusHeight - feedbackHeight,
                      );
                final viewportWidth = math.min(
                  lowWide ? width * .42 : width,
                  stageHeight,
                );
                const panelWidth = 320.0;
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
                        child: SizedBox(
                          key: const ValueKey('avatar-stage'),
                          child: Stack(
                            children: [
                              Positioned.fill(
                                child: IgnorePointer(
                                  child: Live2DView(
                                    key: avatarViewKey,
                                    controller: avatar,
                                  ),
                                ),
                              ),
                              if (!loaded)
                                Center(
                                  child: avatarError == null
                                      ? const CircularProgressIndicator()
                                      : SingleChildScrollView(
                                          child: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Text(
                                                avatarError!,
                                                textAlign: TextAlign.center,
                                              ),
                                              TextButton(
                                                onPressed: loadAvatar,
                                                child: const Text('重新加载人物'),
                                              ),
                                            ],
                                          ),
                                        ),
                                ),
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
                          child: Column(
                            children: [
                              const Padding(
                                padding: EdgeInsets.all(10),
                                child: Text('当前对话'),
                              ),
                              Expanded(child: messages()),
                            ],
                          ),
                        ),
                      ),
                    if (!separateChat && hasFeedback)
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
                            child: feedback(feedbackHeight),
                          ),
                        ),
                      ),
                    Positioned(
                      left: controlsLeft,
                      width: controlsWidth,
                      bottom: footerHeight,
                      height: statusHeight,
                      child: Column(
                        children: [
                          statusLine(),
                          if (demo.error.isNotEmpty ||
                              preferences.error.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                              child: Text(
                                demo.error.isNotEmpty
                                    ? demo.error
                                    : preferences.error,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: theme.colorScheme.error,
                                ),
                              ),
                            ),
                        ],
                      ),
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
