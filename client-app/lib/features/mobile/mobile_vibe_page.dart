import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/app_settings.dart';
import '../../core/overlay_notifier.dart';
import '../../core/pinned_http_client.dart';
import '../../core/theme.dart';
import '../../core/vibe_socket_client.dart';
import '../../core/zoomable_viewport.dart';
import '../../protocol/messages.dart';
import '../connection/connection_controller.dart';
import '../connection/host_pair_dialog.dart';
import '../reader/native_chat_view.dart';
import '../reader/window_content_controller.dart';
import '../stream/remote_direct_ime.dart';
import '../stream/trackpad_surface.dart';
import '../stream/webrtc_stream_controller.dart';
import '../terminal/remote_terminal_view.dart';
import '../update/update_controller.dart';
import '../windows/window_controller.dart';
import '../windows/window_selector_panel.dart';
import 'access_log_sheet.dart';
import 'dev_ports_sheet.dart';
import 'ide_account_sheet.dart';
import 'mobile_host_tab.dart';
import 'mobile_mine_tab.dart';
import 'mobile_session_drawer.dart';
import 'offline_outbox.dart';
import 'prompt_templates.dart';
import 'queue_reconciler.dart';
import 'remote_files_page.dart';
import 'screen_annotate_page.dart';

/// LingGuang-inspired minimalist 5-tab Android Vibe Coding console.
///
/// Tabs:
/// - 0 (`对话`): Pastel frosted greeting home or native AI chat + floating pill composer
/// - 1 (`控屏`): Real-time WS/WebRTC stream & interactive tap-to-click snapshot
/// - 2 (`终端`): Interactive remote PTY / PowerShell command execution over `/ws/terminal`
/// - 3 (`主机`): Multi-Host live health dashboard, AI IDE CDP launcher/switcher, target window picker
/// - 4 (`我的`): Light/Dark theme switch, voice & paste preferences, app metadata
class _PendingAttachment {
  const _PendingAttachment({
    required this.localPath,
    required this.filename,
    required this.kind,
  });

  final String localPath;
  final String filename;
  final String kind;
}

class MobileVibePage extends ConsumerStatefulWidget {
  const MobileVibePage({super.key});

  @override
  ConsumerState<MobileVibePage> createState() => _MobileVibePageState();
}

class _MobileVibePageState extends ConsumerState<MobileVibePage>
    with WidgetsBindingObserver {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final TextEditingController _inputCtrl = TextEditingController();
  final FocusNode _inputFocus = FocusNode();

  Timer? _pauseSendTimer;
  Timer? _draftSyncDebounce;
  StreamSubscription<ProtocolMessage>? _msgSub;
  DateTime _lastLocalEditAt = DateTime.fromMillisecondsSinceEpoch(0);
  String _lastSyncedDraft = '';
  bool _applyingRemoteDraft = false;
  bool _isSending = false;
  bool _flushingOutbox = false;
  bool _isInterrupting = false;
  String _lastSentText = '';
  DateTime _lastSentAt = DateTime.fromMillisecondsSinceEpoch(0);

  int _tabIndex = 0; // 0: 对话, 1: 控屏, 2: 终端, 3: 主机, 4: 我的
  int _screenSubMode = 1; // 0: 静态快照, 1: 实时画面
  final TextEditingController _screenInputCtrl = TextEditingController();
  final FocusNode _screenInputFocus = FocusNode();
  StreamSubscription<PointerFeedbackMessage>? _pointerFeedbackSub;
  bool _screenKeyboardOpen = false;
  bool _resettingScreenIme = false;
  double _lastBottomViewInset = 0.0;
  bool _screenAutoIme = true;
  String _screenTouchMode = 'tap'; // 'tap' | 'trackpad' | 'scroll' | 'drag'
  final ValueNotifier<Offset> _trackpadCursor =
      ValueNotifier<Offset>(const Offset(0.5, 0.5));
  double _trackpadSensitivity = TrackpadPrefs.defaultSensitivity;
  double _trackpadAcceleration = TrackpadPrefs.defaultAcceleration;
  bool _trackpadHintShown = false;
  final ValueNotifier<TerminalOpenRequest?> _terminalOpenRequest =
      ValueNotifier<TerminalOpenRequest?>(null);
  int _terminalOpenSeq = 0;
  final ValueNotifier<int> _chatScrollToLatest = ValueNotifier<int>(0);
  final Set<String> _stickyModifiers = <String>{};
  bool _screenImmersive = false;
  bool _screenLandscape = false;
  bool _screenShowShortcutBar = true;
  Offset? _tapRipplePos;
  Color _tapRippleColor = const Color(0xFF4F7CFF);
  int _tapRippleSeq = 0;
  Timer? _tapRippleTimer;
  DateTime _lastDragMoveAt = DateTime.fromMillisecondsSinceEpoch(0);
  double _scrollAccumX = 0.0;
  double _scrollAccumY = 0.0;
  bool _showPlusMenu = false;
  bool _uploadingFile = false;
  bool _holdingMic = false;
  bool _startedMicByHold = false;
  final List<OptimisticQueuedItem> _localQueuedItems = [];
  bool _queueExpanded = true;
  bool _appInBackground = false;
  bool _notifPermGranted = false;
  bool _overlayPermGranted = false;
  bool _a11yIslandEnabled = false;
  String _lastNotifKey = '';
  final List<_PendingAttachment> _pendingAttachments = [];
  OverlayEntry? _topToastEntry;
  Timer? _topToastTimer;

  // Multi-Host health probe & IDE discovery state
  Map<String, HostHealthProbe> _hostProbes = {};
  bool _probingHosts = false;
  List<HostIdeApp> _ideApps = [];
  bool _loadingApps = false;
  String? _busyIdeId;

  // Project registry & grouping state
  List<ProjectItem> _projects = const [];
  String _defaultProjectRoot = '';
  String? _selectedProjectFilterId;
  bool _loadingProjects = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _inputCtrl.addListener(_onInputControllerChanged);
    unawaited(TrackpadPrefs.load().then((v) {
      if (!mounted) return;
      setState(() {
        _trackpadSensitivity = v.$1;
        _trackpadAcceleration = v.$2;
      });
    }));
    _screenInputCtrl.value = RemoteDirectImeHelper.sentinelValue();
    _screenInputCtrl.addListener(_onScreenDirectImeChanged);
    _msgSub = ref.read(socketClientProvider).messages.listen(_onHostMessage);
    _pointerFeedbackSub = ref
        .read(remoteStreamProvider.notifier)
        .pointerFeedbackStream
        .listen((fb) {
      if (!mounted || _tabIndex != 1 || !_screenAutoIme) return;
      if (fb.textInput && !_screenKeyboardOpen) {
        _openRemoteKeyboard();
      }
    });
    OverlayNotifier.setActionHandler((action) {
      if (!mounted) return;
      if (action == 'overlay_closed') {
        final s = ref.read(settingsProvider);
        if (s.overlayMode != 'off') {
          unawaited(
            ref
                .read(settingsProvider.notifier)
                .update(s.copyWith(overlayMode: 'off')),
          );
        }
        return;
      }
      if (action == 'continue') {
        unawaited(_sendText(overrideText: '继续'));
        return;
      }
      if (action == 'interrupt') {
        _interruptCurrentAgent();
        return;
      }
      final key = action == 'accept'
          ? 'vh:accept'
          : (action == 'reject' ? 'vh:reject' : '');
      if (key.isEmpty) return;
      ref.read(hostActionProvider).sendControlKey(
            key: key,
            targetWindowId: ref.read(windowControllerProvider).selectedWindowId,
          );
    });
    unawaited(_refreshPermissions());
    unawaited(ref.read(offlineOutboxProvider.notifier).ensureLoaded());
    unawaited(ref.read(promptTemplatesProvider.notifier).ensureLoaded());
    _syncKeepAlive();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_autoConnectOnStartup());
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appInBackground = state != AppLifecycleState.resumed;
    if (state == AppLifecycleState.resumed) {
      unawaited(_reconnectOnResume());
      unawaited(_refreshPermissions());
      if (_tabIndex == 0) {
        unawaited(OverlayNotifier.cancelSystemNotification());
      }
      if (OverlayNotifier.isIOS &&
          ref.read(settingsProvider).overlayMode == 'island') {
        unawaited(_syncActiveOverlay(forceShow: true));
      }
    } else if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      if (OverlayNotifier.isIOS &&
          ref.read(settingsProvider).overlayMode == 'island') {
        unawaited(_syncActiveOverlay(forceShow: true));
      }
    } else if (state == AppLifecycleState.detached) {
      if (OverlayNotifier.isIOS) {
        unawaited(OverlayNotifier.hideIsland());
      }
    }
  }

  Future<void> _autoConnectOnStartup() async {
    await ref.read(settingsProvider.notifier).ready;
    if (!mounted) return;
    unawaited(_probeAllHosts());
    final startedAt = DateTime.now();
    final connected = await ref.read(hostActionProvider).autoConnectOnStartup();
    if (!mounted) return;
    if (connected) {
      unawaited(_loadHostApps());
      unawaited(_loadProjects());
      unawaited(ref.read(appUpdateProvider.notifier).syncOnConnected());
      final cs = ref.read(windowContentProvider);
      final contentCtrl = ref.read(windowContentProvider.notifier);
      if (!cs.isLoadingContent && !contentCtrl.hasLiveSyncSince(startedAt)) {
        unawaited(contentCtrl.fetchContent(resetSession: true));
      }
    }
  }

  Future<void> _reconnectOnResume() async {
    final ok = await ref.read(hostActionProvider).reconnectOnResume();
    if (!mounted) return;
    unawaited(_probeAllHosts());
    if (ok) {
      unawaited(_loadHostApps());
      unawaited(_loadProjects());
      unawaited(ref.read(appUpdateProvider.notifier).syncOnConnected());
      final cs = ref.read(windowContentProvider);
      if (!cs.isLoadingContent) {
        unawaited(ref.read(windowContentProvider.notifier).fetchContent());
      }
    }
  }

  Future<void> _refreshPermissions() async {
    if (!OverlayNotifier.isNotificationSupported) return;
    final notifGranted = await OverlayNotifier.canPostNotifications();
    if (!OverlayNotifier.isOverlaySupported) {
      if (mounted && notifGranted != _notifPermGranted) {
        setState(() => _notifPermGranted = notifGranted);
      }
      if (OverlayNotifier.isIOS &&
          ref.read(settingsProvider).overlayMode == 'island') {
        await _syncActiveOverlay(forceShow: true);
      }
      return;
    }
    final overlayGranted = await OverlayNotifier.canDrawOverlays();
    final a11yEnabled = await OverlayNotifier.isAccessibilityIslandEnabled();
    if (!mounted) return;
    if (notifGranted != _notifPermGranted ||
        overlayGranted != _overlayPermGranted ||
        a11yEnabled != _a11yIslandEnabled) {
      setState(() {
        _notifPermGranted = notifGranted;
        _overlayPermGranted = overlayGranted;
        _a11yIslandEnabled = a11yEnabled;
      });
    }
    final mode = ref.read(settingsProvider).overlayMode;
    final canShow = mode == 'island'
        ? (a11yEnabled || overlayGranted)
        : (mode == 'mini' && overlayGranted);
    if (canShow) {
      await _syncActiveOverlay(forceShow: true);
    }
  }

  void _syncKeepAlive() {
    if (!OverlayNotifier.isSupported) return;
    final settings = ref.read(settingsProvider);
    if (!settings.backgroundKeepAlive) {
      unawaited(OverlayNotifier.stopKeepAlive());
      return;
    }
    final connected =
        ref.read(socketSnapshotProvider).valueOrNull?.isConnected ?? false;
    final hostName = settings.activeHost.name.trim().isNotEmpty
        ? settings.activeHost.name.trim()
        : '宿主机';
    final subtitle =
        connected ? '已连接 $hostName · 实时接收状态与通知' : '正在等待连接 $hostName';
    unawaited(OverlayNotifier.startKeepAlive(subtitle: subtitle));
  }

  ({String title, String body, String status, bool showActions})
      _buildOverlayPayload(
    WindowContentMessage? content,
    AppSettings settings,
  ) {
    final connected =
        ref.read(socketSnapshotProvider).valueOrNull?.isConnected ?? false;
    final hostTitle = settings.activeHost.name.trim().isNotEmpty
        ? settings.activeHost.name.trim()
        : 'VibeHelper';
    if (!connected) {
      return (
        title: hostTitle,
        body: '与宿主机连接已断开，点击进入检查网络或重启 Host',
        status: 'disconnected',
        showActions: false,
      );
    }
    if (content == null) {
      return (
        title: hostTitle,
        body: '已连接，等待 Agent 消息...',
        status: 'idle',
        showActions: false,
      );
    }

    String status = content.agentStatus;
    if (status != 'waiting_approval' && content.pendingQuestions.isNotEmpty) {
      status = 'question';
    }

    String body = '';
    if (status == 'waiting_approval') {
      final t = content.pendingApprovalText.trim();
      body = t.isNotEmpty ? t : 'Agent 请求授权操作';
    } else if (status == 'question') {
      final q = content.pendingQuestions.first.question.trim();
      body = q.isNotEmpty ? q : 'Agent 发起交互提问';
    } else if (status == 'working') {
      final t = content.pendingApprovalText.trim();
      body = t.isNotEmpty ? t : 'Agent 正在执行中...';
    } else {
      for (int i = content.dialogBlocks.length - 1; i >= 0; i--) {
        final b = content.dialogBlocks[i];
        if ((b.role == 'assistant' || b.role == 'text') &&
            b.text.trim().isNotEmpty) {
          body = b.text.trim().replaceAll(RegExp(r'\s+'), ' ');
          break;
        }
      }
      if (body.length > 120) {
        body = '${body.substring(0, 120)}…';
      }
      if (body.isEmpty) {
        body = '当前空闲';
      }
    }

    return (
      title: hostTitle,
      body: body,
      status: status,
      showActions: status == 'waiting_approval',
    );
  }

  String _buildActiveHostHealthUrl(AppSettings settings) {
    final parsed = Uri.tryParse(settings.wsUrl.trim());
    if (parsed == null || parsed.host.isEmpty) return '';
    final scheme = parsed.scheme == 'wss' ? 'https' : 'http';
    final token = settings.activeHost.token.trim();
    return Uri(
      scheme: scheme,
      host: parsed.host,
      port: parsed.hasPort ? parsed.port : null,
      path: '/api/health',
      queryParameters: token.isNotEmpty ? {'token': token} : null,
    ).toString();
  }

  Future<void> _syncActiveOverlay({
    bool forceShow = false,
    bool expanded = false,
  }) async {
    if (!OverlayNotifier.isOverlaySupported && !OverlayNotifier.isIOS) return;
    final settings = ref.read(settingsProvider);
    if (settings.overlayMode == 'off') {
      await OverlayNotifier.hideIsland();
      await OverlayNotifier.hideMiniWindow();
      return;
    }

    final payload =
        _buildOverlayPayload(ref.read(windowContentProvider).content, settings);

    if (OverlayNotifier.isIOS) {
      if (settings.overlayMode == 'island') {
        final healthUrl = _buildActiveHostHealthUrl(settings);
        final keepAlive = settings.backgroundKeepAlive;
        if (forceShow) {
          await OverlayNotifier.showIsland(
            title: payload.title,
            body: payload.body,
            status: payload.status,
            showActions: payload.showActions,
            petType: settings.islandPet,
            autoExpand: settings.islandAutoExpand,
            yOffsetDp: settings.islandYOffset,
            widthDp: settings.islandWidth,
            expanded: expanded,
            healthUrl: healthUrl,
            keepAlive: keepAlive,
          );
        } else {
          await OverlayNotifier.updateIsland(
            title: payload.title,
            body: payload.body,
            status: payload.status,
            showActions: payload.showActions,
            petType: settings.islandPet,
            autoExpand: settings.islandAutoExpand,
            yOffsetDp: settings.islandYOffset,
            widthDp: settings.islandWidth,
            healthUrl: healthUrl,
            keepAlive: keepAlive,
          );
        }
      } else {
        await OverlayNotifier.hideIsland();
      }
      return;
    }

    final granted = await OverlayNotifier.canDrawOverlays();
    final a11yEnabled = await OverlayNotifier.isAccessibilityIslandEnabled();
    if (mounted &&
        (granted != _overlayPermGranted || a11yEnabled != _a11yIslandEnabled)) {
      setState(() {
        _overlayPermGranted = granted;
        _a11yIslandEnabled = a11yEnabled;
      });
    }
    final canShow =
        settings.overlayMode == 'island' ? (a11yEnabled || granted) : granted;
    if (!canShow || !mounted) return;

    if (settings.overlayMode == 'island') {
      await OverlayNotifier.hideMiniWindow();
      if (forceShow) {
        await OverlayNotifier.showIsland(
          title: payload.title,
          body: payload.body,
          status: payload.status,
          showActions: payload.showActions,
          petType: settings.islandPet,
          autoExpand: settings.islandAutoExpand,
          yOffsetDp: settings.islandYOffset,
          widthDp: settings.islandWidth,
          expanded: expanded,
        );
      } else {
        await OverlayNotifier.updateIsland(
          title: payload.title,
          body: payload.body,
          status: payload.status,
          showActions: payload.showActions,
          petType: settings.islandPet,
          autoExpand: settings.islandAutoExpand,
          yOffsetDp: settings.islandYOffset,
          widthDp: settings.islandWidth,
        );
      }
    } else if (settings.overlayMode == 'mini') {
      await OverlayNotifier.hideIsland();
      if (forceShow) {
        await OverlayNotifier.showMiniWindow(
          title: payload.title,
          body: payload.body,
          status: payload.status,
          showActions: payload.showActions,
          isDark: settings.isDarkTheme,
          expanded: expanded,
        );
      } else {
        await OverlayNotifier.updateMiniWindow(
          title: payload.title,
          body: payload.body,
          status: payload.status,
          showActions: payload.showActions,
          isDark: settings.isDarkTheme,
        );
      }
    }
  }

  void _onWindowContentUpdated(
    WindowContentMessage? prevContent,
    WindowContentMessage? nextContent,
  ) {
    if (nextContent != null && _localQueuedItems.isNotEmpty) {
      final now = DateTime.now();
      final beforeLen = _localQueuedItems.length;
      final isIdle = nextContent.agentStatus != 'working';
      _localQueuedItems.removeWhere((item) {
        if (isIdle) return true;
        if (isOptimisticQueueMatched(item.text, nextContent.queuedMessages)) {
          return true;
        }
        final elapsedMs = now.difference(item.addedAt).inMilliseconds;
        if (elapsedMs >= 250 &&
            nextContent.queuedMessages.length > item.baseServerQueueLen) {
          return true;
        }
        if (elapsedMs > 3500) return true;
        if (isConsumedIntoDialogBlocks(item.text, nextContent.dialogBlocks)) {
          return true;
        }
        return false;
      });
      if (_localQueuedItems.length != beforeLen && mounted) {
        setState(() {});
      }
    }
    if ((!OverlayNotifier.isNotificationSupported &&
            !OverlayNotifier.isOverlaySupported) ||
        nextContent == null) {
      return;
    }
    final settings = ref.read(settingsProvider);

    // 1. Live-sync active overlay (Android Dynamic Island / Mini-Window, or iOS Live Activity)
    if ((OverlayNotifier.isOverlaySupported || OverlayNotifier.isIOS) &&
        settings.overlayMode != 'off') {
      unawaited(_syncActiveOverlay());
    }

    // 2. Real Android / iOS system heads-up notification when in background or off Chat tab
    if (!OverlayNotifier.isNotificationSupported ||
        !settings.systemNotifications) {
      return;
    }

    if (nextContent.agentStatus == 'working' &&
        nextContent.pendingQuestions.isEmpty) {
      if (_lastNotifKey.startsWith('waiting_approval|')) {
        unawaited(OverlayNotifier.cancelSystemNotification());
      }
      _lastNotifKey = '';
      return;
    }

    if (!_appInBackground && _tabIndex == 0) return;

    String kind = '';
    String title = '';
    String body = '';
    bool showActions = false;

    if (nextContent.agentStatus == 'waiting_approval') {
      kind = 'waiting_approval';
      title = 'Agent 请求授权';
      final approvalText = nextContent.pendingApprovalText.trim();
      body = approvalText.isNotEmpty ? approvalText : '有待确认的操作，请查看并决定允许或拒绝。';
      showActions = true;
    } else if (nextContent.pendingQuestions.isNotEmpty) {
      kind = 'question';
      title = 'Agent 发起提问';
      final q = nextContent.pendingQuestions.first.question.trim();
      body = q.isNotEmpty ? q : 'Agent 提出了问题等待回复。';
      showActions = false;
    } else if (prevContent?.agentStatus == 'working' &&
        nextContent.agentStatus == 'idle') {
      String preview = '';
      for (int i = nextContent.dialogBlocks.length - 1; i >= 0; i--) {
        final b = nextContent.dialogBlocks[i];
        if ((b.role == 'assistant' || b.role == 'text') &&
            b.text.trim().isNotEmpty) {
          preview = b.text.trim().replaceAll(RegExp(r'\s+'), ' ');
          break;
        }
      }
      if (preview.length > 100) {
        preview = '${preview.substring(0, 100)}…';
      }
      kind = 'done';
      title = 'Agent 已完成回复';
      body = preview.isNotEmpty ? preview : '回复已完成，点击查看详情。';
      showActions = false;
    } else {
      return;
    }

    final key = '$kind|$body';
    if (key == _lastNotifKey) return;
    _lastNotifKey = key;

    unawaited(
      OverlayNotifier.showSystemNotification(
        title: title,
        body: body,
        showActions: showActions,
      ),
    );
  }

  @override
  void dispose() {
    OverlayNotifier.setActionHandler(null);
    WidgetsBinding.instance.removeObserver(this);
    _pauseSendTimer?.cancel();
    _draftSyncDebounce?.cancel();
    _tapRippleTimer?.cancel();
    _topToastTimer?.cancel();
    _topToastEntry?.remove();
    _topToastEntry = null;
    unawaited(_msgSub?.cancel());
    unawaited(_pointerFeedbackSub?.cancel());
    if (_screenLandscape) {
      unawaited(SystemChrome.setPreferredOrientations(const []));
    }
    if (_screenImmersive) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    }
    _inputCtrl.removeListener(_onInputControllerChanged);
    _screenInputCtrl.removeListener(_onScreenDirectImeChanged);
    _inputCtrl.dispose();
    _trackpadCursor.dispose();
    _terminalOpenRequest.dispose();
    _chatScrollToLatest.dispose();
    _inputFocus.dispose();
    _screenInputCtrl.dispose();
    _screenInputFocus.dispose();
    super.dispose();
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    if (!mounted) return;
    final view = WidgetsBinding.instance.platformDispatcher.views.firstOrNull;
    final bottomInset = view?.viewInsets.bottom ?? 0.0;
    if (_lastBottomViewInset > 0.0 &&
        bottomInset <= 0.0 &&
        _tabIndex == 1 &&
        _screenKeyboardOpen) {
      _closeRemoteKeyboard();
    }
    _lastBottomViewInset = bottomInset;
  }

  void _onHostMessage(ProtocolMessage msg) {
    if (!mounted || msg is! DraftUpdateMessage) return;
    final wc = ref.read(windowContentProvider);
    if (wc.awaitingNewSession) return;
    final localSid = wc.selectedSessionId ?? wc.content?.activeSessionId;
    if (msg.sessionId != null &&
        msg.sessionId!.isNotEmpty &&
        localSid != null &&
        localSid.isNotEmpty &&
        msg.sessionId!.toLowerCase() != localSid.toLowerCase()) {
      return;
    }
    final composing = _inputCtrl.value.composing;
    if (composing.isValid && !composing.isCollapsed) {
      return;
    }
    final incomingNorm =
        msg.text.replaceAll('\r\n', '\n').replaceAll('\u00a0', ' ');
    if (incomingNorm.trim().isNotEmpty &&
        incomingNorm.trim() == _lastSentText &&
        DateTime.now().difference(_lastSentAt).inMilliseconds < 6000) {
      return;
    }
    final localNorm =
        _inputCtrl.text.replaceAll('\r\n', '\n').replaceAll('\u00a0', ' ');
    if (incomingNorm == localNorm) {
      _lastSyncedDraft = _inputCtrl.text;
      return;
    }
    final incomingTrimRight =
        incomingNorm.replaceFirst(RegExp(r'[ \t]+$'), '');
    final localTrimRight = localNorm.replaceFirst(RegExp(r'[ \t]+$'), '');
    if (incomingTrimRight == localTrimRight) {
      return;
    }
    final elapsedMs = DateTime.now().difference(_lastLocalEditAt).inMilliseconds;
    if (elapsedMs < 2500) {
      return;
    }
    if (_inputFocus.hasFocus &&
        _inputCtrl.text.isNotEmpty &&
        incomingTrimRight.isNotEmpty &&
        localNorm.startsWith(incomingTrimRight) &&
        elapsedMs < 4500) {
      return;
    }
    _applyingRemoteDraft = true;
    _lastSyncedDraft = msg.text;
    _inputCtrl.value = TextEditingValue(
      text: msg.text,
      selection: TextSelection.collapsed(offset: msg.text.length),
    );
    _applyingRemoteDraft = false;
    setState(() {});
  }

  // ---------------------------------------------------------------------------
  // Actions: Messaging, Quick Commands, File Upload, Hold/Tap Mic
  // ---------------------------------------------------------------------------

  Future<void> _sendText({
    String? overrideText,
    bool skipLocalQueue = false,
  }) async {
    if (_isSending) return;
    _isSending = true;
    try {
      _pauseSendTimer?.cancel();
      _draftSyncDebounce?.cancel();
      final text = (overrideText ?? _inputCtrl.text).trim();
      if (text.isEmpty) {
        if (overrideText == null && _pendingAttachments.isNotEmpty) {
          final connected =
              ref.read(socketSnapshotProvider).valueOrNull?.isConnected ?? false;
          if (!connected) return;
          final winState = ref.read(windowControllerProvider);
          HapticFeedback.mediumImpact();
          ref.read(hostActionProvider).sendControlKey(
                key: 'Enter',
                targetWindowId: winState.selectedWindowId,
              );
          setState(() {
            _showPlusMenu = false;
            _pendingAttachments.clear();
          });
          Future<void>.delayed(const Duration(milliseconds: 1200), () {
            if (!mounted) return;
            unawaited(ref.read(windowContentProvider.notifier).fetchContent());
          });
        }
        return;
      }

      final nowTap = DateTime.now();
      if (overrideText == null &&
          text == _lastSentText &&
          nowTap.difference(_lastSentAt).inMilliseconds < 500) {
        return;
      }
      _lastLocalEditAt = nowTap;
      _lastSentText = text;
      _lastSentAt = nowTap;
      final winState = ref.read(windowControllerProvider);
      final selected = winState.selectedWindow;
      final connected =
          ref.read(socketSnapshotProvider).valueOrNull?.isConnected ?? false;
      final contentNow = ref.read(windowContentProvider);
      final activeSid =
          contentNow.selectedSessionId ?? contentNow.content?.activeSessionId;
      final activeTitle = contentNow.content?.sessions
              .where((s) => s.id == activeSid)
              .firstOrNull
              ?.title ??
          '';

      // Offline Outbox: persist message locally when disconnected and flush on reconnect.
      if (!connected) {
        await ref.read(offlineOutboxProvider.notifier).enqueue(
              text: text,
              targetWindowId: winState.selectedWindowId,
              targetWindowTitle:
                  selected != null ? '[${selected.app}] ${selected.title}' : '当前焦点窗口',
              sessionId: activeSid,
              sessionTitle: activeTitle.isNotEmpty ? activeTitle : null,
            );
        if (overrideText == null) {
          _lastSyncedDraft = '';
          _applyingRemoteDraft = true;
          _inputCtrl.clear();
          _applyingRemoteDraft = false;
        }
        if (mounted) {
          _chatScrollToLatest.value++;
          setState(() => _showPlusMenu = false);
          HapticFeedback.lightImpact();
          _showTopNotice('当前离线，已加入待发队列（重连后自动发送）');
        }
        return;
      }

      final previousText = overrideText == null ? _inputCtrl.text : '';
      if (overrideText == null) {
        _lastSyncedDraft = '';
        _applyingRemoteDraft = true;
        _inputCtrl.clear();
        _applyingRemoteDraft = false;
      }
      HapticFeedback.mediumImpact();

      final res = await ref.read(hostActionProvider).injectText(
            text: text,
            targetWindowId: winState.selectedWindowId,
            targetWindowTitle:
                selected != null ? '[${selected.app}] ${selected.title}' : '当前焦点窗口',
            source: overrideText != null ? 'quick_command' : 'stt_final',
            autoEnter: true,
          );

      if (!mounted) return;
      if (res != null && res.ok) {
        _chatScrollToLatest.value++;
        final contentBeforeSend = ref.read(windowContentProvider).content;
        final isWorking = contentBeforeSend?.agentStatus == 'working';
        _lastSyncedDraft = res.autoEnterSent ? '' : text;
        if (overrideText == null && !res.autoEnterSent && _inputCtrl.text.isEmpty) {
          _applyingRemoteDraft = true;
          _inputCtrl.value = TextEditingValue(
            text: previousText,
            selection: TextSelection.collapsed(offset: previousText.length),
          );
          _applyingRemoteDraft = false;
        }
        setState(() {
          _showPlusMenu = false;
          if (overrideText == null && res.autoEnterSent) {
            _pendingAttachments.clear();
          }
          if (isWorking &&
              !skipLocalQueue &&
              !isOptimisticQueueMatched(
                  text, _localQueuedItems.map((e) => e.text))) {
            _localQueuedItems.add(
              OptimisticQueuedItem(
                text: text,
                addedAt: DateTime.now(),
                baseServerQueueLen:
                    contentBeforeSend?.queuedMessages.length ?? 0,
              ),
            );
          }
        });
        for (final ms in const [450, 1200]) {
          Future<void>.delayed(Duration(milliseconds: ms), () {
            if (!mounted) return;
            unawaited(ref.read(windowContentProvider.notifier).fetchContent());
          });
        }
      } else {
        if (overrideText == null && _inputCtrl.text.isEmpty && previousText.isNotEmpty) {
          _lastSyncedDraft = previousText;
          _applyingRemoteDraft = true;
          _inputCtrl.value = TextEditingValue(
            text: previousText,
            selection: TextSelection.collapsed(offset: previousText.length),
          );
          _applyingRemoteDraft = false;
          setState(() {});
        }
        final errMsg = ref.read(hostActionProvider).lastInjectError;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              (errMsg != null && errMsg.isNotEmpty)
                  ? errMsg
                  : '发送失败，请检查被控端连接或目标窗口',
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    } finally {
      _isSending = false;
    }
  }

  void _interruptCurrentAgent({bool pullLastPromptForEdit = false}) {
    HapticFeedback.mediumImpact();
    _pauseSendTimer?.cancel();
    ref.read(hostActionProvider).sendControlKey(
          key: 'vh:interrupt',
          targetWindowId: ref.read(windowControllerProvider).selectedWindowId,
        );
    if (pullLastPromptForEdit && _inputCtrl.text.trim().isEmpty) {
      String? lastPrompt;
      final blocks =
          ref.read(windowContentProvider).content?.dialogBlocks ?? const [];
      for (int i = blocks.length - 1; i >= 0; i--) {
        if (blocks[i].role == 'user' && blocks[i].text.trim().isNotEmpty) {
          lastPrompt = blocks[i].text.trim();
          break;
        }
      }
      lastPrompt ??=
          _lastSentText.trim().isNotEmpty ? _lastSentText.trim() : null;
      if (lastPrompt != null) {
        _lastLocalEditAt = DateTime.now();
        _inputCtrl.value = TextEditingValue(
          text: lastPrompt,
          selection: TextSelection.collapsed(offset: lastPrompt.length),
        );
        _inputFocus.requestFocus();
        _scheduleDraftSync(delayMs: 220);
        setState(() => _showPlusMenu = false);
      }
    }
    _showTopNotice(pullLastPromptForEdit ? '已停止，可重新编辑发送' : '已发送停止指令');
    for (final ms in const [500, 1400]) {
      Future<void>.delayed(Duration(milliseconds: ms), () {
        if (!mounted) return;
        unawaited(ref.read(windowContentProvider.notifier).fetchContent());
      });
    }
  }

  Future<void> _interruptAndSteer(
    String rawText, {
    bool removeFromLocalQueue = false,
    bool clearComposer = false,
  }) async {
    if (_isInterrupting) return;
    final text = rawText.trim();
    if (text.isEmpty) return;
    _isInterrupting = true;
    _pauseSendTimer?.cancel();
    _draftSyncDebounce?.cancel();
    final targetWindowId = ref.read(windowControllerProvider).selectedWindowId;
    try {
      if (removeFromLocalQueue) {
        HapticFeedback.mediumImpact();
        setState(() {
          _localQueuedItems
              .removeWhere((item) => isOptimisticQueueMatched(item.text, [text]));
        });
        ref.read(hostActionProvider).sendControlKey(
              key: 'vh:send_now:$text',
              targetWindowId: targetWindowId,
            );
        for (final ms in const [700, 1600]) {
          Future<void>.delayed(Duration(milliseconds: ms), () {
            if (!mounted) return;
            unawaited(ref.read(windowContentProvider.notifier).fetchContent());
          });
        }
        return;
      }

      if (clearComposer) {
        setState(() {
          _applyingRemoteDraft = true;
          _inputCtrl.clear();
          _applyingRemoteDraft = false;
          _lastSyncedDraft = '';
        });
        ref
            .read(hostActionProvider)
            .syncDraft(text: '', targetWindowId: targetWindowId);
      }
      _interruptCurrentAgent();
      await Future<void>.delayed(const Duration(milliseconds: 700));
      if (!mounted) return;
      await _sendText(overrideText: text, skipLocalQueue: true);
    } finally {
      _isInterrupting = false;
    }
  }

  void _insertDraft(String draft) {
    _inputCtrl.value = TextEditingValue(
      text: draft,
      selection: TextSelection.collapsed(offset: draft.length),
    );
    _inputFocus.requestFocus();
    setState(() => _showPlusMenu = false);
    _onInputChanged(draft);
  }

  void _scheduleDraftSync({int delayMs = 220}) {
    _draftSyncDebounce?.cancel();
    final connected =
        ref.read(socketSnapshotProvider).valueOrNull?.isConnected ?? false;
    if (!connected) return;
    _draftSyncDebounce = Timer(Duration(milliseconds: delayMs), () {
      if (!mounted) return;
      final current = _inputCtrl.text;
      if (current != _lastSyncedDraft) {
        _lastSyncedDraft = current;
        final targetId = ref.read(windowControllerProvider).selectedWindowId;
        ref
            .read(hostActionProvider)
            .syncDraft(text: current, targetWindowId: targetId);
      }
    });
  }

  void _onInputControllerChanged() {
    if (_applyingRemoteDraft || !mounted) return;
    final composing = _inputCtrl.value.composing;
    final isComposing = composing.isValid && !composing.isCollapsed;
    if (!isComposing &&
        _inputCtrl.text != _lastSyncedDraft &&
        (_draftSyncDebounce == null || !_draftSyncDebounce!.isActive)) {
      _scheduleDraftSync(delayMs: 180);
    }
  }

  void _onInputChanged(String val) {
    if (_applyingRemoteDraft) return;
    _lastLocalEditAt = DateTime.now();
    _pauseSendTimer?.cancel();

    final composing = _inputCtrl.value.composing;
    final isComposing = composing.isValid && !composing.isCollapsed;
    _scheduleDraftSync(delayMs: isComposing ? 550 : 220);

    if (isComposing) {
      return;
    }

    final settings = ref.read(settingsProvider);
    final connected =
        ref.read(socketSnapshotProvider).valueOrNull?.isConnected ?? false;
    if (!connected || !settings.imeAutoSendOnPause || val.trim().isEmpty) {
      return;
    }
    _pauseSendTimer = Timer(const Duration(milliseconds: 1800), () {
      if (mounted && _inputCtrl.text.trim().isNotEmpty) {
        unawaited(_sendText());
      }
    });
  }

  void _showTopNotice(
    String message, {
    bool isError = false,
    Duration duration = const Duration(seconds: 2),
  }) {
    if (!mounted) return;
    _topToastTimer?.cancel();
    _topToastEntry?.remove();
    _topToastEntry = null;

    final p = VibeTheme.paletteOf(context);
    final topPad = MediaQuery.of(context).padding.top + 56;
    final entry = OverlayEntry(
      builder: (ctx) => Positioned(
        top: topPad,
        left: 16,
        right: 16,
        child: IgnorePointer(
          ignoring: true,
          child: Center(
            child: Material(
              color: Colors.transparent,
              child: Container(
                constraints: const BoxConstraints(maxWidth: 420),
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: p.panel,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: isError
                        ? p.danger.withValues(alpha: 0.45)
                        : p.accent.withValues(alpha: 0.35),
                  ),
                  boxShadow: [
                    BoxShadow(
                      color:
                          Colors.black.withValues(alpha: p.isDark ? 0.35 : 0.12),
                      blurRadius: 16,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      isError
                          ? Icons.error_outline_rounded
                          : Icons.check_circle_outline_rounded,
                      size: 16,
                      color: isError ? p.danger : p.success,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        message,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: p.text,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;
    overlay.insert(entry);
    _topToastEntry = entry;
    _topToastTimer = Timer(duration, () {
      if (_topToastEntry == entry) {
        entry.remove();
        _topToastEntry = null;
      }
    });
  }

  Future<void> _pickAndUploadFile() async {
    if (_uploadingFile) return;
    final connected =
        ref.read(socketSnapshotProvider).valueOrNull?.isConnected ?? false;
    if (!connected) return;

    setState(() => _showPlusMenu = false);
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.any,
        allowMultiple: false,
      );
      if (picked == null || picked.files.isEmpty) return;
      final f = picked.files.first;
      final path = f.path;
      if (path == null || path.isEmpty) return;

      setState(() => _uploadingFile = true);
      HapticFeedback.lightImpact();

      final winState = ref.read(windowControllerProvider);
      final targetApp = winState.selectedWindow?.app ?? '目标窗口';
      final res = await ref.read(hostActionProvider).uploadFileToDialog(
            filePath: path,
            filename: f.name,
            targetWindowId: winState.selectedWindowId,
            autoPaste: true,
            autoEnter: false,
          );

      if (!mounted) return;
      if (res.ok) {
        final displayName =
            res.filename.isNotEmpty ? res.filename : f.name;
        final kindLabel = res.kind == 'image' ? '图片' : '文件';
        setState(() {
          _pendingAttachments.add(
            _PendingAttachment(
              localPath: path,
              filename: displayName,
              kind: res.kind,
            ),
          );
        });
        _showTopNotice(
          '已将$kindLabel「$displayName」粘贴到 $targetApp (${res.elapsedMs}ms)',
        );
      } else {
        _showTopNotice(
          res.message ?? '上传粘贴失败',
          isError: true,
          duration: const Duration(seconds: 3),
        );
      }
    } catch (e) {
      if (mounted) {
        _showTopNotice(
          '选择或上传文件失败: $e',
          isError: true,
          duration: const Duration(seconds: 3),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _uploadingFile = false);
      }
    }
  }

  void _removePendingAttachment(int index) {
    if (index < 0 || index >= _pendingAttachments.length) return;
    final removed = _pendingAttachments[index];
    HapticFeedback.lightImpact();
    setState(() => _pendingAttachments.removeAt(index));
    final connected =
        ref.read(socketSnapshotProvider).valueOrNull?.isConnected ?? false;
    if (!connected) return;
    final winId = ref.read(windowControllerProvider).selectedWindowId;
    ref.read(hostActionProvider).sendControlKey(
          key: 'vh:remove_attachment:$index|${removed.filename}',
          targetWindowId: winId,
        );
  }

  void _onMicHoldStart() {
    final connected =
        ref.read(socketSnapshotProvider).valueOrNull?.isConnected ?? false;
    if (!connected) return;
    HapticFeedback.heavyImpact();
    final streamState = ref.read(remoteStreamProvider);
    final streamCtrl = ref.read(remoteStreamProvider.notifier);
    final startedHere = !streamState.audioBridgeActive;
    setState(() {
      _holdingMic = true;
      _startedMicByHold = startedHere;
    });
    if (startedHere) {
      unawaited(streamCtrl.startAudioBridge());
    }
  }

  void _onMicHoldEnd() {
    if (!_holdingMic) return;
    final shouldStop = _startedMicByHold;
    setState(() {
      _holdingMic = false;
      _startedMicByHold = false;
    });
    if (shouldStop) {
      HapticFeedback.lightImpact();
      unawaited(
        ref.read(remoteStreamProvider.notifier).stopAudioBridge(forceSendStop: true),
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Tab Switching & Multi-Host / CDP Probing
  // ---------------------------------------------------------------------------

  void _switchToTab(int nextTab, {bool skipContentFetch = false}) {
    if (_tabIndex == nextTab) return;
    final prevTab = _tabIndex;
    setState(() {
      _tabIndex = nextTab;
      if (nextTab != 0) _showPlusMenu = false;
      if (nextTab != 1) {
        _screenKeyboardOpen = false;
        _screenImmersive = false;
        _screenLandscape = false;
        _stickyModifiers.clear();
      }
    });
    if (nextTab != 1) {
      _screenInputFocus.unfocus();
      unawaited(SystemChrome.setPreferredOrientations(const []));
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    }

    final connected =
        ref.read(socketSnapshotProvider).valueOrNull?.isConnected ?? false;
    final streamCtrl = ref.read(remoteStreamProvider.notifier);
    final streamState = ref.read(remoteStreamProvider);
    final contentCtrl = ref.read(windowContentProvider.notifier);

    // Pause video when leaving Screen Control tab (virtual mic remains untouched)
    if (prevTab == 1 &&
        nextTab != 1 &&
        (streamState.isStreaming || streamState.phase == StreamPhase.starting)) {
      unawaited(streamCtrl.stopStream());
    }

    if (nextTab == 0) {
      unawaited(OverlayNotifier.cancelSystemNotification());
      if (connected && !skipContentFetch) {
        unawaited(contentCtrl.fetchContent());
      }
    } else if (nextTab == 1 && connected) {
      unawaited(_fetchMonitors());
      if (_screenSubMode == 0) {
        unawaited(contentCtrl.fetchSnapshot());
      } else {
        unawaited(streamCtrl.startStream(overrideMode: 'window'));
      }
    } else if (nextTab == 3) {
      unawaited(_probeAllHosts());
      if (connected) {
        unawaited(_loadHostApps());
        unawaited(ref.read(windowControllerProvider.notifier).refresh());
      }
    }
  }

  Future<void> _probeAllHosts() async {
    if (_probingHosts) return;
    setState(() => _probingHosts = true);
    try {
      final profiles = ref.read(settingsProvider).hostProfiles;
      final actions = ref.read(hostActionProvider);
      final results = await Future.wait(
        profiles.map((p) => actions.probeHostHealth(p)),
      );
      if (!mounted) return;
      setState(() {
        _hostProbes = {for (final r in results) r.profileId: r};
      });
    } finally {
      if (mounted) {
        setState(() => _probingHosts = false);
      }
    }
  }

  Future<void> _loadHostApps() async {
    if (_loadingApps) return;
    setState(() => _loadingApps = true);
    try {
      final apps = await ref.read(hostActionProvider).fetchHostApps();
      if (!mounted) return;
      if (apps != null) {
        setState(() => _ideApps = apps);
      }
    } finally {
      if (mounted) {
        setState(() => _loadingApps = false);
      }
    }
  }

  Future<void> _loadProjects() async {
    if (_loadingProjects) return;
    _loadingProjects = true;
    try {
      final resp = await ref.read(hostActionProvider).fetchProjects();
      if (!mounted) return;
      if (resp != null) {
        setState(() {
          _projects = resp.projects;
          if (resp.defaultRootDir.isNotEmpty) {
            _defaultProjectRoot = resp.defaultRootDir;
          }
        });
      }
    } finally {
      _loadingProjects = false;
    }
  }

  Future<void> _openProjectIde(ProjectItem proj) async {
    HapticFeedback.mediumImpact();
    final (ok, msg) = await ref.read(hostActionProvider).openProjectInIde(
          projectId: proj.id,
          ideId: proj.defaultIde.isNotEmpty ? proj.defaultIde : 'antigravity',
        );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
    if (ok) {
      unawaited(_loadHostApps());
      Future<void>.delayed(const Duration(milliseconds: 900), () {
        if (mounted) {
          unawaited(ref.read(windowControllerProvider.notifier).refresh());
        }
      });
    }
  }

  Future<void> _confirmDeleteProject(ProjectItem proj) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('移除项目记录'),
        content: Text(
          '确定从项目列表移除「${proj.name}」吗？\n\n宿主机本地目录（${proj.path}）中的文件不会被删除，仅清除归类记录。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('移除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final ok = await ref.read(hostActionProvider).deleteProject(proj.id);
    if (!mounted) return;
    if (ok) {
      if (_selectedProjectFilterId == proj.id) {
        setState(() => _selectedProjectFilterId = null);
      }
      unawaited(_loadProjects());
      unawaited(ref.read(windowContentProvider.notifier).fetchContent());
    }
  }

  Future<void> _connectHost(HostProfile profile) async {
    HapticFeedback.lightImpact();
    await ref.read(settingsProvider.notifier).selectHostProfile(profile.id);
    await ref.read(hostActionProvider).connectFromSettings();
    if (!mounted) return;
    Future<void>.delayed(const Duration(milliseconds: 500), () async {
      if (!mounted) return;
      await ref.read(windowControllerProvider.notifier).refresh();
      await ref
          .read(windowContentProvider.notifier)
          .fetchContent(resetSession: true);
      unawaited(_loadHostApps());
      unawaited(_loadProjects());
      unawaited(_probeAllHosts());
      unawaited(ref.read(appUpdateProvider.notifier).syncOnConnected());
    });
  }

  Future<void> _launchIde(HostIdeApp app, {required bool restart}) async {
    setState(() => _busyIdeId = app.id);
    HapticFeedback.mediumImpact();
    final (ok, msg) = await ref
        .read(hostActionProvider)
        .launchHostIde(app.id, restart: restart);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
    Future<void>.delayed(const Duration(milliseconds: 1100), () async {
      if (!mounted) return;
      await _loadHostApps();
      await ref.read(windowControllerProvider.notifier).refresh();
      unawaited(_probeAllHosts());
      if (mounted) setState(() => _busyIdeId = null);
    });
    if (!ok && mounted) {
      setState(() => _busyIdeId = null);
    }
  }

  Future<void> _focusIde(HostIdeApp app) async {
    setState(() => _busyIdeId = app.id);
    HapticFeedback.mediumImpact();
    final (ok, winId, msg) =
        await ref.read(hostActionProvider).focusHostIde(app.id);
    if (!mounted) return;
    await _loadHostApps();
    if (!mounted) return;
    if (ok) {
      await ref.read(windowControllerProvider.notifier).refresh();
      if (winId != null && winId.isNotEmpty) {
        ref.read(windowControllerProvider.notifier).selectWindow(winId);
      }
      unawaited(ref
          .read(windowContentProvider.notifier)
          .fetchContent(resetSession: true));
      unawaited(ref.read(windowContentProvider.notifier).fetchSnapshot());
    } else {
      await ref.read(windowControllerProvider.notifier).refresh();
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
    setState(() => _busyIdeId = null);
  }

  Future<void> _openIdeAccountSheet({
    required String ideId,
    required String ideName,
  }) {
    return showIdeAccountSheet(
      context,
      ref,
      ideId: ideId,
      ideName: ideName,
      onAccountsChanged: () => unawaited(_loadHostApps()),
      onSwitchedAccount: () {
        unawaited(_loadHostApps());
        Future<void>.delayed(const Duration(milliseconds: 900), () async {
          if (!mounted) return;
          await ref.read(windowControllerProvider.notifier).refresh();
          unawaited(
              ref.read(windowContentProvider.notifier).fetchContent());
          unawaited(_probeAllHosts());
        });
      },
      onOpenRemoteScreen: () => _switchToTab(1),
    );
  }

  void _openWindowPickerSheet() {
    final p = VibeTheme.paletteOf(context);
    var sheetOpen = true;
    var probeTriggered = false;
    var appsTriggered = false;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: p.bg,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, sheetSetState) {
          if (!probeTriggered) {
            probeTriggered = true;
            unawaited(
              _probeAllHosts().then((_) {
                if (sheetOpen && ctx.mounted) {
                  sheetSetState(() {});
                }
              }),
            );
          }
          if (!appsTriggered) {
            appsTriggered = true;
            if (ref.read(socketSnapshotProvider).valueOrNull?.isConnected ??
                false) {
              unawaited(
                _loadHostApps().then((_) {
                  if (sheetOpen && ctx.mounted) {
                    sheetSetState(() {});
                  }
                }),
              );
            }
          }
          return Consumer(
            builder: (ctx, sheetRef, _) {
              final sheetSettings = sheetRef.watch(settingsProvider);
              final sheetConnSnap =
                  sheetRef.watch(socketSnapshotProvider).valueOrNull ??
                      const SocketSnapshot();
              final profiles = sheetSettings.hostProfiles;
              final activeHostId = sheetSettings.activeHost.id;

              return SizedBox(
                height: MediaQuery.of(ctx).size.height * 0.78,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 16),
                  child: Column(
                    children: [
                      Container(
                        width: 36,
                        height: 4,
                        margin: const EdgeInsets.only(bottom: 10),
                        decoration: BoxDecoration(
                          color: p.border,
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                        decoration: BoxDecoration(
                          color: p.panel,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: p.border),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.dns_rounded,
                                    size: 16, color: p.accent),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    '切换主机 (${profiles.length})',
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w700,
                                      color: p.text,
                                    ),
                                  ),
                                ),
                                InkWell(
                                  borderRadius: BorderRadius.circular(8),
                                  onTap: () {
                                    Navigator.of(ctx).pop();
                                    unawaited(_showEditHostDialog());
                                  },
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 6, vertical: 3),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(Icons.add_rounded,
                                            size: 14, color: p.accent),
                                        const SizedBox(width: 2),
                                        Text(
                                          '添加',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                            color: p.accent,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                InkWell(
                                  borderRadius: BorderRadius.circular(8),
                                  onTap: () {
                                    Navigator.of(ctx).pop();
                                    _switchToTab(3);
                                  },
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 6, vertical: 3),
                                    child: Text(
                                      '管理',
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: p.muted,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            SizedBox(
                              height: 54,
                              child: ListView.separated(
                                scrollDirection: Axis.horizontal,
                                itemCount: profiles.length,
                                separatorBuilder: (_, __) =>
                                    const SizedBox(width: 8),
                                itemBuilder: (_, i) {
                                  final profile = profiles[i];
                                  final isActive = profile.id == activeHostId;
                                  final probe = _hostProbes[profile.id];
                                  final isConnecting = isActive &&
                                      (sheetConnSnap.phase ==
                                              ConnectionPhase.connecting ||
                                          sheetConnSnap.phase ==
                                              ConnectionPhase.authenticating ||
                                          sheetConnSnap.phase ==
                                              ConnectionPhase.reconnecting);
                                  final isConnectedThis =
                                      isActive && sheetConnSnap.isConnected;
                                  final isOnline =
                                      isConnectedThis || (probe?.online ?? false);
                                  final hostDotColor = isConnecting
                                      ? p.warning
                                      : (isOnline
                                          ? p.success
                                          : (probe == null
                                              ? p.muted
                                              : p.danger));
                                  final hostLabel =
                                      inferHostLabel(profile.wsUrl);
                                  final subtitle = isConnectedThis
                                      ? '已连接'
                                      : (isConnecting
                                          ? '连接中...'
                                          : (probe == null
                                              ? hostLabel
                                              : (probe.online
                                                  ? '在线 · $hostLabel'
                                                  : '离线 · $hostLabel')));

                                  return InkWell(
                                    borderRadius: BorderRadius.circular(11),
                                    onTap: () {
                                      if (isConnectedThis) {
                                        HapticFeedback.selectionClick();
                                        unawaited(sheetRef
                                            .read(windowControllerProvider
                                                .notifier)
                                            .refresh());
                                      } else {
                                        unawaited(_connectHost(profile));
                                      }
                                    },
                                    child: Container(
                                      constraints: const BoxConstraints(
                                        minWidth: 128,
                                        maxWidth: 200,
                                      ),
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 10, vertical: 7),
                                      decoration: BoxDecoration(
                                        color: isActive
                                            ? p.accent.withValues(alpha: 0.13)
                                            : p.panelAlt,
                                        borderRadius: BorderRadius.circular(11),
                                        border: Border.all(
                                          color: isActive ? p.accent : p.border,
                                          width: isActive ? 1.4 : 1.0,
                                        ),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          if (isConnecting)
                                            SizedBox(
                                              width: 10,
                                              height: 10,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 1.6,
                                                color: p.warning,
                                              ),
                                            )
                                          else
                                            Container(
                                              width: 8,
                                              height: 8,
                                              decoration: BoxDecoration(
                                                color: hostDotColor,
                                                shape: BoxShape.circle,
                                              ),
                                            ),
                                          const SizedBox(width: 7),
                                          Flexible(
                                            child: Column(
                                              mainAxisAlignment:
                                                  MainAxisAlignment.center,
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Text(
                                                  profile.name,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 12.5,
                                                    fontWeight: isActive
                                                        ? FontWeight.w700
                                                        : FontWeight.w600,
                                                    color: p.text,
                                                  ),
                                                ),
                                                const SizedBox(height: 1),
                                                Text(
                                                  subtitle,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 10.5,
                                                    color: p.muted,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          if (isConnectedThis) ...[
                                            const SizedBox(width: 6),
                                            Icon(Icons.check_circle_rounded,
                                                size: 15, color: p.accent),
                                          ],
                                        ],
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),
                      if (sheetConnSnap.isConnected &&
                          sortIdeApps(_ideApps).any((a) => a.installed)) ...[
                        _buildQuickAppStrip(
                          p,
                          sheetSetState: sheetSetState,
                          onDone: () {
                            if (ctx.mounted) Navigator.of(ctx).pop();
                          },
                        ),
                        const SizedBox(height: 10),
                      ],
                      Expanded(
                        child: WindowSelectorPanel(
                          onWindowPicked: () {
                            Navigator.of(ctx).pop();
                            final contentCtrl =
                                ref.read(windowContentProvider.notifier);
                            unawaited(
                                contentCtrl.fetchContent(resetSession: true));
                            unawaited(contentCtrl.fetchSnapshot());
                            if (_tabIndex == 1 && _screenSubMode == 1) {
                              unawaited(ref
                                  .read(remoteStreamProvider.notifier)
                                  .startStream(overrideMode: 'window'));
                            }
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          );
        },
      ),
    ).whenComplete(() => sheetOpen = false);
  }

  Future<void> _showEditHostDialog({HostProfile? existing}) async {
    final saved = await showHostEditOrPairDialog(
      context,
      ref,
      existing: existing,
    );
    if (saved != null) {
      await ref
          .read(settingsProvider.notifier)
          .upsertHostProfile(saved, select: true);
      if (saved.authMode == 'paired' && saved.token.isNotEmpty) {
        unawaited(ref.read(hostActionProvider).connectFromSettings());
      }
      unawaited(_probeAllHosts());
    }
  }

  Future<void> _showEditClientNameDialog() async {
    final settings = ref.read(settingsProvider);
    final ctrl = TextEditingController(text: settings.clientName);
    final nextName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('修改本机显示名称'),
        content: TextField(
          controller: ctrl,
          decoration: const InputDecoration(labelText: '设备名称'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (nextName != null && nextName.isNotEmpty) {
      await ref
          .read(settingsProvider.notifier)
          .update(settings.copyWith(clientName: nextName));
    }
  }

  // ---------------------------------------------------------------------------
  // Build Root Scaffold (Pastel Gradient / Dark Geek + Drawer + Floating Top)
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    ref.listen<String?>(
      windowContentProvider.select((s) => s.content?.agentStatus),
      (_, next) {
        if (next != 'working' && _localQueuedItems.isNotEmpty && mounted) {
          setState(() {
            _localQueuedItems.clear();
          });
        }
      },
    );
    ref.listen<WindowContentState>(
      windowContentProvider,
      (prev, next) {
        _onWindowContentUpdated(prev?.content, next.content);
      },
    );
    ref.listen<String>(
      settingsProvider.select((s) => s.overlayMode),
      (prev, next) {
        if ((!OverlayNotifier.isIslandSupported &&
                !OverlayNotifier.isOverlaySupported) ||
            prev == next) {
          return;
        }
        unawaited(_syncActiveOverlay(forceShow: next != 'off'));
      },
    );
    ref.listen<bool>(
      settingsProvider.select((s) => s.backgroundKeepAlive),
      (prev, next) {
        if (prev == next) return;
        if (OverlayNotifier.isOverlaySupported) {
          _syncKeepAlive();
        }
        if (OverlayNotifier.isIOS &&
            ref.read(settingsProvider).overlayMode == 'island') {
          unawaited(_syncActiveOverlay());
        }
      },
    );
    ref.listen<bool?>(
      socketSnapshotProvider.select((s) => s.valueOrNull?.isConnected),
      (prev, next) {
        if (prev == next) return;
        if (next == true) {
          final connectedAt = DateTime.now();
          unawaited(_loadHostApps());
          unawaited(_loadProjects());
          Future<void>.delayed(const Duration(milliseconds: 450), () {
            if (!mounted) return;
            final cs = ref.read(windowContentProvider);
            final contentCtrl = ref.read(windowContentProvider.notifier);
            if (!cs.isLoadingContent &&
                !contentCtrl.hasLiveSyncSince(connectedAt)) {
              unawaited(contentCtrl.fetchContent(resetSession: true));
            }
            Future<void>.delayed(const Duration(milliseconds: 650), () {
              if (mounted) {
                unawaited(_flushOfflineOutbox());
              }
            });
          });
        }
        if (OverlayNotifier.isOverlaySupported) {
          _syncKeepAlive();
        }
        if ((OverlayNotifier.isOverlaySupported || OverlayNotifier.isIOS) &&
            ref.read(settingsProvider).overlayMode != 'off') {
          unawaited(_syncActiveOverlay());
        }
      },
    );

    final p = VibeTheme.paletteOf(context);
    final connSnap =
        ref.watch(socketSnapshotProvider).valueOrNull ?? const SocketSnapshot();
    final connected = connSnap.isConnected;
    final winState = ref.watch(windowControllerProvider);
    final contentState = ref.watch(windowContentProvider);
    final streamState = ref.watch(remoteStreamProvider);
    final updateState = ref.watch(appUpdateProvider);
    final settings = ref.watch(settingsProvider);

    final selectedWin = winState.selectedWindow;
    final isConnectingPhase = connSnap.phase == ConnectionPhase.connecting ||
        connSnap.phase == ConnectionPhase.authenticating ||
        connSnap.phase == ConnectionPhase.reconnecting;
    final dotColor = switch (connSnap.phase) {
      ConnectionPhase.connected => p.success,
      ConnectionPhase.connecting ||
      ConnectionPhase.authenticating ||
      ConnectionPhase.reconnecting =>
        p.warning,
      ConnectionPhase.error => p.danger,
      ConnectionPhase.disconnected => p.muted,
    };

    final capsuleLabel = switch (connSnap.phase) {
      ConnectionPhase.connected => selectedWin != null
          ? '${settings.activeHost.name} · ${selectedWin.app}'
          : '${settings.activeHost.name} · 焦点窗口',
      ConnectionPhase.connecting ||
      ConnectionPhase.authenticating =>
        '连接 ${settings.activeHost.name}...',
      ConnectionPhase.reconnecting => '重连 ${settings.activeHost.name}...',
      ConnectionPhase.error || ConnectionPhase.disconnected => '连接服务',
    };

    final chatSessions =
        contentState.content?.sessions ?? const <AgentSessionItem>[];
    final chatActiveId = contentState.content?.activeSessionId;
    final chatActiveSession =
        chatSessions.where((s) => s.id == chatActiveId).firstOrNull ??
            (chatSessions.isNotEmpty ? chatSessions.first : null);
    final headerTabTitle = switch (_tabIndex) {
      1 => '远程控屏',
      2 => '远程终端',
      3 => '主机管理',
      4 => '我的与设置',
      _ => chatActiveSession?.title.isNotEmpty == true
          ? chatActiveSession!.title
          : '新对话',
    };

    return Scaffold(
      key: _scaffoldKey,
      backgroundColor: p.bg,
      drawer: MobileSessionDrawer(
        palette: p,
        contentState: contentState,
        connected: connected,
        winState: winState,
        projects: _projects,
        defaultProjectRoot: _defaultProjectRoot,
        selectedProjectFilterId: _selectedProjectFilterId,
        onSelectProjectFilter: (id) =>
            setState(() => _selectedProjectFilterId = id),
        onReloadProjects: _loadProjects,
        onStartNewSession: () => setState(() => _localQueuedItems.clear()),
        onOpenProjectIde: _openProjectIde,
        onConfirmDeleteProject: _confirmDeleteProject,
        onNavigateToChat: () => _switchToTab(0, skipContentFetch: true),
      ),
      body: Container(
        decoration: p.isDark
            ? BoxDecoration(color: p.bg)
            : const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    Color(0xFFF3F6FC),
                    Color(0xFFEEF1FF),
                    Color(0xFFF7F0FA),
                    Color(0xFFF4F6FB),
                  ],
                  stops: [0.0, 0.35, 0.72, 1.0],
                ),
              ),
        child: SafeArea(
          bottom: false,
          child: Column(
            children: [
              // 1. Minimalist Top Header: [=] | [Session Title ▾] | [● Host · RTT]
              if (!(_tabIndex == 1 && _screenImmersive))
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
                child: Row(
                  children: [
                    // Circular `=` drawer toggle with unread badge
                    Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Material(
                          color:
                              p.panel.withValues(alpha: p.isDark ? 1.0 : 0.92),
                          shape: const CircleBorder(),
                          elevation: p.isDark ? 0 : 1.5,
                          shadowColor: Colors.black.withValues(alpha: 0.08),
                          child: InkWell(
                            customBorder: const CircleBorder(),
                            onTap: () {
                              HapticFeedback.selectionClick();
                              _scaffoldKey.currentState?.openDrawer();
                              if (connected) {
                                unawaited(_loadProjects());
                              }
                            },
                            child: Container(
                              width: 38,
                              height: 38,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: p.border.withValues(alpha: 0.8),
                                ),
                              ),
                              child: Icon(
                                Icons.drag_handle_rounded,
                                size: 20,
                                color: p.text,
                              ),
                            ),
                          ),
                        ),
                        if (contentState.totalUnreadSessions > 0)
                          Positioned(
                            right: -2,
                            top: -2,
                            child: IgnorePointer(
                              child: Container(
                                constraints: const BoxConstraints(
                                  minWidth: 16,
                                  minHeight: 16,
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: p.danger,
                                  borderRadius: BorderRadius.circular(999),
                                  border: Border.all(
                                    color: p.bg,
                                    width: 1.4,
                                  ),
                                ),
                                child: Text(
                                  contentState.totalUnreadSessions > 99
                                      ? '99+'
                                      : '${contentState.totalUnreadSessions}',
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w800,
                                    color: Colors.white,
                                    height: 1.15,
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _tabIndex == 0
                          ? InkWell(
                              borderRadius: BorderRadius.circular(12),
                              onTap: () => openSessionPickerSheet(
                                context,
                                ref,
                                chatSessions,
                                chatActiveId,
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 6, vertical: 6),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Flexible(
                                      child: Text(
                                        headerTabTitle,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 15,
                                          fontWeight: FontWeight.w700,
                                          color: p.text,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 3),
                                    Icon(
                                      Icons.expand_more_rounded,
                                      size: 18,
                                      color: p.muted,
                                    ),
                                  ],
                                ),
                              ),
                            )
                          : Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 6),
                              child: Text(
                                headerTabTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 15.5,
                                  fontWeight: FontWeight.w700,
                                  color: p.text,
                                ),
                              ),
                            ),
                    ),
                    const SizedBox(width: 8),
                    // Top-right compact Host / Window pill
                    Material(
                      color: p.panel.withValues(alpha: p.isDark ? 1.0 : 0.92),
                      borderRadius: BorderRadius.circular(999),
                      elevation: p.isDark ? 0 : 1.5,
                      shadowColor: Colors.black.withValues(alpha: 0.08),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: () {
                          HapticFeedback.selectionClick();
                          _openWindowPickerSheet();
                        },
                        onLongPress: () => _switchToTab(3),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 7),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: p.border.withValues(alpha: 0.85),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (isConnectingPhase)
                                SizedBox(
                                  width: 8,
                                  height: 8,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 1.6,
                                    color: p.warning,
                                  ),
                                )
                              else
                                Container(
                                  width: 7.5,
                                  height: 7.5,
                                  decoration: BoxDecoration(
                                    color: dotColor,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                              const SizedBox(width: 5),
                              ConstrainedBox(
                                constraints:
                                    const BoxConstraints(maxWidth: 108),
                                child: Text(
                                  capsuleLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: p.text,
                                  ),
                                ),
                              ),
                              if (connected && connSnap.rttMs != null) ...[
                                const SizedBox(width: 4),
                                Text(
                                  '${connSnap.rttMs}ms',
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: p.muted,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),

              // Virtual mic active pulse bar or connection/stream error bar
              if (streamState.audioBridgeActive)
                Container(
                  margin: const EdgeInsets.fromLTRB(16, 2, 16, 4),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                  decoration: BoxDecoration(
                    color: p.danger.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: p.danger.withValues(alpha: 0.35)),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.graphic_eq_rounded, size: 15, color: p.danger),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          streamState.audioVoiceActive
                              ? '虚拟麦 · 说话中 (${streamState.audioChunksSent} 包)'
                              : (streamState.audioSkippedSilenceChunks > 0
                                  ? '虚拟麦 · 静音省流中 (已跳过 ${streamState.audioSkippedSilenceChunks} 包)'
                                  : '虚拟麦直传中 → ${streamState.audioBridgeDevice ?? '虚拟声卡'}'),
                          style: TextStyle(
                              fontSize: 11.5,
                              color: p.danger,
                              fontWeight: FontWeight.w600),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: () => unawaited(ref
                            .read(remoteStreamProvider.notifier)
                            .stopAudioBridge(forceSendStop: true)),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 3),
                          decoration: BoxDecoration(
                            color: p.danger.withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            '停止',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: p.danger,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              if (streamState.error != null || contentState.error != null)
                Container(
                  margin: const EdgeInsets.fromLTRB(16, 2, 16, 4),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                  decoration: BoxDecoration(
                    color: p.warning.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    streamState.error ?? contentState.error ?? '',
                    style: TextStyle(fontSize: 11.5, color: p.warning),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                )
              else if (!connected &&
                  connSnap.lastError != null &&
                  connSnap.lastError!.isNotEmpty)
                Container(
                  margin: const EdgeInsets.fromLTRB(16, 2, 16, 4),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                  decoration: BoxDecoration(
                    color: p.danger.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          connSnap.lastError!,
                          style: TextStyle(fontSize: 11.5, color: p.danger),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      InkWell(
                        onTap: () => unawaited(
                          ref.read(hostActionProvider).connectFromSettings(),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 4, vertical: 2),
                          child: Text(
                            '重试',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: p.accent,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

              if ((updateState.decision != null &&
                          updateState.decision!.isReinstall ||
                      updateState.hasShorebirdPatchAction) &&
                  !updateState.bannerDismissed)
                Container(
                  margin: const EdgeInsets.fromLTRB(16, 2, 16, 4),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  decoration: BoxDecoration(
                    color: p.accent.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: p.accent.withValues(alpha: 0.35)),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.system_update_rounded, size: 15, color: p.accent),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          updateState.shorebirdPatchStatus == 'restartRequired'
                              ? '代码热更新补丁${updateState.shorebirdNextPatchNumber != null ? ' #${updateState.shorebirdNextPatchNumber}' : ''} 已就绪（重启 App 即生效）'
                              : (updateState.shorebirdPatchStatus == 'outdated'
                                  ? '发现 Dart 代码热更新补丁（免重装升级）'
                                  : '发现新版 v${updateState.decision!.latestVersion}+${updateState.decision!.latestBuild}（需要重新安装）'),
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: p.text,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      TextButton(
                        onPressed: () => openAppUpdateSheet(
                          context,
                          ref,
                          p,
                          hostProbe: _hostProbes[settings.activeHost.id],
                        ),
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        child: const Text('更新', style: TextStyle(fontSize: 11.5)),
                      ),
                      InkWell(
                        onTap: () =>
                            ref.read(appUpdateProvider.notifier).dismissBanner(),
                        child: Icon(Icons.close_rounded, size: 15, color: p.muted),
                      ),
                    ],
                  ),
                ),

              // 2. Active Tab Body
              Expanded(
                child: IndexedStack(
                  index: _tabIndex,
                  children: [
                    RepaintBoundary(
                      child: _buildChatTab(
                        p: p,
                        contentState: contentState,
                        connected: connected,
                        connPhase: connSnap.phase,
                        activeHostName: settings.activeHost.name,
                        winState: winState,
                        streamState: streamState,
                      ),
                    ),
                    RepaintBoundary(
                      child: _buildScreenTab(
                        p: p,
                        connected: connected,
                        contentState: contentState,
                        streamState: streamState,
                        hostOs: connSnap.hostInfo?.os ?? '',
                      ),
                    ),
                    RepaintBoundary(
                      child: RemoteTerminalView(
                        wsUrl: settings.wsUrl,
                        token: settings.token,
                        tlsCertSha256: settings.activeHost.tlsCertSha256,
                        hostConnected: connected,
                        isActiveTab: _tabIndex == 2,
                        hostOs: connSnap.hostInfo?.os ?? '',
                        palette: p,
                        onOpenFiles: (cwd) =>
                            _openRemoteFilesPage(initialPath: cwd),
                        openDirRequest: _terminalOpenRequest,
                        onSendToAi: _insertTerminalSnippetIntoChat,
                      ),
                    ),
                    RepaintBoundary(
                      child: MobileHostTab(
                        palette: p,
                        connected: connected,
                        settings: settings,
                        winState: winState,
                        liveHostInfo: connSnap.hostInfo,
                        isVisible: _tabIndex == 3,
                        hostProbes: _hostProbes,
                        probingHosts: _probingHosts,
                        ideApps: _ideApps,
                        loadingApps: _loadingApps,
                        busyIdeId: _busyIdeId,
                        onProbeAllHosts: _probeAllHosts,
                        onLoadHostApps: _loadHostApps,
                        onEditHost: _showEditHostDialog,
                        onConnectHost: _connectHost,
                        onOpenRemoteFiles: _openRemoteFilesPage,
                        onOpenWindowPicker: _openWindowPickerSheet,
                        onOpenIdeAccount: _openIdeAccountSheet,
                        onLaunchIde: _launchIde,
                        onFocusIde: _focusIde,
                        onSwitchTab: _switchToTab,
                        onNotice: (msg, {bool isError = false}) =>
                            _showTopNotice(msg, isError: isError),
                      ),
                    ),
                    RepaintBoundary(
                      child: MobileMineTab(
                        palette: p,
                        connected: connected,
                        settings: settings,
                        connSnap: connSnap,
                        activeHostProbe: _hostProbes[settings.activeHost.id],
                        notifPermGranted: _notifPermGranted,
                        overlayPermGranted: _overlayPermGranted,
                        a11yIslandEnabled: _a11yIslandEnabled,
                        onPermissionsUpdated: ({
                          bool? notifPermGranted,
                          bool? overlayPermGranted,
                          bool? a11yIslandEnabled,
                        }) {
                          setState(() {
                            if (notifPermGranted != null) {
                              _notifPermGranted = notifPermGranted;
                            }
                            if (overlayPermGranted != null) {
                              _overlayPermGranted = overlayPermGranted;
                            }
                            if (a11yIslandEnabled != null) {
                              _a11yIslandEnabled = a11yIslandEnabled;
                            }
                          });
                        },
                        onEditClientName: _showEditClientNameDialog,
                        onSyncOverlay: _syncActiveOverlay,
                        onSyncKeepAlive: _syncKeepAlive,
                        onSwitchTab: _switchToTab,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      bottomNavigationBar:
          (_tabIndex == 1 && _screenImmersive) ? null : _buildBottomNavBar(p),
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 0: 对话 (LingGuang Home + NativeChatView + Floating Pill Composer)
  // ---------------------------------------------------------------------------

  Widget _buildChatTab({
    required VibePalette p,
    required WindowContentState contentState,
    required bool connected,
    required ConnectionPhase connPhase,
    required String activeHostName,
    required WindowListState winState,
    required RemoteStreamState streamState,
  }) {
    final content = contentState.content;
    final blocks = content?.dialogBlocks ?? const <DialogBlockItem>[];
    final sessions = content?.sessions ?? const <AgentSessionItem>[];
    final activeId = content?.activeSessionId;
    final activeSession =
        sessions.where((s) => s.id == activeId).firstOrNull ??
            (sessions.isNotEmpty ? sessions.first : null);
    final contentCtrl = ref.read(windowContentProvider.notifier);

    String activeModel = cleanModelDisplay(content?.activeModel ?? '');
    if (activeModel.isEmpty) {
      for (final b in blocks.reversed) {
        if (b.model.isNotEmpty) {
          activeModel = cleanModelDisplay(b.model);
          break;
        }
      }
    }

    final now = DateTime.now();
    final selectedWin = winState.selectedWindow;
    final accountApp = _ideApps.where((a) {
      if (!a.supportsAccounts || !a.installed) return false;
      if (selectedWin == null) return true;
      final hay = '${selectedWin.app} ${selectedWin.title}'.toLowerCase();
      return hay.contains(a.id);
    }).firstOrNull;
    final serverQueue = content?.queuedMessages ?? const <String>[];
    final effectiveQueue = buildEffectiveQueue(
      serverQueue: serverQueue,
      localItems: _localQueuedItems,
      agentStatus: content?.agentStatus,
      now: now,
    );

    return Column(
      children: [
        if (contentState.awaitingNewSession)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(
                color: p.accent.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: p.accent.withValues(alpha: 0.35)),
              ),
              child: Row(
                children: [
                  Icon(Icons.add_comment_rounded, size: 15, color: p.accent),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      '新会话已就绪 · 发送第一条消息即可创建',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: p.accent,
                      ),
                    ),
                  ),
                  InkWell(
                    onTap: () => contentCtrl.cancelAwaitingNewSession(),
                    child: Text(
                      '返回原会话',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: p.muted,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        // Row 2: Horizontal scrollable context chip strip (never overlaps on narrow screens)
        if ((blocks.isNotEmpty || connected) &&
            ((activeSession != null &&
                    activeSession.projectName.isNotEmpty) ||
                connected))
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Align(
              alignment: Alignment.centerLeft,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (activeSession != null &&
                        activeSession.projectName.isNotEmpty) ...[
                      InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: () => openSessionPickerSheet(
                            context, ref, sessions, activeId),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 5),
                          decoration: BoxDecoration(
                            color: p.panel
                                .withValues(alpha: p.isDark ? 0.9 : 0.78),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                                color: p.border.withValues(alpha: 0.75)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.folder_rounded,
                                  size: 12, color: p.accent),
                              const SizedBox(width: 4),
                              Text(
                                activeSession.projectName,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: p.text,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    if (connected) ...[
                      InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: () => openModelPickerSheet(
                          context,
                          ref,
                          activeModel,
                          content?.availableModels ?? const <String>[],
                          winState.selectedWindowId,
                        ),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 5),
                          decoration: BoxDecoration(
                            color: p.panel
                                .withValues(alpha: p.isDark ? 0.9 : 0.78),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                                color: p.accent.withValues(alpha: 0.35)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.tune_rounded,
                                  size: 12, color: p.accent),
                              const SizedBox(width: 4),
                              Text(
                                activeModel.isNotEmpty ? activeModel : '选择模型',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: p.accent,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                    if (connected && accountApp != null) ...[
                      const SizedBox(width: 8),
                      InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: () => unawaited(_openIdeAccountSheet(
                          ideId: accountApp.id,
                          ideName: accountApp.name,
                        )),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 5),
                          decoration: BoxDecoration(
                            color: p.panel
                                .withValues(alpha: p.isDark ? 0.9 : 0.78),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                                color: p.border.withValues(alpha: 0.75)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.manage_accounts_rounded,
                                  size: 12, color: p.accent),
                              const SizedBox(width: 4),
                              Text(
                                accountApp.activeAccountLabel.isNotEmpty
                                    ? accountApp.activeAccountLabel
                                    : (accountApp.currentUsername.isNotEmpty
                                        ? accountApp.currentUsername
                                        : '切号'),
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: p.text,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),

        // Main content: LingGuang Greeting Home (when empty) OR Full-Width Native Chat
        Expanded(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () {
              if (_inputFocus.hasFocus) {
                _inputFocus.unfocus();
                setState(() {});
              }
            },
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: blocks.isEmpty ? 14 : 4),
              child: blocks.isEmpty
                  ? _buildGreetingHome(
                      p,
                      connected,
                      connPhase,
                      activeHostName,
                      sessions,
                      contentCtrl,
                    )
                  : NativeChatView(
                      contentState: contentState,
                      connected: connected,
                      compactHeader: true,
                      onPullDraftToInput: _insertDraft,
                      scrollToLatestSignal: _chatScrollToLatest,
                    ),
            ),
          ),
        ),

        // Expandable `+` Action Drawer
        if (_showPlusMenu)
          KeyedSubtree(
            key: const ValueKey('vh_plus_drawer'),
            child: _buildPlusToolsDrawer(
                p, connected, winState, content, activeModel),
          ),

        // Fixed Collapsible Queued Messages Bar (above bottom composer)
        if (effectiveQueue.isNotEmpty) _buildQueuePanel(p, effectiveQueue),

        // Live Agent status strip when working (sole Stop button lives in composer)
        if (connected && content != null && content.agentStatus == 'working')
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: _inputCtrl,
            builder: (ctx, inputVal, _) {
              final hasDraftText = inputVal.text.trim().isNotEmpty;
              return Container(
                key: const ValueKey('vh_interrupt_bar'),
                margin: const EdgeInsets.fromLTRB(16, 2, 16, 4),
                padding:
                    const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                decoration: BoxDecoration(
                  color: p.accent.withValues(alpha: 0.09),
                  borderRadius: BorderRadius.circular(11),
                  border: Border.all(color: p.accent.withValues(alpha: 0.30)),
                ),
                child: Row(
                  children: [
                    SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.8,
                        color: p.accent,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        content.pendingApprovalText.isNotEmpty
                            ? content.pendingApprovalText
                            : (hasDraftText
                                ? 'Agent 运行中，可点击右侧打断并发送'
                                : 'Agent 正在思考与执行…'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: p.accent),
                      ),
                    ),
                    if (hasDraftText) ...[
                      const SizedBox(width: 8),
                      InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () => unawaited(
                          _interruptAndSteer(inputVal.text, clearComposer: true),
                        ),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 9, vertical: 4),
                          decoration: BoxDecoration(
                            color: p.warning.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: p.warning.withValues(alpha: 0.55),
                            ),
                          ),
                          child: Text(
                            '打断并发送',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: p.warning,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              );
            },
          ),

        // Offline Outbox queue banner (persistent while waiting for reconnect)
        Consumer(
          builder: (ctx, ref, _) {
            final outbox = ref.watch(offlineOutboxProvider);
            if (outbox.isEmpty) return const SizedBox.shrink();
            return OfflineOutboxBanner(
              items: outbox,
              connected: connected,
              palette: p,
              onRecall: (item) {
                final recalled = _inputCtrl.text.trim().isEmpty
                    ? item.text
                    : '${_inputCtrl.text.trimRight()}\n${item.text}';
                _insertDraft(recalled);
                unawaited(ref.read(offlineOutboxProvider.notifier).remove(item.id));
              },
              onRemove: (id) => unawaited(
                ref.read(offlineOutboxProvider.notifier).remove(id),
              ),
              onFlushNow: connected ? () => unawaited(_flushOfflineOutbox()) : null,
            );
          },
        ),

        // Pasted pending images / files awaiting Send
        if (_pendingAttachments.isNotEmpty)
          KeyedSubtree(
            key: const ValueKey('vh_pending_attachments'),
            child: _buildPendingAttachmentsBar(p),
          ),

        // LingGuang Floating Pill Composer
        _buildFloatingPillComposer(
          p,
          connected,
          streamState,
          isWorking: content?.agentStatus == 'working',
        ),
      ],
    );
  }

  Widget _buildGreetingHome(
    VibePalette p,
    bool connected,
    ConnectionPhase connPhase,
    String activeHostName,
    List<AgentSessionItem> sessions,
    WindowContentController contentCtrl,
  ) {
    final now = DateTime.now();
    final monthStr = '${now.month}';
    final dayStr = '/${now.day.toString().padLeft(2, '0')}';
    final isConnecting = connPhase == ConnectionPhase.connecting ||
        connPhase == ConnectionPhase.authenticating ||
        connPhase == ConnectionPhase.reconnecting;

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(6, 14, 6, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          RichText(
            text: TextSpan(
              children: [
                TextSpan(
                  text: monthStr,
                  style: TextStyle(
                    fontSize: 32,
                    fontWeight: FontWeight.w600,
                    color: p.text,
                    letterSpacing: -0.5,
                  ),
                ),
                TextSpan(
                  text: dayStr,
                  style: TextStyle(
                    fontSize: 21,
                    fontWeight: FontWeight.w400,
                    color: p.text.withValues(alpha: 0.72),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Text(
            '平凡开发里的大小事\n交给 VibeHelper 就好',
            style: TextStyle(
              fontSize: 25,
              fontWeight: FontWeight.w600,
              height: 1.38,
              color: p.text,
              letterSpacing: -0.2,
            ),
          ),
          const SizedBox(height: 24),
          if (connected && sessions.isNotEmpty) ...[
            for (int i = 0; i < math.min(3, sessions.length); i++) ...[
              _buildGreetingCard(
                p: p,
                icon: i == 0
                    ? Icons.auto_awesome_rounded
                    : (i == 1
                        ? Icons.code_rounded
                        : Icons.chat_bubble_outline_rounded),
                iconColor: i == 0 ? p.accent : const Color(0xFF0EA5E9),
                title: sessions[i].title,
                subtitle:
                    '${sessions[i].projectName.isNotEmpty ? '[${sessions[i].projectName}] · ' : ''}${sessions[i].agent.toUpperCase()} · ${sessions[i].turnCount} 条对话 · 点击恢复上下文',
                highlight: i == 0,
                onTap: () => contentCtrl.selectSession(
                  sessions[i].id,
                  title: sessions[i].title,
                ),
              ),
              const SizedBox(height: 12),
            ],
          ] else ...[
            _buildGreetingCard(
              p: p,
              icon: Icons.dns_rounded,
              iconColor: p.accent,
              title: connected
                  ? '已连接宿主机 · 拉取 IDE 对话'
                  : (isConnecting
                      ? '正在自动连接 $activeHostName...'
                      : '连接电脑或 Linux 宿主机'),
              subtitle: connected
                  ? '直接读取 Antigravity / ChatGPT / Claude / VS Code / Cursor 实时会话'
                  : (isConnecting
                      ? '正在探测可用宿主机并建立实时连接'
                      : '支持多 Host 健康监控与一键无感切换'),
              highlight: !connected,
              onTap: () {
                if (connected) {
                  unawaited(contentCtrl.fetchContent(resetSession: true));
                } else {
                  _switchToTab(3);
                }
              },
            ),
            const SizedBox(height: 12),
            _buildGreetingCard(
              p: p,
              icon: Icons.rocket_launch_rounded,
              iconColor: const Color(0xFF0EA5E9),
              title: '一键启动 AI IDE 与对话应用 (CDP)',
              subtitle: 'Antigravity / ChatGPT / Claude / VS Code / Cursor 启动与切换',
              onTap: () => _switchToTab(3),
            ),
            const SizedBox(height: 12),
            _buildGreetingCard(
              p: p,
              icon: Icons.screenshot_monitor_rounded,
              iconColor: const Color(0xFF10B981),
              title: '低延迟远程控屏与触控',
              subtitle: 'WS 极速流 / WebRTC 画面支持双指缩放与远程点击',
              highlight: connected,
              onTap: () => _switchToTab(1),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildGreetingCard({
    required VibePalette p,
    required IconData icon,
    required Color iconColor,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    bool highlight = false,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(24),
      onTap: () {
        HapticFeedback.selectionClick();
        onTap();
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
        decoration: BoxDecoration(
          gradient: highlight && !p.isDark
              ? const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    Color(0xFFFFFFFF),
                    Color(0xFFF3F4FF),
                    Color(0xFFFCF2F8),
                  ],
                )
              : null,
          color: highlight && !p.isDark
              ? null
              : p.panel.withValues(alpha: p.isDark ? 1.0 : 0.92),
          borderRadius: BorderRadius.circular(24),
          border: Border.all(
            color: highlight
                ? p.accent.withValues(alpha: 0.25)
                : p.border.withValues(alpha: 0.8),
          ),
          boxShadow: p.isDark
              ? null
              : [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.035),
                    blurRadius: 14,
                    offset: const Offset(0, 4),
                  ),
                ],
        ),
        child: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: iconColor.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Icon(icon, size: 22, color: iconColor),
            ),
            const SizedBox(width: 13),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: p.text,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: p.muted,
                      height: 1.35,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: p.panelAlt,
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.north_east_rounded,
                size: 18,
                color: p.text,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPlusToolsDrawer(
    VibePalette p,
    bool connected,
    WindowListState winState,
    WindowContentMessage? content,
    String activeModel,
  ) {
    final actions = ref.read(hostActionProvider);
    final contentCtrl = ref.read(windowContentProvider.notifier);
    final autoRefresh = ref.watch(
      windowContentProvider.select((s) => s.autoRefresh),
    );
    final targetWindowId = winState.selectedWindowId;

    Widget primaryTile({
      required IconData icon,
      required String label,
      Color? tintColor,
      bool semanticTint = false,
      VoidCallback? onTap,
    }) {
      final enabled = onTap != null;
      final base = tintColor ?? p.text;
      final fg = enabled ? base : p.muted;
      final bg = semanticTint
          ? base.withValues(alpha: enabled ? 0.10 : 0.04)
          : p.panelAlt;
      final border = semanticTint
          ? base.withValues(alpha: enabled ? 0.28 : 0.12)
          : p.border;
      return Expanded(
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 9),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: border),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 15, color: fg),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: fg,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    Widget slashChip(String label, VoidCallback? onTap) {
      final enabled = onTap != null;
      return InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: p.panelAlt,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: p.border),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: enabled ? p.text : p.muted,
            ),
          ),
        ),
      );
    }

    Widget keyCap({
      required String label,
      Color? color,
      VoidCallback? onTap,
    }) {
      final enabled = onTap != null;
      final fg = enabled ? (color ?? p.text) : p.muted;
      return Expanded(
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
            decoration: BoxDecoration(
              color: p.panelAlt,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: p.border),
            ),
            child: Center(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: fg,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      margin: const EdgeInsets.fromLTRB(14, 0, 14, 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: p.panel,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: p.border),
        boxShadow: p.isDark
            ? null
            : [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.06),
                  blurRadius: 16,
                  offset: const Offset(0, 4),
                ),
              ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              primaryTile(
                icon: Icons.attach_file_rounded,
                label: _uploadingFile ? '上传中...' : '传图/文件',
                tintColor: p.accent,
                onTap: connected && !_uploadingFile ? _pickAndUploadFile : null,
              ),
              const SizedBox(width: 7),
              primaryTile(
                icon: Icons.tune_rounded,
                label: '切换模型',
                tintColor: p.accent,
                onTap: connected
                    ? () {
                        setState(() => _showPlusMenu = false);
                        openModelPickerSheet(
                          context,
                          ref,
                          activeModel,
                          content?.availableModels ?? const <String>[],
                          targetWindowId,
                        );
                      }
                    : null,
              ),
              const SizedBox(width: 7),
              primaryTile(
                icon: Icons.data_usage_rounded,
                label: '额度与用量',
                tintColor: p.accent,
                onTap: connected
                    ? () {
                        setState(() => _showPlusMenu = false);
                        showUsageQuotaSheet(context, ref);
                      }
                    : null,
              ),
            ],
          ),
          const SizedBox(height: 7),
          Row(
            children: [
              primaryTile(
                icon: Icons.check_rounded,
                label: '允许',
                tintColor: p.success,
                semanticTint: true,
                onTap: connected
                    ? () {
                        setState(() => _showPlusMenu = false);
                        actions.sendControlKey(
                          key: 'vh:accept',
                          targetWindowId: targetWindowId,
                        );
                      }
                    : null,
              ),
              const SizedBox(width: 7),
              primaryTile(
                icon: Icons.close_rounded,
                label: '拒绝',
                tintColor: p.danger,
                semanticTint: true,
                onTap: connected
                    ? () {
                        setState(() => _showPlusMenu = false);
                        actions.sendControlKey(
                          key: 'vh:reject',
                          targetWindowId: targetWindowId,
                        );
                      }
                    : null,
              ),
              const SizedBox(width: 7),
              primaryTile(
                icon: Icons.play_arrow_rounded,
                label: '继续',
                tintColor: p.accent,
                semanticTint: true,
                onTap: connected ? () => _sendText(overrideText: '继续') : null,
              ),
            ],
          ),
          const SizedBox(height: 7),
          Row(
            children: [
              primaryTile(
                icon: autoRefresh
                    ? Icons.sync_rounded
                    : Icons.sync_disabled_rounded,
                label: autoRefresh ? '自动同步:开' : '自动同步:关',
                tintColor: autoRefresh ? p.success : p.muted,
                semanticTint: autoRefresh,
                onTap: connected
                    ? () => contentCtrl.setAutoRefresh(!autoRefresh)
                    : null,
              ),
              const SizedBox(width: 7),
              primaryTile(
                icon: Icons.refresh_rounded,
                label: '刷新对话',
                tintColor: p.accent,
                onTap: connected
                    ? () {
                        setState(() => _showPlusMenu = false);
                        unawaited(contentCtrl.fetchContent());
                      }
                    : null,
              ),
              const SizedBox(width: 7),
              primaryTile(
                icon: Icons.language_rounded,
                label: '端口预览',
                tintColor: p.accent,
                onTap: connected
                    ? () {
                        setState(() => _showPlusMenu = false);
                        final settings = ref.read(settingsProvider);
                        final base = httpBaseFromWsUrl(settings.wsUrl);
                        if (base == null) {
                          _showTopNotice('当前主机地址无效', isError: true);
                          return;
                        }
                        unawaited(
                          showDevPortsSheet(
                            context: context,
                            hostHttpBase: base,
                            hostToken: settings.token,
                            tlsCertSha256: settings.activeHost.tlsCertSha256,
                            palette: p,
                          ),
                        );
                      }
                    : null,
              ),
            ],
          ),
          const SizedBox(height: 9),
          Divider(height: 1, color: p.border),
          const SizedBox(height: 9),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              slashChip(
                '/plan',
                connected ? () => _insertDraft('/plan ') : null,
              ),
              slashChip(
                '/boost',
                connected ? () => _insertDraft('/boost ') : null,
              ),
              slashChip(
                '/compact',
                connected ? () => _sendText(overrideText: '/compact') : null,
              ),
              slashChip(
                '/goal',
                connected ? () => _insertDraft('/goal ') : null,
              ),
              slashChip(
                '/grill-me',
                connected ? () => _insertDraft('/grill-me ') : null,
              ),
              for (final tpl in ref.watch(promptTemplatesProvider))
                slashChip(
                  tpl.title,
                  () => tpl.autoSend
                      ? unawaited(_sendText(overrideText: tpl.content))
                      : _insertDraft(tpl.content),
                ),
              slashChip(
                '+ 管理指令',
                () {
                  setState(() => _showPlusMenu = false);
                  unawaited(
                    showPromptTemplatesSheet(
                      context,
                      ref,
                      palette: p,
                      onTrigger: (tpl) => tpl.autoSend
                          ? unawaited(_sendText(overrideText: tpl.content))
                          : _insertDraft(tpl.content),
                    ),
                  );
                },
              ),
            ],
          ),
          const SizedBox(height: 7),
          Row(
            children: [
              keyCap(
                label: 'Esc',
                color: p.warning,
                onTap: connected
                    ? () {
                        setState(() => _showPlusMenu = false);
                        actions.sendControlKey(
                          key: 'Escape',
                          targetWindowId: targetWindowId,
                        );
                      }
                    : null,
              ),
              const SizedBox(width: 7),
              keyCap(
                label: 'Ctrl+Z',
                onTap: connected
                    ? () {
                        setState(() => _showPlusMenu = false);
                        actions.sendControlKey(
                          key: 'z',
                          modifiers: const ['ctrl'],
                          targetWindowId: targetWindowId,
                        );
                      }
                    : null,
              ),
              const SizedBox(width: 7),
              keyCap(
                label: 'Ctrl+C',
                onTap: connected
                    ? () {
                        setState(() => _showPlusMenu = false);
                        actions.sendControlKey(
                          key: 'c',
                          modifiers: const ['ctrl'],
                          targetWindowId: targetWindowId,
                        );
                      }
                    : null,
              ),
              const SizedBox(width: 7),
              keyCap(
                label: 'Enter',
                onTap: connected
                    ? () {
                        setState(() => _showPlusMenu = false);
                        actions.sendControlKey(
                          key: 'Enter',
                          targetWindowId: targetWindowId,
                        );
                      }
                    : null,
              ),
            ],
          ),
        ],
      ),
    );
  }

  void _showLocalImagePreview(_PendingAttachment att) {
    showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.88),
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(12),
        child: Stack(
          children: [
            Positioned.fill(
              child: InteractiveViewer(
                minScale: 0.6,
                maxScale: 4.0,
                child: Center(
                  child: Image.file(
                    File(att.localPath),
                    fit: BoxFit.contain,
                  ),
                ),
              ),
            ),
            Positioned(
              top: 8,
              right: 8,
              child: Material(
                color: Colors.black.withValues(alpha: 0.6),
                shape: const CircleBorder(),
                child: IconButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  icon: const Icon(Icons.close_rounded, color: Colors.white),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPendingAttachmentsBar(VibePalette p) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 6),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: p.panel.withValues(alpha: p.isDark ? 0.94 : 0.96),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: p.border),
        ),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (int i = 0; i < _pendingAttachments.length; i++) ...[
                if (i > 0) const SizedBox(width: 8),
                if (_pendingAttachments[i].kind == 'image')
                  Stack(
                    clipBehavior: Clip.none,
                    children: [
                      GestureDetector(
                        onTap: () =>
                            _showLocalImagePreview(_pendingAttachments[i]),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(10),
                          child: Container(
                            width: 56,
                            height: 56,
                            decoration: BoxDecoration(
                              color: p.panelAlt,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: p.border),
                            ),
                            child: Image.file(
                              File(_pendingAttachments[i].localPath),
                              width: 56,
                              height: 56,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => Icon(
                                Icons.broken_image_outlined,
                                size: 22,
                                color: p.muted,
                              ),
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        top: -5,
                        right: -5,
                        child: GestureDetector(
                          onTap: () => _removePendingAttachment(i),
                          child: Container(
                            width: 18,
                            height: 18,
                            decoration: BoxDecoration(
                              color: p.isDark
                                  ? const Color(0xFF1F2430)
                                  : Colors.black.withValues(alpha: 0.72),
                              shape: BoxShape.circle,
                              border: Border.all(color: p.panel, width: 1.5),
                            ),
                            child: const Icon(
                              Icons.close_rounded,
                              size: 11,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ],
                  )
                else
                  Container(
                    height: 40,
                    padding: const EdgeInsets.fromLTRB(9, 0, 6, 0),
                    decoration: BoxDecoration(
                      color: p.panelAlt,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: p.border),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.insert_drive_file_outlined,
                            size: 15, color: p.accent),
                        const SizedBox(width: 5),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 140),
                          child: Text(
                            _pendingAttachments[i].filename,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                              color: p.text,
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        InkWell(
                          borderRadius: BorderRadius.circular(999),
                          onTap: () => _removePendingAttachment(i),
                          child: Padding(
                            padding: const EdgeInsets.all(2),
                            child:
                                Icon(Icons.close_rounded, size: 14, color: p.muted),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFloatingPillComposer(
    VibePalette p,
    bool connected,
    RemoteStreamState streamState, {
    bool isWorking = false,
  }) {
    final micOn = streamState.audioBridgeActive;

    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: _inputCtrl,
      builder: (ctx, inputVal, _) {
        final hasText = inputVal.text.trim().isNotEmpty;
        final canSend = hasText || _pendingAttachments.isNotEmpty;
        final canSubmit = connected ? canSend : hasText;
        final showStop = connected && !canSend && isWorking;

        return Padding(
          key: const ValueKey('vh_floating_composer'),
          padding: const EdgeInsets.fromLTRB(14, 4, 14, 10),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
            decoration: BoxDecoration(
              color: p.panel,
              borderRadius: BorderRadius.circular(30),
              border: Border.all(
                color: _holdingMic || micOn
                    ? p.danger.withValues(alpha: 0.6)
                    : p.border,
              ),
              boxShadow: p.isDark
                  ? null
                  : [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.06),
                        blurRadius: 18,
                        offset: const Offset(0, 4),
                      ),
                    ],
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                // Left `+` tools toggle
                IconButton(
                  onPressed: () {
                    HapticFeedback.selectionClick();
                    setState(() => _showPlusMenu = !_showPlusMenu);
                  },
                  icon: AnimatedRotation(
                    turns: _showPlusMenu ? 0.125 : 0,
                    duration: const Duration(milliseconds: 180),
                    child: Icon(Icons.add_rounded, size: 25, color: p.text),
                  ),
                  tooltip: '快捷指令与附件',
                ),

                // Input TextField ("问一问或按住说话")
                Expanded(
                  child: TextField(
                    controller: _inputCtrl,
                    focusNode: _inputFocus,
                    enabled: true,
                    minLines: 1,
                    maxLines: 4,
                    textInputAction: TextInputAction.send,
                    onChanged: _onInputChanged,
                    onSubmitted: (_) => _sendText(),
                    style: TextStyle(fontSize: 15, color: p.text),
                    decoration: InputDecoration(
                      hintText: _holdingMic
                          ? '正在长按说话，松开结束...'
                          : (connected ? '问一问或按住说话' : '离线可先输入，点右侧加入待发队列'),
                      hintStyle: TextStyle(fontSize: 15, color: p.muted),
                      filled: false,
                      fillColor: Colors.transparent,
                      hoverColor: Colors.transparent,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: 4, vertical: 9),
                    ),
                  ),
                ),

                // Keyboard dismiss button (shown on iOS / mobile when soft keyboard or focus is active)
                if (_inputFocus.hasFocus ||
                    MediaQuery.of(context).viewInsets.bottom > 0)
                  IconButton(
                    onPressed: () {
                      HapticFeedback.selectionClick();
                      FocusManager.instance.primaryFocus?.unfocus();
                      setState(() {});
                    },
                    icon: Icon(
                      Icons.keyboard_hide_rounded,
                      size: 20,
                      color: p.muted,
                    ),
                    tooltip: '收起键盘',
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 32, minHeight: 32),
                  ),

                // Mic Button: Tap toggles continuous virtual mic, Long Press holds-to-talk
                GestureDetector(
                  onTap: connected
                      ? () {
                          HapticFeedback.lightImpact();
                          unawaited(
                            ref
                                .read(remoteStreamProvider.notifier)
                                .toggleAudioBridge(),
                          );
                        }
                      : null,
                  onLongPressStart: connected ? (_) => _onMicHoldStart() : null,
                  onLongPressEnd: connected ? (_) => _onMicHoldEnd() : null,
                  onLongPressCancel: _onMicHoldEnd,
                  child: Container(
                    width: 38,
                    height: 38,
                    margin: const EdgeInsets.symmetric(horizontal: 3),
                    decoration: BoxDecoration(
                      color: micOn || _holdingMic
                          ? p.danger.withValues(alpha: 0.16)
                          : Colors.transparent,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      micOn ? Icons.graphic_eq_rounded : Icons.mic_none_rounded,
                      size: 22,
                      color: micOn || _holdingMic
                          ? p.danger
                          : (connected ? p.text : p.muted),
                    ),
                  ),
                ),

                // Right Circular Action: Send (online) | Offline Queue (offline+text) | Stop | Screen
                InkWell(
                  borderRadius: BorderRadius.circular(999),
                  onTap: canSubmit
                      ? () => _sendText()
                      : showStop
                          ? () => _interruptCurrentAgent(
                              pullLastPromptForEdit: true)
                          : () {
                              HapticFeedback.lightImpact();
                              _switchToTab(1);
                            },
                  child: Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: canSubmit
                          ? (connected ? p.accent : p.warning)
                          : (showStop ? p.danger : p.panelAlt),
                      shape: BoxShape.circle,
                      border: (canSubmit || showStop)
                          ? null
                          : Border.all(color: p.border),
                    ),
                    child: Icon(
                      canSubmit
                          ? (connected
                              ? Icons.arrow_upward_rounded
                              : Icons.schedule_send_rounded)
                          : (showStop
                              ? Icons.stop_rounded
                              : Icons.visibility_outlined),
                      size: 20,
                      color: (canSubmit || showStop) ? Colors.white : p.text,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildQueuePanel(VibePalette p, List<String> queue) {
    return Padding(
      key: const ValueKey('vh_queue_panel'),
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 6),
      child: Container(
        decoration: BoxDecoration(
          color: p.panel.withValues(alpha: p.isDark ? 0.94 : 0.96),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: p.accent.withValues(alpha: 0.35)),
          boxShadow: p.isDark
              ? null
              : [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.04),
                    blurRadius: 10,
                    offset: const Offset(0, 2),
                  ),
                ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            InkWell(
              borderRadius: BorderRadius.circular(14),
              onTap: () => setState(() => _queueExpanded = !_queueExpanded),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                child: Row(
                  children: [
                    Icon(Icons.playlist_play_rounded,
                        size: 16, color: p.accent),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '排队中 (${queue.length} 条待执行)',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: p.accent,
                        ),
                      ),
                    ),
                    InkWell(
                      borderRadius: BorderRadius.circular(7),
                      onTap: () => _interruptCurrentAgent(),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 3),
                        margin: const EdgeInsets.only(right: 6),
                        decoration: BoxDecoration(
                          color: p.warning.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(7),
                          border: Border.all(
                              color: p.warning.withValues(alpha: 0.5)),
                        ),
                        child: Text(
                          '打断',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: p.warning,
                          ),
                        ),
                      ),
                    ),
                    Icon(
                      _queueExpanded
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                      size: 18,
                      color: p.muted,
                    ),
                  ],
                ),
              ),
            ),
            if (_queueExpanded) ...[
              Divider(height: 1, color: p.border.withValues(alpha: 0.7)),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 110),
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
                  itemCount: queue.length,
                  itemBuilder: (_, idx) => Padding(
                    padding: EdgeInsets.only(top: idx > 0 ? 4 : 0),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Container(
                          width: 18,
                          height: 18,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: p.panelAlt,
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Text(
                            '${idx + 1}',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: p.accent,
                            ),
                          ),
                        ),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            queue[idx],
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: p.text,
                              height: 1.3,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        InkWell(
                          borderRadius: BorderRadius.circular(7),
                          onTap: () => unawaited(
                            _interruptAndSteer(
                              queue[idx],
                              removeFromLocalQueue: true,
                            ),
                          ),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 7, vertical: 3),
                            decoration: BoxDecoration(
                              color: p.accent.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(7),
                              border: Border.all(
                                  color: p.accent.withValues(alpha: 0.45)),
                            ),
                            child: Text(
                              '打断发送',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: p.accent,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        InkWell(
                          borderRadius: BorderRadius.circular(7),
                          onTap: () {
                            final qText = queue[idx];
                            HapticFeedback.lightImpact();
                            setState(() {
                              _localQueuedItems.removeWhere((item) =>
                                  isOptimisticQueueMatched(item.text, [qText]));
                            });
                            ref.read(hostActionProvider).sendControlKey(
                                  key: 'vh:delete_queued:$qText',
                                  targetWindowId: ref
                                      .read(windowControllerProvider)
                                      .selectedWindowId,
                                );
                            Future<void>.delayed(
                                const Duration(milliseconds: 500), () {
                              if (!mounted) return;
                              unawaited(ref
                                  .read(windowContentProvider.notifier)
                                  .fetchContent());
                            });
                          },
                          child: Padding(
                            padding: const EdgeInsets.all(3),
                            child: Icon(
                              Icons.close_rounded,
                              size: 16,
                              color: p.muted,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 1: 控屏 (Live Stream / Snapshot + ZoomableViewport + Remote IME Dock)
  // ---------------------------------------------------------------------------

  void _openRemoteKeyboard() {
    _resettingScreenIme = true;
    _screenInputCtrl.value = RemoteDirectImeHelper.sentinelValue();
    _resettingScreenIme = false;
    if (!_screenKeyboardOpen) {
      setState(() => _screenKeyboardOpen = true);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _screenKeyboardOpen) {
        _screenInputFocus.requestFocus();
        unawaited(SystemChannels.textInput.invokeMethod('TextInput.show'));
      }
    });
  }

  Future<void> _fetchMonitors() async {
    final settings = ref.read(settingsProvider);
    final base = httpBaseFromWsUrl(settings.wsUrl);
    if (base == null) return;
    final client = createPinnedHttpClient(
      pinnedCertSha256: settings.activeHost.tlsCertSha256,
      connectionTimeout: const Duration(seconds: 4),
    );
    try {
      final req = await client.getUrl(Uri.parse('$base/api/monitors'));
      applyAuthHeaders(req, settings.token);
      final resp = await req.close().timeout(const Duration(seconds: 4));
      final body = await resp.transform(utf8.decoder).join();
      if (resp.statusCode != 200) return;
      final data = jsonDecode(body);
      if (data is Map<String, dynamic>) {
        final monitors = data['monitors'];
        if (monitors is List && mounted) {
          ref
              .read(remoteStreamProvider.notifier)
              .setMonitorCount(monitors.length);
        }
      }
    } catch (_) {
      // Non-fatal; multi-monitor switcher simply stays hidden if endpoint unavailable.
    } finally {
      client.close(force: true);
    }
  }

  /// Flush persisted offline messages in order once WebSocket reconnects.
  Future<void> _flushOfflineOutbox() async {
    if (_flushingOutbox) return;
    final items = List<OfflineOutboxItem>.from(ref.read(offlineOutboxProvider));
    if (items.isEmpty) return;
    _flushingOutbox = true;
    int sentCount = 0;
    try {
      for (final item in items) {
        if (!mounted) break;
        final isConn =
            ref.read(socketSnapshotProvider).valueOrNull?.isConnected ?? false;
        if (!isConn) break;
        final res = await ref.read(hostActionProvider).injectText(
              text: item.text,
              targetWindowId: item.targetWindowId,
              targetWindowTitle: item.targetWindowTitle ?? '当前焦点窗口',
              sessionId: item.sessionId,
              sessionTitle: item.sessionTitle,
              source: 'offline_outbox',
              autoEnter: true,
            );
        if (!mounted) break;
        if (res != null && res.ok) {
          await ref.read(offlineOutboxProvider.notifier).remove(item.id);
          sentCount++;
        } else {
          final err = ref.read(hostActionProvider).lastInjectError ?? '发送失败';
          await ref.read(offlineOutboxProvider.notifier).markError(item.id, err);
          break;
        }
      }
      if (mounted && sentCount > 0) {
        _showTopNotice('已自动发送 $sentCount 条离线待发消息');
        unawaited(ref.read(windowContentProvider.notifier).fetchContent());
      }
    } finally {
      _flushingOutbox = false;
    }
  }

  /// Insert a terminal log/selection snippet into the chat composer and switch to Chat.
  void _insertTerminalSnippetIntoChat(String snippet) {
    if (snippet.trim().isEmpty) return;
    final cur = _inputCtrl.text.trimRight();
    final next = cur.isEmpty ? '$snippet\n' : '$cur\n\n$snippet\n';
    _inputCtrl.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    _switchToTab(0);
    _showTopNotice('已截取终端内容到对话输入框');
  }

  /// Capture current host window/screen in HD, open annotation canvas, and attach to Chat.
  Future<void> _captureAndAnnotateForAi() async {
    final settings = ref.read(settingsProvider);
    final base = httpBaseFromWsUrl(settings.wsUrl);
    final streamState = ref.read(remoteStreamProvider);
    final contentState = ref.read(windowContentProvider);
    final winState = ref.read(windowControllerProvider);
    final p = VibeTheme.paletteOf(context);

    Uint8List? rawBytes;
    if (base != null && base.isNotEmpty) {
      rawBytes = await fetchHostScreenCapture(
        hostHttpBase: base,
        hostToken: settings.token,
        tlsCertSha256: settings.activeHost.tlsCertSha256,
        mode: streamState.mode == 'screen' ? 'screen' : 'window',
        targetWindowId: winState.selectedWindowId,
        monitorIndex: streamState.monitorIndex,
      );
    }
    rawBytes ??= streamState.liveFrameBytes ?? contentState.snapshotBytes;
    if (!mounted) return;
    if (rawBytes == null || rawBytes.isEmpty) {
      _showTopNotice('暂无可标注的画面，请先开启实时画面或刷新快照', isError: true);
      return;
    }

    final result = await Navigator.of(context).push<ScreenAnnotateResult>(
      MaterialPageRoute<ScreenAnnotateResult>(
        builder: (_) => ScreenAnnotatePage(
          imageBytes: rawBytes!,
          palette: p,
        ),
      ),
    );
    if (!mounted || result == null) return;

    try {
      final tmpDir = await getTemporaryDirectory();
      final ts = DateTime.now().millisecondsSinceEpoch;
      final outPath = '${tmpDir.path}/vh_annot_$ts.png';
      await File(outPath).writeAsBytes(result.pngBytes, flush: true);

      final filename = 'screen_annot_$ts.png';
      final up = await ref.read(hostActionProvider).uploadFileToDialog(
            filePath: outPath,
            filename: filename,
            targetWindowId: winState.selectedWindowId,
            autoPaste: true,
            autoEnter: false,
          );
      if (!mounted) return;
      if (up.ok) {
        setState(() {
          _pendingAttachments.add(
            _PendingAttachment(
              localPath: outPath,
              filename: up.filename.isNotEmpty ? up.filename : filename,
              kind: 'image',
            ),
          );
        });
      } else {
        _showTopNotice(up.message ?? '上传标注图片失败', isError: true);
        return;
      }

      final note = result.promptNote.trim();
      if (note.isNotEmpty) {
        final cur = _inputCtrl.text.trimRight();
        final next = cur.isEmpty ? note : '$cur\n$note';
        _inputCtrl.value = TextEditingValue(
          text: next,
          selection: TextSelection.collapsed(offset: next.length),
        );
      }
      _switchToTab(0);
      _showTopNotice('标注截图已附带到当前会话');
    } catch (e) {
      if (mounted) {
        _showTopNotice('保存或上传标注截图失败: $e', isError: true);
      }
    }
  }

  /// Open a new remote terminal tab in [dir] and switch to the terminal tab.
  void _openTerminalAt(String dir) {
    if (dir.trim().isEmpty) return;
    _terminalOpenRequest.value =
        TerminalOpenRequest(dir: dir, seq: ++_terminalOpenSeq);
    _switchToTab(2);
  }

  /// Insert a remote file path into the chat composer (quoted when needed).
  void _insertPathIntoChat(String path) {
    if (path.trim().isEmpty) return;
    final quoted = RegExp(r'\s').hasMatch(path) ? '"$path"' : path;
    final value = _inputCtrl.value;
    final text = value.text;
    final sel = value.selection.isValid
        ? value.selection
        : TextSelection.collapsed(offset: text.length);
    final start = sel.start.clamp(0, text.length);
    final end = sel.end.clamp(start, text.length);
    final needsLeadingSpace =
        start > 0 && !RegExp(r'\s').hasMatch(text[start - 1]);
    final insert = '${needsLeadingSpace ? ' ' : ''}$quoted ';
    _inputCtrl.value = TextEditingValue(
      text: text.replaceRange(start, end, insert),
      selection: TextSelection.collapsed(offset: start + insert.length),
    );
    _switchToTab(0);
    final name = path.split(RegExp(r'[\\/]')).where((e) => e.isNotEmpty).lastOrNull ?? path;
    _showTopNotice('已引用到输入框：$name');
  }

  void _openRemoteFilesPage({String? initialPath}) {
    final settings = ref.read(settingsProvider);
    final base = httpBaseFromWsUrl(settings.wsUrl);
    if (base == null) return;
    final p = VibeTheme.paletteOf(context);
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RemoteFilesPage(
          hostHttpBase: base,
          hostToken: settings.token,
          tlsCertSha256: settings.activeHost.tlsCertSha256,
          palette: p,
          initialPath: initialPath,
          onInsertPath: _insertPathIntoChat,
          onOpenTerminalHere: _openTerminalAt,
        ),
      ),
    );
  }

  void _openSystemAudioVolumeSheet() {
    final p = VibeTheme.paletteOf(context);
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: p.panel,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetCtx) => Consumer(
        builder: (ctx, ref, _) {
          final st = ref.watch(remoteStreamProvider);
          final ctrl = ref.read(remoteStreamProvider.notifier);
          final muted = st.systemAudioMuted;
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('电脑声音回传',
                      style: TextStyle(
                          color: p.text,
                          fontSize: 15,
                          fontWeight: FontWeight.w700)),
                  const SizedBox(height: 4),
                  Text(
                    st.systemAudioActive
                        ? '正在通过 WebRTC 播放电脑系统声音'
                        : '等待电脑系统音频流连接…',
                    style: TextStyle(color: p.muted, fontSize: 12),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      IconButton(
                        icon: Icon(
                          muted
                              ? Icons.volume_off_rounded
                              : Icons.volume_up_rounded,
                          color: muted ? p.danger : p.accent,
                        ),
                        tooltip: muted ? '取消静音' : '静音',
                        onPressed: () =>
                            unawaited(ctrl.toggleSystemAudioMute()),
                      ),
                      Expanded(
                        child: Slider(
                          value: muted ? 0.0 : st.systemAudioVolume,
                          onChanged: (v) =>
                              unawaited(ctrl.setSystemAudioVolume(v)),
                        ),
                      ),
                      SizedBox(
                        width: 44,
                        child: Text(
                          muted
                              ? '静音'
                              : '${(st.systemAudioVolume * 100).round()}%',
                          textAlign: TextAlign.right,
                          style: TextStyle(color: p.text, fontSize: 12.5),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton.icon(
                      icon: Icon(Icons.power_settings_new_rounded,
                          color: p.danger, size: 18),
                      label: Text('关闭声音回传',
                          style: TextStyle(color: p.danger)),
                      onPressed: () {
                        Navigator.of(sheetCtx).pop();
                        unawaited(ctrl.toggleSystemAudio());
                      },
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _openTrackpadSettingsSheet() {
    final p = VibeTheme.paletteOf(context);
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: p.panel,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetCtx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          void update(double s, double a) {
            setSheet(() {});
            setState(() {
              _trackpadSensitivity = s;
              _trackpadAcceleration = a;
            });
            unawaited(TrackpadPrefs.save(s, a));
          }

          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('触控板设置',
                      style: TextStyle(
                          color: p.text,
                          fontSize: 15,
                          fontWeight: FontWeight.w700)),
                  const SizedBox(height: 4),
                  Text(
                    '单指移动 · 轻点左键 · 双击 · 长按/双指轻点右键 · 双指滚动 · 轻点后滑动=拖拽',
                    style: TextStyle(color: p.muted, fontSize: 11.5),
                  ),
                  const SizedBox(height: 12),
                  Text('灵敏度 ${_trackpadSensitivity.toStringAsFixed(1)}',
                      style: TextStyle(color: p.text, fontSize: 13)),
                  Slider(
                    min: TrackpadPrefs.minSensitivity,
                    max: TrackpadPrefs.maxSensitivity,
                    divisions: 26,
                    value: _trackpadSensitivity,
                    onChanged: (v) => update(v, _trackpadAcceleration),
                  ),
                  Text(
                    '指针加速度 ${_trackpadAcceleration.toStringAsFixed(1)}（0 = 关闭）',
                    style: TextStyle(color: p.text, fontSize: 13),
                  ),
                  Slider(
                    min: 0.0,
                    max: TrackpadPrefs.maxAcceleration,
                    divisions: 25,
                    value: _trackpadAcceleration,
                    onChanged: (v) => update(_trackpadSensitivity, v),
                  ),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton(
                      onPressed: () => update(
                        TrackpadPrefs.defaultSensitivity,
                        TrackpadPrefs.defaultAcceleration,
                      ),
                      child: const Text('恢复默认'),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _closeRemoteKeyboard() {
    _screenInputFocus.unfocus();
    unawaited(SystemChannels.textInput.invokeMethod('TextInput.hide'));
    if (_screenKeyboardOpen || _stickyModifiers.isNotEmpty) {
      setState(() {
        _screenKeyboardOpen = false;
        _stickyModifiers.clear();
      });
    }
  }

  void _onScreenDirectImeChanged() {
    if (_resettingScreenIme || !_screenKeyboardOpen || _tabIndex != 1) return;
    final action = RemoteDirectImeHelper.processValue(_screenInputCtrl.value);
    if (action == null) return;
    if (action.resetToSentinel) {
      _resettingScreenIme = true;
      _screenInputCtrl.value = RemoteDirectImeHelper.sentinelValue();
      _resettingScreenIme = false;
    }
    final connected =
        ref.read(socketSnapshotProvider).valueOrNull?.isConnected ?? false;
    if (!connected) return;
    final streamCtrl = ref.read(remoteStreamProvider.notifier);
    final stickyMods = _stickyModifiers.isNotEmpty
        ? _stickyModifiers.toList()
        : const <String>[];
    if (_stickyModifiers.isNotEmpty) {
      setState(() => _stickyModifiers.clear());
    }
    if (action.controlKey != null) {
      HapticFeedback.selectionClick();
      streamCtrl.sendRemoteKey(action.controlKey!, modifiers: stickyMods);
    } else if (action.text != null && action.text!.isNotEmpty) {
      final text = action.text!;
      if (stickyMods.isNotEmpty && text.length == 1) {
        HapticFeedback.selectionClick();
        if (text == ' ') {
          streamCtrl.sendRemoteKey('space', modifiers: stickyMods);
        } else if (text == '\n' || text == '\r') {
          streamCtrl.sendRemoteKey('enter', modifiers: stickyMods);
        } else {
          streamCtrl.sendRemoteKey(text.toLowerCase(), modifiers: stickyMods);
        }
      } else {
        streamCtrl.sendRemoteText(text, autoEnter: action.autoEnter);
      }
    }
  }

  void _triggerScreenRipple(Offset localPos, Color color) {
    _tapRippleTimer?.cancel();
    setState(() {
      _tapRipplePos = localPos;
      _tapRippleColor = color;
      _tapRippleSeq += 1;
    });
    _tapRippleTimer = Timer(const Duration(milliseconds: 380), () {
      if (mounted) {
        setState(() => _tapRipplePos = null);
      }
    });
  }

  Future<void> _setScreenLandscape(bool enable) async {
    setState(() => _screenLandscape = enable);
    if (enable) {
      await SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      await SystemChrome.setPreferredOrientations(const []);
    }
  }

  Future<void> _setScreenImmersive(bool enable) async {
    setState(() => _screenImmersive = enable);
    await SystemChrome.setEnabledSystemUIMode(
      enable ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
    );
  }

  Future<void> _openRemoteClipboardSheet(VibePalette p) async {
    final settings = ref.read(settingsProvider);
    final base = httpBaseFromWsUrl(settings.wsUrl);
    if (base == null) {
      _showTopNotice('当前未连接到有效的宿主机地址', isError: true);
      return;
    }
    final ctrl = TextEditingController();
    var loading = true;
    var busy = false;
    String? errMsg;

    Future<void> fetchPcClipboard(
      StateSetter setModalState,
      BuildContext sheetCtx,
    ) async {
      setModalState(() {
        loading = true;
        errMsg = null;
      });
      final client = createPinnedHttpClient(
        pinnedCertSha256: settings.activeHost.tlsCertSha256,
        connectionTimeout: const Duration(seconds: 4),
      );
      try {
        final uri = Uri.parse('$base/api/clipboard');
        final req = await client.getUrl(uri);
        applyAuthHeaders(req, settings.token);
        final resp = await req.close().timeout(const Duration(seconds: 5));
        final body = await utf8.decoder.bind(resp).join();
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        if (!sheetCtx.mounted) return;
        if (resp.statusCode == 200 && decoded['ok'] == true) {
          ctrl.text = (decoded['text'] as String?) ?? '';
        } else {
          errMsg = (decoded['message'] as String?) ?? '读取失败 (${resp.statusCode})';
        }
      } catch (e) {
        errMsg = '读取失败: $e';
      } finally {
        client.close(force: true);
        if (sheetCtx.mounted) {
          setModalState(() => loading = false);
        }
      }
    }

    Future<void> pushPcClipboard(
      StateSetter setModalState, {
      required bool autoPaste,
      required BuildContext sheetCtx,
    }) async {
      setModalState(() {
        busy = true;
        errMsg = null;
      });
      final client = createPinnedHttpClient(
        pinnedCertSha256: settings.activeHost.tlsCertSha256,
        connectionTimeout: const Duration(seconds: 4),
      );
      try {
        final uri = Uri.parse('$base/api/clipboard');
        final req = await client.postUrl(uri);
        applyAuthHeaders(req, settings.token);
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode({'text': ctrl.text, 'auto_paste': autoPaste}));
        final resp = await req.close().timeout(const Duration(seconds: 5));
        final body = await utf8.decoder.bind(resp).join();
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        if (!sheetCtx.mounted) return;
        if (resp.statusCode == 200 && decoded['ok'] == true) {
          Navigator.of(sheetCtx).pop();
          _showTopNotice(autoPaste ? '已同步并粘贴到电脑光标处' : '已写入电脑剪贴板');
        } else {
          setModalState(() {
            errMsg = (decoded['message'] as String?) ?? '写入失败 (${resp.statusCode})';
          });
        }
      } catch (e) {
        if (sheetCtx.mounted) {
          setModalState(() => errMsg = '写入失败: $e');
        }
      } finally {
        client.close(force: true);
        if (sheetCtx.mounted) {
          setModalState(() => busy = false);
        }
      }
    }

    var startedLoad = false;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: p.panel,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            if (!startedLoad) {
              startedLoad = true;
              unawaited(fetchPcClipboard(setModalState, ctx));
            }
            return SafeArea(
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  16,
                  14,
                  16,
                  16 + MediaQuery.of(ctx).viewInsets.bottom,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.content_paste_rounded, size: 18, color: p.accent),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '电脑 ↔ 手机剪贴板互通',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: p.text,
                            ),
                          ),
                        ),
                        IconButton(
                          onPressed: loading
                              ? null
                              : () => unawaited(fetchPcClipboard(setModalState, ctx)),
                          icon: Icon(Icons.refresh_rounded, size: 19, color: p.muted),
                          tooltip: '刷新电脑剪贴板',
                        ),
                      ],
                    ),
                    if (errMsg != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        errMsg!,
                        style: TextStyle(fontSize: 12, color: p.danger),
                      ),
                    ],
                    const SizedBox(height: 8),
                    TextField(
                      controller: ctrl,
                      maxLines: 5,
                      minLines: 3,
                      style: TextStyle(fontSize: 13, color: p.text),
                      decoration: InputDecoration(
                        hintText: loading ? '正在读取电脑剪贴板...' : '输入或粘贴要发送到电脑的内容',
                        hintStyle: TextStyle(color: p.muted, fontSize: 12.5),
                        filled: true,
                        fillColor: p.bg,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(color: p.border),
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        OutlinedButton.icon(
                          onPressed: () async {
                            await Clipboard.setData(ClipboardData(text: ctrl.text));
                            if (sheetCtx.mounted) {
                              _showTopNotice('已复制到手机剪贴板');
                            }
                          },
                          icon: const Icon(Icons.copy_rounded, size: 15),
                          label: const Text('复制到手机', style: TextStyle(fontSize: 12)),
                        ),
                        OutlinedButton.icon(
                          onPressed: () async {
                            final data = await Clipboard.getData(Clipboard.kTextPlain);
                            if (data?.text != null) {
                              setModalState(() => ctrl.text = data!.text!);
                            }
                          },
                          icon: const Icon(Icons.smartphone_rounded, size: 15),
                          label: const Text('读手机剪贴板', style: TextStyle(fontSize: 12)),
                        ),
                        FilledButton.tonal(
                          onPressed: busy
                              ? null
                              : () => unawaited(
                                    pushPcClipboard(
                                      setModalState,
                                      autoPaste: false,
                                      sheetCtx: sheetCtx,
                                    ),
                                  ),
                          child: const Text('写入电脑', style: TextStyle(fontSize: 12)),
                        ),
                        FilledButton.icon(
                          onPressed: busy
                              ? null
                              : () => unawaited(
                                    pushPcClipboard(
                                      setModalState,
                                      autoPaste: true,
                                      sheetCtx: sheetCtx,
                                    ),
                                  ),
                          icon: const Icon(Icons.send_rounded, size: 14),
                          label: const Text('粘贴到光标', style: TextStyle(fontSize: 12)),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
    ctrl.dispose();
  }

  void _openRemoteMoreSheet({
    required VibePalette p,
    required RemoteStreamState streamState,
    required RemoteStreamController streamCtrl,
    required String hostOs,
    required bool connected,
  }) {
    unawaited(
      showModalBottomSheet<void>(
        context: context,
        backgroundColor: p.panel,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (sheetCtx) {
          return StatefulBuilder(
            builder: (ctx, setModalState) {
              final osLow = hostOs.toLowerCase();
              final isWin = osLow.contains('win');
              return SafeArea(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SwitchListTile(
                      value: _screenAutoIme,
                      activeColor: p.accent,
                      secondary: Icon(Icons.keyboard_alt_rounded, color: p.accent),
                      title: Text('点击输入框自动弹出键盘',
                          style: TextStyle(color: p.text, fontSize: 14)),
                      subtitle: Text('检测到远程光标处于文本框或终端时自动拉起手机输入法',
                          style: TextStyle(color: p.muted, fontSize: 11.5)),
                      onChanged: (v) {
                        setState(() => _screenAutoIme = v);
                        setModalState(() {});
                      },
                    ),
                    SwitchListTile(
                      value: _screenShowShortcutBar,
                      activeColor: p.accent,
                      secondary: Icon(Icons.view_week_rounded, color: p.accent),
                      title: Text('常驻快捷按键条',
                          style: TextStyle(color: p.text, fontSize: 14)),
                      subtitle: Text('在控屏底部展示 Esc/Tab/方向键/Ctrl+C 等常用组合键',
                          style: TextStyle(color: p.muted, fontSize: 11.5)),
                      onChanged: (v) {
                        setState(() => _screenShowShortcutBar = v);
                        setModalState(() {});
                      },
                    ),
                    ListTile(
                      leading: Icon(
                        streamState.audioBridgeActive
                            ? Icons.settings_voice_rounded
                            : Icons.mic_external_on_rounded,
                        color: streamState.audioBridgeActive
                            ? p.danger
                            : p.accent,
                      ),
                      title: Text(
                        streamState.audioBridgeActive ? '关闭虚拟麦直传' : '开启虚拟麦直传',
                        style: TextStyle(color: p.text, fontSize: 14),
                      ),
                      subtitle: Text('将手机麦克风实时推送至电脑虚拟声卡',
                          style: TextStyle(color: p.muted, fontSize: 11.5)),
                      onTap: connected
                          ? () {
                              Navigator.of(sheetCtx).pop();
                              unawaited(streamCtrl.toggleAudioBridge());
                            }
                          : null,
                    ),
                    SwitchListTile(
                      secondary: Icon(
                        streamState.systemAudioEnabled
                            ? Icons.volume_up_rounded
                            : Icons.volume_off_rounded,
                        color: streamState.systemAudioActive
                            ? p.success
                            : (streamState.systemAudioEnabled
                                ? p.accent
                                : p.muted),
                      ),
                      title: Text(
                        '电脑声音回传 (WebRTC)',
                        style: TextStyle(color: p.text, fontSize: 14),
                      ),
                      subtitle: Text(
                        streamState.systemAudioEnabled
                            ? (streamState.systemAudioActive
                                ? '电脑音频已通过 WebRTC 实时回传手机'
                                : '等待电脑系统音频流连接…')
                            : '在 WebRTC 实时画面模式下监听电脑系统声音',
                        style: TextStyle(color: p.muted, fontSize: 11.5),
                      ),
                      value: streamState.systemAudioEnabled,
                      onChanged: connected
                          ? (_) {
                              Navigator.of(sheetCtx).pop();
                              unawaited(streamCtrl.toggleSystemAudio());
                            }
                          : null,
                    ),
                    if (streamState.systemAudioEnabled)
                      ListTile(
                        leading: Icon(
                          streamState.systemAudioMuted
                              ? Icons.volume_off_rounded
                              : Icons.tune_rounded,
                          color: p.accent,
                        ),
                        title: Text('回传音量 / 静音',
                            style: TextStyle(color: p.text, fontSize: 14)),
                        subtitle: Text(
                          streamState.systemAudioMuted
                              ? '已静音'
                              : '手机播放音量 ${(streamState.systemAudioVolume * 100).round()}%',
                          style: TextStyle(color: p.muted, fontSize: 11.5),
                        ),
                        onTap: () {
                          Navigator.of(sheetCtx).pop();
                          _openSystemAudioVolumeSheet();
                        },
                      ),
                    ListTile(
                      leading: Icon(Icons.mouse_rounded, color: p.accent),
                      title: Text('触控板设置',
                          style: TextStyle(color: p.text, fontSize: 14)),
                      subtitle: Text(
                        '灵敏度 ${_trackpadSensitivity.toStringAsFixed(1)} · 加速度 ${_trackpadAcceleration.toStringAsFixed(1)}',
                        style: TextStyle(color: p.muted, fontSize: 11.5),
                      ),
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        _openTrackpadSettingsSheet();
                      },
                    ),
                    ListTile(
                      leading: Icon(Icons.draw_rounded, color: p.accent),
                      title: Text('截图标注发给 AI',
                          style: TextStyle(color: p.text, fontSize: 14)),
                      subtitle: Text('定格当前高清画面，画框圈选后作为附件发给 AI',
                          style: TextStyle(color: p.muted, fontSize: 11.5)),
                      onTap: connected
                          ? () {
                              Navigator.of(sheetCtx).pop();
                              unawaited(_captureAndAnnotateForAi());
                            }
                          : null,
                    ),
                    ListTile(
                      leading: Icon(Icons.desktop_windows_rounded, color: p.accent),
                      title: Text('切换目标窗口',
                          style: TextStyle(color: p.text, fontSize: 14)),
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        _openWindowPickerSheet();
                      },
                    ),
                    ListTile(
                      leading: Icon(Icons.lock_outline_rounded, color: p.warning),
                      title: Text(isWin ? '锁定电脑屏幕 (Win+L)' : '锁定电脑屏幕 (Ctrl+Alt+L)',
                          style: TextStyle(color: p.text, fontSize: 14)),
                      onTap: connected
                          ? () {
                              Navigator.of(sheetCtx).pop();
                              streamCtrl.sendRemoteKey(
                                'l',
                                modifiers: isWin
                                    ? const ['meta']
                                    : const ['ctrl', 'alt'],
                              );
                              _showTopNotice('已发送锁屏快捷键');
                            }
                          : null,
                    ),
                    const SizedBox(height: 6),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }

  Widget _buildScreenTab({
    required VibePalette p,
    required bool connected,
    required WindowContentState contentState,
    required RemoteStreamState streamState,
    required String hostOs,
  }) {
    final contentCtrl = ref.read(windowContentProvider.notifier);
    final streamCtrl = ref.read(remoteStreamProvider.notifier);
    final modeLabel = switch (_screenTouchMode) {
      'trackpad' => '触控板',
      'scroll' => '滚轮',
      'drag' => '拖拽',
      _ => '点击',
    };

    return Stack(
      children: [
        Column(
          children: [
            if (!_screenImmersive)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 2, 14, 8),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _screenPill(
                        p: p,
                        label: '实时画面',
                        active: _screenSubMode == 1,
                        onTap: () {
                          setState(() => _screenSubMode = 1);
                          if (connected) {
                            unawaited(streamCtrl.startStream(overrideMode: 'window'));
                          }
                        },
                      ),
                      const SizedBox(width: 6),
                      _screenPill(
                        p: p,
                        label: '静态快照',
                        active: _screenSubMode == 0,
                        onTap: () {
                          setState(() => _screenSubMode = 0);
                          if (streamState.isStreaming) {
                            unawaited(streamCtrl.stopStream());
                          }
                          if (connected) {
                            unawaited(contentCtrl.fetchSnapshot());
                          }
                        },
                      ),
                      const SizedBox(width: 8),
                      if (_screenSubMode == 1) ...[
                        if (streamState.mode != 'audio_only') ...[
                          _screenPill(
                            p: p,
                            label: '画质:${streamState.qualityPresetLabel}',
                            active: false,
                            textColor: p.success,
                            onTap: connected
                                ? () => unawaited(streamCtrl.cycleQualityPreset())
                                : null,
                          ),
                          const SizedBox(width: 6),
                        ],
                        _screenPill(
                          p: p,
                          label: streamState.isWsVideo ? 'WS极速流' : 'WebRTC',
                          active: false,
                          textColor: p.accent,
                          onTap: connected
                              ? () {
                                  final next = streamState.transport == 'ws_mjpeg'
                                      ? 'webrtc'
                                      : 'ws_mjpeg';
                                  unawaited(
                                    streamCtrl.startStream(overrideTransport: next),
                                  );
                                }
                              : null,
                        ),
                        const SizedBox(width: 6),
                        _screenPill(
                          p: p,
                          label: streamState.mode == 'screen' ? '整屏' : '单窗',
                          active: false,
                          onTap: connected
                              ? () {
                                  final next = streamState.mode == 'screen'
                                      ? 'window'
                                      : 'screen';
                                  unawaited(
                                    streamCtrl.startStream(overrideMode: next),
                                  );
                                }
                              : null,
                        ),
                        const SizedBox(width: 6),
                        if (streamState.mode == 'screen' &&
                            streamState.monitorCount > 1) ...[
                          _screenPill(
                            p: p,
                            label:
                                '屏${streamState.monitorIndex + 1}/${streamState.monitorCount}',
                            active: true,
                            icon: Icons.desktop_windows_rounded,
                            onTap: connected
                                ? () {
                                    HapticFeedback.selectionClick();
                                    unawaited(streamCtrl.cycleMonitor());
                                  }
                                : null,
                          ),
                          const SizedBox(width: 6),
                        ],
                        if (streamState.systemAudioEnabled) ...[
                          _screenPill(
                            p: p,
                            label: !streamState.systemAudioActive
                                ? '声音:待'
                                : (streamState.systemAudioMuted
                                    ? '声音:静音'
                                    : '声音:${(streamState.systemAudioVolume * 100).round()}%'),
                            active: streamState.systemAudioActive &&
                                !streamState.systemAudioMuted,
                            icon: streamState.systemAudioMuted
                                ? Icons.volume_off_rounded
                                : Icons.volume_up_rounded,
                            textColor: streamState.systemAudioActive
                                ? p.success
                                : p.accent,
                            onTap: connected
                                ? _openSystemAudioVolumeSheet
                                : null,
                          ),
                          const SizedBox(width: 6),
                        ],
                      ],
                      _screenPill(
                        p: p,
                        label: '刷新',
                        active: false,
                        textColor: p.accent,
                        onTap: connected
                            ? () {
                                if (_screenSubMode == 0) {
                                  unawaited(contentCtrl.fetchSnapshot());
                                } else {
                                  unawaited(streamCtrl.startStream(
                                    overrideMode: streamState.mode,
                                  ));
                                }
                              }
                            : null,
                      ),
                    ],
                  ),
                ),
              ),
            Expanded(
              child: Padding(
                padding: _screenImmersive
                    ? EdgeInsets.zero
                    : const EdgeInsets.fromLTRB(14, 0, 14, 6),
                child: _screenSubMode == 0
                    ? _buildSnapshotViewer(p, contentState, contentCtrl)
                    : _buildWebRtcViewer(p, streamState, streamCtrl),
              ),
            ),
            if (_screenShowShortcutBar || _screenKeyboardOpen)
              _buildRemoteShortcutBar(p: p, connected: connected, streamCtrl: streamCtrl),
            if (!_screenImmersive || _screenKeyboardOpen)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 4, 14, 6),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _screenPill(
                        p: p,
                        label: _screenKeyboardOpen ? '键盘(开)' : '键盘',
                        active: _screenKeyboardOpen,
                        icon: Icons.keyboard_rounded,
                        onTap: () {
                          HapticFeedback.selectionClick();
                          if (_screenKeyboardOpen) {
                            _closeRemoteKeyboard();
                          } else {
                            _openRemoteKeyboard();
                          }
                        },
                      ),
                      const SizedBox(width: 6),
                      _screenPill(
                        p: p,
                        label: '模式:$modeLabel',
                        active: _screenTouchMode != 'tap',
                        icon: switch (_screenTouchMode) {
                          'trackpad' => Icons.mouse_rounded,
                          'scroll' => Icons.swap_vert_rounded,
                          'drag' => Icons.open_with_rounded,
                          _ => Icons.touch_app_rounded,
                        },
                        onTap: () {
                          HapticFeedback.selectionClick();
                          final next = switch (_screenTouchMode) {
                            'tap' => 'trackpad',
                            'trackpad' => 'scroll',
                            'scroll' => 'drag',
                            _ => 'tap',
                          };
                          setState(() => _screenTouchMode = next);
                          if (next == 'trackpad' && !_trackpadHintShown) {
                            _trackpadHintShown = true;
                            _showTopNotice(
                              '触控板：单指移动 · 轻点左键 · 双击 · 长按/双指轻点右键 · 双指滚动 · 轻点后滑动=拖拽',
                            );
                          }
                        },
                      ),
                      const SizedBox(width: 6),
                      _screenPill(
                        p: p,
                        label: '标注发AI',
                        active: false,
                        icon: Icons.draw_rounded,
                        textColor: p.accent,
                        onTap: connected
                            ? () => unawaited(_captureAndAnnotateForAi())
                            : null,
                      ),
                      const SizedBox(width: 6),
                      _screenPill(
                        p: p,
                        label: '剪贴板',
                        active: false,
                        icon: Icons.content_paste_rounded,
                        onTap: connected
                            ? () => unawaited(_openRemoteClipboardSheet(p))
                            : null,
                      ),
                      const SizedBox(width: 6),
                      _screenPill(
                        p: p,
                        label: _screenLandscape ? '竖屏' : '横屏',
                        active: _screenLandscape,
                        icon: Icons.screen_rotation_rounded,
                        onTap: () => unawaited(_setScreenLandscape(!_screenLandscape)),
                      ),
                      const SizedBox(width: 6),
                      _screenPill(
                        p: p,
                        label: _screenImmersive ? '退出全屏' : '沉浸全屏',
                        active: _screenImmersive,
                        icon: _screenImmersive
                            ? Icons.fullscreen_exit_rounded
                            : Icons.fullscreen_rounded,
                        onTap: () => unawaited(_setScreenImmersive(!_screenImmersive)),
                      ),
                      const SizedBox(width: 6),
                      _screenPill(
                        p: p,
                        label: '更多',
                        active: false,
                        icon: Icons.tune_rounded,
                        onTap: () => _openRemoteMoreSheet(
                          p: p,
                          streamState: streamState,
                          streamCtrl: streamCtrl,
                          hostOs: hostOs,
                          connected: connected,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
        Positioned(
          left: 0,
          bottom: 0,
          width: 1,
          height: 1,
          child: IgnorePointer(
            child: Opacity(
              opacity: 0.0,
              child: TextField(
                controller: _screenInputCtrl,
                focusNode: _screenInputFocus,
                keyboardType: TextInputType.multiline,
                textInputAction: TextInputAction.newline,
                maxLines: null,
                autocorrect: false,
                enableSuggestions: true,
                showCursor: false,
                decoration: const InputDecoration(
                  border: InputBorder.none,
                  isCollapsed: true,
                  contentPadding: EdgeInsets.zero,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildRemoteShortcutBar({
    required VibePalette p,
    required bool connected,
    required RemoteStreamController streamCtrl,
  }) {
    const stickyMods = <(String, String)>[
      ('Ctrl', 'ctrl'),
      ('Alt', 'alt'),
      ('Shift', 'shift'),
      ('Win+', 'meta'),
    ];
    const shortcuts = <(String, String, List<String>)>[
      ('Esc', 'esc', []),
      ('Tab', 'tab', []),
      ('⌫', 'backspace', []),
      ('↵', 'enter', []),
      ('↑', 'up', []),
      ('↓', 'down', []),
      ('←', 'left', []),
      ('→', 'right', []),
      ('Ctrl+C', 'c', ['ctrl']),
      ('Ctrl+V', 'v', ['ctrl']),
      ('Ctrl+Z', 'z', ['ctrl']),
      ('Ctrl+A', 'a', ['ctrl']),
      ('Ctrl+S', 's', ['ctrl']),
      ('Ctrl+W', 'w', ['ctrl']),
      ('Alt+Tab', 'tab', ['alt']),
      ('Win', 'meta', []),
    ];

    final totalCount = stickyMods.length + shortcuts.length;

    return Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: totalCount,
        separatorBuilder: (_, __) => const SizedBox(width: 6),
        itemBuilder: (_, idx) {
          if (idx < stickyMods.length) {
            final (label, modKey) = stickyMods[idx];
            final active = _stickyModifiers.contains(modKey);
            return InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: connected
                  ? () {
                      HapticFeedback.selectionClick();
                      setState(() {
                        if (active) {
                          _stickyModifiers.remove(modKey);
                        } else {
                          _stickyModifiers.add(modKey);
                        }
                      });
                    }
                  : null,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: active
                      ? p.accent.withValues(alpha: 0.22)
                      : p.panel,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: active ? p.accent : p.border,
                    width: active ? 1.3 : 1.0,
                  ),
                ),
                alignment: Alignment.center,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (active) ...[
                      Container(
                        width: 5,
                        height: 5,
                        decoration: BoxDecoration(
                          color: p.accent,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 4),
                    ],
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        fontFamily: 'monospace',
                        color: !connected
                            ? p.muted
                            : (active ? p.accent : p.text),
                      ),
                    ),
                  ],
                ),
              ),
            );
          }

          final (label, keyName, mods) = shortcuts[idx - stickyMods.length];
          return InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: connected
                ? () {
                    HapticFeedback.selectionClick();
                    final merged = <String>{...mods, ..._stickyModifiers}
                        .toList();
                    if (_stickyModifiers.isNotEmpty) {
                      setState(() => _stickyModifiers.clear());
                    }
                    streamCtrl.sendRemoteKey(keyName, modifiers: merged);
                  }
                : null,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: p.panel,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: p.border),
              ),
              alignment: Alignment.center,
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  fontFamily: 'monospace',
                  color: connected ? p.text : p.muted,
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _screenPill({
    required VibePalette p,
    required String label,
    required bool active,
    Color? textColor,
    IconData? icon,
    VoidCallback? onTap,
  }) {
    final fg = active ? Colors.white : (textColor ?? p.text);
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        decoration: BoxDecoration(
          color: active ? p.accent : p.panel,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: active ? p.accent : p.border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 14, color: fg),
              const SizedBox(width: 4),
            ],
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: fg,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Rect _fitRect(Size box, double aspect) {
    final boxAspect = box.width / math.max(1.0, box.height);
    if (boxAspect > aspect) {
      final h = box.height;
      final w = h * aspect;
      return Rect.fromLTWH((box.width - w) / 2, 0, w, h);
    }
    final w = box.width;
    final h = w / math.max(0.01, aspect);
    return Rect.fromLTWH(0, (box.height - h) / 2, w, h);
  }

  Widget _buildSnapshotViewer(
    VibePalette p,
    WindowContentState st,
    WindowContentController ctrl,
  ) {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF050811),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: p.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: st.snapshotBytes == null
          ? Center(
              child: Text(
                '点击上方「刷新」抓取窗口快照\n轻触画面任意位置即可远程点击对应坐标',
                textAlign: TextAlign.center,
                style: TextStyle(color: p.muted, fontSize: 13),
              ),
            )
          : LayoutBuilder(
              builder: (ctx, c) {
                final box = Size(c.maxWidth, c.maxHeight);
                return ZoomableViewport(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTapUp: (d) {
                      final r = _fitRect(box, st.snapshotAspectRatio);
                      if (!r.contains(d.localPosition)) return;
                      ctrl.sendSnapshotClick(
                        xNorm: (d.localPosition.dx - r.left) / r.width,
                        yNorm: (d.localPosition.dy - r.top) / r.height,
                      );
                    },
                    child: Image.memory(
                      st.snapshotBytes!,
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                    ),
                  ),
                );
              },
            ),
    );
  }

  Widget _buildWebRtcViewer(
    VibePalette p,
    RemoteStreamState st,
    RemoteStreamController ctrl,
  ) {
    final panActive = _screenTouchMode != 'tap';
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF050811),
        borderRadius: BorderRadius.circular(_screenImmersive ? 0 : 16),
        border: _screenImmersive ? null : Border.all(color: p.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: LayoutBuilder(
        builder: (ctx, c) {
          final box = Size(c.maxWidth, c.maxHeight);
          return Stack(
            fit: StackFit.expand,
            children: [
              ZoomableViewport(
                showControls: st.isVideoStreaming,
                allowPan: !panActive,
                allowScale: _screenTouchMode != 'trackpad',
                child: TrackpadSurface(
                  enabled: _screenTouchMode == 'trackpad' && st.isVideoStreaming,
                  aspectRatio: st.aspectRatio,
                  cursor: _trackpadCursor,
                  sensitivity: _trackpadSensitivity,
                  acceleration: _trackpadAcceleration,
                  cursorColor: p.accent,
                  onFeedback: (kind, pos) => _triggerScreenRipple(
                    pos,
                    switch (kind) {
                      TrackpadFeedback.click => p.accent,
                      TrackpadFeedback.doubleClick => p.success,
                      TrackpadFeedback.rightClick => p.warning,
                      TrackpadFeedback.dragStart => p.danger,
                    },
                  ),
                  onPointer: (ev) => ctrl.sendPointer(
                    action: ev.action,
                    button: ev.button,
                    xNorm: ev.xNorm,
                    yNorm: ev.yNorm,
                    deltaX: ev.deltaX,
                    deltaY: ev.deltaY,
                  ),
                  child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapUp: (d) {
                    if (!st.isVideoStreaming) return;
                    final r = _fitRect(box, st.aspectRatio);
                    if (_screenTouchMode == 'trackpad') return;
                    if (!r.contains(d.localPosition)) return;
                    _triggerScreenRipple(d.localPosition, p.accent);
                    ctrl.sendPointer(
                      action: 'click',
                      xNorm: (d.localPosition.dx - r.left) / r.width,
                      yNorm: (d.localPosition.dy - r.top) / r.height,
                    );
                  },
                  onDoubleTapDown: (d) {
                    if (!st.isVideoStreaming) return;
                    final r = _fitRect(box, st.aspectRatio);
                    if (_screenTouchMode == 'trackpad') return;
                    if (!r.contains(d.localPosition)) return;
                    _triggerScreenRipple(d.localPosition, p.success);
                    ctrl.sendPointer(
                      action: 'double_click',
                      xNorm: (d.localPosition.dx - r.left) / r.width,
                      yNorm: (d.localPosition.dy - r.top) / r.height,
                    );
                  },
                  onLongPressStart: (d) {
                    if (!st.isVideoStreaming) return;
                    final r = _fitRect(box, st.aspectRatio);
                    if (_screenTouchMode == 'trackpad') return;
                    if (!r.contains(d.localPosition)) return;
                    HapticFeedback.mediumImpact();
                    _triggerScreenRipple(d.localPosition, p.warning);
                    ctrl.sendPointer(
                      action: 'right_click',
                      button: 'right',
                      xNorm: (d.localPosition.dx - r.left) / r.width,
                      yNorm: (d.localPosition.dy - r.top) / r.height,
                    );
                  },
                  onSecondaryTapUp: (d) {
                    if (!st.isVideoStreaming) return;
                    final r = _fitRect(box, st.aspectRatio);
                    if (_screenTouchMode == 'trackpad') return;
                    if (!r.contains(d.localPosition)) return;
                    _triggerScreenRipple(d.localPosition, p.warning);
                    ctrl.sendPointer(
                      action: 'right_click',
                      button: 'right',
                      xNorm: (d.localPosition.dx - r.left) / r.width,
                      yNorm: (d.localPosition.dy - r.top) / r.height,
                    );
                  },
                  onPanStart: panActive
                      ? (d) {
                          if (!st.isVideoStreaming) return;
                          _scrollAccumX = 0.0;
                          _scrollAccumY = 0.0;
                          if (_screenTouchMode == 'drag') {
                            final r = _fitRect(box, st.aspectRatio);
                            if (!r.contains(d.localPosition)) return;
                            _triggerScreenRipple(d.localPosition, p.accent);
                            ctrl.sendPointer(
                              action: 'down',
                              xNorm: (d.localPosition.dx - r.left) / r.width,
                              yNorm: (d.localPosition.dy - r.top) / r.height,
                            );
                          }
                        }
                      : null,
                  onPanUpdate: panActive
                      ? (d) {
                          if (!st.isVideoStreaming) return;
                          final r = _fitRect(box, st.aspectRatio);
                          if (_screenTouchMode == 'trackpad') return;
                          if (!r.contains(d.localPosition)) return;
                          final xn = (d.localPosition.dx - r.left) / r.width;
                          final yn = (d.localPosition.dy - r.top) / r.height;
                          if (_screenTouchMode == 'drag') {
                            final now = DateTime.now();
                            if (now.difference(_lastDragMoveAt).inMilliseconds >=
                                32) {
                              _lastDragMoveAt = now;
                              ctrl.sendPointer(
                                action: 'move',
                                xNorm: xn,
                                yNorm: yn,
                              );
                            }
                          } else if (_screenTouchMode == 'scroll') {
                            _scrollAccumX += d.delta.dx;
                            _scrollAccumY += d.delta.dy;
                            const stepPx = 18.0;
                            double stepX = 0.0;
                            double stepY = 0.0;
                            if (_scrollAccumY.abs() >= stepPx) {
                              stepY = -(_scrollAccumY / stepPx)
                                  .truncateToDouble();
                              _scrollAccumY = _scrollAccumY.remainder(stepPx);
                            }
                            if (_scrollAccumX.abs() >= stepPx) {
                              stepX = -(_scrollAccumX / stepPx)
                                  .truncateToDouble();
                              _scrollAccumX = _scrollAccumX.remainder(stepPx);
                            }
                            if (stepX != 0.0 || stepY != 0.0) {
                              ctrl.sendPointer(
                                action: 'scroll',
                                xNorm: xn,
                                yNorm: yn,
                                deltaX: stepX,
                                deltaY: stepY,
                              );
                            }
                          }
                        }
                      : null,
                  onPanEnd: panActive
                      ? (d) {
                          if (!st.isVideoStreaming ||
                              _screenTouchMode != 'drag') {
                            return;
                          }
                          ctrl.sendPointer(
                            action: 'up',
                            xNorm: 0.5,
                            yNorm: 0.5,
                          );
                        }
                      : null,
                  onPanCancel: panActive
                      ? () {
                          if (!st.isVideoStreaming ||
                              _screenTouchMode != 'drag') {
                            return;
                          }
                          ctrl.sendPointer(
                            action: 'up',
                            xNorm: 0.5,
                            yNorm: 0.5,
                          );
                        }
                      : null,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (st.isVideoStreaming &&
                          st.isWsVideo &&
                          st.liveFrameBytes != null)
                        Image.memory(
                          st.liveFrameBytes!,
                          fit: BoxFit.contain,
                          gaplessPlayback: true,
                        )
                      else if (st.isVideoStreaming && !st.isWsVideo)
                        RTCVideoView(
                          ctrl.renderer,
                          objectFit:
                              RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
                          filterQuality: FilterQuality.medium,
                        )
                      else
                        Center(
                          child: Text(
                            st.phase == StreamPhase.starting
                                ? (st.isWsVideo
                                    ? '正在拉取实时画面 (WS 极速流)...'
                                    : '正在连接 WebRTC 视频流...')
                                : '点击上方「刷新」开启实时远程画面\n轻触=左键 · 双击=双击 · 长按=右键',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: p.muted, fontSize: 13),
                          ),
                        ),
                      if (_tapRipplePos != null)
                        Positioned(
                          left: _tapRipplePos!.dx - 16,
                          top: _tapRipplePos!.dy - 16,
                          child: IgnorePointer(
                            child: TweenAnimationBuilder<double>(
                              key: ValueKey(_tapRippleSeq),
                              tween: Tween(begin: 0.3, end: 1.35),
                              duration: const Duration(milliseconds: 340),
                              builder: (_, val, __) {
                                final alpha =
                                    (1.0 - ((val - 0.3) / 1.05)).clamp(0.0, 1.0);
                                return Transform.scale(
                                  scale: val,
                                  child: Container(
                                    width: 32,
                                    height: 32,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: _tapRippleColor
                                          .withValues(alpha: alpha * 0.25),
                                      border: Border.all(
                                        color: _tapRippleColor
                                            .withValues(alpha: alpha * 0.9),
                                        width: 2,
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                ),
              ),
              if (_screenImmersive)
                Positioned(
                  right: 10,
                  top: 10,
                  child: Material(
                    color: Colors.black.withValues(alpha: 0.62),
                    borderRadius: BorderRadius.circular(999),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 3),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            icon: Icon(
                              _screenKeyboardOpen
                                  ? Icons.keyboard_hide_rounded
                                  : Icons.keyboard_rounded,
                              size: 18,
                              color: Colors.white,
                            ),
                            onPressed: () {
                              if (_screenKeyboardOpen) {
                                _closeRemoteKeyboard();
                              } else {
                                _openRemoteKeyboard();
                              }
                            },
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(
                              Icons.screen_rotation_rounded,
                              size: 18,
                              color: Colors.white,
                            ),
                            onPressed: () => unawaited(
                              _setScreenLandscape(!_screenLandscape),
                            ),
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(
                              Icons.fullscreen_exit_rounded,
                              size: 18,
                              color: Colors.white,
                            ),
                            onPressed: () =>
                                unawaited(_setScreenImmersive(false)),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildQuickAppStrip(
    VibePalette p, {
    required void Function(VoidCallback) sheetSetState,
    required VoidCallback onDone,
  }) {
    final installed = sortIdeApps(_ideApps).where((a) => a.installed).toList();
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: p.panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: p.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.apps_rounded, size: 15, color: p.accent),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '快捷启动 / 切换应用 (${installed.length})',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: p.text,
                  ),
                ),
              ),
              if (_loadingApps)
                SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(strokeWidth: 1.6, color: p.accent),
                ),
            ],
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 36,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: installed.length,
              separatorBuilder: (_, __) => const SizedBox(width: 7),
              itemBuilder: (_, idx) {
                final app = installed[idx];
                final busy = _busyIdeId == app.id;
                final dotColor = app.running
                    ? (app.cdpActive || app.isCli ? p.success : p.warning)
                    : p.muted;
                final actionLabel = app.running ? '切换' : '启动';
                return InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: busy
                      ? null
                      : () async {
                          sheetSetState(() {});
                          if (app.running) {
                            onDone();
                            await _focusIde(app);
                          } else {
                            await _launchIde(app, restart: false);
                            sheetSetState(() {});
                          }
                        },
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: app.running
                          ? p.accent.withValues(alpha: 0.11)
                          : p.panelAlt,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: app.running
                            ? p.accent.withValues(alpha: 0.45)
                            : p.border,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: dotColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Icon(ideIconFor(app.id), size: 15, color: p.text),
                        const SizedBox(width: 5),
                        Text(
                          app.name,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: p.text,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          busy ? '...' : actionLabel,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: app.running ? p.accent : p.muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Bottom 4-Tab Navigation Bar
  // ---------------------------------------------------------------------------

  Widget _buildBottomNavBar(VibePalette p) {
    Widget navItem(int idx, IconData icon, IconData activeIcon, String label) {
      final active = _tabIndex == idx;
      final color = active ? (p.isDark ? p.accent : p.text) : p.muted;
      return Expanded(
        child: InkWell(
          onTap: () {
            HapticFeedback.selectionClick();
            _switchToTab(idx);
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(active ? activeIcon : icon, size: 22, color: color),
                const SizedBox(height: 3),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                    color: color,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: p.panel.withValues(alpha: p.isDark ? 0.98 : 0.94),
        border: Border(top: BorderSide(color: p.border.withValues(alpha: 0.8))),
      ),
      child: SafeArea(
        top: false,
        child: Row(
          children: [
            navItem(0, Icons.chat_bubble_outline_rounded,
                Icons.chat_bubble_rounded, '对话'),
            navItem(1, Icons.desktop_windows_outlined,
                Icons.desktop_windows_rounded, '控屏'),
            navItem(2, Icons.terminal_outlined, Icons.terminal_rounded, '终端'),
            navItem(3, Icons.dns_outlined, Icons.dns_rounded, '主机'),
            navItem(4, Icons.person_outline_rounded, Icons.person_rounded, '我的'),
          ],
        ),
      ),
    );
  }
}
