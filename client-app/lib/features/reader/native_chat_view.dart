import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/app_settings.dart';
import '../../core/theme.dart';
import '../../protocol/messages.dart';
import '../connection/connection_controller.dart';
import '../miniapps/miniapp_runtime_controller.dart';
import '../terminal/terminal_helpers.dart';
import '../windows/window_controller.dart';
import 'chat_sheets.dart';
import 'chat_turn_widgets.dart';
import 'code_file_preview_sheet.dart';
import 'multi_window_agent_bar.dart';
import 'window_content_controller.dart';

export 'chat_sheets.dart';
export 'code_file_preview_sheet.dart';
export 'vibe_markdown_view.dart';

class _JumpLatestState {
  const _JumpLatestState({
    this.visible = false,
    this.unreadTurns = 0,
    this.hasStreamingUpdate = false,
  });

  final bool visible;
  final int unreadTurns;
  final bool hasStreamingUpdate;

  _JumpLatestState copyWith({
    bool? visible,
    int? unreadTurns,
    bool? hasStreamingUpdate,
  }) {
    return _JumpLatestState(
      visible: visible ?? this.visible,
      unreadTurns: unreadTurns ?? this.unreadTurns,
      hasStreamingUpdate: hasStreamingUpdate ?? this.hasStreamingUpdate,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is _JumpLatestState &&
        other.visible == visible &&
        other.unreadTurns == unreadTurns &&
        other.hasStreamingUpdate == hasStreamingUpdate;
  }

  @override
  int get hashCode => Object.hash(visible, unreadTurns, hasStreamingUpdate);
}

final Expando<void Function(String code, String? cwd)>
    _chatTerminalRunnerExpando =
    Expando<void Function(String code, String? cwd)>('_chatTerminalRunner');

/// Attaches a mobile remote-terminal runner callback to [view] via [Expando]
/// without altering [NativeChatView]'s AOT constructor or field layout.
NativeChatView withChatTerminalRunner(
  NativeChatView view,
  void Function(String code, String? cwd) onRunInTerminal,
) {
  _chatTerminalRunnerExpando[view] = onRunInTerminal;
  return view;
}

Future<void> _dispatchCodeBlockToTerminal(
  BuildContext context,
  WidgetRef ref,
  NativeChatView view,
  String rawCode, {
  String? projectPath,
}) async {
  if (!view.connected) return;
  final cmd = normalizeTerminalInjectCommand(rawCode);
  if (cmd.isEmpty) return;
  HapticFeedback.mediumImpact();

  final mobileRunner = _chatTerminalRunnerExpando[view];
  if (mobileRunner != null) {
    mobileRunner(cmd, projectPath);
    return;
  }

  // Desktop fallback (WindowContentPanel has no embedded RemoteTerminalView tab):
  // prefer an open terminal window on the Host if available.
  final winState = ref.read(windowControllerProvider);
  final selected = winState.selectedWindow;
  WindowInfo? termWin =
      (selected != null && selected.isTerminal) ? selected : null;
  if (termWin == null) {
    for (final w in winState.windows) {
      if (w.isTerminal) {
        termWin = w;
        break;
      }
    }
  }
  if (termWin != null) {
    final res = await ref.read(hostActionProvider).injectText(
          text: cmd,
          targetWindowId: termWin.id,
          targetWindowTitle: '[${termWin.app}] ${termWin.title}',
          source: 'code_block_terminal',
          autoEnter: true,
        );
    if (context.mounted && res != null && res.ok) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text('已注入终端窗口并执行：${termWin.title}'),
          duration: const Duration(milliseconds: 1500),
        ),
      );
    }
    return;
  }
  if (context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(
        content: Text('未检测到打开的远端终端窗口'),
        duration: Duration(milliseconds: 1600),
      ),
    );
  }
}

final Expando<VoidCallback> _searchFocusListenerExpando =
    Expando<VoidCallback>('search_focus_listener');
final Expando<bool> _searchHadFocusExpando =
    Expando<bool>('search_had_focus');

void _attachSearchFocusAutoCollapse(_NativeChatViewState state) {
  final prev = _searchFocusListenerExpando[state];
  if (prev != null) {
    state._searchFocus.removeListener(prev);
  }
  void onFocusChanged() {
    if (state._searchFocus.hasFocus) {
      _searchHadFocusExpando[state] = true;
      return;
    }
    if (state._searchOpen && _searchHadFocusExpando[state] == true) {
      _searchHadFocusExpando[state] = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (state.mounted &&
            state._searchOpen &&
            !state._searchFocus.hasFocus) {
          state._closeSearch();
        }
      });
    }
  }

  _searchFocusListenerExpando[state] = onFocusChanged;
  state._searchFocus.addListener(onFocusChanged);
}

void _detachSearchFocusAutoCollapse(_NativeChatViewState state) {
  final prev = _searchFocusListenerExpando[state];
  if (prev != null) {
    state._searchFocus.removeListener(prev);
    _searchFocusListenerExpando[state] = null;
  }
  _searchHadFocusExpando[state] = null;
}

void _openFavoritesFromChat(
  BuildContext context,
  _NativeChatViewState state, {
  required String hostHttpBase,
  required String hostToken,
  required String tlsCertSha256,
  String? currentProjectPath,
}) {
  unawaited(
    openFavoritePathsSheet(
      context,
      hostHttpBase: hostHttpBase,
      hostToken: hostToken,
      tlsCertSha256: tlsCertSha256,
      currentProjectPath: currentProjectPath,
      onQuoteToChat: (quote) {
        if (state.widget.onQuoteToChat != null) {
          state.widget.onQuoteToChat!(quote);
        } else if (state.widget.onPullDraftToInput != null) {
          state.widget.onPullDraftToInput!(quote);
        } else {
          Clipboard.setData(ClipboardData(text: quote));
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('已复制引用内容到剪贴板'),
                duration: Duration(milliseconds: 1200),
              ),
            );
          }
        }
      },
    ),
  );
}

Widget _buildChatFloatingButtons(
  BuildContext context,
  _NativeChatViewState state,
  VibePalette p, {
  required bool showSearchBtn,
  required bool showFavoritesBtn,
  required VoidCallback onOpenFavorites,
  bool showMiniAppsBtn = false,
  int runningMiniAppsCount = 0,
  VoidCallback? onOpenMiniApps,
}) {
  if (!showSearchBtn && !showFavoritesBtn && !showMiniAppsBtn) {
    return const SizedBox.shrink();
  }
  return Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      if (showSearchBtn)
        Tooltip(
          message: '搜索会话内容',
          child: Material(
            key: const ValueKey('vh_chat_search_fab'),
            color: p.panel.withValues(alpha: 0.88),
            shape: const CircleBorder(),
            elevation: 2,
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: state._toggleSearch,
              child: Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: p.border),
                ),
                child: Icon(
                  Icons.search_rounded,
                  size: 16,
                  color: p.muted,
                ),
              ),
            ),
          ),
        ),
      if (showSearchBtn && showFavoritesBtn) const SizedBox(height: 8),
      if (showFavoritesBtn)
        ValueListenableBuilder<List<Map<String, dynamic>>>(
          valueListenable: favoritePathsNotifier,
          builder: (_, items, __) {
            return Tooltip(
              message: '文件夹收藏',
              child: Material(
                key: const ValueKey('vh_chat_favorites_fab'),
                color: p.panel.withValues(alpha: 0.88),
                shape: const CircleBorder(),
                elevation: 2,
                child: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: onOpenFavorites,
                  child: Container(
                    padding: const EdgeInsets.all(7),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(color: p.border),
                    ),
                    child: Icon(
                      Icons.folder_open_rounded,
                      size: 16,
                      color: items.isNotEmpty ? p.accent : p.muted,
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      if (showMiniAppsBtn && (showSearchBtn || showFavoritesBtn))
        const SizedBox(height: 8),
      if (showMiniAppsBtn)
        Tooltip(
          message: '小程序与网页',
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Material(
                key: const ValueKey('vh_chat_miniapps_fab'),
                color: p.panel.withValues(alpha: 0.88),
                shape: const CircleBorder(),
                elevation: 2,
                child: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: onOpenMiniApps,
                  child: Container(
                    padding: const EdgeInsets.all(7),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(color: p.border),
                    ),
                    child: Icon(
                      Icons.apps_rounded,
                      size: 16,
                      color: runningMiniAppsCount > 0 ? p.accent : p.muted,
                    ),
                  ),
                ),
              ),
              if (runningMiniAppsCount > 0)
                Positioned(
                  right: -1,
                  top: -1,
                  child: IgnorePointer(
                    child: Container(
                      width: 9,
                      height: 9,
                      decoration: BoxDecoration(
                        color: p.success,
                        shape: BoxShape.circle,
                        border: Border.all(color: p.bg, width: 1.5),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
    ],
  );
}

/// Native mobile-style AI conversation reader with:
/// - Session / conversation switcher (Antigravity / WorkBuddy / Cursor / Claude Code / Codex)
/// - Remote Model Selector pill & sheet (`vh:select_model:<name>` / `vh:model_menu`)
/// - Agent Guidance & Slash Action Bar (Proceed/Accept, Reject, Continue, Remote Voice, /plan, /boost, /compact)
/// - Interactive multi-question cards (`ask_question`) with CDP or text-injection answer submission
/// - Rich Markdown rendering adapting to Light ("灵光") and Dark geek palettes
/// - Expandable/collapsible thinking, tool calls, and code diff cards
class NativeChatView extends ConsumerStatefulWidget {
  const NativeChatView({
    super.key,
    required this.contentState,
    required this.connected,
    this.onPullDraftToInput,
    this.onQuoteToChat,
    this.onOpenMiniApps,
    this.compactHeader = false,
    this.scrollToLatestSignal,
  });

  final WindowContentState contentState;
  final bool connected;
  final ValueChanged<String>? onPullDraftToInput;
  final ValueChanged<String>? onQuoteToChat;
  final VoidCallback? onOpenMiniApps;

  /// When `true` (e.g. inside MobileVibePage), hides the top session/model bar
  /// and guidance chips because sessions live in the Drawer and actions live in `+`.
  final bool compactHeader;

  /// Incrementing this listenable triggers a smooth jump to the latest message.
  final ValueListenable<int>? scrollToLatestSignal;

  @override
  ConsumerState<NativeChatView> createState() => _NativeChatViewState();
}

class _NativeChatViewState extends ConsumerState<NativeChatView> {
  static const double _showThresholdPx = 120.0;

  final ScrollController _scrollCtrl = ScrollController();
  final ValueNotifier<_JumpLatestState> _jumpState =
      ValueNotifier<_JumpLatestState>(const _JumpLatestState());
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  final Map<int, GlobalKey> _turnKeys = <int, GlobalKey>{};

  bool _searchOpen = false;
  String _searchQuery = '';
  int _activeMatchCursor = 0;

  String? _trackedSessionId;
  int _trackedBlockCount = 0;
  String _trackedLastBlockSig = '';

  static String _lastBlockSignature(List<DialogBlockItem> blocks) {
    if (blocks.isEmpty) return '';
    final b = blocks.last;
    return '${b.role}:${b.text.length}:${b.thinking.length}:${b.toolCalls.length}:${b.diffItems.length}';
  }

  @override
  void initState() {
    super.initState();
    final content = widget.contentState.content;
    final blocks = content?.dialogBlocks ?? const <DialogBlockItem>[];
    _trackedSessionId =
        content?.activeSessionId ?? widget.contentState.selectedSessionId;
    _trackedBlockCount = blocks.length;
    _trackedLastBlockSig = _lastBlockSignature(blocks);
    _scrollCtrl.addListener(_onScroll);
    widget.scrollToLatestSignal?.addListener(_onExternalScrollSignal);
    _attachSearchFocusAutoCollapse(this);
    unawaited(loadFavoritePaths(force: true));
  }

  @override
  void didUpdateWidget(covariant NativeChatView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scrollToLatestSignal != widget.scrollToLatestSignal) {
      oldWidget.scrollToLatestSignal?.removeListener(_onExternalScrollSignal);
      widget.scrollToLatestSignal?.addListener(_onExternalScrollSignal);
    }

    final content = widget.contentState.content;
    final blocks = content?.dialogBlocks ?? const <DialogBlockItem>[];
    final newSid =
        content?.activeSessionId ?? widget.contentState.selectedSessionId;
    final newSig = _lastBlockSignature(blocks);

    if (_trackedSessionId != null &&
        newSid != null &&
        newSid != _trackedSessionId) {
      _turnKeys.clear();
      _activeMatchCursor = 0;
      if (_searchOpen) {
        _searchOpen = false;
        _searchQuery = '';
        _searchCtrl.clear();
        _searchFocus.unfocus();
        _searchHadFocusExpando[this] = false;
      }
      _jumpState.value = const _JumpLatestState(visible: false);
      if (_scrollCtrl.hasClients && _scrollCtrl.offset > 0) {
        _scrollCtrl.jumpTo(0.0);
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _scrollCtrl.hasClients && _scrollCtrl.offset > 0) {
          _scrollCtrl.jumpTo(0.0);
        }
      });
    } else if (_scrollCtrl.hasClients &&
        _scrollCtrl.offset > _showThresholdPx) {
      final addedTurns =
          blocks.length > _trackedBlockCount ? blocks.length - _trackedBlockCount : 0;
      final streamChanged = addedTurns == 0 &&
          blocks.isNotEmpty &&
          newSig != _trackedLastBlockSig;
      if (addedTurns > 0 || streamChanged) {
        final cur = _jumpState.value;
        _jumpState.value = cur.copyWith(
          visible: true,
          unreadTurns: cur.unreadTurns + addedTurns,
          hasStreamingUpdate: cur.hasStreamingUpdate || streamChanged,
        );
      }
    }

    if (blocks.length < _turnKeys.length) {
      _turnKeys.removeWhere((idx, _) => idx >= blocks.length);
    }

    _trackedSessionId = newSid ?? _trackedSessionId;
    _trackedBlockCount = blocks.length;
    _trackedLastBlockSig = newSig;
  }

  GlobalKey _keyForBlock(int index) {
    return _turnKeys.putIfAbsent(index, GlobalKey.new);
  }

  List<int> _computeMatchedIndices(List<DialogBlockItem> blocks) {
    final q = _searchQuery.trim().toLowerCase();
    if (q.isEmpty || blocks.isEmpty) return const [];
    final out = <int>[];
    for (int i = 0; i < blocks.length; i++) {
      final b = blocks[i];
      if (b.text.toLowerCase().contains(q) ||
          b.thinking.toLowerCase().contains(q)) {
        out.add(i);
      }
    }
    return out;
  }

  void _toggleSearch() {
    HapticFeedback.selectionClick();
    if (_searchOpen) {
      _closeSearch();
    } else {
      _searchHadFocusExpando[this] = false;
      setState(() => _searchOpen = true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _searchFocus.requestFocus();
      });
    }
  }

  void _closeSearch() {
    _searchHadFocusExpando[this] = false;
    setState(() {
      _searchOpen = false;
      _searchQuery = '';
      _activeMatchCursor = 0;
      _searchCtrl.clear();
    });
    _searchFocus.unfocus();
  }

  void _onSearchQueryChanged(String value, List<DialogBlockItem> blocks) {
    setState(() {
      _searchQuery = value;
      final matches = _computeMatchedIndices(blocks);
      _activeMatchCursor = matches.isEmpty ? 0 : (matches.length - 1);
    });
    final matches = _computeMatchedIndices(blocks);
    if (matches.isNotEmpty) {
      _jumpToBlockIndex(matches[_activeMatchCursor], blocks.length);
    }
  }

  void _stepSearchMatch(int delta, List<DialogBlockItem> blocks) {
    final matches = _computeMatchedIndices(blocks);
    if (matches.isEmpty) return;
    HapticFeedback.selectionClick();
    final nextCursor =
        (_activeMatchCursor + delta + matches.length) % matches.length;
    setState(() => _activeMatchCursor = nextCursor);
    _jumpToBlockIndex(matches[nextCursor], blocks.length);
  }

  void _jumpToBlockIndex(int targetBlockIdx, int totalBlocks) {
    if (totalBlocks <= 0 || targetBlockIdx < 0 || targetBlockIdx >= totalBlocks) {
      return;
    }
    final existingCtx = _turnKeys[targetBlockIdx]?.currentContext;
    if (existingCtx != null) {
      unawaited(
        Scrollable.ensureVisible(
          existingCtx,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          alignment: 0.35,
        ),
      );
      return;
    }

    if (_scrollCtrl.hasClients) {
      final maxExt = _scrollCtrl.position.maxScrollExtent;
      final fraction = totalBlocks <= 1
          ? 0.0
          : (totalBlocks - 1 - targetBlockIdx) / (totalBlocks - 1);
      _scrollCtrl.jumpTo((maxExt * fraction).clamp(0.0, maxExt));
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _turnKeys[targetBlockIdx]?.currentContext;
      if (ctx != null) {
        unawaited(
          Scrollable.ensureVisible(
            ctx,
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOutCubic,
            alignment: 0.35,
          ),
        );
        return;
      }
      if (_scrollCtrl.hasClients) {
        final maxExt2 = _scrollCtrl.position.maxScrollExtent;
        final frac2 = totalBlocks <= 1
            ? 0.0
            : (totalBlocks - 1 - targetBlockIdx) / (totalBlocks - 1);
        _scrollCtrl.jumpTo((maxExt2 * frac2).clamp(0.0, maxExt2));
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final ctx2 = _turnKeys[targetBlockIdx]?.currentContext;
          if (ctx2 != null) {
            unawaited(
              Scrollable.ensureVisible(
                ctx2,
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOutCubic,
                alignment: 0.35,
              ),
            );
          }
        });
      }
    });
  }

  void _openFilePreview(
    BuildContext context, {
    required String hostHttpBase,
    required String hostToken,
    required String tlsCertSha256,
    required String rawTarget,
    String? baseDir,
  }) {
    final parsed = parseFileLinkTarget(rawTarget);
    if (parsed.path.isEmpty) return;
    unawaited(
      openCodeFilePreviewSheet(
        context,
        hostHttpBase: hostHttpBase,
        hostToken: hostToken,
        tlsCertSha256: tlsCertSha256,
        rawPath: parsed.path,
        baseDir: baseDir,
        startLine: parsed.startLine,
        endLine: parsed.endLine,
        onQuoteToChat: (quote) {
          if (widget.onQuoteToChat != null) {
            widget.onQuoteToChat!(quote);
          } else if (widget.onPullDraftToInput != null) {
            widget.onPullDraftToInput!(quote);
          } else {
            Clipboard.setData(ClipboardData(text: quote));
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('已复制引用内容到剪贴板'),
                  duration: Duration(milliseconds: 1200),
                ),
              );
            }
          }
        },
      ),
    );
  }

  void _onExternalScrollSignal() {
    unawaited(scrollToLatest(haptic: false));
  }

  void _onScroll() {
    if (!_scrollCtrl.hasClients) return;
    final offset = _scrollCtrl.offset;
    if (offset <= _showThresholdPx) {
      if (_jumpState.value.visible ||
          _jumpState.value.unreadTurns > 0 ||
          _jumpState.value.hasStreamingUpdate) {
        _jumpState.value = const _JumpLatestState(visible: false);
      }
    } else if (!_jumpState.value.visible) {
      _jumpState.value = _jumpState.value.copyWith(visible: true);
    }
  }

  Future<void> scrollToLatest({bool haptic = true}) async {
    _jumpState.value = const _JumpLatestState(visible: false);
    if (haptic) {
      HapticFeedback.selectionClick();
    }
    if (!_scrollCtrl.hasClients) return;
    if (_scrollCtrl.offset <= 1.0) {
      _scrollCtrl.jumpTo(0.0);
      return;
    }
    if (_scrollCtrl.offset > 1600.0) {
      _scrollCtrl.jumpTo(480.0);
    }
    await _scrollCtrl.animateTo(
      0.0,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
    if (mounted && _scrollCtrl.hasClients && _scrollCtrl.offset > 0.5) {
      _scrollCtrl.jumpTo(0.0);
    }
  }

  @override
  void dispose() {
    _detachSearchFocusAutoCollapse(this);
    _scrollCtrl.removeListener(_onScroll);
    widget.scrollToLatestSignal?.removeListener(_onExternalScrollSignal);
    _scrollCtrl.dispose();
    _jumpState.dispose();
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  Future<void> _sendQuickPrompt(
    BuildContext context,
    String text, {
    bool autoSend = true,
  }) async {
    if (!widget.connected) return;
    HapticFeedback.mediumImpact();
    if (!autoSend && widget.onPullDraftToInput != null) {
      widget.onPullDraftToInput!(text);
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
      unawaited(scrollToLatest(haptic: false));
      Future<void>.delayed(const Duration(milliseconds: 1200), () {
        if (!mounted) return;
        unawaited(ref.read(windowContentProvider.notifier).fetchContent());
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final contentState = widget.contentState;
    final connected = widget.connected;
    final compactHeader = widget.compactHeader;
    final onPullDraftToInput = widget.onPullDraftToInput;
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
    setActiveChatFavoriteBaseDir(activeSession?.projectPath);
    setActiveChatFavoriteHost(
      hostHttpBase: hostHttpBase,
      hostToken: hostToken,
      tlsCertSha256: settings.activeHost.tlsCertSha256,
    );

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
    final matchedBlockIndices =
        _searchOpen ? _computeMatchedIndices(blocks) : const <int>[];
    final clampedMatchCursor = matchedBlockIndices.isEmpty
        ? 0
        : _activeMatchCursor.clamp(0, matchedBlockIndices.length - 1);
    final activeMatchBlockIdx = matchedBlockIndices.isEmpty
        ? -1
        : matchedBlockIndices[clampedMatchCursor];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (connected) const MultiWindowAgentBar(),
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
                const SizedBox(width: 4),
                _actionIconBtn(
                  p: p,
                  icon: Icons.search_rounded,
                  tooltip: '搜索会话内容',
                  color: _searchOpen ? p.accent : null,
                  onTap: blocks.isNotEmpty ? _toggleSearch : null,
                ),
                const SizedBox(width: 4),
                _actionIconBtn(
                  p: p,
                  icon: Icons.folder_open_rounded,
                  tooltip: '文件夹收藏',
                  onTap: hostHttpBase.isNotEmpty
                      ? () => _openFavoritesFromChat(
                            context,
                            this,
                            hostHttpBase: hostHttpBase,
                            hostToken: hostToken,
                            tlsCertSha256: settings.activeHost.tlsCertSha256,
                            currentProjectPath: activeSession?.projectPath,
                          )
                      : null,
                ),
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
                      ? () => _sendQuickPrompt(context, '继续')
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
                      ? () => _sendQuickPrompt(context, '/plan ',
                          autoSend: false)
                      : null,
                ),
                _guidanceChip(
                  p: p,
                  icon: Icons.rocket_launch_outlined,
                  label: '/boost 深度',
                  onTap: connected
                      ? () => _sendQuickPrompt(context, '/boost ',
                          autoSend: false)
                      : null,
                ),
                _guidanceChip(
                  p: p,
                  icon: Icons.compress_rounded,
                  label: '/compact 压缩',
                  onTap: connected
                      ? () => _sendQuickPrompt(context, '/compact')
                      : null,
                ),
                _guidanceChip(
                  p: p,
                  icon: Icons.flag_outlined,
                  label: '/goal 目标',
                  onTap: connected
                      ? () => _sendQuickPrompt(context, '/goal ',
                          autoSend: false)
                      : null,
                ),
                _guidanceChip(
                  p: p,
                  icon: Icons.quiz_outlined,
                  label: '/grill-me 追问',
                  onTap: connected
                      ? () => _sendQuickPrompt(context, '/grill-me ',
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
                ? () => onPullDraftToInput(draftBox.text)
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

        // 2b. In-Chat Search Bar
        if (_searchOpen)
          Container(
            margin: const EdgeInsets.only(bottom: 7),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            decoration: BoxDecoration(
              color: p.panel,
              borderRadius: BorderRadius.circular(11),
              border: Border.all(color: p.accent.withValues(alpha: 0.45)),
            ),
            child: Row(
              children: [
                InkWell(
                  borderRadius: BorderRadius.circular(6),
                  onTap: _closeSearch,
                  child: Padding(
                    padding: const EdgeInsets.all(2),
                    child: Icon(Icons.search_rounded, size: 16, color: p.accent),
                  ),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: TextField(
                    controller: _searchCtrl,
                    focusNode: _searchFocus,
                    onChanged: (v) => _onSearchQueryChanged(v, blocks),
                    onSubmitted: (_) {
                      _stepSearchMatch(-1, blocks);
                      _searchFocus.requestFocus();
                    },
                    style: TextStyle(fontSize: 12.5, color: p.text),
                    decoration: InputDecoration(
                      isDense: true,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      filled: false,
                      contentPadding: const EdgeInsets.symmetric(vertical: 4),
                      hintText: '搜索当前会话内容...',
                      hintStyle: TextStyle(fontSize: 12, color: p.muted),
                    ),
                  ),
                ),
                if (_searchQuery.trim().isNotEmpty) ...[
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Text(
                      matchedBlockIndices.isEmpty
                          ? '0 / 0'
                          : '${clampedMatchCursor + 1} / ${matchedBlockIndices.length}',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        fontFamily: 'monospace',
                        color: matchedBlockIndices.isEmpty ? p.warning : p.accent,
                      ),
                    ),
                  ),
                  InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: matchedBlockIndices.isEmpty
                        ? null
                        : () {
                            _stepSearchMatch(-1, blocks);
                            _searchFocus.requestFocus();
                          },
                    child: Padding(
                      padding: const EdgeInsets.all(3),
                      child: Icon(
                        Icons.keyboard_arrow_up_rounded,
                        size: 18,
                        color: matchedBlockIndices.isEmpty ? p.muted : p.text,
                      ),
                    ),
                  ),
                  InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: matchedBlockIndices.isEmpty
                        ? null
                        : () {
                            _stepSearchMatch(1, blocks);
                            _searchFocus.requestFocus();
                          },
                    child: Padding(
                      padding: const EdgeInsets.all(3),
                      child: Icon(
                        Icons.keyboard_arrow_down_rounded,
                        size: 18,
                        color: matchedBlockIndices.isEmpty ? p.muted : p.text,
                      ),
                    ),
                  ),
                ],
                InkWell(
                  borderRadius: BorderRadius.circular(6),
                  onTap: _closeSearch,
                  child: Padding(
                    padding: const EdgeInsets.all(3),
                    child: Icon(Icons.clear_rounded, size: 17, color: p.muted),
                  ),
                ),
              ],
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
            child: Stack(
              fit: StackFit.expand,
              children: [
                GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: () {
                    if (_searchOpen) {
                      _closeSearch();
                    }
                  },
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
                          onRefresh: () => ref
                              .read(windowContentProvider.notifier)
                              .fetchContent(),
                          child: ListView.builder(
                            controller: _scrollCtrl,
                            reverse: true,
                            physics: const AlwaysScrollableScrollPhysics(),
                            padding: EdgeInsets.symmetric(
                              horizontal: compactHeader ? 6 : 10,
                              vertical: 8,
                            ),
                            itemCount: blocks.length,
                            itemBuilder: (ctx, revIdx) {
                              final blockIdx = blocks.length - 1 - revIdx;
                              final block = blocks[blockIdx];
                              return ChatTurnCard(
                                key: _keyForBlock(blockIdx),
                                block: block,
                                hostHttpBase: hostHttpBase,
                                hostToken: hostToken,
                                highlightQuery:
                                    _searchOpen ? _searchQuery.trim() : '',
                                isActiveSearchMatch:
                                    activeMatchBlockIdx == blockIdx,
                                onTapFileLink: hostHttpBase.isNotEmpty
                                    ? (rawTarget) => _openFilePreview(
                                          context,
                                          hostHttpBase: hostHttpBase,
                                          hostToken: hostToken,
                                          tlsCertSha256:
                                              settings.activeHost.tlsCertSha256,
                                          rawTarget: rawTarget,
                                          baseDir: activeSession?.projectPath,
                                        )
                                    : null,
                                onRunCode: connected
                                    ? (code) => unawaited(
                                          _dispatchCodeBlockToTerminal(
                                            context,
                                            ref,
                                            widget,
                                            code,
                                            projectPath:
                                                activeSession?.projectPath,
                                          ),
                                        )
                                    : null,
                              );
                            },
                          ),
                        ),
                ),
                if (compactHeader)
                  Positioned(
                    right: 10,
                    top: 6,
                    child: _buildChatFloatingButtons(
                      context,
                      this,
                      p,
                      showSearchBtn: !_searchOpen && blocks.isNotEmpty,
                      showFavoritesBtn: hostHttpBase.isNotEmpty,
                      onOpenFavorites: () => _openFavoritesFromChat(
                        context,
                        this,
                        hostHttpBase: hostHttpBase,
                        hostToken: hostToken,
                        tlsCertSha256: settings.activeHost.tlsCertSha256,
                        currentProjectPath: activeSession?.projectPath,
                      ),
                      showMiniAppsBtn: widget.onOpenMiniApps != null,
                      runningMiniAppsCount: ref.watch(
                        miniAppRuntimeProvider.select((r) => r.instances.length),
                      ),
                      onOpenMiniApps: widget.onOpenMiniApps,
                    ),
                  ),
                if (blocks.isNotEmpty)
                  Positioned(
                    right: 12,
                    bottom: 10,
                    child: _buildJumpToLatestButton(p),
                  ),
              ],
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

  Widget _buildJumpToLatestButton(VibePalette p) {
    return ValueListenableBuilder<_JumpLatestState>(
      valueListenable: _jumpState,
      builder: (context, st, _) {
        final hasNew = st.unreadTurns > 0 || st.hasStreamingUpdate;
        final label = st.unreadTurns > 0
            ? '${st.unreadTurns} 条新消息'
            : (st.hasStreamingUpdate ? '最新回复' : '最新消息');
        final bg = hasNew ? p.accent : p.panel.withValues(alpha: 0.95);
        final fg = hasNew ? Colors.white : p.text;
        final iconColor = hasNew ? Colors.white : p.accent;
        final borderColor = hasNew ? p.accent : p.border;

        return IgnorePointer(
          key: const ValueKey('vh_jump_latest_ignore'),
          ignoring: !st.visible,
          child: AnimatedSlide(
            offset: st.visible ? Offset.zero : const Offset(0, 0.35),
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            child: AnimatedOpacity(
              opacity: st.visible ? 1.0 : 0.0,
              duration: const Duration(milliseconds: 160),
              child: Tooltip(
                message: '直达最新消息',
                child: Material(
                  color: bg,
                  elevation: 4,
                  shadowColor: Colors.black.withValues(alpha: 0.25),
                  borderRadius: BorderRadius.circular(999),
                  child: InkWell(
                    key: const ValueKey('vh_jump_latest_btn'),
                    borderRadius: BorderRadius.circular(999),
                    onTap: st.visible ? () => unawaited(scrollToLatest()) : null,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 7),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: borderColor),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.arrow_downward_rounded,
                            size: 16,
                            color: iconColor,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            label,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: fg,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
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
