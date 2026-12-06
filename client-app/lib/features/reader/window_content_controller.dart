import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/app_settings.dart';
import '../../core/vibe_socket_client.dart';
import '../../protocol/messages.dart';
import '../connection/connection_controller.dart';
import '../windows/window_controller.dart';
import 'chat_cache_store.dart';

class WindowContentState {
  const WindowContentState({
    this.isLoadingContent = false,
    this.isLoadingSnapshot = false,
    this.autoRefresh = false,
    this.methodMode = 'auto', // 'auto' (transcript+uia) | 'transcript' | 'uia'
    this.selectedSessionId,
    this.awaitingNewSession = false,
    this.previousSessionIdBeforeNew,
    this.dismissedQuestionsSignature,
    this.content,
    this.snapshotBytes,
    this.snapshotWidth = 1280,
    this.snapshotHeight = 720,
    this.snapshotElapsedMs = 0,
    this.unreadCounts = const <String, int>{},
    this.error,
  });

  final bool isLoadingContent;
  final bool isLoadingSnapshot;
  final bool autoRefresh;
  final String methodMode;
  final String? selectedSessionId;
  final bool awaitingNewSession;
  final String? previousSessionIdBeforeNew;
  final String? dismissedQuestionsSignature;
  final WindowContentMessage? content;
  final Uint8List? snapshotBytes;
  final int snapshotWidth;
  final int snapshotHeight;
  final int snapshotElapsedMs;
  final Map<String, int> unreadCounts;
  final String? error;

  int get totalUnreadSessions => unreadCounts.length;

  int unreadFor(String sessionId) => unreadCounts[sessionId] ?? 0;

  double get snapshotAspectRatio =>
      snapshotHeight > 0 ? (snapshotWidth / snapshotHeight) : (16 / 9);

  WindowContentState copyWith({
    bool? isLoadingContent,
    bool? isLoadingSnapshot,
    bool? autoRefresh,
    String? methodMode,
    String? selectedSessionId,
    bool clearSelectedSession = false,
    bool? awaitingNewSession,
    String? previousSessionIdBeforeNew,
    bool clearPreviousSessionId = false,
    String? dismissedQuestionsSignature,
    bool clearDismissedQuestions = false,
    WindowContentMessage? content,
    bool clearContent = false,
    Uint8List? snapshotBytes,
    bool clearSnapshot = false,
    int? snapshotWidth,
    int? snapshotHeight,
    int? snapshotElapsedMs,
    Map<String, int>? unreadCounts,
    String? error,
    bool clearError = false,
  }) {
    return WindowContentState(
      isLoadingContent: isLoadingContent ?? this.isLoadingContent,
      isLoadingSnapshot: isLoadingSnapshot ?? this.isLoadingSnapshot,
      autoRefresh: autoRefresh ?? this.autoRefresh,
      methodMode: methodMode ?? this.methodMode,
      selectedSessionId: clearSelectedSession
          ? null
          : (selectedSessionId ?? this.selectedSessionId),
      awaitingNewSession: awaitingNewSession ?? this.awaitingNewSession,
      previousSessionIdBeforeNew: clearPreviousSessionId
          ? null
          : (previousSessionIdBeforeNew ?? this.previousSessionIdBeforeNew),
      dismissedQuestionsSignature: clearDismissedQuestions
          ? null
          : (dismissedQuestionsSignature ?? this.dismissedQuestionsSignature),
      content: clearContent ? null : (content ?? this.content),
      snapshotBytes:
          clearSnapshot ? null : (snapshotBytes ?? this.snapshotBytes),
      snapshotWidth: snapshotWidth ?? this.snapshotWidth,
      snapshotHeight: snapshotHeight ?? this.snapshotHeight,
      snapshotElapsedMs: snapshotElapsedMs ?? this.snapshotElapsedMs,
      unreadCounts: unreadCounts ?? this.unreadCounts,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

final Expando<Set<String>> _excludedNewSessionIdsExpando =
    Expando<Set<String>>('_excludedNewSessionIds');
final Expando<int> _sessionIntentGenExpando =
    Expando<int>('_sessionIntentGen');

int _readSessionIntentGen(WindowContentController ctrl) =>
    _sessionIntentGenExpando[ctrl] ?? 0;

int _bumpSessionIntentGen(WindowContentController ctrl) {
  final next = _readSessionIntentGen(ctrl) + 1;
  _sessionIntentGenExpando[ctrl] = next;
  return next;
}

class WindowContentController extends StateNotifier<WindowContentState> {
  WindowContentController(this._ref) : super(const WindowContentState()) {
    _msgSub = _client.messages.listen(_onPushedHostMessage);
    unawaited(_ensureReadMarksLoaded());
    unawaited(_hydrateInitialCache());
    _ref.listen<String>(
      settingsProvider.select((s) => s.activeHost.id),
      (prev, next) {
        if (prev == next) return;
        unawaited(_onActiveHostChanged(next));
      },
    );
    // Automatically clear old view and refresh both content & snapshot whenever target window changes
    _ref.listen<String?>(
      windowControllerProvider.select((s) => s.selectedWindowId),
      (prev, next) {
        if (prev == next) return;
        if (prev == null && next != null) {
          // Keep startup-hydrated cache on screen while checking for delta updates.
          if (_client.snapshot.isConnected) {
            unawaited(fetchContent(resetSession: true));
            unawaited(fetchSnapshot());
          }
          return;
        }
        if (next == null && !_client.snapshot.isConnected) {
          return;
        }
        _excludedNewSessionIdsExpando[this] = null;
        _bumpSessionIntentGen(this);
        state = state.copyWith(
          clearSelectedSession: true,
          awaitingNewSession: false,
          clearPreviousSessionId: true,
          clearDismissedQuestions: true,
          clearContent: true,
          clearSnapshot: true,
          clearError: true,
        );
        if (_client.snapshot.isConnected) {
          unawaited(fetchContent(resetSession: true));
          unawaited(fetchSnapshot());
        }
      },
    );
  }

  static const String _readMarksPrefKey = 'vh_session_read_marks_v1';

  final Ref _ref;
  final ChatCacheStore _cacheStore = ChatCacheStore();
  final Map<String, ({int turnCount, String updatedAt})> _readMarks = {};
  final Set<String> _baselineInitializedHosts = {};
  final Set<String> _deletedSessionIds = <String>{};
  bool _readMarksLoaded = false;
  Future<void>? _readMarksLoadFuture;
  Timer? _pollTimer;
  StreamSubscription<ProtocolMessage>? _msgSub;
  DateTime? _lastLiveSyncAt;
  bool _disposed = false;

  VibeSocketClient get _client => _ref.read(socketClientProvider);
  String get _activeHostId => _ref.read(settingsProvider).activeHost.id;
  bool hasLiveSyncSince(DateTime since) =>
      _lastLiveSyncAt != null && !_lastLiveSyncAt!.isBefore(since);

  String _markKey(String hostId, String sessionId) => '$hostId::$sessionId';

  Future<void> _ensureReadMarksLoaded() {
    if (_readMarksLoaded) return Future.value();
    return _readMarksLoadFuture ??= () async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final raw = prefs.getString(_readMarksPrefKey);
        if (raw != null && raw.isNotEmpty) {
          final decoded = jsonDecode(raw);
          if (decoded is Map) {
            for (final entry in decoded.entries) {
              final k = entry.key.toString();
              final v = entry.value;
              if (k.isEmpty || v is! Map) continue;
              final sep = k.indexOf('::');
              if (sep > 0) {
                _baselineInitializedHosts.add(k.substring(0, sep));
              }
              _readMarks[k] = (
                turnCount: (v['t'] as num?)?.toInt() ?? 0,
                updatedAt: (v['u'] as String?) ?? '',
              );
            }
          }
        }
      } catch (_) {
      } finally {
        _readMarksLoaded = true;
      }
    }();
  }

  void _persistReadMarks() {
    if (_disposed) return;
    while (_readMarks.length > 400) {
      _readMarks.remove(_readMarks.keys.first);
    }
    final snapshot = <String, Map<String, Object>>{
      for (final entry in _readMarks.entries)
        entry.key: {
          't': entry.value.turnCount,
          'u': entry.value.updatedAt,
        },
    };
    unawaited(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_readMarksPrefKey, jsonEncode(snapshot));
      } catch (_) {}
    }());
  }

  Map<String, int> _reconcileUnreadCounts(
    List<AgentSessionItem> sessions, {
    required String? activeSessionId,
    required bool isAwaitingNew,
  }) {
    final hostId = _activeHostId;
    if (hostId.isEmpty || sessions.isEmpty) {
      return state.unreadCounts;
    }
    if (!_baselineInitializedHosts.contains(hostId)) {
      _baselineInitializedHosts.add(hostId);
      for (final s in sessions) {
        if (s.id.isEmpty) continue;
        _readMarks[_markKey(hostId, s.id)] = (
          turnCount: s.turnCount,
          updatedAt: s.updatedAt,
        );
      }
      _persistReadMarks();
      return const <String, int>{};
    }

    final liveIds = {for (final s in sessions) s.id};
    final nextUnread = <String, int>{
      for (final e in state.unreadCounts.entries)
        if (liveIds.contains(e.key) && e.value > 0) e.key: e.value,
    };
    bool dirty = false;

    for (final s in sessions) {
      if (s.id.isEmpty) continue;
      final key = _markKey(hostId, s.id);
      if (!isAwaitingNew && activeSessionId != null && s.id == activeSessionId) {
        final prev = _readMarks[key];
        if (prev == null ||
            prev.turnCount != s.turnCount ||
            prev.updatedAt != s.updatedAt) {
          _readMarks[key] = (turnCount: s.turnCount, updatedAt: s.updatedAt);
          dirty = true;
        }
        nextUnread.remove(s.id);
        continue;
      }

      final mark = _readMarks[key];
      if (mark == null) {
        nextUnread[s.id] = s.turnCount > 0 ? s.turnCount : 1;
      } else if (s.turnCount > mark.turnCount) {
        nextUnread[s.id] = s.turnCount - mark.turnCount;
      } else if (s.updatedAt.isNotEmpty &&
          mark.updatedAt.isNotEmpty &&
          s.updatedAt != mark.updatedAt) {
        final existing = nextUnread[s.id] ?? 0;
        nextUnread[s.id] = existing > 0 ? existing : 1;
      }
    }

    if (dirty) {
      _persistReadMarks();
    }
    return Map<String, int>.unmodifiable(nextUnread);
  }

  Future<void> _hydrateInitialCache() async {
    await _ref.read(settingsProvider.notifier).ready;
    await Future.wait([_cacheStore.ensureLoaded(), _ensureReadMarksLoaded()]);
    if (_disposed || state.content != null) return;
    final cached = _cacheStore.getLastForHost(_activeHostId);
    if (cached != null) {
      state = state.copyWith(
        content: cached,
        selectedSessionId: cached.activeSessionId,
        clearError: true,
      );
    }
  }

  Future<void> _onActiveHostChanged(String nextHostId) async {
    _deletedSessionIds.clear();
    _excludedNewSessionIdsExpando[this] = null;
    _bumpSessionIntentGen(this);
    await Future.wait([_cacheStore.ensureLoaded(), _ensureReadMarksLoaded()]);
    if (_disposed || _activeHostId != nextHostId) return;
    final cached = _cacheStore.getLastForHost(nextHostId);
    if (cached != null) {
      state = state.copyWith(
        selectedSessionId: cached.activeSessionId,
        awaitingNewSession: false,
        clearPreviousSessionId: true,
        clearDismissedQuestions: true,
        content: cached,
        clearSnapshot: true,
        unreadCounts: const <String, int>{},
        clearError: true,
      );
    } else {
      state = state.copyWith(
        clearSelectedSession: true,
        awaitingNewSession: false,
        clearPreviousSessionId: true,
        clearDismissedQuestions: true,
        clearContent: true,
        clearSnapshot: true,
        unreadCounts: const <String, int>{},
        clearError: true,
      );
    }
  }

  void dismissPendingQuestions(String signature) {
    if (signature.trim().isEmpty) return;
    state = state.copyWith(dismissedQuestionsSignature: signature);
  }

  WindowContentMessage? _resolveDeltaBase({
    required bool resetSession,
    required bool forceFull,
    String? incomingSessionId,
  }) {
    if (forceFull) return null;
    final targetSid = incomingSessionId ??
        (resetSession ? null : state.selectedSessionId);
    final cur = state.content;
    if (targetSid != null && targetSid.isNotEmpty) {
      if (cur != null && cur.activeSessionId == targetSid) {
        return cur;
      }
      return _cacheStore.getCached(_activeHostId, targetSid);
    }
    if (cur != null &&
        cur.activeSessionId != null &&
        cur.activeSessionId!.isNotEmpty) {
      return cur;
    }
    if (resetSession && !state.awaitingNewSession) {
      return _cacheStore.getLastForHost(_activeHostId);
    }
    return null;
  }

  WindowContentMessage? _mergeDelta(WindowContentMessage msg) {
    final sid = msg.activeSessionId;
    final base = _resolveDeltaBase(
      resetSession: false,
      forceFull: false,
      incomingSessionId: sid,
    );
    if (base == null ||
        msg.deltaFromIndex < 0 ||
        msg.deltaFromIndex > base.dialogBlocks.length ||
        (msg.totalBlockCount > 0 &&
            msg.deltaFromIndex + msg.dialogBlocks.length != msg.totalBlockCount)) {
      return null;
    }

    final mergedBlocks = <DialogBlockItem>[
      ...base.dialogBlocks.sublist(0, msg.deltaFromIndex),
      ...msg.dialogBlocks,
    ];
    final String rebuiltFullText;
    if (msg.fullText.isNotEmpty) {
      rebuiltFullText = msg.fullText;
    } else if (base.fullText.isNotEmpty &&
        msg.deltaFromIndex == base.dialogBlocks.length) {
      final deltaText = buildFullTextFromBlocks(msg.dialogBlocks);
      if (deltaText.isEmpty) {
        rebuiltFullText = base.fullText;
      } else {
        final combined = '${base.fullText}\n\n$deltaText';
        if (combined.length <= 40000) {
          rebuiltFullText = combined;
        } else {
          final tailLen = (40000 - 16).clamp(0, combined.length);
          rebuiltFullText =
              '...(前文已截断)...\n${combined.substring(combined.length - tailLen)}';
        }
      }
    } else {
      rebuiltFullText = buildFullTextFromBlocks(mergedBlocks);
    }
    return WindowContentMessage(
      targetWindowId: msg.targetWindowId ?? base.targetWindowId,
      windowTitle: msg.windowTitle.isNotEmpty ? msg.windowTitle : base.windowTitle,
      app: msg.app.isNotEmpty ? msg.app : base.app,
      methodUsed: msg.methodUsed != 'none' ? msg.methodUsed : base.methodUsed,
      agentName: msg.agentName.isNotEmpty ? msg.agentName : base.agentName,
      activeSessionId: msg.activeSessionId ?? base.activeSessionId,
      activeModel: msg.activeModel.isNotEmpty ? msg.activeModel : base.activeModel,
      availableModels: msg.availableModels.isNotEmpty
          ? msg.availableModels
          : base.availableModels,
      agentStatus: msg.agentStatus,
      pendingApprovalText: msg.pendingApprovalText,
      pendingQuestions: msg.pendingQuestions,
      queuedMessages: msg.queuedMessages,
      actionButtons: msg.actionButtons,
      sessions: msg.sessions.isNotEmpty ? msg.sessions : base.sessions,
      inputBoxes: msg.inputBoxes,
      dialogBlocks: mergedBlocks,
      fullText: rebuiltFullText,
      isDelta: false,
      deltaFromIndex: 0,
      totalBlockCount: msg.totalBlockCount > 0
          ? msg.totalBlockCount
          : mergedBlocks.length,
      syncPrefixHash: msg.syncPrefixHash,
      syncLastHash: msg.syncLastHash,
      sessionsHash: msg.sessionsHash.isNotEmpty
          ? msg.sessionsHash
          : base.sessionsHash,
      elapsedMs: msg.elapsedMs,
      note: msg.note,
      requestId: msg.requestId,
      timestamp: msg.timestamp,
    );
  }

  void _cacheResolved(WindowContentMessage resolved) {
    final sid = resolved.activeSessionId;
    if (sid == null || sid.isEmpty || resolved.dialogBlocks.isEmpty) return;
    _cacheStore.put(
      _activeHostId,
      resolved,
      immediateFlush: resolved.agentStatus != 'working',
    );
  }

  WindowContentState _applyIncomingContent(WindowContentMessage msg) {
    late final WindowContentMessage resolved;
    if (msg.isDelta) {
      final merged = _mergeDelta(msg);
      if (merged == null) {
        if (!state.awaitingNewSession && _client.snapshot.isConnected) {
          unawaited(fetchContent(forceFull: true));
        }
        return state.copyWith(isLoadingContent: false);
      }
      resolved = merged;
    } else {
      resolved = msg;
    }

    final filteredSessions = _deletedSessionIds.isEmpty
        ? resolved.sessions
        : resolved.sessions
            .where((s) => !_deletedSessionIds.contains(s.id))
            .toList();
    final isDeletedActive = resolved.activeSessionId != null &&
        _deletedSessionIds.contains(resolved.activeSessionId);
    final sanitized = (filteredSessions.length != resolved.sessions.length ||
            isDeletedActive)
        ? WindowContentMessage(
            targetWindowId: resolved.targetWindowId,
            windowTitle: resolved.windowTitle,
            app: resolved.app,
            methodUsed: resolved.methodUsed,
            agentName: resolved.agentName,
            activeSessionId:
                isDeletedActive ? null : resolved.activeSessionId,
            activeModel: resolved.activeModel,
            availableModels: resolved.availableModels,
            agentStatus: isDeletedActive ? 'idle' : resolved.agentStatus,
            pendingApprovalText:
                isDeletedActive ? '' : resolved.pendingApprovalText,
            pendingQuestions:
                isDeletedActive ? const [] : resolved.pendingQuestions,
            queuedMessages:
                isDeletedActive ? const [] : resolved.queuedMessages,
            actionButtons: isDeletedActive ? const [] : resolved.actionButtons,
            sessions: filteredSessions,
            inputBoxes: resolved.inputBoxes,
            dialogBlocks: isDeletedActive ? const [] : resolved.dialogBlocks,
            fullText: isDeletedActive ? '' : resolved.fullText,
            isDelta: false,
            deltaFromIndex: 0,
            totalBlockCount: isDeletedActive ? 0 : resolved.totalBlockCount,
            syncPrefixHash: isDeletedActive ? '' : resolved.syncPrefixHash,
            syncLastHash: isDeletedActive ? '' : resolved.syncLastHash,
            sessionsHash: resolved.sessionsHash,
            elapsedMs: resolved.elapsedMs,
            note: resolved.note,
            requestId: resolved.requestId,
            timestamp: resolved.timestamp,
          )
        : resolved;

    _lastLiveSyncAt = DateTime.now();

    final incomingSig = sanitized.pendingQuestions
        .map((q) => '${q.question}:${q.options.join(",")}')
        .join('|');
    final shouldClearDismissed =
        sanitized.pendingQuestions.isEmpty ||
            (state.dismissedQuestionsSignature != null &&
                incomingSig != state.dismissedQuestionsSignature);
    if (state.awaitingNewSession) {
      final prevId = state.previousSessionIdBeforeNew;
      final nextId = sanitized.activeSessionId;
      final excluded = _excludedNewSessionIdsExpando[this];
      final isPreExisting = (prevId != null && nextId == prevId) ||
          (excluded != null && nextId != null && excluded.contains(nextId));
      final switchedToFresh =
          nextId != null && nextId.isNotEmpty && !isPreExisting;
      if (!switchedToFresh) {
        final cur = state.content;
        final blankKeepingMeta = WindowContentMessage(
          targetWindowId: sanitized.targetWindowId ?? cur?.targetWindowId,
          windowTitle: sanitized.windowTitle.isNotEmpty
              ? sanitized.windowTitle
              : (cur?.windowTitle ?? ''),
          app: sanitized.app.isNotEmpty ? sanitized.app : (cur?.app ?? ''),
          methodUsed: sanitized.methodUsed,
          agentName: sanitized.agentName.isNotEmpty
              ? sanitized.agentName
              : (cur?.agentName ?? ''),
          activeSessionId: null,
          activeModel: sanitized.activeModel.isNotEmpty
              ? sanitized.activeModel
              : (cur?.activeModel ?? ''),
          availableModels: sanitized.availableModels.isNotEmpty
              ? sanitized.availableModels
              : (cur?.availableModels ?? const []),
          agentStatus: 'idle',
          sessions: sanitized.sessions.isNotEmpty
              ? sanitized.sessions
              : (cur?.sessions ?? const []),
          dialogBlocks: const [],
          fullText: '',
        );
        final nextUnread = _reconcileUnreadCounts(
          blankKeepingMeta.sessions,
          activeSessionId: null,
          isAwaitingNew: true,
        );
        return state.copyWith(
          isLoadingContent: false,
          content: blankKeepingMeta,
          unreadCounts: nextUnread,
          clearDismissedQuestions: shouldClearDismissed,
          clearError: true,
        );
      }
      _excludedNewSessionIdsExpando[this] = null;
      _cacheResolved(sanitized);
      final nextUnread = _reconcileUnreadCounts(
        sanitized.sessions,
        activeSessionId: nextId,
        isAwaitingNew: false,
      );
      return state.copyWith(
        isLoadingContent: false,
        awaitingNewSession: false,
        clearPreviousSessionId: true,
        clearDismissedQuestions: shouldClearDismissed,
        selectedSessionId: nextId,
        content: sanitized,
        unreadCounts: nextUnread,
        clearError: true,
      );
    }
    if (!isDeletedActive) {
      _cacheResolved(sanitized);
    }
    final nextUnread = _reconcileUnreadCounts(
      sanitized.sessions,
      activeSessionId: sanitized.activeSessionId,
      isAwaitingNew: false,
    );
    return state.copyWith(
      isLoadingContent: false,
      clearSelectedSession: isDeletedActive,
      clearDismissedQuestions: shouldClearDismissed,
      content: sanitized,
      unreadCounts: nextUnread,
      clearError: true,
    );
  }

  @visibleForTesting
  void applyIncomingContentForTest(WindowContentMessage msg) {
    state = _applyIncomingContent(msg);
  }

  void _onPushedHostMessage(ProtocolMessage msg) {
    if (msg is WindowContentMessage && msg.requestId == 'push') {
      final selectedId = state.selectedSessionId;
      final incomingId = msg.activeSessionId;
      if (!state.awaitingNewSession &&
          selectedId != null &&
          selectedId.isNotEmpty &&
          incomingId != null &&
          incomingId.isNotEmpty &&
          incomingId != selectedId) {
        return;
      }
      final prevStatus = state.content?.agentStatus;
      state = _applyIncomingContent(msg);
      if (!state.awaitingNewSession &&
          prevStatus == 'working' &&
          (msg.agentStatus == 'waiting_approval' ||
              msg.agentStatus == 'idle')) {
        HapticFeedback.heavyImpact();
      }
    }
  }

  void startNewSession() {
    _bumpSessionIntentGen(this);
    final cur = state.content;
    final prevId = cur?.activeSessionId ?? state.selectedSessionId;
    final excluded = <String>{
      if (prevId != null && prevId.isNotEmpty) prevId,
      if (cur != null)
        for (final s in cur.sessions)
          if (s.id.isNotEmpty) s.id,
    };
    _excludedNewSessionIdsExpando[this] = excluded;
    final cleared = WindowContentMessage(
      targetWindowId: cur?.targetWindowId,
      windowTitle: cur?.windowTitle ?? '',
      app: cur?.app ?? '',
      methodUsed: cur?.methodUsed ?? 'none',
      agentName: cur?.agentName ?? '',
      activeSessionId: null,
      activeModel: cur?.activeModel ?? '',
      availableModels: cur?.availableModels ?? const [],
      agentStatus: 'idle',
      sessions: cur?.sessions ?? const [],
      dialogBlocks: const [],
      fullText: '',
    );
    state = state.copyWith(
      awaitingNewSession: true,
      previousSessionIdBeforeNew: prevId,
      clearSelectedSession: true,
      content: cleared,
      clearError: true,
    );
    if (_client.snapshot.isConnected) {
      final targetId = _ref.read(windowControllerProvider).selectedWindowId;
      _client.send(
        InputKeyMessage(
          requestId: _client.nextRequestId(),
          timestamp: DateTime.now().millisecondsSinceEpoch,
          key: 'vh:new_session',
          modifiers: const [],
          targetWindowId: targetId,
        ),
      );
    }
  }

  void cancelAwaitingNewSession() {
    _excludedNewSessionIdsExpando[this] = null;
    _bumpSessionIntentGen(this);
    state = state.copyWith(
      awaitingNewSession: false,
      clearPreviousSessionId: true,
    );
    unawaited(fetchContent());
  }

  void setMethodMode(String mode) {
    state = state.copyWith(methodMode: mode);
    unawaited(fetchContent());
  }

  void selectSession(String? sessionId, {String? title}) {
    _excludedNewSessionIdsExpando[this] = null;
    _bumpSessionIntentGen(this);
    if (sessionId == null || sessionId.isEmpty) {
      state = state.copyWith(
        clearSelectedSession: true,
        awaitingNewSession: false,
        clearPreviousSessionId: true,
      );
    } else {
      final cached = _cacheStore.getCached(_activeHostId, sessionId);
      final nextUnread = Map<String, int>.from(state.unreadCounts);
      final hadUnread = nextUnread.remove(sessionId) != null;
      final hostId = _activeHostId;
      if (hostId.isNotEmpty) {
        AgentSessionItem? matched;
        if (state.content != null) {
          for (final s in state.content!.sessions) {
            if (s.id == sessionId) {
              matched = s;
              break;
            }
          }
        }
        if (matched != null) {
          _readMarks[_markKey(hostId, sessionId)] = (
            turnCount: matched.turnCount,
            updatedAt: matched.updatedAt,
          );
          _persistReadMarks();
        } else if (hadUnread) {
          _persistReadMarks();
        }
      }
      state = state.copyWith(
        selectedSessionId: sessionId,
        awaitingNewSession: false,
        clearPreviousSessionId: true,
        content: cached,
        unreadCounts: Map<String, int>.unmodifiable(nextUnread),
        clearError: true,
      );
      // Sync session switch onto Host IDE (CDP DOM click or Windows UIA sidebar / Claude CLI resume)
      if (_client.snapshot.isConnected) {
        String effectiveTitle = title ?? '';
        if (effectiveTitle.isEmpty && state.content != null) {
          for (final s in state.content!.sessions) {
            if (s.id == sessionId) {
              effectiveTitle = s.title;
              break;
            }
          }
        }
        final targetId = _ref.read(windowControllerProvider).selectedWindowId;
        _client.send(
          InputKeyMessage(
            requestId: _client.nextRequestId(),
            timestamp: DateTime.now().millisecondsSinceEpoch,
            key: 'vh:switch_session:$sessionId|$effectiveTitle',
            modifiers: const [],
            targetWindowId: targetId,
          ),
        );
      }
    }
    unawaited(fetchContent());
  }

  void markAllSessionsRead() {
    final hostId = _activeHostId;
    final sessions = state.content?.sessions ?? const <AgentSessionItem>[];
    if (hostId.isNotEmpty) {
      for (final s in sessions) {
        if (s.id.isEmpty) continue;
        _readMarks[_markKey(hostId, s.id)] = (
          turnCount: s.turnCount,
          updatedAt: s.updatedAt,
        );
      }
      _persistReadMarks();
    }
    if (state.unreadCounts.isNotEmpty) {
      state = state.copyWith(unreadCounts: const <String, int>{});
    }
  }

  void removeDeletedSession(String sessionId) {
    if (sessionId.isEmpty) return;
    _deletedSessionIds.add(sessionId);
    unawaited(_cacheStore.remove(_activeHostId, sessionId));
    final hostId = _activeHostId;
    if (hostId.isNotEmpty) {
      if (_readMarks.remove(_markKey(hostId, sessionId)) != null) {
        _persistReadMarks();
      }
    }
    final nextUnread = Map<String, int>.from(state.unreadCounts)
      ..remove(sessionId);
    final unreadMap = Map<String, int>.unmodifiable(nextUnread);
    final cur = state.content;
    final wasActive = state.selectedSessionId == sessionId ||
        cur?.activeSessionId == sessionId;
    final filteredSessions = cur == null
        ? const <AgentSessionItem>[]
        : cur.sessions.where((s) => s.id != sessionId).toList();
    if (wasActive) {
      _excludedNewSessionIdsExpando[this] = null;
      _bumpSessionIntentGen(this);
      final cleared = cur == null
          ? null
          : WindowContentMessage(
              targetWindowId: cur.targetWindowId,
              windowTitle: cur.windowTitle,
              app: cur.app,
              methodUsed: cur.methodUsed,
              agentName: cur.agentName,
              activeSessionId: null,
              activeModel: cur.activeModel,
              availableModels: cur.availableModels,
              agentStatus: 'idle',
              sessions: filteredSessions,
              dialogBlocks: const [],
              fullText: '',
            );
      state = state.copyWith(
        clearSelectedSession: true,
        awaitingNewSession: false,
        clearPreviousSessionId: true,
        content: cleared,
        unreadCounts: unreadMap,
        clearError: true,
      );
      unawaited(fetchContent(resetSession: true, forceFull: true));
    } else {
      if (cur != null) {
        final updated = WindowContentMessage(
          targetWindowId: cur.targetWindowId,
          windowTitle: cur.windowTitle,
          app: cur.app,
          methodUsed: cur.methodUsed,
          agentName: cur.agentName,
          activeSessionId: cur.activeSessionId,
          activeModel: cur.activeModel,
          availableModels: cur.availableModels,
          agentStatus: cur.agentStatus,
          pendingApprovalText: cur.pendingApprovalText,
          pendingQuestions: cur.pendingQuestions,
          queuedMessages: cur.queuedMessages,
          actionButtons: cur.actionButtons,
          sessions: filteredSessions,
          inputBoxes: cur.inputBoxes,
          dialogBlocks: cur.dialogBlocks,
          fullText: cur.fullText,
          isDelta: cur.isDelta,
          deltaFromIndex: cur.deltaFromIndex,
          totalBlockCount: cur.totalBlockCount,
          syncPrefixHash: cur.syncPrefixHash,
          syncLastHash: cur.syncLastHash,
          sessionsHash: cur.sessionsHash,
          elapsedMs: cur.elapsedMs,
          note: cur.note,
          requestId: cur.requestId,
          timestamp: cur.timestamp,
        );
        state = state.copyWith(
          content: updated,
          unreadCounts: unreadMap,
          clearError: true,
        );
      } else {
        state = state.copyWith(unreadCounts: unreadMap);
      }
      unawaited(fetchContent(forceFull: true));
    }
  }

  void setAutoRefresh(bool enabled) {
    _pollTimer?.cancel();
    _pollTimer = null;
    state = state.copyWith(autoRefresh: enabled);
    if (enabled) {
      unawaited(fetchContent());
      _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) {
        if (_client.snapshot.isConnected && !state.isLoadingContent) {
          unawaited(fetchContent());
        }
      });
    }
  }

  List<String> _resolveMethods() {
    return switch (state.methodMode) {
      'transcript' => const ['transcript'],
      'uia' => const ['uia'],
      _ => const ['transcript', 'uia'],
    };
  }

  Future<void> fetchContent({
    bool resetSession = false,
    bool forceFull = false,
  }) async {
    if (!_client.snapshot.isConnected) return;
    await Future.wait([_cacheStore.ensureLoaded(), _ensureReadMarksLoaded()]);
    if (_disposed) return;

    final reqGen = _readSessionIntentGen(this);
    final base = _resolveDeltaBase(
      resetSession: resetSession,
      forceFull: forceFull,
    );
    if (resetSession) {
      state = state.copyWith(
        isLoadingContent: true,
        clearSelectedSession: true,
        clearError: true,
      );
    } else {
      state = state.copyWith(isLoadingContent: true, clearError: true);
    }
    final targetId = _ref.read(windowControllerProvider).selectedWindowId;
    final canUseDelta = !forceFull &&
        base != null &&
        base.activeSessionId != null &&
        base.activeSessionId!.isNotEmpty &&
        base.dialogBlocks.isNotEmpty;
    try {
      final resp = await _client.sendAndWait(
        GetWindowContentMessage(
          requestId: _client.nextRequestId(),
          timestamp: DateTime.now().millisecondsSinceEpoch,
          targetWindowId: targetId,
          sessionId: resetSession ? null : state.selectedSessionId,
          methods: _resolveMethods(),
          supportsDelta: !forceFull,
          knownSessionId: canUseDelta ? base.activeSessionId : null,
          knownBlockCount: canUseDelta ? base.dialogBlocks.length : 0,
          knownPrefixHash: canUseDelta ? base.syncPrefixHash : '',
          knownLastHash: canUseDelta ? base.syncLastHash : '',
          knownSessionsHash: canUseDelta ? base.sessionsHash : '',
        ),
        timeout: const Duration(seconds: 12),
      );
      if (_disposed || _readSessionIntentGen(this) != reqGen) return;
      if (resp is WindowContentMessage) {
        state = _applyIncomingContent(resp);
      } else if (resp is ErrorMessage) {
        state = state.copyWith(isLoadingContent: false, error: resp.message);
      } else {
        state = state.copyWith(isLoadingContent: false);
      }
    } catch (e) {
      if (_disposed || _readSessionIntentGen(this) != reqGen) return;
      state = state.copyWith(isLoadingContent: false, error: '读取窗口内容失败: $e');
    }
  }

  Future<void> fetchSnapshot({String mode = 'window'}) async {
    if (!_client.snapshot.isConnected) return;
    state = state.copyWith(isLoadingSnapshot: true, clearError: true);
    final targetId = _ref.read(windowControllerProvider).selectedWindowId;
    final effectiveMode = (mode == 'window' && targetId == null) ? 'screen' : mode;
    try {
      final resp = await _client.sendAndWait(
        GetSnapshotMessage(
          requestId: _client.nextRequestId(),
          timestamp: DateTime.now().millisecondsSinceEpoch,
          mode: effectiveMode,
          targetWindowId: effectiveMode == 'window' ? targetId : null,
          quality: 70,
          maxWidth: 1280,
        ),
        timeout: const Duration(seconds: 10),
      );
      if (resp is WindowSnapshotMessage && resp.imageBase64.isNotEmpty) {
        final bytes = base64Decode(resp.imageBase64);
        state = state.copyWith(
          isLoadingSnapshot: false,
          snapshotBytes: bytes,
          snapshotWidth: resp.width,
          snapshotHeight: resp.height,
          snapshotElapsedMs: resp.elapsedMs,
          clearError: true,
        );
      } else if (resp is ErrorMessage) {
        state = state.copyWith(isLoadingSnapshot: false, error: resp.message);
      } else {
        state = state.copyWith(isLoadingSnapshot: false);
      }
    } catch (e) {
      state = state.copyWith(isLoadingSnapshot: false, error: '抓取快照失败: $e');
    }
  }

  void sendSnapshotClick({
    required double xNorm,
    required double yNorm,
    String action = 'click',
    String button = 'left',
  }) {
    if (!_client.snapshot.isConnected) return;
    final targetId = _ref.read(windowControllerProvider).selectedWindowId;
    _client.send(
      InputPointerMessage(
        timestamp: DateTime.now().millisecondsSinceEpoch,
        action: action,
        button: button,
        xNorm: xNorm.clamp(0.0, 1.0),
        yNorm: yNorm.clamp(0.0, 1.0),
        targetWindowId: targetId,
      ),
    );
    // Automatically refresh snapshot briefly after click so user sees updated UI
    Future<void>.delayed(const Duration(milliseconds: 350), () {
      if (_client.snapshot.isConnected && !state.isLoadingSnapshot) {
        unawaited(fetchSnapshot());
      }
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _pollTimer?.cancel();
    _cacheStore.dispose();
    unawaited(_msgSub?.cancel());
    super.dispose();
  }
}

final windowContentProvider =
    StateNotifierProvider<WindowContentController, WindowContentState>((ref) {
  return WindowContentController(ref);
});
