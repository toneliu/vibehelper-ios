import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/app_settings.dart';
import '../../core/pinned_http_client.dart';
import '../../core/theme.dart';
import '../../core/vibe_socket_client.dart';
import '../connection/connection_controller.dart';
import '../windows/window_controller.dart';
import 'window_content_controller.dart';

class _WindowAgentOverviewItem {
  const _WindowAgentOverviewItem({
    required this.id,
    required this.title,
    required this.app,
    required this.agentStatus,
    this.activeSessionTitle = '',
    this.pendingApprovalText = '',
  });

  final String id;
  final String title;
  final String app;
  final String agentStatus; // 'working' | 'waiting_approval' | 'idle'
  final String activeSessionTitle;
  final String pendingApprovalText;

  factory _WindowAgentOverviewItem.fromJson(Map<String, dynamic> json) {
    return _WindowAgentOverviewItem(
      id: (json['id'] ?? json['window_id'] ?? '').toString(),
      title: (json['title'] ?? json['window_title'] ?? '').toString(),
      app: (json['app'] ?? '').toString(),
      agentStatus: (json['agent_status'] ?? 'idle').toString(),
      activeSessionTitle:
          (json['active_session_title'] ?? json['session_title'] ?? '')
              .toString(),
      pendingApprovalText: (json['pending_approval_text'] ?? '').toString(),
    );
  }
}

/// Compact multi-window Agent status strip polling `GET /api/windows/agent-overview`.
/// Shown when >= 2 IDE windows are open or another window needs attention.
class MultiWindowAgentBar extends ConsumerStatefulWidget {
  const MultiWindowAgentBar({super.key});

  @override
  ConsumerState<MultiWindowAgentBar> createState() =>
      _MultiWindowAgentBarState();
}

class _MultiWindowAgentBarState extends ConsumerState<MultiWindowAgentBar> {
  static const Duration _pollInterval = Duration(seconds: 4);

  Timer? _pollTimer;
  bool _fetching = false;
  bool _disposed = false;
  final Set<String> _approvingIds = <String>{};
  List<_WindowAgentOverviewItem> _windows = const [];

  @override
  void initState() {
    super.initState();
    final connected =
        ref.read(socketSnapshotProvider).valueOrNull?.isConnected ?? false;
    if (connected) {
      _startPolling();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _stopPolling();
    super.dispose();
  }

  void _startPolling() {
    if (_pollTimer != null) return;
    unawaited(_fetchOverview());
    _pollTimer = Timer.periodic(_pollInterval, (_) {
      if (!_disposed && !_fetching) {
        unawaited(_fetchOverview());
      }
    });
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  ({String baseUrl, String token, String tlsCertSha256})? _resolveHostTarget() {
    final activeHost = ref.read(settingsProvider).activeHost;
    final wsUri = Uri.tryParse(activeHost.wsUrl.trim());
    if (wsUri == null || wsUri.host.isEmpty) return null;
    final scheme = wsUri.scheme == 'wss' ? 'https' : 'http';
    final port = wsUri.hasPort ? wsUri.port : (scheme == 'https' ? 443 : 8765);
    final baseUrl = Uri(scheme: scheme, host: wsUri.host, port: port).toString();
    return (
      baseUrl: baseUrl,
      token: activeHost.token.trim(),
      tlsCertSha256: activeHost.tlsCertSha256,
    );
  }

  Future<void> _fetchOverview() async {
    if (_disposed || _fetching) return;
    final connected =
        ref.read(socketSnapshotProvider).valueOrNull?.isConnected ?? false;
    if (!connected) return;
    final target = _resolveHostTarget();
    if (target == null) return;

    _fetching = true;
    final client = createPinnedHttpClient(
      pinnedCertSha256: target.tlsCertSha256,
      connectionTimeout: const Duration(seconds: 3),
    );
    try {
      final uri = Uri.parse('${target.baseUrl}/api/windows/agent-overview')
          .replace(
        queryParameters:
            target.token.isNotEmpty ? {'token': target.token} : null,
      );
      final req = await client.getUrl(uri);
      applyAuthHeaders(req, target.token);
      final resp = await req.close().timeout(const Duration(seconds: 4));
      final bodyStr = await utf8.decoder
          .bind(resp)
          .join()
          .timeout(const Duration(seconds: 4));
      if (_disposed || !mounted) return;
      if (resp.statusCode != 200) return;

      final decoded = jsonDecode(bodyStr);
      if (decoded is! Map) return;
      final rawData = decoded['data'];
      final List<dynamic> list;
      if (rawData is List) {
        list = rawData;
      } else if (rawData is Map && rawData['windows'] is List) {
        list = rawData['windows'] as List;
      } else if (decoded['windows'] is List) {
        list = decoded['windows'] as List;
      } else {
        list = const [];
      }

      final parsed = list
          .whereType<Map>()
          .map((m) =>
              _WindowAgentOverviewItem.fromJson(Map<String, dynamic>.from(m)))
          .where((w) => w.id.isNotEmpty)
          .toList();

      if (!_disposed && mounted) {
        setState(() => _windows = parsed);
      }
    } catch (_) {
      // Best-effort background overview polling; ignore transient errors.
    } finally {
      _fetching = false;
      client.close(force: true);
    }
  }

  Future<void> _quickAccept(_WindowAgentOverviewItem win) async {
    if (_approvingIds.contains(win.id)) return;
    final target = _resolveHostTarget();
    if (target == null) return;

    HapticFeedback.mediumImpact();
    setState(() => _approvingIds.add(win.id));
    final client = createPinnedHttpClient(
      pinnedCertSha256: target.tlsCertSha256,
      connectionTimeout: const Duration(seconds: 4),
    );
    try {
      final uri = Uri.parse('${target.baseUrl}/api/windows/quick-action')
          .replace(
        queryParameters:
            target.token.isNotEmpty ? {'token': target.token} : null,
      );
      final req = await client.postUrl(uri);
      applyAuthHeaders(req, target.token);
      req.headers.contentType = ContentType.json;
      final bytes = utf8.encode(jsonEncode({
        'target_window_id': win.id,
        'action': 'accept',
      }));
      req.contentLength = bytes.length;
      req.add(bytes);
      final resp = await req.close().timeout(const Duration(seconds: 5));
      await resp.drain<void>();
      if (_disposed || !mounted) return;
      if (resp.statusCode == 200) {
        unawaited(_fetchOverview());
        final selectedId = ref.read(windowControllerProvider).selectedWindowId;
        if (selectedId == win.id) {
          unawaited(ref.read(windowContentProvider.notifier).fetchContent());
        }
      }
    } catch (_) {
      // Ignore transient network failure
    } finally {
      client.close(force: true);
      if (!_disposed && mounted) {
        setState(() => _approvingIds.remove(win.id));
      }
    }
  }

  static String _shortWindowLabel(_WindowAgentOverviewItem w) {
    final t = w.title.trim();
    if (t.isNotEmpty) {
      final dash = t.indexOf(' - ');
      if (dash > 0) return t.substring(0, dash).trim();
      return t;
    }
    return w.app.trim().isNotEmpty ? w.app.trim() : '窗口 ${w.id}';
  }

  static (Color, String) _statusMeta(VibePalette p, String status) {
    return switch (status) {
      'working' => (p.accent, '思考中'),
      'waiting_approval' => (p.warning, '待确认'),
      _ => (p.success, '空闲'),
    };
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<AsyncValue<SocketSnapshot>>(socketSnapshotProvider, (prev, next) {
      final wasConn = prev?.valueOrNull?.isConnected ?? false;
      final isConn = next.valueOrNull?.isConnected ?? false;
      if (!wasConn && isConn) {
        _startPolling();
      } else if (wasConn && !isConn) {
        _stopPolling();
        if (mounted && _windows.isNotEmpty) {
          setState(() => _windows = const []);
        }
      }
    });

    final connected =
        ref.watch(socketSnapshotProvider).valueOrNull?.isConnected ?? false;
    if (!connected) return const SizedBox.shrink();

    final selectedId = ref.watch(
      windowControllerProvider.select((s) => s.selectedWindowId),
    );
    final hasAttentionOther = _windows.any((w) =>
        w.id != selectedId &&
        (w.agentStatus == 'working' || w.agentStatus == 'waiting_approval'));

    if (_windows.length < 2 && !hasAttentionOther) {
      return const SizedBox.shrink();
    }

    final p = VibeTheme.paletteOf(context);

    return Container(
      height: 36,
      margin: const EdgeInsets.only(bottom: 7),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: _windows.length,
        separatorBuilder: (_, __) => const SizedBox(width: 6),
        itemBuilder: (ctx, idx) {
          final w = _windows[idx];
          final isSelected = w.id == selectedId;
          final (dotColor, statusText) = _statusMeta(p, w.agentStatus);
          final isWaiting = w.agentStatus == 'waiting_approval';
          final approving = _approvingIds.contains(w.id);

          return Material(
            color: isSelected
                ? p.accent.withValues(alpha: 0.13)
                : (isWaiting ? p.warning.withValues(alpha: 0.10) : p.panel),
            borderRadius: BorderRadius.circular(10),
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: () {
                HapticFeedback.selectionClick();
                ref.read(windowControllerProvider.notifier).selectWindow(w.id);
                unawaited(
                  ref
                      .read(windowContentProvider.notifier)
                      .fetchContent(resetSession: true),
                );
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: isSelected
                        ? p.accent
                        : (isWaiting
                            ? p.warning.withValues(alpha: 0.65)
                            : p.border),
                    width: isSelected ? 1.3 : 1.0,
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
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 112),
                      child: Text(
                        _shortWindowLabel(w),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight:
                              isSelected ? FontWeight.w700 : FontWeight.w600,
                          color: isSelected ? p.accent : p.text,
                        ),
                      ),
                    ),
                    const SizedBox(width: 5),
                    Text(
                      statusText,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: dotColor,
                      ),
                    ),
                    if (isWaiting) ...[
                      const SizedBox(width: 6),
                      InkWell(
                        borderRadius: BorderRadius.circular(6),
                        onTap: approving ? null : () => _quickAccept(w),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 7, vertical: 2),
                          decoration: BoxDecoration(
                            color: p.success.withValues(alpha: 0.2),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: p.success),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (approving)
                                SizedBox(
                                  width: 10,
                                  height: 10,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 1.5,
                                    color: p.success,
                                  ),
                                )
                              else
                                Icon(Icons.check_rounded,
                                    size: 11, color: p.success),
                              const SizedBox(width: 2),
                              Text(
                                '允许',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                  color: p.success,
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
          );
        },
      ),
    );
  }
}
