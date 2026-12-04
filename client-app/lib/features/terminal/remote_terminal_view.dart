import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/pinned_http_client.dart';
import '../../core/theme.dart';

class _TerminalTab {
  _TerminalTab({
    required this.id,
    required this.label,
    required this.remoteOs,
  });

  final int id;
  final String label;
  final ScrollController scrollCtrl = ScrollController();
  final List<String> history = [];

  WebSocket? ws;
  StreamSubscription<dynamic>? wsSub;
  bool connecting = false;
  bool ready = false;
  String shellName = 'terminal';
  String remoteOs;
  String cwd = '';
  String statusText = '未连接';
  String buffer = '';
  int historyIdx = -1;

  void disconnect() {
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
    scrollCtrl.dispose();
  }
}

/// Interactive multi-tab remote terminal backed by `/ws/terminal` with persisted snippets.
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
  });

  final String wsUrl;
  final String token;
  final String tlsCertSha256;
  final bool hostConnected;
  final bool isActiveTab;
  final String hostOs;
  final VibePalette palette;
  final void Function(String cwd)? onOpenFiles;

  @override
  State<RemoteTerminalView> createState() => _RemoteTerminalViewState();
}

class _RemoteTerminalViewState extends State<RemoteTerminalView> {
  static const int _maxBufferChars = 60000;
  static const int _maxTabs = 6;
  static const String _snippetsPrefsKey = 'vh_terminal_snippets_v1';
  static final RegExp _oscRe =
      RegExp(r'\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)');
  static final RegExp _csiRe = RegExp(r'\x1B\[[0-?]*[ -/]*[@-~]');
  static final RegExp _escSingleRe = RegExp(r'\x1B[@-Z\\-_]');

  final TextEditingController _cmdCtrl = TextEditingController();
  final FocusNode _cmdFocus = FocusNode();

  final List<_TerminalTab> _tabs = [];
  int _activeTabIdx = 0;
  int _nextTabSeq = 1;
  List<String> _customSnippets = const [];

  _TerminalTab get _activeTab => _tabs[_activeTabIdx];

  @override
  void initState() {
    super.initState();
    _tabs.add(
      _TerminalTab(
        id: _nextTabSeq++,
        label: '终端 1',
        remoteOs: widget.hostOs.toLowerCase(),
      ),
    );
    unawaited(_loadSnippets());
    if (widget.isActiveTab && widget.hostConnected) {
      unawaited(_connectTab(_activeTab));
    }
  }

  @override
  void didUpdateWidget(covariant RemoteTerminalView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.wsUrl != oldWidget.wsUrl || widget.token != oldWidget.token) {
      for (final tab in _tabs) {
        tab.disconnect();
        tab.buffer = '';
        tab.ready = false;
        tab.remoteOs = widget.hostOs.toLowerCase();
        tab.statusText = '未连接';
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
        (!oldWidget.isActiveTab ||
            (widget.hostConnected && !oldWidget.hostConnected))) {
      final active = _activeTab;
      if (active.ws == null && !active.connecting) {
        unawaited(_connectTab(active));
      }
    }
  }

  @override
  void dispose() {
    for (final tab in _tabs) {
      tab.dispose();
    }
    _cmdCtrl.dispose();
    _cmdFocus.dispose();
    super.dispose();
  }

  Future<void> _loadSnippets() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList(_snippetsPrefsKey);
      if (saved != null && mounted) {
        setState(() => _customSnippets = saved);
      }
    } catch (_) {}
  }

  Future<void> _saveSnippets(List<String> list) async {
    setState(() => _customSnippets = list);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_snippetsPrefsKey, list);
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
          style: TextStyle(
              fontFamily: 'monospace', fontSize: 13.5, color: p.text),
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

  void _addTerminalTab() {
    if (_tabs.length >= _maxTabs) return;
    final tab = _TerminalTab(
      id: _nextTabSeq++,
      label: '终端 $_nextTabSeq',
      remoteOs: widget.hostOs.toLowerCase(),
    );
    setState(() {
      _tabs.add(tab);
      _activeTabIdx = _tabs.length - 1;
    });
    if (widget.hostConnected) {
      unawaited(_connectTab(tab));
    }
  }

  void _closeTerminalTab(int idx) {
    if (_tabs.length <= 1 || idx < 0 || idx >= _tabs.length) return;
    final removed = _tabs.removeAt(idx);
    removed.dispose();
    setState(() {
      if (_activeTabIdx >= _tabs.length) {
        _activeTabIdx = _tabs.length - 1;
      }
    });
  }

  Uri? _buildTerminalWsUri() {
    final base = Uri.tryParse(widget.wsUrl.trim());
    if (base == null || base.host.isEmpty) return null;
    final token = widget.token.trim();
    return Uri(
      scheme: base.scheme == 'wss' ? 'wss' : 'ws',
      host: base.host,
      port: base.hasPort ? base.port : (base.scheme == 'wss' ? 443 : 8765),
      path: '/ws/terminal',
      queryParameters: token.isNotEmpty ? {'token': token} : null,
    );
  }

  String _stripAnsi(String raw) {
    return raw
        .replaceAll(_oscRe, '')
        .replaceAll(_csiRe, '')
        .replaceAll(_escSingleRe, '')
        .replaceAll('\x07', '')
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n');
  }

  void _appendOutput(_TerminalTab tab, String text) {
    final cleaned = _stripAnsi(text);
    if (cleaned.isEmpty || !mounted) return;
    setState(() {
      var next = tab.buffer + cleaned;
      if (next.length > _maxBufferChars) {
        next = next.substring(next.length - _maxBufferChars);
      }
      tab.buffer = next;
    });
    if (tab == _activeTab) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !tab.scrollCtrl.hasClients) return;
        tab.scrollCtrl.jumpTo(tab.scrollCtrl.position.maxScrollExtent);
      });
    }
  }

  Future<void> _connectTab(_TerminalTab tab) async {
    if (tab.connecting) return;
    final uri = _buildTerminalWsUri();
    if (uri == null) {
      setState(() => tab.statusText = 'Host 地址无效');
      return;
    }

    tab.disconnect();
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
      if (!mounted || !_tabs.contains(tab)) {
        await ws.close();
        return;
      }
      ws.pingInterval = const Duration(seconds: 10);
      tab.ws = ws;
      tab.wsSub = ws.listen(
        (raw) => _onServerData(tab, raw),
        onError: (Object err) {
          if (!mounted) return;
          setState(() {
            tab.ready = false;
            tab.connecting = false;
            tab.statusText = '连接异常';
          });
          _appendOutput(tab, '\n[终端连接错误: $err]\n');
          tab.ws = null;
        },
        onDone: () {
          if (!mounted) return;
          setState(() {
            tab.ready = false;
            tab.connecting = false;
            tab.statusText = '已断开';
          });
          tab.ws = null;
        },
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        tab.connecting = false;
        tab.ready = false;
        tab.statusText = '连接失败';
      });
      _appendOutput(tab, '\n[无法连接远程终端: $e]\n');
    }
  }

  void _onServerData(_TerminalTab tab, dynamic raw) {
    if (!mounted || raw is! String) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      final type = decoded['type'] as String? ?? '';
      if (type == 'ready') {
        setState(() {
          tab.connecting = false;
          tab.ready = true;
          tab.shellName = (decoded['shell'] as String?) ?? 'shell';
          tab.remoteOs = ((decoded['os'] as String?) ?? tab.remoteOs).toLowerCase();
          tab.cwd = (decoded['cwd'] as String?) ?? '';
          tab.statusText = '${tab.shellName} · 已连接';
        });
      } else if (type == 'output') {
        _appendOutput(tab, (decoded['data'] as String?) ?? '');
      } else if (type == 'exit') {
        final code = decoded['code'];
        _appendOutput(tab, '\n[Shell 已退出 (code=$code)，可点击重开]\n');
        setState(() => tab.ready = false);
      } else if (type == 'error') {
        _appendOutput(tab, '\n[错误: ${decoded['message'] ?? 'unknown'}]\n');
      }
    } catch (_) {}
  }

  void _sendPayload(_TerminalTab tab, Map<String, dynamic> payload) {
    final ws = tab.ws;
    if (ws == null) return;
    try {
      ws.add(jsonEncode(payload));
    } catch (_) {}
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
    if (tab.history.isEmpty || tab.history.last != cmd) {
      tab.history.add(cmd);
      if (tab.history.length > 100) {
        tab.history.removeAt(0);
      }
    }
    tab.historyIdx = -1;

    if (tab.remoteOs == 'windows') {
      _appendOutput(tab, '\nPS> $cmd\n');
    }
    _sendPayload(tab, {'type': 'input', 'data': '$cmd\n'});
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

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final tab = _activeTab;
    final isWin = tab.remoteOs == 'windows';
    final builtinCmds = isWin
        ? const ['dir', 'pwd', 'git status', 'ipconfig']
        : const ['ls -la', 'pwd', 'git status', 'nvidia-smi', 'df -h'];

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      child: Column(
        children: [
          // Multi-tab strip + File Manager shortcut
          SizedBox(
            height: 34,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                for (int i = 0; i < _tabs.length; i++) ...[
                  InkWell(
                    borderRadius: BorderRadius.circular(999),
                    onTap: () {
                      setState(() => _activeTabIdx = i);
                      final target = _tabs[i];
                      if (widget.hostConnected &&
                          target.ws == null &&
                          !target.connecting) {
                        unawaited(_connectTab(target));
                      }
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: i == _activeTabIdx ? p.accent : p.panel,
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                            color: i == _activeTabIdx ? p.accent : p.border),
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
                                  ? (i == _activeTabIdx
                                      ? Colors.white
                                      : p.success)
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
                                color: i == _activeTabIdx
                                    ? Colors.white70
                                    : p.muted,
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
                    onPressed: _addTerminalTab,
                  ),
                if (widget.onOpenFiles != null) ...[
                  const SizedBox(width: 6),
                  ActionChip(
                    avatar: Icon(Icons.folder_open_rounded,
                        size: 14, color: p.accent),
                    label: const Text('文件', style: TextStyle(fontSize: 11.5)),
                    visualDensity: VisualDensity.compact,
                    backgroundColor: p.panel,
                    side: BorderSide(color: p.border),
                    onPressed: widget.hostConnected
                        ? () => widget.onOpenFiles!(tab.cwd)
                        : null,
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 6),

          // Top Status & Actions Bar
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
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
                    color: tab.ready
                        ? p.success
                        : (tab.connecting ? p.warning : p.danger),
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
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
                _topBtn(p, '清屏', Icons.cleaning_services_outlined, () {
                  setState(() => tab.buffer = '');
                }),
                const SizedBox(width: 4),
                _topBtn(p, '重开', Icons.restart_alt_rounded, () {
                  if (tab.ws != null) {
                    _sendPayload(tab, {'type': 'restart'});
                  } else {
                    unawaited(_connectTab(tab));
                  }
                }),
                const SizedBox(width: 4),
                _topBtn(p, '重连', Icons.refresh_rounded, () {
                  unawaited(_connectTab(tab));
                }),
              ],
            ),
          ),
          const SizedBox(height: 6),

          // Quick & Custom Favorite Commands Bar
          SizedBox(
            height: 34,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ActionChip(
                    label: Text(
                      'Ctrl+C',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: p.danger,
                        fontFamily: 'monospace',
                      ),
                    ),
                    backgroundColor: p.danger.withValues(alpha: 0.12),
                    side: BorderSide(color: p.danger.withValues(alpha: 0.35)),
                    visualDensity: VisualDensity.compact,
                    onPressed: tab.ready
                        ? () {
                            HapticFeedback.mediumImpact();
                            _sendPayload(
                                tab, {'type': 'signal', 'signal': 'SIGINT'});
                          }
                        : null,
                  ),
                ),
                for (final cmd in _customSnippets)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => unawaited(_sendCommand(cmd)),
                      onLongPress: () => unawaited(
                        _saveSnippets(
                          _customSnippets.where((c) => c != cmd).toList(),
                        ),
                      ),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: p.accent.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                              color: p.accent.withValues(alpha: 0.45)),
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
                  avatar: Icon(Icons.bookmark_add_outlined,
                      size: 14, color: p.accent),
                  label: const Text('收藏', style: TextStyle(fontSize: 11.5)),
                  backgroundColor: p.panel,
                  side: BorderSide(color: p.border),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => unawaited(_promptAddSnippet()),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),

          // Terminal Viewport
          Expanded(
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFF0D1117),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: p.isDark ? p.border : const Color(0xFF30363D),
                ),
              ),
              child: SingleChildScrollView(
                controller: tab.scrollCtrl,
                child: SelectableText(
                  tab.buffer.isEmpty
                      ? (tab.ready
                          ? '远程 Shell 已就绪，在下方输入命令并发送...'
                          : '点击上方「重连」接入 Host 终端，或直接在下方输入命令发送')
                      : tab.buffer,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12.5,
                    height: 1.42,
                    color: Color(0xFFE6EDF3),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),

          // Bottom Command Input Bar
          Container(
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
                  icon: Icon(Icons.keyboard_arrow_up_rounded,
                      size: 20, color: p.muted),
                ),
                IconButton(
                  tooltip: '下一条命令',
                  visualDensity: VisualDensity.compact,
                  onPressed: tab.history.isNotEmpty ? () => _stepHistory(1) : null,
                  icon: Icon(Icons.keyboard_arrow_down_rounded,
                      size: 20, color: p.muted),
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
                      hintText: '输入 Shell 命令...',
                      hintStyle: TextStyle(fontSize: 13, color: p.muted),
                      filled: false,
                      fillColor: Colors.transparent,
                      hoverColor: Colors.transparent,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: 4, vertical: 8),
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
          ),
        ],
      ),
    );
  }

  Widget _topBtn(
    VibePalette p,
    String label,
    IconData icon,
    VoidCallback onTap,
  ) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
        decoration: BoxDecoration(
          color: p.panelAlt,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: p.border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: p.text),
            const SizedBox(width: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: p.text,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
