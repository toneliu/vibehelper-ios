import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../core/theme.dart';

/// Queued outbound prompt saved while the Host connection is offline.
class OfflineOutboxItem {
  const OfflineOutboxItem({
    required this.id,
    required this.text,
    this.targetWindowId,
    this.targetWindowTitle,
    this.sessionId,
    this.sessionTitle,
    required this.createdAtMs,
    this.lastError,
  });

  final String id;
  final String text;
  final String? targetWindowId;
  final String? targetWindowTitle;
  final String? sessionId;
  final String? sessionTitle;
  final int createdAtMs;
  final String? lastError;

  OfflineOutboxItem copyWith({
    String? id,
    String? text,
    String? targetWindowId,
    String? targetWindowTitle,
    String? sessionId,
    String? sessionTitle,
    int? createdAtMs,
    String? lastError,
  }) {
    return OfflineOutboxItem(
      id: id ?? this.id,
      text: text ?? this.text,
      targetWindowId: targetWindowId ?? this.targetWindowId,
      targetWindowTitle: targetWindowTitle ?? this.targetWindowTitle,
      sessionId: sessionId ?? this.sessionId,
      sessionTitle: sessionTitle ?? this.sessionTitle,
      createdAtMs: createdAtMs ?? this.createdAtMs,
      lastError: lastError ?? this.lastError,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'text': text,
        if (targetWindowId != null) 'targetWindowId': targetWindowId,
        if (targetWindowTitle != null) 'targetWindowTitle': targetWindowTitle,
        if (sessionId != null) 'sessionId': sessionId,
        if (sessionTitle != null) 'sessionTitle': sessionTitle,
        'createdAtMs': createdAtMs,
        if (lastError != null) 'lastError': lastError,
      };

  factory OfflineOutboxItem.fromJson(Map<String, dynamic> json) {
    return OfflineOutboxItem(
      id: (json['id'] as String?) ?? '',
      text: (json['text'] as String?) ?? '',
      targetWindowId: (json['targetWindowId'] as String?) ??
          (json['target_window_id'] as String?),
      targetWindowTitle: (json['targetWindowTitle'] as String?) ??
          (json['target_window_title'] as String?),
      sessionId:
          (json['sessionId'] as String?) ?? (json['session_id'] as String?),
      sessionTitle: (json['sessionTitle'] as String?) ??
          (json['session_title'] as String?),
      createdAtMs: (json['createdAtMs'] as num?)?.toInt() ??
          (json['created_at_ms'] as num?)?.toInt() ??
          0,
      lastError:
          (json['lastError'] as String?) ?? (json['last_error'] as String?),
    );
  }
}

/// Persisted queue of offline AI messages (capped at [maxItems]).
class OfflineOutboxNotifier extends StateNotifier<List<OfflineOutboxItem>> {
  OfflineOutboxNotifier() : super(const []) {
    _loadFuture = _load();
  }

  static const String prefsKey = 'vh_offline_outbox_v1';
  static const int maxItems = 30;
  static const Uuid _uuid = Uuid();

  late final Future<void> _loadFuture;
  bool _loaded = false;

  Future<void> ensureLoaded() => _loadFuture;

  Future<void> _load() async {
    if (_loaded) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(prefsKey);
      if (raw != null && raw.trim().isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          var parsed = decoded
              .whereType<Map>()
              .map(
                (m) => OfflineOutboxItem.fromJson(Map<String, dynamic>.from(m)),
              )
              .where((item) => item.id.isNotEmpty && item.text.isNotEmpty)
              .toList();
          if (parsed.length > maxItems) {
            parsed = parsed.sublist(parsed.length - maxItems);
          }
          state = parsed;
        }
      }
    } catch (_) {
      // Keep empty list if stored JSON cannot be parsed.
    } finally {
      _loaded = true;
    }
  }

  Future<void> _persist(List<OfflineOutboxItem> list) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final encoded = jsonEncode(list.map((e) => e.toJson()).toList());
      await prefs.setString(prefsKey, encoded);
    } catch (_) {}
  }

  Future<OfflineOutboxItem> enqueue({
    required String text,
    String? targetWindowId,
    String? targetWindowTitle,
    String? sessionId,
    String? sessionTitle,
    String? lastError,
  }) async {
    await ensureLoaded();
    final item = OfflineOutboxItem(
      id: _uuid.v4(),
      text: text,
      targetWindowId: targetWindowId,
      targetWindowTitle: targetWindowTitle,
      sessionId: sessionId,
      sessionTitle: sessionTitle,
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
      lastError: lastError,
    );
    var next = [...state, item];
    if (next.length > maxItems) {
      next = next.sublist(next.length - maxItems);
    }
    state = next;
    await _persist(next);
    return item;
  }

  Future<void> remove(String id) async {
    await ensureLoaded();
    final next = state.where((e) => e.id != id).toList();
    state = next;
    await _persist(next);
  }

  Future<void> markError(String id, String err) async {
    await ensureLoaded();
    final next = [
      for (final item in state)
        if (item.id == id) item.copyWith(lastError: err) else item,
    ];
    state = next;
    await _persist(next);
  }

  Future<void> clearAll() async {
    await ensureLoaded();
    state = const [];
    await _persist(const []);
  }
}

final offlineOutboxProvider =
    StateNotifierProvider<OfflineOutboxNotifier, List<OfflineOutboxItem>>(
  (ref) => OfflineOutboxNotifier(),
);

/// Compact collapsible banner above the composer displaying pending offline messages.
class OfflineOutboxBanner extends StatelessWidget {
  const OfflineOutboxBanner({
    super.key,
    required this.items,
    required this.connected,
    required this.palette,
    required this.onRecall,
    required this.onRemove,
    this.onFlushNow,
  });

  final List<OfflineOutboxItem> items;
  final bool connected;
  final VibePalette palette;
  final void Function(OfflineOutboxItem item) onRecall;
  final void Function(String id) onRemove;
  final VoidCallback? onFlushNow;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final p = palette;

    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: p.panel,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(
            color: (connected ? p.accent : p.warning).withValues(alpha: 0.45),
          ),
        ),
        child: Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
          initiallyExpanded: true,
          dense: true,
          visualDensity: VisualDensity.compact,
          tilePadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 0),
          childrenPadding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
          leading: Icon(
            connected ? Icons.cloud_upload_outlined : Icons.cloud_off_rounded,
            size: 17,
            color: connected ? p.accent : p.warning,
          ),
          title: Text(
            '离线待发 · ${items.length} 条，重连后自动发出',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: p.text,
            ),
          ),
          trailing: connected && onFlushNow != null
              ? TextButton(
                  onPressed: onFlushNow,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  child: Text(
                    '立即全部发送',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: p.accent,
                    ),
                  ),
                )
              : null,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 150),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: items.length,
                separatorBuilder: (_, __) => const SizedBox(height: 6),
                itemBuilder: (ctx, i) {
                  final item = items[i];
                  final targetLabel = (item.sessionTitle ?? '').isNotEmpty
                      ? item.sessionTitle!
                      : (item.targetWindowTitle ?? '');
                  return Container(
                    padding: const EdgeInsets.fromLTRB(9, 6, 6, 6),
                    decoration: BoxDecoration(
                      color: p.panelAlt,
                      borderRadius: BorderRadius.circular(9),
                      border: Border.all(color: p.border),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                item.text.trim(),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 12, color: p.text),
                              ),
                              if (targetLabel.isNotEmpty ||
                                  (item.lastError ?? '').isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(top: 2),
                                  child: Text(
                                    (item.lastError ?? '').isNotEmpty
                                        ? '发送失败: ${item.lastError}'
                                        : targetLabel,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      color: (item.lastError ?? '').isNotEmpty
                                          ? p.danger
                                          : p.muted,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        TextButton(
                          onPressed: () => onRecall(item),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            minimumSize: Size.zero,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                          ),
                          child: Text(
                            '撤回',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: p.accent,
                            ),
                          ),
                        ),
                        TextButton(
                          onPressed: () => onRemove(item.id),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            minimumSize: Size.zero,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 4,
                            ),
                          ),
                          child: Text(
                            '删除',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: p.danger,
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
        ),
      ),
    );
  }
}
