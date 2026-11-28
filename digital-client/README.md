# 数字人 Demo 客户端

Flutter 桌面 Web / 移动 Web 共用客户端，交互名称为“小七”，使用 DeepSeek-chan（大肥鱼）模型，后端为 `digital-backend`。
客户端与前端设计稿中的人物出自神宫凉子免费配布的模型。原画及拆分由神宫凉子完成，Live2D 建模由霓虹猫_NeonNeko 完成。
本地运行资源不进入 Git；公开发布前另行处理模型及 Cubism 许可。

## 本地运行

从项目根目录执行：

```powershell
. .\scripts\dev-env.ps1
.\scripts\prepare-client.ps1
```

本工作区已准备好依赖、人物和 VAD，可以直接在 `digital-backend/.env` 填写 `DIGITAL_MIMO_API_KEY`，然后在两个终端分别运行（更改 Key 后重启 API）：

```powershell
.\scripts\start-api.ps1
```

```powershell
.\scripts\start-web.ps1
```

打开 `http://127.0.0.1:3000`；API 文档为 `http://127.0.0.1:8000/docs`，配置状态为 `/api/v1/health`。无 Key 时可以检查人物和健康状态，模型请求会明确报配置缺失。
文字输入默认静音；小七每条回答右上角的小喇叭（悬停提示“朗读此回答”）朗读现有答案，长回答可进入聊天视图查找。底部麦克风用于开启自动判停、半双工语音；再次单击关闭后续监听，停止/取消由独立按钮控制。
顶部“查看对话”进入聊天视图，“返回人物”回到人物舞台；切换保留当前消息、草稿与会话上下文。

## 依赖准备

Flutter 3.50.0 / Dart 3.14.0 已安装于项目 `.tools/flutter`，通过 `scripts/flutter.ps1` 调用，配置和缓存留在项目内。不要把 `digital-client` 单独移出项目运行，其插件路径依赖同级 `.tools`。

`prepare-client.ps1` 会保留已有 `.env`，准备人物副本，核对 Silero 模型，下载并核对官方 `live2d_flutter 1.0.3`，应用本项目补丁，以锁定的 esbuild 0.28.2 构建 Web 资源，最后执行 Flutter pub get。复用现有 Python 虚拟环境、Bun 与 Node，不安装全局插件；后端依赖重建见后端 README。
适配处理动画/物理更新后的嘴部参数优先级、Web Idle时的眨眼、全身等比适配，以及 Android 动作完成后的释放（Android未验收）。运行模型使用英文资源别名，避免 Flutter 发布构建与静态服务的中文路径编码差异；原始文件和使用须知仍保留。

首次 Web 加载还需要访问官方在线 Cubism Core `https://cubism.live2d.com/sdk-web/core/06/live2dcubismcore.min.js`；页面须支持 WebGL2。断网或该地址不可达时会显示人物加载错误，可重试。

语音模式依赖 `scripts/prepare-voice.ps1` 下载的本地 Silero ONNX 模型。服务端只在判停后把完整 WAV 送给 MiMo，不上传空静音。

若迁移工作区，Flutter SDK 使用 [官方 Windows 3.50.0 压缩包](https://storage.googleapis.com/flutter_infra_release/releases/stable/windows/flutter_windows_3.50.0-stable.zip)，解压后的 `flutter` 目录放在 `.tools/`；SHA256 为 `35fb843409c80a1c69b64bbae1756bba437222f909622d83540e266e1759aab8`。其余依赖分别由 `pubspec.lock`、`requirements.lock` 和 `scripts/live2d-web.bun.lock` 锁定。

## 移动端界面

按用户 2026-11-18 最新确认，本轮移动端仅实现响应式 Web 界面；不要求安装 Android SDK、生成 APK 或连接实机。保留现有 Android 工程供后续使用，未将其标为通过。

运行同一个 `start-web.ps1`，浏览器打开页面后可用响应式视口检查：320×568（小屏）、390×844（竖屏）、844×390（横屏）、390×440/844×240（键盘或浏览器栏压缩可用高度）。人物等比缩放，空消息区不占位；消息和字幕有高度上限，输入栏保持在可用区域底部。小图标保留44px手机点击区域，手机输入字号16px；页面支持安全区和横竖屏。

键盘布局检查以可用高度缩小验证，不冒充真实手机键盘测试。手机直接访问时，`127.0.0.1` 指向手机自身：需要另行提供手机可达的页面和 API 地址，通过 `--dart-define=API_URL=...` 配置后端。手机远程收音需可信 HTTPS/WSS；本轮未部署外网入口，也未要求手机语音验收。

## 检查

从项目根目录执行后端检查：

```powershell
. .\scripts\dev-env.ps1
.\scripts\prepare-probe-audio.ps1
.\digital-backend\.venv\Scripts\python.exe -m pytest digital-backend/tests -q
.\digital-backend\.venv\Scripts\python.exe -m ruff check digital-backend scripts/prepare-avatar.py scripts/prepare-live2d.py
.\digital-backend\.venv\Scripts\python.exe -m ruff format --check digital-backend scripts/prepare-avatar.py scripts/prepare-live2d.py
```

在 `digital-client` 中执行：

```powershell
..\scripts\flutter.ps1 analyze
..\scripts\flutter.ps1 test
..\scripts\flutter.ps1 build web --no-wasm-dry-run
```

后端测试不需要 MiMo Key；VAD测试需要已准备的ONNX文件及中文WAV。`prepare-probe-audio.ps1`复用本机已安装的Microsoft Huihui中文SAPI生成项目内固定样例，不联网合成；其他机器需安装该声音或另行准备匹配的样例。

本地浏览器专项可在`digital-client`目录运行（与普通应用入口分开）：

```powershell
..\scripts\flutter.ps1 run -d web-server --web-hostname 127.0.0.1 --web-port 3001 -t lib/probe_main.dart
```

打开`http://127.0.0.1:3001/?probes=1`，先以前台点击“播放四秒样例”，检查真实完成、口型和字幕复位，再点“播放一秒后停止”。“验证48k→16k采集”仅接入WebAudio虚拟音源，不使用实体麦克风；它验证真实record_web重采样链，不代替设备/权限验收。无手势启动检查使用`?probes=1&autoplay=1`；浏览器策略不同可能直接播放或触发15秒启动超时。普通应用在`?probes=1`时仅额外输出画布参数/FPS/JS堆数据，不自动运行音频探针。

本地样例已验证实际WAV播放/停止和人物口型。2026-11-19用户授权后，实体麦克风连续三轮及真实播报已通过；用户确认拒绝权限后提示/文字正常、后台停录停播不自动重开、主动朗读可重试，连续语音的回答期间插话被忽略且播完才恢复监听。

## 真实模型联调

真实MiMo联调（服务端已填写Key并启动后，从项目根目录手动运行）：

```powershell
. .\scripts\dev-env.ps1
.\digital-backend\.venv\Scripts\python.exe scripts\probe-mimo.py
.\digital-backend\.venv\Scripts\python.exe scripts\probe-realtime.py
```

第一份脚本分别调用一次真实文字、ASR和TTS；第二份用固定中文WAV走一次真实WebSocket链路，均不自动重试、不采集实体麦克风，证据写入`.cache/demo-evidence`。2026-11-19两项已通过，浏览器真实文字三轮及朗读也已通过；随后实体麦克风三轮完成“小林/Python→简单练习→姓名与学习内容”上下文验证，用户确认三轮有声音且自动继续。

## 署名

DeepSeek-chan（大肥鱼）；原画及拆分：神宫凉子；Live2D 建模：霓虹猫_NeonNeko；模型来源：神宫凉子免费配布模型。保留原作者使用须知与原始素材。

验收结果见 `docs/poc/mimo-live2d-demo.md`，未填写 Key 时不宣称完成真实 MiMo 闭环。
