import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/app_settings.dart';
import '../../core/theme.dart';
import '../../protocol/messages.dart';
import '../connection/connection_controller.dart';
import '../windows/window_controller.dart';
import 'chat_sheets.dart';
import 'chat_turn_widgets.dart';
import 'window_content_controller.dart';

export 'chat_sheets.dart';
export 'vibe_markdown_view.dart';

/// Native mobile-style AI conversation reader with:
/// - Session / conversation switcher (Antigravity / WorkBuddy / Cursor / Claude Code / Codex)
/// - Remote Model Selector pill & sheet (`vh:select_model:<name>` / `vh:model_menu`)
/// - Agent Guidance & Slash Action Bar (Proceed/Accept, Reject, Continue, Remote Voice, /plan, /boost, /compact)
/// - Interactive multi-question cards (`ask_question`) with CDP or text-injection answer submission
/// - Rich Markdown rendering adapting to Light ("灵光") and Dark geek palettes
/// - Expandable/collapsible thinking, tool calls, and code diff cards
class NativeChatView extends ConsumerWidget {
  const NativeChatView({
    super.key,
    required this.contentState,
    required this.connected,
    this.onPullDraftToInput,
    this.compactHeader = false,
  });

  final WindowContentState contentState;
  final bool connected;
  final ValueChanged<String>? onPullDraftToInput;

  /// When `true` (e.g. inside MobileVibePage), hides the top session/model bar
  /// and guidance chips because sessions live in the Drawer and actions live in `+`.
  final bool compactHeader;

  Future<void> _sendQuickPrompt(
    BuildContext context,
    WidgetRef ref,
    String text, {
    bool autoSend = true,
  }) async {
    if (!connected) return;
    HapticFeedback.mediumImpact();
    if (!autoSend && onPullDraftToInput != null) {
      onPullDraftToInput!(text);
      return;
    }
    final winState = ref.read(windowControllerProvider);
    final selected = winState.selectedWindow;
    final res = await ref.read(hostActionProvider).injectText(
          text: text,
          targetWindowId: winState.selectedWindowId,
          targetWindowTitle: selected != null
              ? '[${selected.app}] ${selected.title}'
              : '当前焦点窗口',
          source: 'quick_command',
          autoEnter: true,
        );
    if (res != null && res.ok) {
      Future<void>.delayed(const Duration(milliseconds: 1200), () {
        unawaited(ref.read(windowContentProvider.notifier).fetchContent());
      });
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = VibeTheme.paletteOf(context);
    final settings = ref.watch(settingsProvider);
    final wsUri = Uri.tryParse(settings.wsUrl.trim());
    String hostHttpBase = '';
    if (wsUri != null && wsUri.host.isNotEmpty) {
      final httpScheme = wsUri.scheme == 'wss' ? 'https' : 'http';
      final httpPort =
          wsUri.hasPort ? wsUri.port : (httpScheme == 'https' ? 443 : 8765);
      hostHttpBase = Uri(
        scheme: httpScheme,
        host: wsUri.host,
        port: httpPort,
      ).toString();
    }
    final hostToken = settings.token.trim();
    final content = contentState.content;
    final sessions = content?.sessions ?? const <AgentSessionItem>[];
    final activeId = content?.activeSessionId;
    final activeSession =
        sessions.where((s) => s.id == activeId).firstOrNull ??
            (sessions.isNotEmpty ? sessions.first : null);

    final draftBox = (content != null && content.inputBoxes.isNotEmpty)
        ? content.inputBoxes.first
        : null;
    final blocks = content?.dialogBlocks ?? const <DialogBlockItem>[];
    final actions = ref.read(hostActionProvider);
    final targetWindowId = ref.watch(windowControllerProvider).selectedWindowId;

    String activeModel = cleanModelDisplay(content?.activeModel ?? '');
    if (activeModel.isEmpty) {
      for (final b in blocks.reversed) {
        if (b.model.isNotEmpty) {
          activeModel = cleanModelDisplay(b.model);
          break;
        }
      }
    }
    final availableModels = content?.availableModels ?? const <String>[];
    final pendingQuestions =
        content?.pendingQuestions ?? const <PendingQuestionItem>[];
    final pendingSig = pendingQuestions
        .map((q) => '${q.question}:${q.options.join(",")}')
        .join('|');
    final showPendingQuestions = connected &&
        pendingQuestions.isNotEmpty &&
        pendingSig != contentState.dismissedQuestionsSignature;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!compactHeader) ...[
          // 1. Session Switcher, Model Selector Pill & Quick Agent Action Buttons
          Container(
            margin: const EdgeInsets.only(bottom: 6),
            child: Row(
              children: [
                Expanded(
                  child: InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: (connected && sessions.isNotEmpty)
                        ? () => openSessionPickerSheet(
                            context, ref, sessions, activeId)
                        : null,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 9, vertical: 7),
                      decoration: BoxDecoration(
                        color: p.panel,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: p.border),
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.forum_outlined, size: 14, color: p.accent),
                          const SizedBox(width: 5),
                          if (activeSession != null) ...[
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 5, vertical: 1),
                              decoration: BoxDecoration(
                                color: p.accent.withValues(alpha: 0.16),
                                borderRadius: BorderRadius.circular(5),
                              ),
                              child: Text(
                                agentDisplayName(activeSession.agent),
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  color: p.accent,
                                ),
                              ),
                            ),
                            const SizedBox(width: 5),
                          ],
                          Expanded(
                            child: Text(
                              activeSession != null
                                  ? '${activeSession.title} (${activeSession.turnCount})'
                                  : (content?.windowTitle.isNotEmpty == true
                                      ? content!.windowTitle
                                      : '选择会话...'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: p.text,
                              ),
                            ),
                          ),
                          if (sessions.isNotEmpty)
                            Icon(Icons.expand_more_rounded,
                                size: 16, color: p.muted),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 5),
                InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: connected
                      ? () => openModelPickerSheet(
                            context,
                            ref,
                            activeModel,
                            availableModels,
                            targetWindowId,
                          )
                      : null,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
                    decoration: BoxDecoration(
                      color: p.panel,
                      borderRadius: BorderRadius.circular(10),
                      border:
                          Border.all(color: p.accent.withValues(alpha: 0.45)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.auto_awesome_rounded,
                            size: 13, color: p.accent),
                        const SizedBox(width: 4),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 96),
                          child: Text(
                            shortModelName(activeModel),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: p.accent,
                            ),
                          ),
                        ),
                        Icon(Icons.arrow_drop_down_rounded,
                            size: 15, color: p.muted),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 5),
                _actionIconBtn(
                  p: p,
                  icon: Icons.add_comment_outlined,
                  tooltip: '新建会话',
                  onTap: connected
                      ? () {
                          HapticFeedback.lightImpact();
                          ref
                              .read(windowContentProvider.notifier)
                              .startNewSession();
                        }
                      : null,
                ),
                const SizedBox(width: 4),
                _actionIconBtn(
                  p: p,
                  icon: Icons.stop_circle_outlined,
                  tooltip: '停止生成',
                  color: p.warning,
                  onTap: connected
                      ? () {
                          HapticFeedback.lightImpact();
                          actions.sendControlKey(
                            key: 'vh:interrupt',
                            targetWindowId: targetWindowId,
                          );
                        }
                      : null,
                ),
                if (content != null && content.fullText.isNotEmpty) ...[
                  const SizedBox(width: 4),
                  _actionIconBtn(
                    p: p,
                    icon: Icons.copy_all_rounded,
                    tooltip: '复制整个会话',
                    onTap: () {
                      Clipboard.setData(ClipboardData(text: content.fullText));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('已复制完整会话文本'),
                          duration: Duration(seconds: 1),
                        ),
                      );
                    },
                  ),
                ],
              ],
            ),
          ),

          // 1b. Agent Guidance & High-Frequency Action Bar
          Container(
            height: 30,
            margin: const EdgeInsets.only(bottom: 7),
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                _guidanceChip(
                  p: p,
                  icon: Icons.check_circle_outline_rounded,
                  label: '接受/Proceed',
                  color: p.success,
                  onTap: connected
                      ? () {
                          HapticFeedback.mediumImpact();
                          actions.sendControlKey(
                            key: 'vh:accept',
                            targetWindowId: targetWindowId,
                          );
                        }
                      : null,
                ),
                _guidanceChip(
                  p: p,
                  icon: Icons.cancel_outlined,
                  label: '拒绝/Reject',
                  color: p.danger,
                  onTap: connected
                      ? () {
                          HapticFeedback.lightImpact();
                          actions.sendControlKey(
                            key: 'vh:reject',
                            targetWindowId: targetWindowId,
                          );
                        }
                      : null,
                ),
                _guidanceChip(
                  p: p,
                  icon: Icons.play_arrow_rounded,
                  label: '继续生成',
                  color: p.accent,
                  onTap: connected
                      ? () => _sendQuickPrompt(context, ref, '继续')
                      : null,
                ),
                _guidanceChip(
                  p: p,
                  icon: Icons.mic_external_on_rounded,
                  label: '唤醒远端听写',
                  color: p.warning,
                  onTap: connected
                      ? () {
                          HapticFeedback.mediumImpact();
                          actions.sendControlKey(
                            key: 'vh:voice_dictate',
                            targetWindowId: targetWindowId,
                          );
                        }
                      : null,
                ),
                _guidanceChip(
                  p: p,
                  icon: Icons.graphic_eq_rounded,
                  label: '远端实时语音',
                  color: p.accent,
                  onTap: connected
                      ? () {
                          HapticFeedback.mediumImpact();
                          actions.sendControlKey(
                            key: 'vh:voice_live',
                            targetWindowId: targetWindowId,
                          );
                        }
                      : null,
                ),
                _guidanceChip(
                  p: p,
                  icon: Icons.route_outlined,
                  label: '/plan 规划',
                  onTap: connected
                      ? () => _sendQuickPrompt(context, ref, '/plan ',
                          autoSend: false)
                      : null,
                ),
                _guidanceChip(
                  p: p,
                  icon: Icons.rocket_launch_outlined,
                  label: '/boost 深度',
                  onTap: connected
                      ? () => _sendQuickPrompt(context, ref, '/boost ',
                          autoSend: false)
                      : null,
                ),
                _guidanceChip(
                  p: p,
                  icon: Icons.compress_rounded,
                  label: '/compact 压缩',
                  onTap: connected
                      ? () => _sendQuickPrompt(context, ref, '/compact')
                      : null,
                ),
                _guidanceChip(
                  p: p,
                  icon: Icons.flag_outlined,
                  label: '/goal 目标',
                  onTap: connected
                      ? () => _sendQuickPrompt(context, ref, '/goal ',
                          autoSend: false)
                      : null,
                ),
                _guidanceChip(
                  p: p,
                  icon: Icons.quiz_outlined,
                  label: '/grill-me 追问',
                  onTap: connected
                      ? () => _sendQuickPrompt(context, ref, '/grill-me ',
                          autoSend: false)
                      : null,
                ),
              ],
            ),
          ),
        ],

        // 2. Remote Input Box Draft Banner (desktop/expanded mode only; mobile composer syncs live)
        if (!compactHeader && draftBox != null && draftBox.text.trim().isNotEmpty)
          InkWell(
            borderRadius: BorderRadius.circular(11),
            onTap: onPullDraftToInput != null
                ? () => onPullDraftToInput!(draftBox.text)
                : null,
            child: Container(
              margin: const EdgeInsets.only(bottom: 7),
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
              decoration: BoxDecoration(
                color: p.accent.withValues(alpha: 0.11),
                borderRadius: BorderRadius.circular(11),
                border: Border.all(color: p.accent.withValues(alpha: 0.38)),
              ),
              child: Row(
                children: [
                  Icon(Icons.edit_note_rounded, size: 16, color: p.accent),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '远端输入框草稿: ${draftBox.text}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: p.text),
                    ),
                  ),
                  if (onPullDraftToInput != null)
                    Text(
                      '拉入',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: p.accent,
                      ),
                    ),
                ],
              ),
            ),
          ),

        // 3. Native Chat Message Stream
        Expanded(
          child: Container(
            decoration: compactHeader
                ? null
                : BoxDecoration(
                    color: p.chatCanvas,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: p.border),
                  ),
            child: blocks.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Text(
                        connected
                            ? (content?.note ??
                                '点击刷新，直接从本地存储读取 Antigravity / WorkBuddy / Cursor / Claude 完整会话\n（支持 Markdown 富文本渲染、代码块复制、模型切换、思考过程展开）')
                            : '请先点击顶部栏选择或连接被控端 (Host)',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: p.muted,
                          fontSize: 13,
                          height: 1.6,
                        ),
                      ),
                    ),
                  )
                : RefreshIndicator(
                    onRefresh: () =>
                        ref.read(windowContentProvider.notifier).fetchContent(),
                    child: ListView.builder(
                      reverse: true,
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: EdgeInsets.symmetric(
                        horizontal: compactHeader ? 6 : 10,
                        vertical: 8,
                      ),
                      itemCount: blocks.length,
                      itemBuilder: (ctx, revIdx) {
                        final block = blocks[blocks.length - 1 - revIdx];
                        return ChatTurnCard(
                          block: block,
                          hostHttpBase: hostHttpBase,
                          hostToken: hostToken,
                          onRunCode: connected
                              ? (code) => _sendQuickPrompt(context, ref, code,
                                  autoSend: false)
                              : null,
                        );
                      },
                    ),
                  ),
          ),
        ),

        // 4. Interactive Pending Multi-Question Card (ask_question)
        if (showPendingQuestions)
          PendingQuestionsCard(
            key: ValueKey(pendingSig),
            questions: pendingQuestions,
            targetWindowId: targetWindowId,
            onDismiss: () {
              ref
                  .read(windowContentProvider.notifier)
                  .dismissPendingQuestions(pendingSig);
            },
            onSubmitted: () {
              final notifier = ref.read(windowContentProvider.notifier);
              notifier.dismissPendingQuestions(pendingSig);
              Future<void>.delayed(const Duration(milliseconds: 1600), () {
                unawaited(notifier.fetchContent());
              });
              Future<void>.delayed(const Duration(milliseconds: 3600), () {
                unawaited(notifier.fetchContent());
              });
            },
          ),

        // 5. Agent Real-Time Approval / Running Status Banner
        if (connected &&
            content != null &&
            !showPendingQuestions &&
            content.agentStatus == 'waiting_approval')
          Container(
            margin: const EdgeInsets.only(top: 6),
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
            decoration: BoxDecoration(
              color: p.warning.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(11),
              border: Border.all(color: p.warning.withValues(alpha: 0.55)),
            ),
            child: Row(
              children: [
                Icon(Icons.notifications_active_rounded,
                    size: 16, color: p.warning),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    content.pendingApprovalText.isNotEmpty
                        ? content.pendingApprovalText
                        : 'Agent 等待确认操作',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: p.warning,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                InkWell(
                  borderRadius: BorderRadius.circular(7),
                  onTap: () {
                    HapticFeedback.mediumImpact();
                    actions.sendControlKey(
                      key: 'vh:accept',
                      targetWindowId: targetWindowId,
                    );
                  },
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                    decoration: BoxDecoration(
                      color: p.success.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(color: p.success),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.check_rounded, size: 13, color: p.success),
                        const SizedBox(width: 3),
                        Text(
                          '允许',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: p.success,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 5),
                InkWell(
                  borderRadius: BorderRadius.circular(7),
                  onTap: () {
                    HapticFeedback.lightImpact();
                    actions.sendControlKey(
                      key: 'vh:reject',
                      targetWindowId: targetWindowId,
                    );
                  },
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: p.danger.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(color: p.danger),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.close_rounded, size: 13, color: p.danger),
                        const SizedBox(width: 3),
                        Text(
                          '拒绝',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: p.danger,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          )
        else if (!compactHeader &&
            connected &&
            content != null &&
            content.agentStatus == 'working')
          Container(
            margin: const EdgeInsets.only(top: 6),
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
            decoration: BoxDecoration(
              color: p.accent.withValues(alpha: 0.11),
              borderRadius: BorderRadius.circular(11),
              border: Border.all(color: p.accent.withValues(alpha: 0.42)),
            ),
            child: Row(
              children: [
                const SizedBox(
                  width: 13,
                  height: 13,
                  child: CircularProgressIndicator(strokeWidth: 1.8),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    content.pendingApprovalText.isNotEmpty
                        ? content.pendingApprovalText
                        : 'Agent 正在实时思考与执行 (自动推送中)...',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: p.accent,
                    ),
                  ),
                ),
                InkWell(
                  borderRadius: BorderRadius.circular(6),
                  onTap: () {
                    HapticFeedback.lightImpact();
                    actions.sendControlKey(
                      key: 'vh:interrupt',
                      targetWindowId: targetWindowId,
                    );
                  },
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.stop_rounded, size: 14, color: p.warning),
                        const SizedBox(width: 2),
                        Text(
                          '停止',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: p.warning,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        const SizedBox(height: 4),
      ],
    );
  }

  Widget _guidanceChip({
    required VibePalette p,
    required IconData icon,
    required String label,
    Color? color,
    VoidCallback? onTap,
  }) {
    final c = color ?? p.text;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Material(
        color: color != null ? color.withValues(alpha: 0.12) : p.panel,
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: color != null ? color.withValues(alpha: 0.4) : p.border,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  icon,
                  size: 13.5,
                  color: onTap == null ? p.muted.withValues(alpha: 0.4) : c,
                ),
                const SizedBox(width: 4),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: onTap == null ? p.muted.withValues(alpha: 0.4) : c,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _actionIconBtn({
    required VibePalette p,
    required IconData icon,
    required String tooltip,
    VoidCallback? onTap,
    Color? color,
  }) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: p.panel,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.all(7),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: p.border),
            ),
            child: Icon(
              icon,
              size: 16,
              color: onTap == null
                  ? p.muted.withValues(alpha: 0.4)
                  : (color ?? p.text),
            ),
          ),
        ),
      ),
    );
  }
}
