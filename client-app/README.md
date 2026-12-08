# VibeHelper Client App (`client-app`)

跨平台控制端（Flutter：一套 Dart 代码同时构建 **Windows 桌面端** 与 **Android 移动端**）。

## 已完成模块（Step 3）

- **连接与会话管理（`lib/core/vibe_socket_client.dart`, `lib/features/connection/`）**：
  - WebSocket 连接、Token 鉴权、10s 心跳与实时 RTT（ms）监测、指数退避自动重连、`SharedPreferences` 配置持久化。
- **窗口检索与锁定（`lib/features/windows/`）**：
  - 实时拉取活跃窗口、搜索过滤、最小化开关、聚焦验证、锁定目标窗口或“跟随当前焦点窗口（Wayland 兜底）”。
- **跨平台语音交互（`lib/features/voice/`）**：
  - **双识别引擎统一抽象（`SttEngine`）**：
    1. `NativeSttEngine`（`speech_to_text`）：调用 Android 原生 `SpeechRecognizer` 实时流式出字。
    2. `WhisperHttpSttEngine`（`record` 16kHz 单声道 WAV + OpenAI 兼容 `/v1/audio/transcriptions`）：Windows 与 Android 通用，支持本地 `faster-whisper-server` / `whisper.cpp` / Groq / OpenAI，解决 Windows 端中英混排代码术语识别率问题。
  - **双采集模式**：**按住说话（PTT，上滑取消 + 触觉反馈）**与**连续听写模式**；Windows 桌面端支持全局快捷键（`Alt+Space` / `Ctrl+Alt+V` / `F9`）随时触发录音并自动注入。
  - **快捷控制键与历史重发**：单手发送 `Enter` / `Backspace` / `Esc` / `Tab` / `Ctrl+Z` / `Ctrl+C`，保留最近 25 条注入记录支持一键补发。
  - **模式 2 预留接口**：`lib/features/voice/audio_bridge_stub.dart` 已预留 Opus 音频流桥接契约（Step 5 实现）。

---

## 构建与运行指南

### 1. 初始化 Flutter 平台工程（首次执行）
安装 [Flutter SDK](https://docs.flutter.dev/get-started/install)（≥ 3.22 / Dart ≥ 3.4）后，在 `client-app/` 目录执行：

```powershell
cd g:\vibehelper\client-app
flutter create --platforms=windows,android .
flutter pub get
```

### 2. Android 权限配置（`android/app/src/main/AndroidManifest.xml`）
在 `<manifest>` 根节点内补充以下权限与 Android 11+ 语音服务查询声明：

```xml
<uses-permission android:name="android.permission.INTERNET" />
<uses-permission android:name="android.permission.RECORD_AUDIO" />
<uses-permission android:name="android.permission.ACCESS_NETWORK_STATE" />

<queries>
    <intent>
        <action android:name="android.speech.RecognitionService" />
    </intent>
</queries>
```

并在 `<application>` 节点添加 `android:usesCleartextTraffic="true"` 以允许局域网 `ws://` 明文 WebSocket 连接。

### 3. 运行与联调

```powershell
# 先在被控端启动 server-host（如 192.168.199.10:8765）
# Windows 桌面端运行：
flutter run -d windows

# Android 手机 USB 调试运行：
flutter run -d android

# 运行 Dart 协议单元测试：
flutter test
```

> **Windows 语音识别推荐**：Windows 端默认选中 `Whisper / OpenAI 兼容接口`（因为 Windows 原生语音识别对中英文混排代码支持较弱）。你可以在本机或局域网运行任意 OpenAI 兼容的 Whisper 服务（如 `faster-whisper-server` 或 `whisper.cpp --server`），在客户端右上角 **设置** 中填入接口地址即可。
