import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:live2d_flutter/live2d_flutter.dart';

import 'demo_controller.dart';

void main() => runApp(
  const MaterialApp(
    title: '小七 · 学习伴侣 Demo',
    debugShowCheckedModeBanner: false,
    home: DemoPage(),
  ),
);

class DemoPage extends StatefulWidget {
  const DemoPage({super.key});
  @override
  State<DemoPage> createState() => _DemoPageState();
}

class _DemoPageState extends State<DemoPage> with WidgetsBindingObserver {
  final demo = DemoController();
  final avatar = Live2DViewController();
  final avatarViewKey = GlobalKey();
  final input = TextEditingController();
  String? avatarError;
  bool loaded = false, updatingMouth = false;
  bool chatOpen = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    demo.addListener(updateAvatar);
    unawaited(loadAvatar());
  }

  Future<void> loadAvatar() async {
    try {
      await avatar.whenAttached.timeout(const Duration(seconds: 30));
      final success = await avatar.loadModel(
        modelDir: 'assets/avatar/',
        modelFileName: 'avatar.model3.json',
      );
      if (!success) throw Exception('Live2D 加载失败，请检查资源及 WebGL2');
      await avatar.setParameter('ParamMouthOpenY', 0);
      if (mounted)
        setState(() {
          loaded = true;
          avatarError = null;
        });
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
    demo.removeListener(updateAvatar);
    demo.dispose();
    avatar.dispose();
    input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: demo,
    builder: (context, _) {
      return Scaffold(
        backgroundColor: const Color(0xfff2f4f5),
        appBar: AppBar(
          toolbarHeight: 44,
          title: const Text('小七 · 学习伴侣 Demo', style: TextStyle(fontSize: 18)),
          backgroundColor: Colors.white,
          actions: [
            IconButton(
              tooltip: chatOpen ? '返回人物' : '查看对话',
              iconSize: 20,
              icon: Icon(chatOpen ? Icons.person_outline : Icons.chat_outlined),
              onPressed: () => setState(() => chatOpen = !chatOpen),
            ),
            IconButton(
              tooltip: '模型署名',
              iconSize: 20,
              icon: const Icon(Icons.info_outline),
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => const AlertDialog(
                  title: Text('模型署名'),
                  content: Text(
                    'DeepSeek-chan（大肥鱼）\n原画及拆分：神宫凉子\nLive2D 建模：霓虹猫_NeonNeko\n来源：神宫凉子免费配布模型\n仅用于个人本地测试。',
                  ),
                ),
              ),
            ),
          ],
        ),
        body: SafeArea(
          child: LayoutBuilder(
            builder: (context, space) {
              final landscape =
                  space.maxWidth > space.maxHeight * 1.4 &&
                  space.maxHeight < 500;
              final controlsWidth = landscape
                  ? space.maxWidth / 2
                  : space.maxWidth;
              Widget messageArea(Widget child) =>
                  chatOpen ? Expanded(child: child) : child;
              final stage = Expanded(
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        child: IgnorePointer(
                          child: Live2DView(
                            key: avatarViewKey,
                            controller: avatar,
                          ),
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
              );
              final controls = <Widget>[
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    '${demo.voiceOn ? "语音模式已开启 · " : ""}${demo.status}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xff60656b),
                    ),
                  ),
                ),
                if (demo.subtitle.isNotEmpty)
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: (space.maxHeight * .12).clamp(0, 60),
                      maxWidth: 720,
                    ),
                    child: SingleChildScrollView(
                      child: Padding(
                        padding: const EdgeInsets.all(6),
                        child: Text(demo.subtitle),
                      ),
                    ),
                  ),
                if (demo.error.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 2,
                    ),
                    child: Text(
                      demo.error,
                      style: const TextStyle(color: Colors.red, fontSize: 12),
                      maxLines: space.maxHeight < 400 ? 1 : 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                if (chatOpen && demo.messages.isEmpty)
                  const Expanded(child: Center(child: Text('和小七聊聊，消息会显示在这里'))),
                if (demo.messages.isNotEmpty)
                  messageArea(
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: chatOpen
                            ? double.infinity
                            : (space.maxHeight * .22).clamp(0, 160),
                        maxWidth: 760,
                      ),
                      child: ListView.builder(
                        shrinkWrap: true,
                        reverse: true,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 4,
                        ),
                        itemCount: demo.messages.length,
                        itemBuilder: (_, index) {
                          final message =
                              demo.messages[demo.messages.length - 1 - index];
                          final assistant = message['role'] == 'assistant';
                          return Card(
                            margin: const EdgeInsets.symmetric(vertical: 3),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 7,
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(
                                    child: SelectableText(
                                      '${assistant ? "小七" : "你"}：${message['content']}${message['pending'] == 'true' ? '（尚未完成）' : ''}',
                                      style: const TextStyle(fontSize: 13),
                                    ),
                                  ),
                                  if (assistant)
                                    IconButton(
                                      tooltip: '朗读此回答',
                                      iconSize: 18,
                                      visualDensity: VisualDensity.compact,
                                      icon: const Icon(
                                        Icons.volume_up_outlined,
                                      ),
                                      onPressed: demo.busy
                                          ? null
                                          : () => demo.readAnswer(
                                              message['content']!,
                                            ),
                                    ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 760),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
                      child: Row(
                        children: [
                          IconButton(
                            tooltip: demo.voiceOn ? '关闭语音模式' : '开启连续语音',
                            iconSize: 19,
                            constraints: BoxConstraints.tightFor(
                              width: controlsWidth < 600 ? 44 : 36,
                              height: controlsWidth < 600 ? 44 : 36,
                            ),
                            padding: EdgeInsets.zero,
                            onPressed: demo.voiceOn || !demo.busy
                                ? demo.toggleVoice
                                : null,
                            icon: Icon(
                              demo.voiceOn ? Icons.mic : Icons.mic_none,
                              color: demo.voiceOn ? Colors.teal : null,
                            ),
                          ),
                          IconButton(
                            tooltip: demo.playing ? '停止播放' : '取消等待',
                            iconSize: 19,
                            constraints: BoxConstraints.tightFor(
                              width: controlsWidth < 600 ? 44 : 36,
                              height: controlsWidth < 600 ? 44 : 36,
                            ),
                            padding: EdgeInsets.zero,
                            onPressed: demo.busy ? demo.stop : null,
                            icon: const Icon(Icons.stop_circle_outlined),
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: TextField(
                              controller: input,
                              maxLength: 4000,
                              style: TextStyle(
                                fontSize: controlsWidth < 600 ? 16 : 13,
                              ),
                              textInputAction: TextInputAction.send,
                              onTap: () {
                                if (demo.voiceOn) demo.closeVoice();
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
                              onSubmitted: (_) {
                                if (!demo.busy) {
                                  demo.sendText(input.text);
                                  input.clear();
                                }
                              },
                            ),
                          ),
                          const SizedBox(width: 4),
                          IconButton(
                            tooltip: '发送',
                            iconSize: 20,
                            constraints: BoxConstraints.tightFor(
                              width: controlsWidth < 600 ? 44 : 36,
                              height: controlsWidth < 600 ? 44 : 36,
                            ),
                            padding: EdgeInsets.zero,
                            onPressed: demo.busy
                                ? null
                                : () {
                                    demo.sendText(input.text);
                                    input.clear();
                                  },
                            icon: const Icon(Icons.send),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ];
              final stageView = landscape
                  ? Row(
                      children: [
                        stage,
                        Expanded(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: chatOpen ? const [] : controls,
                          ),
                        ),
                      ],
                    )
                  : Column(children: [stage, if (!chatOpen) ...controls]);
              // Keep the same Live2D view attached while the chat view is open.
              return Stack(
                children: [
                  Offstage(offstage: chatOpen, child: stageView),
                  if (chatOpen) Column(children: controls),
                ],
              );
            },
          ),
        ),
      );
    },
  );
}
