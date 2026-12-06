import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../core/theme.dart';
import '../../core/vibe_socket_client.dart';
import '../../protocol/messages.dart';
import 'prompt_templates.dart';

/// Locally staged image or file attachment awaiting send in the mobile composer.
class PendingAttachment {
  const PendingAttachment({
    required this.localPath,
    required this.filename,
    required this.kind,
  });

  final String localPath;
  final String filename;
  final String kind;
}

/// Greeting home screen displayed in the Chat tab when no blocks are loaded.
class MobileGreetingHome extends StatelessWidget {
  const MobileGreetingHome({
    super.key,
    required this.palette,
    required this.connected,
    required this.connPhase,
    required this.activeHostName,
    required this.sessions,
    required this.onSelectSession,
    required this.onFetchContent,
    required this.onSwitchTab,
  });

  final VibePalette palette;
  final bool connected;
  final ConnectionPhase connPhase;
  final String activeHostName;
  final List<AgentSessionItem> sessions;
  final void Function(String sessionId, {String? title}) onSelectSession;
  final VoidCallback onFetchContent;
  final ValueChanged<int> onSwitchTab;

  @override
  Widget build(BuildContext context) {
    final p = palette;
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
                onTap: () => onSelectSession(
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
                  onFetchContent();
                } else {
                  onSwitchTab(3);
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
              onTap: () => onSwitchTab(3),
            ),
            const SizedBox(height: 12),
            _buildGreetingCard(
              p: p,
              icon: Icons.screenshot_monitor_rounded,
              iconColor: const Color(0xFF10B981),
              title: '低延迟远程控屏与触控',
              subtitle: 'WS 极速流 / WebRTC 画面支持双指缩放与远程点击',
              highlight: connected,
              onTap: () => onSwitchTab(1),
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
}

/// Expandable `+` action drawer above the floating pill composer.
class MobilePlusToolsDrawer extends StatelessWidget {
  const MobilePlusToolsDrawer({
    super.key,
    required this.palette,
    required this.connected,
    required this.uploadingFile,
    required this.autoRefresh,
    required this.promptTemplates,
    required this.onPickAndUploadFile,
    required this.onOpenModelPicker,
    required this.onOpenUsageQuota,
    required this.onAccept,
    required this.onReject,
    required this.onContinue,
    required this.onToggleAutoRefresh,
    required this.onRefreshChat,
    required this.onOpenDevPorts,
    required this.onOpenGitChanges,
    required this.onInsertDraft,
    required this.onSendText,
    required this.onManageTemplates,
    required this.onSendControlKey,
  });

  final VibePalette palette;
  final bool connected;
  final bool uploadingFile;
  final bool autoRefresh;
  final List<PromptTemplate> promptTemplates;
  final VoidCallback? onPickAndUploadFile;
  final VoidCallback? onOpenModelPicker;
  final VoidCallback? onOpenUsageQuota;
  final VoidCallback? onAccept;
  final VoidCallback? onReject;
  final VoidCallback? onContinue;
  final VoidCallback? onToggleAutoRefresh;
  final VoidCallback? onRefreshChat;
  final VoidCallback? onOpenDevPorts;
  final VoidCallback? onOpenGitChanges;
  final ValueChanged<String> onInsertDraft;
  final ValueChanged<String> onSendText;
  final VoidCallback onManageTemplates;
  final void Function(String key, {List<String> modifiers}) onSendControlKey;

  @override
  Widget build(BuildContext context) {
    final p = palette;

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
                label: uploadingFile ? '上传中...' : '传图/文件',
                tintColor: p.accent,
                onTap: connected && !uploadingFile ? onPickAndUploadFile : null,
              ),
              const SizedBox(width: 7),
              primaryTile(
                icon: Icons.tune_rounded,
                label: '切换模型',
                tintColor: p.accent,
                onTap: connected ? onOpenModelPicker : null,
              ),
              const SizedBox(width: 7),
              primaryTile(
                icon: Icons.data_usage_rounded,
                label: '额度与用量',
                tintColor: p.accent,
                onTap: connected ? onOpenUsageQuota : null,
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
                onTap: connected ? onAccept : null,
              ),
              const SizedBox(width: 7),
              primaryTile(
                icon: Icons.close_rounded,
                label: '拒绝',
                tintColor: p.danger,
                semanticTint: true,
                onTap: connected ? onReject : null,
              ),
              const SizedBox(width: 7),
              primaryTile(
                icon: Icons.play_arrow_rounded,
                label: '继续',
                tintColor: p.accent,
                semanticTint: true,
                onTap: connected ? onContinue : null,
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
                onTap: connected ? onToggleAutoRefresh : null,
              ),
              const SizedBox(width: 7),
              primaryTile(
                icon: Icons.refresh_rounded,
                label: '刷新对话',
                tintColor: p.accent,
                onTap: connected ? onRefreshChat : null,
              ),
            ],
          ),
          const SizedBox(height: 7),
          Row(
            children: [
              primaryTile(
                icon: Icons.language_rounded,
                label: '端口预览',
                tintColor: p.accent,
                onTap: connected ? onOpenDevPorts : null,
              ),
              const SizedBox(width: 7),
              primaryTile(
                icon: Icons.difference_outlined,
                label: 'Git 变更',
                tintColor: p.accent,
                onTap: connected ? onOpenGitChanges : null,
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
                connected ? () => onInsertDraft('/plan ') : null,
              ),
              slashChip(
                '/boost',
                connected ? () => onInsertDraft('/boost ') : null,
              ),
              slashChip(
                '/compact',
                connected ? () => onSendText('/compact') : null,
              ),
              slashChip(
                '/goal',
                connected ? () => onInsertDraft('/goal ') : null,
              ),
              slashChip(
                '/grill-me',
                connected ? () => onInsertDraft('/grill-me ') : null,
              ),
              for (final tpl in promptTemplates)
                slashChip(
                  tpl.title,
                  () => tpl.autoSend
                      ? onSendText(tpl.content)
                      : onInsertDraft(tpl.content),
                ),
              slashChip('+ 管理指令', onManageTemplates),
            ],
          ),
          const SizedBox(height: 7),
          Row(
            children: [
              keyCap(
                label: 'Esc',
                color: p.warning,
                onTap: connected ? () => onSendControlKey('Escape') : null,
              ),
              const SizedBox(width: 7),
              keyCap(
                label: 'Ctrl+Z',
                onTap: connected
                    ? () => onSendControlKey('z', modifiers: const ['ctrl'])
                    : null,
              ),
              const SizedBox(width: 7),
              keyCap(
                label: 'Ctrl+C',
                onTap: connected
                    ? () => onSendControlKey('c', modifiers: const ['ctrl'])
                    : null,
              ),
              const SizedBox(width: 7),
              keyCap(
                label: 'Enter',
                onTap: connected ? () => onSendControlKey('Enter') : null,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Horizontal preview strip of staged image/file attachments above the composer.
class MobilePendingAttachmentsBar extends StatelessWidget {
  const MobilePendingAttachmentsBar({
    super.key,
    required this.palette,
    required this.attachments,
    required this.onRemove,
    this.onPreviewImage,
  });

  final VibePalette palette;
  final List<PendingAttachment> attachments;
  final ValueChanged<int> onRemove;
  final ValueChanged<PendingAttachment>? onPreviewImage;

  void _showLocalImagePreview(BuildContext context, PendingAttachment att) {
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

  @override
  Widget build(BuildContext context) {
    final p = palette;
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
              for (int i = 0; i < attachments.length; i++) ...[
                if (i > 0) const SizedBox(width: 8),
                if (attachments[i].kind == 'image')
                  Stack(
                    clipBehavior: Clip.none,
                    children: [
                      GestureDetector(
                        onTap: () {
                          if (onPreviewImage != null) {
                            onPreviewImage!(attachments[i]);
                          } else {
                            _showLocalImagePreview(context, attachments[i]);
                          }
                        },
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
                              File(attachments[i].localPath),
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
                          onTap: () => onRemove(i),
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
                        Icon(
                          Icons.insert_drive_file_outlined,
                          size: 15,
                          color: p.accent,
                        ),
                        const SizedBox(width: 5),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 140),
                          child: Text(
                            attachments[i].filename,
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
                          onTap: () => onRemove(i),
                          child: Padding(
                            padding: const EdgeInsets.all(2),
                            child: Icon(
                              Icons.close_rounded,
                              size: 14,
                              color: p.muted,
                            ),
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
}

/// Auto-scrolling multi-line input field for the mobile composer pill.
///
/// Ensures live voice recognition / dictation text that overflows [maxLines]
/// stays scrolled to the bottom so the newest recognized words are visible.
class MobileComposerTextField extends StatefulWidget {
  const MobileComposerTextField({
    super.key,
    required this.controller,
    required this.focusNode,
    this.scrollController,
    this.onChanged,
    this.onSubmitted,
    required this.hintText,
    this.style,
    this.hintStyle,
    this.forceFollowLatest = false,
    this.minLines = 1,
    this.maxLines = 4,
    this.contentPadding = const EdgeInsets.symmetric(horizontal: 4, vertical: 9),
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final ScrollController? scrollController;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final String hintText;
  final TextStyle? style;
  final TextStyle? hintStyle;
  final bool forceFollowLatest;
  final int minLines;
  final int maxLines;
  final EdgeInsetsGeometry contentPadding;

  @override
  State<MobileComposerTextField> createState() =>
      _MobileComposerTextFieldState();
}

class _MobileComposerTextFieldState extends State<MobileComposerTextField> {
  ScrollController? _ownedScrollCtrl;
  String _lastText = '';
  bool _userDragging = false;
  int _scrollSeq = 0;

  ScrollController get _effectiveScrollCtrl =>
      widget.scrollController ?? (_ownedScrollCtrl ??= ScrollController());

  @override
  void initState() {
    super.initState();
    _lastText = widget.controller.text;
    widget.controller.addListener(_onControllerChanged);
    if (_lastText.isNotEmpty &&
        (widget.forceFollowLatest || !widget.focusNode.hasFocus)) {
      _scheduleScrollToLatest();
    }
  }

  @override
  void didUpdateWidget(covariant MobileComposerTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      _lastText = widget.controller.text;
      widget.controller.addListener(_onControllerChanged);
    }
    if (!oldWidget.forceFollowLatest &&
        widget.forceFollowLatest &&
        widget.controller.text.isNotEmpty) {
      _scheduleScrollToLatest();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    _ownedScrollCtrl?.dispose();
    super.dispose();
  }

  static int _commonSuffixLength(String a, String b) {
    final maxLen = math.min(a.length, b.length);
    int matched = 0;
    while (matched < maxLen &&
        a.codeUnitAt(a.length - 1 - matched) ==
            b.codeUnitAt(b.length - 1 - matched)) {
      matched++;
    }
    return matched;
  }

  void _onControllerChanged() {
    final value = widget.controller.value;
    final text = value.text;
    if (text == _lastText) return;
    final oldText = _lastText;
    _lastText = text;
    if (text.isEmpty || _userDragging) return;

    final sel = value.selection;
    final comp = value.composing;
    final unfocused = !widget.focusNode.hasFocus;
    final cursorAtEnd = !sel.isValid ||
        sel.extentOffset < 0 ||
        sel.extentOffset >= text.length - 1;
    final composingAtEnd =
        comp.isValid && !comp.isCollapsed && comp.end >= text.length - 1;
    final suffixLen = _commonSuffixLength(oldText, text);
    final tailChanged = suffixLen <= 6;

    if (widget.forceFollowLatest ||
        unfocused ||
        cursorAtEnd ||
        composingAtEnd ||
        tailChanged) {
      _scheduleScrollToLatest();
    }
  }

  void _jumpToMaxExtent(int seq) {
    if (!mounted || seq != _scrollSeq || _userDragging) return;
    final ctrl = _effectiveScrollCtrl;
    if (!ctrl.hasClients) return;
    final maxExt = ctrl.position.maxScrollExtent;
    if (maxExt > 0 && (ctrl.offset - maxExt).abs() > 0.5) {
      ctrl.jumpTo(maxExt);
    }
  }

  void _scheduleScrollToLatest() {
    final seq = ++_scrollSeq;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _jumpToMaxExtent(seq);
      // Run after EditableTextState._showCaretOnScreen's own post-frame callback
      // so IME composing updates with selection pinned at start stay at bottom.
      unawaited(Future<void>.microtask(() => _jumpToMaxExtent(seq)));
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _jumpToMaxExtent(seq);
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final scrollCtrl = _effectiveScrollCtrl;
    return NotificationListener<UserScrollNotification>(
      onNotification: (notification) {
        final dragging = notification.direction != ScrollDirection.idle;
        if (dragging) {
          _scrollSeq++;
        }
        _userDragging = dragging;
        return false;
      },
      child: Scrollbar(
        controller: scrollCtrl,
        thickness: 2.5,
        radius: const Radius.circular(2),
        child: TextField(
          controller: widget.controller,
          focusNode: widget.focusNode,
          scrollController: scrollCtrl,
          enabled: true,
          minLines: widget.minLines,
          maxLines: widget.maxLines,
          textInputAction: TextInputAction.send,
          onChanged: widget.onChanged,
          onSubmitted: widget.onSubmitted,
          style: widget.style,
          decoration: InputDecoration(
            hintText: widget.hintText,
            hintStyle: widget.hintStyle,
            filled: false,
            fillColor: Colors.transparent,
            hoverColor: Colors.transparent,
            border: InputBorder.none,
            enabledBorder: InputBorder.none,
            focusedBorder: InputBorder.none,
            isDense: true,
            contentPadding: widget.contentPadding,
          ),
        ),
      ),
    );
  }
}

/// Collapsible queued-messages panel docked above the floating pill composer.
class MobileQueuePanel extends StatelessWidget {
  const MobileQueuePanel({
    super.key,
    required this.palette,
    required this.queue,
    required this.expanded,
    required this.onToggleExpanded,
    required this.onInterruptAgent,
    required this.onInterruptAndSteer,
    required this.onRemoveQueued,
  });

  final VibePalette palette;
  final List<String> queue;
  final bool expanded;
  final VoidCallback onToggleExpanded;
  final VoidCallback onInterruptAgent;
  final ValueChanged<String> onInterruptAndSteer;
  final ValueChanged<String> onRemoveQueued;

  @override
  Widget build(BuildContext context) {
    final p = palette;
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
              onTap: onToggleExpanded,
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                child: Row(
                  children: [
                    Icon(
                      Icons.playlist_play_rounded,
                      size: 16,
                      color: p.accent,
                    ),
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
                      onTap: onInterruptAgent,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 3),
                        margin: const EdgeInsets.only(right: 6),
                        decoration: BoxDecoration(
                          color: p.warning.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(7),
                          border: Border.all(
                            color: p.warning.withValues(alpha: 0.5),
                          ),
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
                      expanded
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                      size: 18,
                      color: p.muted,
                    ),
                  ],
                ),
              ),
            ),
            if (expanded) ...[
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
                          onTap: () => onInterruptAndSteer(queue[idx]),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 7, vertical: 3),
                            decoration: BoxDecoration(
                              color: p.accent.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(7),
                              border: Border.all(
                                color: p.accent.withValues(alpha: 0.45),
                              ),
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
                            HapticFeedback.lightImpact();
                            onRemoveQueued(queue[idx]);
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
}
