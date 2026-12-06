import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

import '../../core/pinned_http_client.dart';
import '../../core/theme.dart';
import 'terminal_helpers.dart';

/// Request from the parent page to open a terminal in [dir].
///
/// Emit a new instance with a different [seq] for every request; the terminal opens
/// a new tab started in [dir] (or `cd`s the active tab when the tab limit is reached).
class TerminalOpenRequest {
  const TerminalOpenRequest({required this.dir, required this.seq});

  final String dir;
  final int seq;
}

final Expando<String> _terminalCommandRequestExpando =
    Expando<String>('_terminalCommandRequest');
final Expando<List<String>> _pendingTabCommandsExpando =
    Expando<List<String>>('_pendingTabCommands');

/// Creates a [TerminalOpenRequest] carrying an executable shell [command] via [Expando]
/// without altering [TerminalOpenRequest]'s AOT field/constructor layout.
TerminalOpenRequest createTerminalCommandRequest({
  required String command,
  String cwd = '',
  required int seq,
}) {
  final req = TerminalOpenRequest(dir: cwd, seq: seq);
  _terminalCommandRequestExpando[req] = command;
  return req;
}

/// Returns any shell command attached to [req] by [createTerminalCommandRequest].
String? readTerminalCommandRequest(TerminalOpenRequest req) =>
    _terminalCommandRequestExpando[req];

void _enqueuePendingTabCommand(_TerminalTab tab, String command) {
  final cmd = normalizeTerminalInjectCommand(command);
  if (cmd.isEmpty) return;
  final list = _pendingTabCommandsExpando[tab] ?? <String>[];
  list.add(cmd);
  _pendingTabCommandsExpando[tab] = list;
}

List<String> _takePendingTabCommands(_TerminalTab tab) {
  final list = _pendingTabCommandsExpando[tab];
  if (list == null || list.isEmpty) return const <String>[];
  _pendingTabCommandsExpando[tab] = null;
  return List<String>.from(list);
}

void _executeNormalizedTabCommand(
  _TerminalTab tab,
  String cmd,
  void Function(_TerminalTab, String) sendInput,
) {
  if (cmd.isEmpty) return;
  if (tab.history.isEmpty || tab.history.last != cmd) {
    tab.history.add(cmd);
    if (tab.history.length > 100) {
      tab.history.removeAt(0);
    }
  }
  tab.historyIdx = -1;
  final wireCmd = tab.isWindows ? cmd.replaceAll('\n', '\r\n') : cmd;
  if (tab.isWindows) {
    tab.winLine.clear();
    tab.terminal.write('\r\n\x1b[2mPS> \x1b[0m$wireCmd\r\n');
  }
  sendInput(tab, wireCmd + submitTerminator(tab.remoteOs));
}

class _TerminalTab {
  _TerminalTab({
    required this.id,
    required this.label,
    required this.remoteOs,
    this.cwd = '',
  }) : terminal = Terminal(maxLines: 5000);

  final int id;
  final String label;
  final Terminal terminal;
  final TerminalController controller = TerminalController();
  final List<String> history = [];

  WebSocket? ws;
  StreamSubscription<dynamic>? wsSub;
  bool connecting = false;
  bool ready = false;
  bool everReady = false;
  String shellName = 'terminal';
  String remoteOs;
  String cwd;
  String statusText = '未连接';
  int historyIdx = -1;
  int connectGen = 0;
  int cwdReqSeq = 0;

  /// Local line buffer for piped (non-PTY) Windows shells.
  final StringBuffer winLine = StringBuffer();

  Timer? resizeDebounce;
  Timer? pingTimer;
  Timer? cwdRefreshDebounce;
  final Map<String, Completer<String>> cwdWaiters = {};

  bool get isWindows => isWindowsOs(remoteOs);

  void _failCwdWaiters() {
    for (final c in cwdWaiters.values) {
      if (!c.isCompleted) c.complete(cwd);
    }
    cwdWaiters.clear();
  }

  void disconnect() {
    connectGen++;
    connecting = false;
    ready = false;
    pingTimer?.cancel();
    pingTimer = null;
    cwdRefreshDebounce?.cancel();
    cwdRefreshDebounce = null;
    _failCwdWaiters();
    unawaited(wsSub?.cancel());
    wsSub = null;
    final old = ws;
    ws = null;
    if (old != null) {
      unawaited(old.close());
    }
  }

  void dispose() {
    disconnect();
    resizeDebounce?.cancel();
    terminal.onOutput = null;
    terminal.onResize = null;
    terminal.onPrivateOSC = null;
    controller.dispose();
  }
}

/// Interactive multi-tab remote terminal (xterm emulator) backed by `/ws/terminal`.
class RemoteTerminalView extends StatefulWidget {
  const RemoteTerminalView({
    super.key,
    required this.wsUrl,
    required this.token,
    this.tlsCertSha256 = '',
    required this.hostConnected,
    required this.isActiveTab,
    required this.hostOs,
    required this.palette,
    this.onOpenFiles,
    this.openDirRequest,
    this.onSendToAi,
  });

  final String wsUrl;
  final String token;
  final String tlsCertSha256;
  final bool hostConnected;
  final bool isActiveTab;
  final String hostOs;
  final VibePalette palette;
  final void Function(String cwd)? onOpenFiles;

  /// Parent-driven "open terminal here" requests (see [TerminalOpenRequest]).
  final ValueListenable<TerminalOpenRequest?>? openDirRequest;

  /// Sends selected terminal text or recent output lines to the AI composer.
  final void Function(String snippet)? onSendToAi;

  @override
  State<RemoteTerminalView> createState() => _RemoteTerminalViewState();
}

class _RemoteTerminalViewState extends State<RemoteTerminalView> {
  static const int _maxTabs = 6;
  static const String _snippetsPrefsKey = 'vh_terminal_snippets_v1';
  static const String _fontSizePrefsKey = 'vh_terminal_font_size_v1';
  static const double _defaultFontSize = 13;
  static const double _minFontSize = 8;
  static const double _maxFontSize = 24;
  static const Duration _cwdTimeout = Duration(milliseconds: 1500);

  static const List<TerminalQuickKey> _quickKeys = [
    TerminalQuickKey.esc,
    TerminalQuickKey.tab,
    TerminalQuickKey.ctrlC,
    TerminalQuickKey.ctrlD,
    TerminalQuickKey.ctrlL,
    TerminalQuickKey.ctrlZ,
    TerminalQuickKey.up,
    TerminalQuickKey.down,
    TerminalQuickKey.left,
    TerminalQuickKey.right,
    TerminalQuickKey.home,
    TerminalQuickKey.end,
    TerminalQuickKey.pageUp,
    TerminalQuickKey.pageDown,
    TerminalQuickKey.pipe,
    TerminalQuickKey.tilde,
    TerminalQuickKey.slash,
    TerminalQuickKey.dash,
  ];

  final TextEditingController _cmdCtrl = TextEditingController();
  final FocusNode _cmdFocus = FocusNode();

  final List<_TerminalTab> _tabs = [];
  int _activeTabIdx = 0;
  int _nextTabSeq = 1;
  List<String> _customSnippets = const [];
  double _fontSize = _defaultFontSize;
  bool _stickyCtrl = false;
  int? _handledOpenSeq;

  _TerminalTab get _activeTab => _tabs[_activeTabIdx];

  bool get _isMobilePlatform {
    if (kIsWeb) return false;
    return Platform.isAndroid || Platform.isIOS;
  }

  @override
  void initState() {
    super.initState();
    var initialCwd = '';
    String? initialCmd;
    final pending = widget.openDirRequest?.value;
    if (pending != null) {
      _handledOpenSeq = pending.seq;
      initialCwd = pending.dir.trim();
      initialCmd = readTerminalCommandRequest(pending);
    }
    _tabs.add(_createTab(cwd: initialCwd));
    if (initialCmd != null) {
      _enqueuePendingTabCommand(_activeTab, initialCmd);
    }
    widget.openDirRequest?.addListener(_onOpenDirRequest);
    unawaited(_loadPrefs());
    if (widget.isActiveTab && widget.hostConnected) {
      unawaited(_connectTab(_activeTab));
    }
  }

  @override
  void didUpdateWidget(covariant RemoteTerminalView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.openDirRequest, oldWidget.openDirRequest)) {
      oldWidget.openDirRequest?.removeListener(_onOpenDirRequest);
      widget.openDirRequest?.addListener(_onOpenDirRequest);
      _scheduleOpenDirCheck();
    }
    if (widget.wsUrl != oldWidget.wsUrl || widget.token != oldWidget.token) {
      for (final tab in _tabs) {
        tab.disconnect();
        tab.remoteOs = widget.hostOs.toLowerCase();
        tab.statusText = '未连接';
        if (widget.wsUrl != oldWidget.wsUrl) {
          tab.cwd = '';
          tab.terminal.write('\x1b[0m\x1b[H\x1b[2J\x1b[3J');
        }
      }
      if (mounted) setState(() {});
      if (widget.isActiveTab && widget.hostConnected) {
        unawaited(_connectTab(_activeTab));
      }
      return;
    }
    if (widget.hostOs.isNotEmpty) {
      for (final tab in _tabs) {
        if (tab.remoteOs.isEmpty) {
          tab.remoteOs = widget.hostOs.toLowerCase();
        }
      }
    }
    if (widget.isActiveTab &&
        widget.hostConnected &&
        (!oldWidget.isActiveTab || !oldWidget.hostConnected)) {
      final active = _activeTab;
      if (active.ws == null && !active.connecting) {
        unawaited(_connectTab(active));
      }
    }
  }

  @override
  void dispose() {
    widget.openDirRequest?.removeListener(_onOpenDirRequest);
    for (final tab in _tabs) {
      tab.dispose();
    }
    _cmdCtrl.dispose();
    _cmdFocus.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // Tabs
  // ---------------------------------------------------------------------------

  _TerminalTab _createTab({String cwd = ''}) {
    final seq = _nextTabSeq++;
    final tab = _TerminalTab(
      id: seq,
      label: '终端 $seq',
      remoteOs: widget.hostOs.toLowerCase(),
      cwd: cwd,
    );
    _wireTerminal(tab);
    return tab;
  }

  void _wireTerminal(_TerminalTab tab) {
    tab.terminal.onOutput = (data) => _onTerminalOutput(tab, data);
    tab.terminal.onResize = (cols, rows, _, __) => _scheduleResize(tab);
    tab.terminal.onPrivateOSC = (code, args) {
      if (code != '7') return;
      final dir = parseOsc7Cwd(args);
      if (dir == null || dir == tab.cwd) return;
      tab.cwd = dir;
      if (mounted && _tabs.contains(tab) && identical(tab, _activeTab)) {
        setState(() {});
      }
    };
  }

  void _addTerminalTab({String cwd = ''}) {
    if (_tabs.length >= _maxTabs) return;
    final tab = _createTab(cwd: cwd);
    setState(() {
      _tabs.add(tab);
      _activeTabIdx = _tabs.length - 1;
    });
    if (widget.hostConnected) {
      unawaited(_connectTab(tab));
    }
  }

  void _selectTab(int idx) {
    if (idx < 0 || idx >= _tabs.length) return;
    setState(() => _activeTabIdx = idx);
    final target = _tabs[idx];
    if (widget.hostConnected && target.ws == null && !target.connecting) {
      unawaited(_connectTab(target));
    }
  }

  void _closeTerminalTab(int idx) {
    if (_tabs.length <= 1 || idx < 0 || idx >= _tabs.length) return;
    final removed = _tabs[idx];
    removed.disconnect();
    setState(() {
      _tabs.removeAt(idx);
      if (idx < _activeTabIdx) {
        _activeTabIdx--;
      } else if (_activeTabIdx >= _tabs.length) {
        _activeTabIdx = _tabs.length - 1;
      }
    });
    // The TerminalView of the removed tab unmounts in the next frame.
    WidgetsBinding.instance.addPostFrameCallback((_) => removed.dispose());
    final active = _activeTab;
    if (widget.isActiveTab &&
        widget.hostConnected &&
        active.ws == null &&
        !active.connecting) {
      unawaited(_connectTab(active));
    }
  }

  // ---------------------------------------------------------------------------
  // Open-directory requests from the parent page
  // ---------------------------------------------------------------------------

  void _onOpenDirRequest() => _scheduleOpenDirCheck();

  void _scheduleOpenDirCheck() {
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _checkOpenDir());
    } else {
      _checkOpenDir();
    }
  }

  void _checkOpenDir() {
    if (!mounted) return;
    final req = widget.openDirRequest?.value;
    if (req == null || req.seq == _handledOpenSeq) return;
    _handledOpenSeq = req.seq;
    final pendingCmd = readTerminalCommandRequest(req);
    if (pendingCmd != null) {
      final cmd = normalizeTerminalInjectCommand(pendingCmd);
      if (cmd.isEmpty) return;
      final tab = _activeTab;
      final reqCwd = req.dir.trim();
      if (tab.ws != null && tab.ready) {
        _executeNormalizedTabCommand(tab, cmd, _sendInput);
      } else {
        if (!tab.connecting && tab.cwd.isEmpty && reqCwd.isNotEmpty) {
          tab.cwd = reqCwd;
        }
        _enqueuePendingTabCommand(tab, cmd);
        if (!tab.connecting && widget.hostConnected) {
          unawaited(_connectTab(tab));
        }
      }
      return;
    }
    _openDirectory(req.dir);
  }

  void _openDirectory(String rawDir) {
    final dir = rawDir.trim();
    if (dir.isEmpty) return;
    if (_tabs.length < _maxTabs) {
      _addTerminalTab(cwd: dir);
      return;
    }
    final tab = _activeTab;
    if (tab.ws != null && tab.ready) {
      final cmd = buildCdCommand(dir, remoteOs: tab.remoteOs, shell: tab.shellName);
      if (tab.isWindows) {
        tab.winLine.clear();
        tab.terminal.write('\r\n\x1b[2mPS> \x1b[0m$cmd\r\n');
      }
      _sendPayload(tab, {'type': 'input', 'data': cmd + submitTerminator(tab.remoteOs)});
      setState(() => tab.cwd = dir);
      _scheduleCwdRefresh(tab);
    } else {
      tab.disconnect();
      setState(() => tab.cwd = dir);
      if (widget.hostConnected) {
        unawaited(_connectTab(tab));
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Preferences
  // ---------------------------------------------------------------------------

  Future<void> _loadPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList(_snippetsPrefsKey);
      final size = prefs.getDouble(_fontSizePrefsKey);
      if (!mounted) return;
      setState(() {
        if (saved != null) _customSnippets = saved;
        if (size != null) {
          _fontSize = size.clamp(_minFontSize, _maxFontSize).toDouble();
        }
      });
    } catch (_) {}
  }

  Future<void> _saveSnippets(List<String> list) async {
    setState(() => _customSnippets = list);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_snippetsPrefsKey, list);
    } catch (_) {}
  }

  Future<void> _changeFontSize(double delta) async {
    final next = (_fontSize + delta).clamp(_minFontSize, _maxFontSize).toDouble();
    if (next == _fontSize) return;
    setState(() => _fontSize = next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_fontSizePrefsKey, next);
    } catch (_) {}
  }

  Future<void> _promptAddSnippet() async {
    final p = widget.palette;
    final ctrl = TextEditingController();
    final cmd = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: p.panel,
        title: Text('添加常用命令', style: TextStyle(fontSize: 15, color: p.text)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: TextStyle(fontFamily: 'monospace', fontSize: 13.5, color: p.text),
          decoration: InputDecoration(
            hintText: '如: journalctl --user -u vibehelper-host -n 40',
            hintStyle: TextStyle(color: p.muted, fontSize: 12),
          ),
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
    if (cmd == null || cmd.isEmpty) return;
    if (!_customSnippets.contains(cmd)) {
      await _saveSnippets([..._customSnippets, cmd]);
    }
  }

  Future<void> _confirmDeleteSnippet(String cmd) async {
    final p = widget.palette;
    HapticFeedback.mediumImpact();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: p.panel,
        title: Text('删除常用命令？', style: TextStyle(fontSize: 15, color: p.text)),
        content: Text(
          cmd,
          style: TextStyle(fontFamily: 'monospace', fontSize: 13, color: p.text),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) {
      await _saveSnippets(_customSnippets.where((c) => c != cmd).toList());
    }
  }

  // ---------------------------------------------------------------------------
  // Connection
  // ---------------------------------------------------------------------------

  void _writeNotice(_TerminalTab tab, String text, {String sgr = '33'}) {
    tab.terminal.write('\r\n\x1b[${sgr}m$text\x1b[0m\r\n');
  }

  Future<void> _connectTab(_TerminalTab tab) async {
    if (tab.connecting) return;
    final uri = buildTerminalWsUri(
      widget.wsUrl,
      token: widget.token,
      cwd: tab.cwd,
      cols: tab.terminal.viewWidth,
      rows: tab.terminal.viewHeight,
    );
    if (uri == null) {
      setState(() => tab.statusText = 'Host 地址无效');
      return;
    }

    tab.disconnect();
    final gen = ++tab.connectGen;
    setState(() {
      tab.connecting = true;
      tab.ready = false;
      tab.statusText = '正在连接终端...';
    });

    try {
      final pinnedClient = createPinnedHttpClient(
        pinnedCertSha256: widget.tlsCertSha256,
        connectionTimeout: const Duration(seconds: 6),
      );
      final token = widget.token.trim();
      final ws = await WebSocket.connect(
        uri.toString(),
        headers: token.isNotEmpty
            ? <String, dynamic>{'Authorization': 'Bearer $token'}
            : null,
        customClient: pinnedClient,
      ).timeout(const Duration(seconds: 6));
      if (!mounted || !_tabs.contains(tab) || gen != tab.connectGen) {
        await ws.close();
        return;
      }
      ws.pingInterval = const Duration(seconds: 10);
      tab.ws = ws;
      tab.wsSub = ws.listen(
        (raw) => _onServerData(tab, raw),
        onError: (Object err) {
          if (!mounted || !identical(tab.ws, ws)) return;
          _writeNotice(tab, '[终端连接错误: $err]', sgr: '31');
          tab.disconnect();
          setState(() => tab.statusText = '连接异常');
        },
        onDone: () {
          if (!mounted || !identical(tab.ws, ws)) return;
          tab.disconnect();
          setState(() => tab.statusText = '已断开');
        },
      );
      tab.pingTimer = Timer.periodic(const Duration(seconds: 25), (_) {
        _sendPayload(tab, {'type': 'ping'});
      });
    } catch (e) {
      if (!mounted || gen != tab.connectGen) return;
      _takePendingTabCommands(tab);
      _writeNotice(tab, '[无法连接远程终端: $e]', sgr: '31');
      setState(() {
        tab.connecting = false;
        tab.ready = false;
        tab.statusText = '连接失败';
      });
    }
  }

  void _onServerData(_TerminalTab tab, dynamic raw) {
    if (!mounted || raw is! String) return;
    Map<String, dynamic> decoded;
    try {
      final obj = jsonDecode(raw);
      if (obj is! Map<String, dynamic>) return;
      decoded = obj;
    } catch (_) {
      return;
    }
    final type = decoded['type'] as String? ?? '';
    switch (type) {
      case 'output':
        var data = (decoded['data'] as String?) ?? '';
        if (data.isEmpty) return;
        if (tab.isWindows) data = normalizePipedNewlines(data);
        tab.terminal.write(data);
        break;
      case 'ready':
        final wasReady = tab.everReady;
        setState(() {
          tab.connecting = false;
          tab.ready = true;
          tab.everReady = true;
          tab.shellName = (decoded['shell'] as String?) ?? 'shell';
          tab.remoteOs = ((decoded['os'] as String?) ?? tab.remoteOs).toLowerCase();
          final cwd = (decoded['cwd'] as String?) ?? '';
          if (cwd.isNotEmpty) tab.cwd = cwd;
          tab.statusText = '${tab.shellName} · 已连接';
          tab.winLine.clear();
        });
        if (wasReady) {
          _writeNotice(tab, '── 已连接新的 ${tab.shellName} 会话 ──', sgr: '2');
        }
        _sendResize(tab);
        final queued = _takePendingTabCommands(tab);
        for (final qCmd in queued) {
          _executeNormalizedTabCommand(tab, qCmd, _sendInput);
        }
        break;
      case 'exit':
        _writeNotice(tab, '[Shell 已退出 (code=${decoded['code']})，可点击「重开」]');
        setState(() {
          tab.ready = false;
          tab.statusText = 'Shell 已退出';
        });
        break;
      case 'error':
        _writeNotice(tab, '[错误: ${decoded['message'] ?? 'unknown'}]', sgr: '31');
        break;
      case 'cwd':
        final cwd = (decoded['cwd'] as String?) ?? '';
        final reqId = decoded['request_id']?.toString();
        if (cwd.isNotEmpty && cwd != tab.cwd) {
          setState(() => tab.cwd = cwd);
        }
        if (reqId != null && tab.cwdWaiters.containsKey(reqId)) {
          final c = tab.cwdWaiters.remove(reqId)!;
          if (!c.isCompleted) c.complete(tab.cwd);
        } else if (reqId == null) {
          for (final c in tab.cwdWaiters.values) {
            if (!c.isCompleted) c.complete(tab.cwd);
          }
          tab.cwdWaiters.clear();
        }
        break;
      default:
        break;
    }
  }

  void _sendPayload(_TerminalTab tab, Map<String, dynamic> payload) {
    final ws = tab.ws;
    if (ws == null) return;
    try {
      ws.add(jsonEncode(payload));
    } catch (_) {}
  }

  void _sendInput(_TerminalTab tab, String data) {
    if (data.isEmpty) return;
    if (tab.ws == null) {
      if (widget.hostConnected && !tab.connecting) {
        unawaited(_connectTab(tab));
      }
      return;
    }
    _sendPayload(tab, {'type': 'input', 'data': data});
    if (data.contains('\r') || data.contains('\n')) {
      _scheduleCwdRefresh(tab);
    }
  }

  void _scheduleResize(_TerminalTab tab) {
    tab.resizeDebounce?.cancel();
    tab.resizeDebounce = Timer(const Duration(milliseconds: 150), () => _sendResize(tab));
  }

  void _sendResize(_TerminalTab tab) {
    _sendPayload(tab, {
      'type': 'resize',
      'cols': tab.terminal.viewWidth,
      'rows': tab.terminal.viewHeight,
    });
  }

  /// Refreshes the cwd label shortly after a command was submitted.
  void _scheduleCwdRefresh(_TerminalTab tab) {
    tab.cwdRefreshDebounce?.cancel();
    tab.cwdRefreshDebounce = Timer(const Duration(milliseconds: 800), () {
      if (!mounted || !_tabs.contains(tab) || tab.ws == null) return;
      unawaited(_requestCwd(tab));
    });
  }

  /// Asks the host for the shell's live working directory (falls back to last known).
  Future<String> _requestCwd(_TerminalTab tab) async {
    if (tab.ws == null || !tab.ready) return tab.cwd;
    final id = 'cwd-${tab.id}-${++tab.cwdReqSeq}';
    final completer = Completer<String>();
    tab.cwdWaiters[id] = completer;
    _sendPayload(tab, {'type': 'get_cwd', 'request_id': id});
    try {
      return await completer.future.timeout(_cwdTimeout);
    } on TimeoutException {
      return tab.cwd;
    } finally {
      tab.cwdWaiters.remove(id);
    }
  }

  Future<void> _openFilesForActive() async {
    final cb = widget.onOpenFiles;
    if (cb == null) return;
    final cwd = await _requestCwd(_activeTab);
    if (!mounted) return;
    cb(cwd);
  }

  // ---------------------------------------------------------------------------
  // Input
  // ---------------------------------------------------------------------------

  void _onTerminalOutput(_TerminalTab tab, String data) {
    var out = data;
    if (_stickyCtrl && data.runes.length == 1) {
      final ctrl = applyStickyCtrl(data);
      if (ctrl != null) out = ctrl;
      if (mounted) setState(() => _stickyCtrl = false);
    }
    if (tab.isWindows) {
      _handleWindowsTyped(tab, out);
    } else {
      _sendInput(tab, out);
    }
  }

  /// Piped Windows shells have no PTY echo/line editing: edit the line locally.
  void _handleWindowsTyped(_TerminalTab tab, String data) {
    // Strip bracketed-paste markers and escape sequences (arrows etc. are unsupported).
    final cleaned = data
        .replaceAll('\x1b[200~', '')
        .replaceAll('\x1b[201~', '')
        .replaceAll(RegExp(r'\x1b(\[[0-?]*[ -/]*[@-~]|O.)?'), '')
        .replaceAll('\r\n', '\r')
        .replaceAll('\n', '\r');
    for (final rune in cleaned.runes) {
      final ch = String.fromCharCode(rune);
      if (rune == 0x0d) {
        final line = tab.winLine.toString();
        tab.winLine.clear();
        tab.terminal.write('\r\n');
        _sendInput(tab, '$line\r\n');
      } else if (rune == 0x7f || rune == 0x08) {
        final cur = tab.winLine.toString();
        if (cur.isNotEmpty) {
          final runes = cur.runes.toList()..removeLast();
          tab.winLine
            ..clear()
            ..write(String.fromCharCodes(runes));
          tab.terminal.write('\b \b');
        }
      } else if (rune == 0x03) {
        tab.winLine.clear();
        tab.terminal.write('^C\r\n');
        _sendPayload(tab, {'type': 'signal', 'signal': 'SIGINT'});
      } else if (rune == 0x15) {
        // Ctrl+U: clear line.
        final len = tab.winLine.length;
        tab.winLine.clear();
        if (len > 0) tab.terminal.write('\r\x1b[K');
      } else if (rune >= 0x20 || rune == 0x09) {
        tab.winLine.write(ch);
        tab.terminal.write(ch);
      }
    }
  }

  void _sendQuickKey(TerminalQuickKey key) {
    final tab = _activeTab;
    HapticFeedback.selectionClick();
    if (tab.isWindows) {
      final seq = quickKeySequence(key);
      if (key == TerminalQuickKey.ctrlC || seq.length == 1) {
        _handleWindowsTyped(tab, seq);
      }
      return;
    }
    _sendInput(tab, quickKeySequence(key, appCursorKeys: tab.terminal.cursorKeysMode));
  }

  Future<void> _sendCommand([String? overrideCmd]) async {
    final tab = _activeTab;
    final cmd = (overrideCmd ?? _cmdCtrl.text).trimRight();
    if (cmd.isEmpty) return;

    if (tab.ws == null) {
      await _connectTab(tab);
      if (tab.ws == null) return;
    }

    HapticFeedback.lightImpact();
    if (overrideCmd == null) {
      _cmdCtrl.clear();
    }
    _executeNormalizedTabCommand(tab, cmd, _sendInput);
  }

  void _stepHistory(int delta) {
    final tab = _activeTab;
    if (tab.history.isEmpty) return;
    var nextIdx = tab.historyIdx;
    if (nextIdx == -1) {
      if (delta < 0) {
        nextIdx = tab.history.length - 1;
      } else {
        return;
      }
    } else {
      nextIdx += delta;
    }

    if (nextIdx < 0) {
      nextIdx = 0;
    } else if (nextIdx >= tab.history.length) {
      tab.historyIdx = -1;
      _cmdCtrl.clear();
      return;
    }

    tab.historyIdx = nextIdx;
    final val = tab.history[nextIdx];
    _cmdCtrl.value = TextEditingValue(
      text: val,
      selection: TextSelection.collapsed(offset: val.length),
    );
  }

  void _toast(String msg) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(milliseconds: 1200)),
    );
  }

  Future<void> _copySelection() async {
    final tab = _activeTab;
    final sel = tab.controller.selection;
    if (sel == null) {
      _toast('请先长按终端选择文本');
      return;
    }
    final text = tab.terminal.buffer.getText(sel);
    await Clipboard.setData(ClipboardData(text: text));
    tab.controller.clearSelection();
    if (mounted) _toast('已复制');
  }

  Future<void> _pasteClipboard() async {
    final tab = _activeTab;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    if (text.isEmpty || !mounted) return;
    tab.terminal.paste(text);
  }

  void _clearScreen() {
    final tab = _activeTab;
    tab.controller.clearSelection();
    tab.terminal.write('\x1b[H\x1b[2J\x1b[3J');
    if (tab.isWindows) {
      tab.winLine.clear();
    } else if (tab.ready) {
      _sendInput(tab, '\x0c');
    }
  }

  void _restartShell() {
    final tab = _activeTab;
    if (tab.ws != null) {
      _sendPayload(tab, {'type': 'restart'});
    } else {
      unawaited(_connectTab(tab));
    }
  }

  void _sendActiveTerminalToAi({int maxLines = 60, bool preferSelection = true}) {
    final cb = widget.onSendToAi;
    if (cb == null) return;
    final tab = _activeTab;
    var snippet = '';
    if (preferSelection) {
      final sel = tab.controller.selection;
      if (sel != null) {
        final selected = tab.terminal.buffer.getText(sel).trim();
        if (selected.isNotEmpty) {
          final cleanShell = tab.shellName.trim();
          final cleanCwd = tab.cwd.trim();
          final meta = <String>[
            if (cleanShell.isNotEmpty) 'terminal ($cleanShell)',
            if (cleanCwd.isNotEmpty) 'cwd: $cleanCwd',
          ];
          final header = meta.isEmpty ? '' : '# ${meta.join(' ')}\n';
          final fence = selected.contains('```') ? '````' : '```';
          snippet = '${fence}text\n$header$selected\n$fence';
          tab.controller.clearSelection();
        }
      }
    }
    if (snippet.isEmpty) {
      snippet = extractTerminalTailForAi(
        tab.terminal,
        maxLines: maxLines,
        cwd: tab.cwd,
        shell: tab.shellName,
      );
    }
    if (snippet.isEmpty) {
      _toast('终端暂无内容可发送');
      return;
    }
    cb(snippet);
  }

  Future<void> _showSendToAiMenu(BuildContext btnCtx) async {
    final overlay = Overlay.of(btnCtx).context.findRenderObject() as RenderBox?;
    final box = btnCtx.findRenderObject() as RenderBox?;
    if (overlay == null || box == null) return;
    final pos = RelativeRect.fromRect(
      Rect.fromPoints(
        box.localToGlobal(Offset.zero, ancestor: overlay),
        box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: overlay),
      ),
      Offset.zero & overlay.size,
    );
    final lines = await showMenu<int>(
      context: btnCtx,
      position: pos,
      items: const [
        PopupMenuItem<int>(value: 30, child: Text('截取最近 30 行')),
        PopupMenuItem<int>(value: 60, child: Text('截取最近 60 行')),
        PopupMenuItem<int>(value: 120, child: Text('截取最近 120 行')),
      ],
    );
    if (!mounted || lines == null) return;
    _sendActiveTerminalToAi(maxLines: lines, preferSelection: false);
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final tab = _activeTab;
    final isWin = tab.isWindows;
    final theme = terminalThemeFor(p);
    final builtinCmds = isWin
        ? const ['dir', 'pwd', 'git status', 'ipconfig']
        : const ['ls -la', 'pwd', 'git status', 'nvidia-smi', 'df -h'];

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      child: Column(
        children: [
          _buildTabStrip(p, tab),
          const SizedBox(height: 6),
          _buildStatusBar(p, tab),
          const SizedBox(height: 6),
          _buildSnippetRow(p, builtinCmds),
          const SizedBox(height: 6),
          // Terminal viewport (one xterm per tab; IndexedStack keeps each laid out & sized).
          Expanded(
            child: Container(
              width: double.infinity,
              decoration: BoxDecoration(
                color: theme.background,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: p.isDark ? p.border : const Color(0xFFD0D7DE),
                ),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(13),
                child: IndexedStack(
                  index: _activeTabIdx,
                  sizing: StackFit.expand,
                  children: [
                    for (final t in _tabs)
                      TerminalView(
                        t.terminal,
                        key: ValueKey('vh-term-${t.id}'),
                        controller: t.controller,
                        theme: theme,
                        textStyle: TerminalStyle(fontSize: _fontSize),
                        padding: const EdgeInsets.all(6),
                        keyboardAppearance:
                            p.isDark ? Brightness.dark : Brightness.light,
                        deleteDetection: _isMobilePlatform,
                        cursorType: TerminalCursorType.block,
                      ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          _buildQuickKeyRow(p),
          const SizedBox(height: 6),
          _buildInputBar(p, tab, isWin),
        ],
      ),
    );
  }

  Widget _buildTabStrip(VibePalette p, _TerminalTab tab) {
    return SizedBox(
      height: 34,
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          for (int i = 0; i < _tabs.length; i++) ...[
            InkWell(
              borderRadius: BorderRadius.circular(999),
              onTap: () => _selectTab(i),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: i == _activeTabIdx ? p.accent : p.panel,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: i == _activeTabIdx ? p.accent : p.border),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: _tabs[i].ready
                            ? (i == _activeTabIdx ? Colors.white : p.success)
                            : p.muted,
                      ),
                    ),
                    const SizedBox(width: 5),
                    Text(
                      _tabs[i].label,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: i == _activeTabIdx ? Colors.white : p.text,
                      ),
                    ),
                    if (_tabs.length > 1) ...[
                      const SizedBox(width: 4),
                      GestureDetector(
                        onTap: () => _closeTerminalTab(i),
                        child: Icon(
                          Icons.close_rounded,
                          size: 13,
                          color: i == _activeTabIdx ? Colors.white70 : p.muted,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(width: 6),
          ],
          if (_tabs.length < _maxTabs)
            ActionChip(
              avatar: Icon(Icons.add_rounded, size: 14, color: p.accent),
              label: const Text('新终端', style: TextStyle(fontSize: 11.5)),
              visualDensity: VisualDensity.compact,
              backgroundColor: p.panel,
              side: BorderSide(color: p.border),
              onPressed: () => _addTerminalTab(),
            ),
          if (widget.onOpenFiles != null) ...[
            const SizedBox(width: 6),
            ActionChip(
              avatar: Icon(Icons.folder_open_rounded, size: 14, color: p.accent),
              label: const Text('文件', style: TextStyle(fontSize: 11.5)),
              visualDensity: VisualDensity.compact,
              backgroundColor: p.panel,
              side: BorderSide(color: p.border),
              onPressed: widget.hostConnected
                  ? () => unawaited(_openFilesForActive())
                  : null,
            ),
          ],
          if (widget.onSendToAi != null) ...[
            const SizedBox(width: 6),
            Builder(
              builder: (btnCtx) => Tooltip(
                message: '发送选中内容或最近输出给 AI（长按可选行数）',
                child: Material(
                  color: p.panel,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                    side: BorderSide(color: p.border),
                  ),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: () => _sendActiveTerminalToAi(),
                    onLongPress: () => unawaited(_showSendToAiMenu(btnCtx)),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 7,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.auto_awesome_rounded,
                            size: 14,
                            color: p.accent,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            '发给AI',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w500,
                              color: p.text,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildStatusBar(VibePalette p, _TerminalTab tab) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: p.panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: p.border),
      ),
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: tab.ready ? p.success : (tab.connecting ? p.warning : p.danger),
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  tab.statusText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: p.text,
                  ),
                ),
                if (tab.cwd.isNotEmpty)
                  Text(
                    tab.cwd,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10.5,
                      color: p.muted,
                      fontFamily: 'monospace',
                    ),
                  ),
              ],
            ),
          ),
          _iconBtn(p, Icons.text_decrease_rounded, '缩小字号',
              _fontSize > _minFontSize ? () => unawaited(_changeFontSize(-1)) : null),
          _iconBtn(p, Icons.text_increase_rounded, '放大字号',
              _fontSize < _maxFontSize ? () => unawaited(_changeFontSize(1)) : null),
          _iconBtn(p, Icons.cleaning_services_outlined, '清屏', _clearScreen),
          _iconBtn(p, Icons.restart_alt_rounded, '重开 Shell', _restartShell),
          _iconBtn(p, Icons.refresh_rounded, '重新连接',
              () => unawaited(_connectTab(tab))),
        ],
      ),
    );
  }

  Widget _buildSnippetRow(VibePalette p, List<String> builtinCmds) {
    return SizedBox(
      height: 34,
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          for (final cmd in _customSnippets)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => unawaited(_sendCommand(cmd)),
                onLongPress: () => unawaited(_confirmDeleteSnippet(cmd)),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: p.accent.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: p.accent.withValues(alpha: 0.45)),
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    cmd,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: p.accent,
                      fontFamily: 'monospace',
                    ),
                  ),
                ),
              ),
            ),
          for (final cmd in builtinCmds)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: ActionChip(
                label: Text(
                  cmd,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: p.text,
                    fontFamily: 'monospace',
                  ),
                ),
                backgroundColor: p.panel,
                side: BorderSide(color: p.border),
                visualDensity: VisualDensity.compact,
                onPressed: () => unawaited(_sendCommand(cmd)),
              ),
            ),
          ActionChip(
            avatar: Icon(Icons.bookmark_add_outlined, size: 14, color: p.accent),
            label: const Text('收藏', style: TextStyle(fontSize: 11.5)),
            backgroundColor: p.panel,
            side: BorderSide(color: p.border),
            visualDensity: VisualDensity.compact,
            onPressed: () => unawaited(_promptAddSnippet()),
          ),
        ],
      ),
    );
  }

  Widget _buildQuickKeyRow(VibePalette p) {
    return SizedBox(
      height: 32,
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          _keyCap(
            p,
            'Ctrl',
            () => setState(() => _stickyCtrl = !_stickyCtrl),
            highlighted: _stickyCtrl,
          ),
          for (final k in _quickKeys)
            _keyCap(
              p,
              k.label,
              () => _sendQuickKey(k),
              danger: k == TerminalQuickKey.ctrlC,
            ),
          _keyCap(p, '复制', () => unawaited(_copySelection()), icon: Icons.copy_rounded),
          _keyCap(p, '粘贴', () => unawaited(_pasteClipboard()),
              icon: Icons.content_paste_rounded),
        ],
      ),
    );
  }

  Widget _buildInputBar(VibePalette p, _TerminalTab tab, bool isWin) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: BoxDecoration(
        color: p.panel,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: p.border),
      ),
      child: Row(
        children: [
          IconButton(
            tooltip: '上一条命令',
            visualDensity: VisualDensity.compact,
            onPressed: tab.history.isNotEmpty ? () => _stepHistory(-1) : null,
            icon: Icon(Icons.keyboard_arrow_up_rounded, size: 20, color: p.muted),
          ),
          IconButton(
            tooltip: '下一条命令',
            visualDensity: VisualDensity.compact,
            onPressed: tab.history.isNotEmpty ? () => _stepHistory(1) : null,
            icon: Icon(Icons.keyboard_arrow_down_rounded, size: 20, color: p.muted),
          ),
          Text(
            isWin ? '> ' : r'$ ',
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: p.accent,
            ),
          ),
          Expanded(
            child: TextField(
              controller: _cmdCtrl,
              focusNode: _cmdFocus,
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => unawaited(_sendCommand()),
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 13.5,
                color: p.text,
              ),
              decoration: InputDecoration(
                hintText: '输入命令发送（支持中文输入法）...',
                hintStyle: TextStyle(fontSize: 13, color: p.muted),
                filled: false,
                fillColor: Colors.transparent,
                hoverColor: Colors.transparent,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
              ),
            ),
          ),
          InkWell(
            borderRadius: BorderRadius.circular(999),
            onTap: () => unawaited(_sendCommand()),
            child: Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: p.accent,
                shape: BoxShape.circle,
              ),
              child: const Icon(
                Icons.send_rounded,
                size: 18,
                color: Colors.white,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _keyCap(
    VibePalette p,
    String label,
    VoidCallback onTap, {
    bool highlighted = false,
    bool danger = false,
    IconData? icon,
  }) {
    final fg = highlighted ? Colors.white : (danger ? p.danger : p.text);
    final bg = highlighted
        ? p.accent
        : (danger ? p.danger.withValues(alpha: 0.12) : p.panel);
    final border = highlighted
        ? p.accent
        : (danger ? p.danger.withValues(alpha: 0.35) : p.border);
    return Padding(
      padding: const EdgeInsets.only(right: 5),
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minWidth: 34),
            padding: const EdgeInsets.symmetric(horizontal: 9),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: border),
            ),
            alignment: Alignment.center,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 13, color: fg),
                  const SizedBox(width: 3),
                ],
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: fg,
                    fontFamily: icon == null ? 'monospace' : null,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _iconBtn(
    VibePalette p,
    IconData icon,
    String tooltip,
    VoidCallback? onTap,
  ) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Icon(
            icon,
            size: 17,
            color: onTap == null ? p.muted.withValues(alpha: 0.4) : p.text,
          ),
        ),
      ),
    );
  }
}
