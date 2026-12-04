import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme.dart';
import '../../protocol/messages.dart';
import '../connection/connection_controller.dart';
import '../mobile/project_sheets.dart';
import '../windows/window_controller.dart';
import 'window_content_controller.dart';

String agentDisplayName(String agent) {
  return switch (agent.toLowerCase()) {
    'antigravity' => 'Antigravity',
    'workbuddy' => 'WorkBuddy',
    'cursor' => 'Cursor',
    'claude_code' || 'claude' => 'Claude',
    'chatgpt' => 'ChatGPT',
    'vscode' => 'VS Code',
    'codex' => 'Codex',
    _ => agent.isEmpty ? 'Agent' : agent,
  };
}

String shortModelName(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return '选择模型';
  return s
      .replaceAll(' (Medium)', '')
      .replaceAll(' (High)', '·High')
      .replaceAll(' (Thinking)', '·Think');
}

/// Prompts the user to confirm and permanently delete (or hide) a host session.
Future<bool> confirmAndDeleteSession(
  BuildContext context,
  WidgetRef ref, {
  required AgentSessionItem session,
  String? activeSessionId,
}) async {
  final p = VibeTheme.paletteOf(context);
  final isActive =
      activeSessionId != null && activeSessionId == session.id;
  final isCodex = session.agent.toLowerCase() == 'codex';
  bool deleting = false;

  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogCtx) => StatefulBuilder(
      builder: (dialogCtx, setDialogState) => AlertDialog(
        backgroundColor: p.panel,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: Row(
          children: [
            Icon(Icons.delete_outline_rounded, color: p.danger, size: 22),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '删除对话',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: p.text,
                ),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '[${agentDisplayName(session.agent)}] ${session.title}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
                color: p.text,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              isCodex
                  ? '该 Codex 会话记录存储在本地数据库中，确认后将从对话列表移除并隐藏。'
                  : '确认从宿主机磁盘永久删除该对话记录吗？删除后无法恢复。',
              style: TextStyle(fontSize: 12.5, color: p.muted, height: 1.4),
            ),
            if (isActive) ...[
              const SizedBox(height: 8),
              Text(
                '当前正在查看此对话，删除后将自动切换回最新可用对话。',
                style: TextStyle(
                  fontSize: 12,
                  color: p.accent,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: deleting ? null : () => Navigator.of(dialogCtx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: p.danger,
              foregroundColor: Colors.white,
            ),
            onPressed: deleting
                ? null
                : () async {
                    setDialogState(() => deleting = true);
                    final (ok, msg) = await ref
                        .read(hostActionProvider)
                        .deleteSession(sessionId: session.id);
                    if (!dialogCtx.mounted) return;
                    if (ok) {
                      HapticFeedback.mediumImpact();
                      ref
                          .read(windowContentProvider.notifier)
                          .removeDeletedSession(session.id);
                    }
                    Navigator.of(dialogCtx).pop(ok);
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(msg),
                          duration: const Duration(milliseconds: 1800),
                        ),
                      );
                    }
                  },
            child: deleting
                ? const SizedBox(
                    width: 15,
                    height: 15,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Text('删除'),
          ),
        ],
      ),
    ),
  );
  return confirmed == true;
}

/// Opens the Agent session history sheet; tapping a session syncs mobile AND
/// dispatches `vh:switch_session` to the Host IDE.
void openSessionPickerSheet(
  BuildContext context,
  WidgetRef ref,
  List<AgentSessionItem> sessions,
  String? activeId,
) {
  final ctrl = ref.read(windowContentProvider.notifier);
  final p = VibeTheme.paletteOf(context);
  final currentSessions = List<AgentSessionItem>.of(sessions);
  String? currentActiveId = activeId;
  String? selectedProjectId;
  List<ProjectItem> fetchedProjects = const [];
  String defaultRootDir = '';
  bool loadedProjectsOnce = false;

  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: p.bg,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setSheetState) {
        if (!loadedProjectsOnce) {
          loadedProjectsOnce = true;
          unawaited(
            ref.read(hostActionProvider).fetchProjects().then((resp) {
              if (!ctx.mounted || resp == null) return;
              setSheetState(() {
                fetchedProjects = resp.projects;
                defaultRootDir = resp.defaultRootDir;
              });
            }),
          );
        }

        final mergedProjects =
            mergeProjectsWithSessions(fetchedProjects, currentSessions);
        final unassignedCount =
            currentSessions.where((s) => s.projectId.isEmpty).length;
        final filtered = currentSessions.where((s) {
          if (selectedProjectId == null) return true;
          if (selectedProjectId == '__unassigned__') return s.projectId.isEmpty;
          return s.projectId == selectedProjectId;
        }).toList();

        Widget filterChip(String label, String? targetId) {
          final active = selectedProjectId == targetId;
          return Padding(
            padding: const EdgeInsets.only(right: 6),
            child: InkWell(
              borderRadius: BorderRadius.circular(999),
              onTap: () => setSheetState(() => selectedProjectId = targetId),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: active ? p.accent.withValues(alpha: 0.16) : p.panel,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: active ? p.accent : p.border),
                ),
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                    color: active ? p.accent : p.text,
                  ),
                ),
              ),
            ),
          );
        }

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.forum_rounded, size: 20, color: p.accent),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '切换 Agent 会话 (同步宿主机)',
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w700,
                          color: p.text,
                        ),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        ctrl.selectSession(null);
                      },
                      icon: const Icon(Icons.auto_awesome_rounded, size: 15),
                      label: const Text('自动最新', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
                if (mergedProjects.length >= 2 ||
                    (mergedProjects.isNotEmpty && unassignedCount > 0)) ...[
                  const SizedBox(height: 6),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        filterChip('全部', null),
                        for (final proj in mergedProjects)
                          filterChip('📁 ${proj.name}', proj.id),
                        if (unassignedCount > 0)
                          filterChip('未归类', '__unassigned__'),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.of(ctx).size.height * 0.58,
                  ),
                  child: filtered.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.symmetric(vertical: 28),
                          child: Center(
                            child: Text(
                              currentSessions.isEmpty
                                  ? '暂无历史会话，请先连接 Host 并选择 AI IDE 窗口'
                                  : '当前项目下暂无历史会话',
                              style: TextStyle(color: p.muted, fontSize: 13),
                            ),
                          ),
                        )
                      : ListView.separated(
                          shrinkWrap: true,
                          itemCount: filtered.length,
                          separatorBuilder: (_, __) =>
                              const SizedBox(height: 8),
                          itemBuilder: (_, idx) {
                            final s = filtered[idx];
                            final selected = s.id == currentActiveId;
                            final unreadCount = selected
                                ? 0
                                : (ref
                                        .read(windowContentProvider)
                                        .unreadCounts[s.id] ??
                                    0);
                            return InkWell(
                              borderRadius: BorderRadius.circular(13),
                              onTap: () {
                                Navigator.of(ctx).pop();
                                ctrl.selectSession(s.id, title: s.title);
                              },
                              onLongPress: () => unawaited(
                                showAssignProjectSheet(
                                  ctx,
                                  ref,
                                  session: s,
                                  projects: mergedProjects,
                                  defaultRootDir: defaultRootDir,
                                ).then((changed) {
                                  if (changed && ctx.mounted) {
                                    Navigator.of(ctx).pop();
                                  }
                                }),
                              ),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 12, vertical: 11),
                                decoration: BoxDecoration(
                                  color: selected
                                      ? p.accent.withValues(alpha: 0.14)
                                      : p.panel,
                                  borderRadius: BorderRadius.circular(13),
                                  border: Border.all(
                                    color: selected ? p.accent : p.border,
                                    width: selected ? 1.4 : 1.0,
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 7, vertical: 2.5),
                                      decoration: BoxDecoration(
                                        color: p.accent.withValues(alpha: 0.16),
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Text(
                                        agentDisplayName(s.agent),
                                        style: TextStyle(
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w700,
                                          color: p.accent,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 9),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            s.title,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 13.5,
                                              fontWeight: FontWeight.w600,
                                              color: p.text,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Row(
                                            children: [
                                              if (s.projectName.isNotEmpty) ...[
                                                Container(
                                                  padding: const EdgeInsets
                                                      .symmetric(
                                                      horizontal: 5,
                                                      vertical: 1),
                                                  margin: const EdgeInsets.only(
                                                      right: 6),
                                                  decoration: BoxDecoration(
                                                    color: const Color(0xFFF59E0B)
                                                        .withValues(alpha: 0.14),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            5),
                                                  ),
                                                  child: Text(
                                                    '📁 ${s.projectName}',
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 9.5,
                                                      fontWeight:
                                                          FontWeight.w600,
                                                      color: p.isDark
                                                          ? const Color(
                                                              0xFFFBBF24)
                                                          : const Color(
                                                              0xFFB45309),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                              Expanded(
                                                child: Text(
                                                  '${s.turnCount} 条消息${s.updatedAt.isNotEmpty ? ' · ${s.updatedAt}' : ''}',
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 11,
                                                    color: p.muted,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (unreadCount > 0)
                                      Container(
                                        margin: const EdgeInsets.only(right: 4),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: p.danger,
                                          borderRadius:
                                              BorderRadius.circular(999),
                                        ),
                                        child: Text(
                                          unreadCount > 99
                                              ? '99+'
                                              : '$unreadCount',
                                          style: const TextStyle(
                                            fontSize: 10,
                                            fontWeight: FontWeight.w700,
                                            color: Colors.white,
                                            height: 1.1,
                                          ),
                                        ),
                                      ),
                                    IconButton(
                                      tooltip: '归类到项目',
                                      onPressed: () => unawaited(
                                        showAssignProjectSheet(
                                          ctx,
                                          ref,
                                          session: s,
                                          projects: mergedProjects,
                                          defaultRootDir: defaultRootDir,
                                        ).then((changed) {
                                          if (changed && ctx.mounted) {
                                            Navigator.of(ctx).pop();
                                          }
                                        }),
                                      ),
                                      icon: Icon(
                                        Icons.drive_file_move_outlined,
                                        size: 16,
                                        color: p.muted,
                                      ),
                                      visualDensity: VisualDensity.compact,
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                          minWidth: 28, minHeight: 28),
                                    ),
                                    if (!s.id.startsWith('cdp:'))
                                      IconButton(
                                        tooltip: '删除对话',
                                        onPressed: () => unawaited(
                                          confirmAndDeleteSession(
                                            ctx,
                                            ref,
                                            session: s,
                                            activeSessionId: currentActiveId,
                                          ).then((deleted) {
                                            if (!deleted || !ctx.mounted) {
                                              return;
                                            }
                                            setSheetState(() {
                                              currentSessions.removeWhere(
                                                  (item) => item.id == s.id);
                                              if (currentActiveId == s.id) {
                                                currentActiveId = null;
                                              }
                                            });
                                          }),
                                        ),
                                        icon: Icon(
                                          Icons.delete_outline_rounded,
                                          size: 16,
                                          color: p.muted,
                                        ),
                                        visualDensity: VisualDensity.compact,
                                        padding: EdgeInsets.zero,
                                        constraints: const BoxConstraints(
                                            minWidth: 28, minHeight: 28),
                                      ),
                                    if (selected)
                                      Icon(Icons.check_circle_rounded,
                                          size: 18, color: p.accent),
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
        );
      },
    ),
  );
}

String cleanModelDisplay(String raw) {
  var s = raw.trim();
  s = s.replaceFirst(
      RegExp(r'^select\s+model,\s*current:\s*', caseSensitive: false), '');
  s = s.replaceFirst(RegExp(r'\s*·\s*\d+(?:\.\d+)?[kmgt]?\s*$',
      caseSensitive: false), '');
  return s.trim();
}

class _ModelEffortOption {
  const _ModelEffortOption({
    required this.effortLabel,
    required this.fullValue,
  });

  final String effortLabel;
  final String fullValue;
}

class _ModelGroupEntry {
  const _ModelGroupEntry({
    required this.baseName,
    required this.options,
  });

  final String baseName;
  final List<_ModelEffortOption> options;
}

({String baseName, String effortLabel}) _splitModelEffortLabel(String raw) {
  final trimmed = raw.trim();
  final match = RegExp(
    r'\s+(extra\s*high|xhigh|high|medium|low|thinking)$',
    caseSensitive: false,
  ).firstMatch(trimmed);
  if (match == null) {
    return (baseName: trimmed, effortLabel: '');
  }
  final rawEff = (match.group(1) ?? '').trim().toLowerCase();
  final eff = switch (rawEff) {
    'extra high' || 'xhigh' => 'Extra High',
    'high' => 'High',
    'medium' => 'Medium',
    'low' => 'Low',
    'thinking' => 'Thinking',
    _ => (match.group(1) ?? '').trim(),
  };
  final base = trimmed.substring(0, match.start).trim();
  return (
    baseName: base.isNotEmpty ? base : trimmed,
    effortLabel: eff,
  );
}

({
  List<_ModelGroupEntry> orchestrator,
  List<_ModelGroupEntry> standard,
  bool hasBareOrchestrator,
}) _parseModelGroups(List<String> models) {
  final orchMap = <String, List<_ModelEffortOption>>{};
  final stdMap = <String, List<_ModelEffortOption>>{};
  bool hasBareOrch = false;

  final orchRe = RegExp(
    r'^orchestrator(?:\s*[·:\-/|]\s*(.+))?$',
    caseSensitive: false,
  );

  for (final raw in models) {
    final clean = raw.trim();
    if (clean.isEmpty) continue;
    final orchMatch = orchRe.firstMatch(clean);
    if (orchMatch != null) {
      final subSpec = (orchMatch.group(1) ?? '').trim();
      if (subSpec.isEmpty) {
        hasBareOrch = true;
        continue;
      }
      final split = _splitModelEffortLabel(subSpec);
      final list = orchMap.putIfAbsent(split.baseName, () => []);
      if (!list.any(
          (o) => o.fullValue.toLowerCase() == clean.toLowerCase())) {
        list.add(_ModelEffortOption(
          effortLabel: split.effortLabel,
          fullValue: clean,
        ));
      }
      continue;
    }

    final split = _splitModelEffortLabel(clean);
    final list = stdMap.putIfAbsent(split.baseName, () => []);
    if (!list.any((o) => o.fullValue.toLowerCase() == clean.toLowerCase())) {
      list.add(_ModelEffortOption(
        effortLabel: split.effortLabel,
        fullValue: clean,
      ));
    }
  }

  return (
    orchestrator: orchMap.entries
        .map((e) => _ModelGroupEntry(baseName: e.key, options: e.value))
        .toList(),
    standard: stdMap.entries
        .map((e) => _ModelGroupEntry(baseName: e.key, options: e.value))
        .toList(),
    hasBareOrchestrator: hasBareOrch,
  );
}

String _shortEffortChipLabel(String effortLabel) {
  return switch (effortLabel.toLowerCase()) {
    'low' => '低 Low',
    'medium' => '中 Med',
    'high' => '高 High',
    'extra high' => '极高 XHigh',
    'thinking' => '深度',
    _ => effortLabel,
  };
}

String _normModelCmp(String value) => value
    .toLowerCase()
    .replaceAll('·', ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// Opens the remote AI model, Orchestrator sub-model, and Thinking effort picker sheet.
void openModelPickerSheet(
  BuildContext context,
  WidgetRef ref,
  String activeModel,
  List<String> availableModels,
  String? targetWindowId,
) {
  final actions = ref.read(hostActionProvider);
  final p = VibeTheme.paletteOf(context);
  const fallbackModels = <String>[
    'Gemini 4 Neon Low',
    'Gemini 4 Neon Medium',
    'Gemini 4 Neon High',
    'Gemini 4 Neon Extra High',
    'Gemini 4 Carbon Low',
    'Gemini 4 Carbon Medium',
    'Gemini 4 Carbon High',
    'Gemini 4 Argon Low',
    'Gemini 4 Argon Medium',
    'Gemini 4 Argon High',
    'Gemini 4 Hydrogen Low',
    'Gemini 4 Hydrogen Medium',
    'Gemini 4 Hydrogen High',
    'Gemini 4 Hydrogen Extra High',
    'Gemini 3.8 Flash Low',
    'Gemini 3.8 Flash Medium',
    'Gemini 3.8 Flash High',
    'Claude Opus 5.5 Low',
    'Claude Opus 5.5 Medium',
    'Claude Opus 5.5 High',
    'Claude Sonnet 5.5 Low',
    'Claude Sonnet 5.5 Medium',
    'Claude Sonnet 5.5 High',
    'GPT-OSS 120B (Medium)',
    'Orchestrator · Gemini 4 Neon Low',
    'Orchestrator · Gemini 4 Neon Medium',
    'Orchestrator · Gemini 4 Neon High',
    'Orchestrator · Gemini 4 Neon Extra High',
    'Orchestrator · Gemini 4 Carbon Low',
    'Orchestrator · Gemini 4 Carbon Medium',
    'Orchestrator · Gemini 4 Carbon High',
    'Orchestrator · Gemini 4 Argon Low',
    'Orchestrator · Gemini 4 Argon Medium',
    'Orchestrator · Gemini 4 Argon High',
    'Orchestrator · Claude Opus 5.5 Low',
    'Orchestrator · Claude Opus 5.5 Medium',
    'Orchestrator · Claude Opus 5.5 High',
  ];

  final initialCleaned = <String>[];
  for (final raw in availableModels) {
    final cleaned = cleanModelDisplay(raw);
    if (cleaned.isEmpty) continue;
    if (!RegExp(r'^select\s+model', caseSensitive: false).hasMatch(cleaned) &&
        !initialCleaned.any((e) => e.toLowerCase() == cleaned.toLowerCase())) {
      initialCleaned.add(cleaned);
    }
  }

  var models = initialCleaned.isNotEmpty
      ? initialCleaned
      : List<String>.from(fallbackModels);
  var currentActive = cleanModelDisplay(activeModel);
  var currentPermMode = '';
  var permissionModes = const <({String id, String label, String zh})>[];
  var loadingLive = true;
  var initialized = false;
  var liveSource = '';

  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: p.bg,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setSheetState) {
        Future<void> refreshModels() async {
          if (ctx.mounted) {
            setSheetState(() => loadingLive = true);
          }
          final res = await actions.fetchHostModels(windowId: targetWindowId);
          if (!ctx.mounted) return;
          setSheetState(() {
            loadingLive = false;
            if (res.source.isNotEmpty) {
              liveSource = res.source;
            }
            final fetchedClean = <String>[];
            for (final raw in res.models) {
              final cleaned = cleanModelDisplay(raw);
              if (cleaned.isEmpty) continue;
              if (!fetchedClean
                  .any((e) => e.toLowerCase() == cleaned.toLowerCase())) {
                fetchedClean.add(cleaned);
              }
            }
            if (fetchedClean.isNotEmpty) {
              models = fetchedClean;
            }
            final fetchedActive = cleanModelDisplay(res.activeModel);
            if (fetchedActive.isNotEmpty) {
              currentActive = fetchedActive;
            }
            if (res.activePermissionMode.isNotEmpty) {
              currentPermMode = res.activePermissionMode;
            }
            if (res.permissionModes.isNotEmpty) {
              permissionModes = res.permissionModes;
            }
          });
        }

        void selectTargetModel(String targetModel) {
          Navigator.of(ctx).pop();
          HapticFeedback.mediumImpact();
          actions.sendControlKey(
            key: 'vh:select_model:$targetModel',
            targetWindowId: targetWindowId,
          );
          for (final ms in const [1100, 2100]) {
            Future<void>.delayed(Duration(milliseconds: ms), () {
              unawaited(
                ref.read(windowContentProvider.notifier).fetchContent(),
              );
            });
          }
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('已向被控端发送模型切换指令: $targetModel'),
              duration: const Duration(milliseconds: 1400),
            ),
          );
        }

        void selectPermissionMode(String modeId, String displayLabel) {
          HapticFeedback.mediumImpact();
          setSheetState(() {
            currentPermMode = modeId;
          });
          actions.sendControlKey(
            key: 'vh:select_mode:$modeId',
            targetWindowId: targetWindowId,
          );
          Future<void>.delayed(const Duration(milliseconds: 900), () {
            if (ctx.mounted) {
              unawaited(refreshModels());
            }
          });
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('已切换 Agent 权限模式: $displayLabel'),
              duration: const Duration(milliseconds: 1400),
            ),
          );
        }

        if (!initialized) {
          initialized = true;
          Future<void>.microtask(refreshModels);
        }

        final parsed = _parseModelGroups(models);
        final activeNorm = _normModelCmp(currentActive);

        bool isOptionActive(_ModelEffortOption opt) {
          if (activeNorm.isEmpty) return false;
          return activeNorm == _normModelCmp(opt.fullValue);
        }

        Widget effortPill(_ModelEffortOption opt) {
          final selected = isOptionActive(opt);
          final label = opt.effortLabel.isNotEmpty
              ? _shortEffortChipLabel(opt.effortLabel)
              : '默认';
          return InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => selectTargetModel(opt.fullValue),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
              decoration: BoxDecoration(
                color: selected
                    ? p.accent
                    : p.panelAlt.withValues(alpha: p.isDark ? 0.9 : 1.0),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: selected ? p.accent : p.border,
                ),
              ),
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                  color: selected ? Colors.white : p.text,
                ),
              ),
            ),
          );
        }

        Widget buildGroupCard(
          _ModelGroupEntry group, {
          bool insideOrchestrator = false,
        }) {
          final hasEfforts = group.options.length > 1 ||
              group.options.first.effortLabel.isNotEmpty;
          final groupSelected = group.options.any(isOptionActive);

          if (!hasEfforts && group.options.length == 1) {
            final single = group.options.first;
            final selected = isOptionActive(single);
            return InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () => selectTargetModel(single.fullValue),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color: selected
                      ? p.accent.withValues(alpha: 0.14)
                      : (insideOrchestrator ? p.bg : p.panel),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: selected ? p.accent : p.border,
                    width: selected ? 1.4 : 1.0,
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      insideOrchestrator
                          ? Icons.subdirectory_arrow_right_rounded
                          : Icons.auto_awesome_rounded,
                      size: 16,
                      color: selected ? p.accent : p.muted,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        group.baseName,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight:
                              selected ? FontWeight.w700 : FontWeight.w500,
                          color: p.text,
                        ),
                      ),
                    ),
                    if (selected)
                      Icon(Icons.check_circle_rounded,
                          size: 18, color: p.accent),
                  ],
                ),
              ),
            );
          }

          return Container(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
            decoration: BoxDecoration(
              color: groupSelected
                  ? p.accent.withValues(alpha: insideOrchestrator ? 0.14 : 0.10)
                  : (insideOrchestrator ? p.bg : p.panel),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: groupSelected ? p.accent : p.border,
                width: groupSelected ? 1.4 : 1.0,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      insideOrchestrator
                          ? Icons.subdirectory_arrow_right_rounded
                          : Icons.auto_awesome_rounded,
                      size: 15,
                      color: groupSelected ? p.accent : p.muted,
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        group.baseName,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight:
                              groupSelected ? FontWeight.w700 : FontWeight.w600,
                          color: p.text,
                        ),
                      ),
                    ),
                    if (groupSelected)
                      Icon(Icons.check_circle_rounded,
                          size: 16, color: p.accent),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [for (final opt in group.options) effortPill(opt)],
                ),
              ],
            ),
          );
        }

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.psychology_alt_rounded, size: 20, color: p.accent),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '模型与思考强度选择',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: p.text,
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: loadingLive ? null : refreshModels,
                      tooltip: '刷新模型列表',
                      icon: loadingLive
                          ? SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: p.accent,
                              ),
                            )
                          : Icon(Icons.refresh_rounded, size: 17, color: p.muted),
                    ),
                    TextButton.icon(
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        showUsageQuotaSheet(
                          context,
                          ref,
                          targetWindowId: targetWindowId,
                        );
                      },
                      icon: const Icon(Icons.data_usage_rounded, size: 14),
                      label: const Text('额度查询', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text(
                    loadingLive
                        ? '正在从远端实时读取模型、档位与权限状态...'
                        : (liveSource == 'cdp_live'
                            ? '已同步远端实时模型列表 (${models.length} 个档位)'
                            : '当前显示可用模型与强度档位 (${models.length} 项)'),
                    style: TextStyle(fontSize: 11, color: p.muted),
                  ),
                ),
                if (permissionModes.isNotEmpty) ...[
                  Container(
                    padding: const EdgeInsets.fromLTRB(10, 8, 10, 9),
                    decoration: BoxDecoration(
                      color: p.panel,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: p.border),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.shield_outlined,
                              size: 14,
                              color: p.accent,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              'Agent 权限模式',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: p.text,
                              ),
                            ),
                            const Spacer(),
                            if (currentPermMode.isNotEmpty)
                              Text(
                                currentPermMode.toUpperCase(),
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                  color: p.accent,
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 7),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final mode in permissionModes)
                              Builder(
                                builder: (_) {
                                  final selected =
                                      currentPermMode.toLowerCase() ==
                                          mode.id.toLowerCase();
                                  final isTurbo =
                                      mode.id.toLowerCase() == 'turbo';
                                  final activeColor = isTurbo
                                      ? const Color(0xFFD97706)
                                      : p.accent;
                                  return InkWell(
                                    borderRadius: BorderRadius.circular(9),
                                    onTap: () => selectPermissionMode(
                                      mode.id,
                                      '${mode.label} (${mode.zh})',
                                    ),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 9,
                                        vertical: 6,
                                      ),
                                      decoration: BoxDecoration(
                                        color: selected
                                            ? activeColor.withValues(
                                                alpha: 0.14)
                                            : p.bg,
                                        borderRadius: BorderRadius.circular(9),
                                        border: Border.all(
                                          color: selected
                                              ? activeColor
                                              : p.border,
                                          width: selected ? 1.3 : 1,
                                        ),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          if (isTurbo) ...[
                                            Icon(
                                              Icons.bolt_rounded,
                                              size: 13,
                                              color: selected
                                                  ? activeColor
                                                  : p.muted,
                                            ),
                                            const SizedBox(width: 3),
                                          ],
                                          Text(
                                            mode.label,
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              fontWeight: selected
                                                  ? FontWeight.w700
                                                  : FontWeight.w600,
                                              color: selected
                                                  ? activeColor
                                                  : p.text,
                                            ),
                                          ),
                                          const SizedBox(width: 4),
                                          Text(
                                            mode.zh,
                                            style: TextStyle(
                                              fontSize: 10.5,
                                              color: selected
                                                  ? activeColor
                                                  : p.muted,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  );
                                },
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                const SizedBox(height: 2),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.of(ctx).size.height * 0.56,
                  ),
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      if (parsed.orchestrator.isNotEmpty ||
                          parsed.hasBareOrchestrator) ...[
                        Container(
                          margin: const EdgeInsets.only(bottom: 10),
                          padding: const EdgeInsets.all(11),
                          decoration: BoxDecoration(
                            color: p.accent.withValues(alpha: 0.06),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(
                              color: p.accent.withValues(alpha: 0.35),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                children: [
                                  Icon(Icons.hub_rounded,
                                      size: 17, color: p.accent),
                                  const SizedBox(width: 7),
                                  Expanded(
                                    child: Text(
                                      'Orchestrator · 智能编排模型',
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w700,
                                        color: p.text,
                                      ),
                                    ),
                                  ),
                                  if (parsed.hasBareOrchestrator &&
                                      parsed.orchestrator.isEmpty)
                                    TextButton(
                                      onPressed: () =>
                                          selectTargetModel('Orchestrator'),
                                      child: const Text('直接启用'),
                                    ),
                                ],
                              ),
                              if (parsed.orchestrator.isNotEmpty) ...[
                                const SizedBox(height: 8),
                                for (int i = 0;
                                    i < parsed.orchestrator.length;
                                    i++) ...[
                                  if (i > 0) const SizedBox(height: 7),
                                  buildGroupCard(
                                    parsed.orchestrator[i],
                                    insideOrchestrator: true,
                                  ),
                                ],
                              ],
                            ],
                          ),
                        ),
                      ],
                      for (int i = 0; i < parsed.standard.length; i++) ...[
                        if (i > 0) const SizedBox(height: 8),
                        buildGroupCard(parsed.standard[i]),
                      ],
                    ],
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

String _formatTokenCompact(int tokens) {
  if (tokens >= 1000000) {
    return '${(tokens / 1000000).toStringAsFixed(1)}M';
  }
  if (tokens >= 1000) {
    return '${(tokens / 1000).toStringAsFixed(1)}K';
  }
  return '$tokens';
}

/// Opens a live Usage & Remaining Quota modal bottom sheet backed by `/api/host/usage`.
void showUsageQuotaSheet(
  BuildContext context,
  WidgetRef ref, {
  String? targetWindowId,
}) {
  final p = VibeTheme.paletteOf(context);
  Future<HostUsageReport> loadUsageReport() {
    final winState = ref.read(windowControllerProvider);
    final contentState = ref.read(windowContentProvider);
    final sessionId = contentState.content?.activeSessionId ??
        contentState.selectedSessionId;
    final windowId = targetWindowId ?? winState.selectedWindowId;
    return ref.read(hostActionProvider).fetchHostUsage(
          sessionId: sessionId,
          windowId: windowId,
        );
  }

  Future<HostUsageReport> reportFuture = loadUsageReport();

  String modelSourceLabel(String src) {
    return switch (src) {
      'cdp_live' => 'CDP 实时',
      'uia_live' => '窗口实时',
      'ocr_live' => '屏幕识别',
      'transcript' => '对话日志',
      _ => '',
    };
  }

  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: p.bg,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setSheetState) {
        Widget statCard(String label, String value, Color accent) {
          return Expanded(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
              decoration: BoxDecoration(
                color: p.panel,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: p.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    value,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      fontFamily: 'monospace',
                      color: accent,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    label,
                    style: TextStyle(fontSize: 11, color: p.muted),
                  ),
                ],
              ),
            ),
          );
        }

        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(ctx).size.height * 0.80,
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(Icons.data_usage_rounded, size: 20, color: p.accent),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '当前对话用量与剩余额度',
                          style: TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w700,
                            color: p.text,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '刷新',
                        onPressed: () {
                          HapticFeedback.selectionClick();
                          setSheetState(() {
                            reportFuture = loadUsageReport();
                          });
                        },
                        icon: Icon(Icons.refresh_rounded, color: p.accent),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Flexible(
                    child: FutureBuilder<HostUsageReport>(
                      future: reportFuture,
                      builder: (ctx, snap) {
                        if (snap.connectionState == ConnectionState.waiting) {
                          return const Padding(
                            padding: EdgeInsets.symmetric(vertical: 42),
                            child: Center(
                              child: CircularProgressIndicator(strokeWidth: 2.4),
                            ),
                          );
                        }
                        final report = snap.data;
                        if (report == null || report.error != null) {
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 28),
                            child: Center(
                              child: Text(
                                report?.error ?? '暂未获取到数据',
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: 13, color: p.danger),
                              ),
                            ),
                          );
                        }

                        final srcLabel =
                            modelSourceLabel(report.currentModelSource);

                        return SingleChildScrollView(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              // 1. Current active conversation (bound by session_id + window_id)
                              Text(
                                '当前对话',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                  color: p.muted,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Container(
                                padding: const EdgeInsets.all(12),
                                decoration: BoxDecoration(
                                  color: p.panel,
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(
                                    color: p.accent.withValues(alpha: 0.35),
                                  ),
                                ),
                                child: report.currentTitle.isEmpty &&
                                        report.currentModel.isEmpty
                                    ? Text(
                                        '暂无活动会话日志，请先在聊天页选中目标窗口或对话',
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: p.muted,
                                        ),
                                      )
                                    : Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          if (report.currentTitle.isNotEmpty)
                                            Text(
                                              report.currentTitle,
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 13.5,
                                                fontWeight: FontWeight.w700,
                                                color: p.text,
                                              ),
                                            ),
                                          if (report
                                              .currentModel.isNotEmpty) ...[
                                            const SizedBox(height: 6),
                                            Wrap(
                                              spacing: 6,
                                              runSpacing: 4,
                                              crossAxisAlignment:
                                                  WrapCrossAlignment.center,
                                              children: [
                                                Container(
                                                  padding: const EdgeInsets
                                                      .symmetric(
                                                      horizontal: 8,
                                                      vertical: 3),
                                                  decoration: BoxDecoration(
                                                    color: p.accent
                                                        .withValues(alpha: 0.14),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            7),
                                                  ),
                                                  child: Text(
                                                    cleanModelDisplay(
                                                        report.currentModel),
                                                    style: TextStyle(
                                                      fontSize: 11.5,
                                                      fontWeight:
                                                          FontWeight.w600,
                                                      color: p.accent,
                                                    ),
                                                  ),
                                                ),
                                                if (srcLabel.isNotEmpty)
                                                  Container(
                                                    padding: const EdgeInsets
                                                        .symmetric(
                                                        horizontal: 6,
                                                        vertical: 2),
                                                    decoration: BoxDecoration(
                                                      color: p.panelAlt,
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                              6),
                                                    ),
                                                    child: Text(
                                                      srcLabel,
                                                      style: TextStyle(
                                                        fontSize: 10.5,
                                                        color: p.muted,
                                                      ),
                                                    ),
                                                  ),
                                              ],
                                            ),
                                          ],
                                          const SizedBox(height: 10),
                                          Row(
                                            children: [
                                              statCard(
                                                '当前上下文',
                                                report.currentContextTokens > 0
                                                    ? _formatTokenCompact(report
                                                        .currentContextTokens)
                                                    : '--',
                                                p.accent,
                                              ),
                                              const SizedBox(width: 8),
                                              statCard(
                                                report.currentExactTokens
                                                    ? '累计精确 Token'
                                                    : '累计估算 Token',
                                                _formatTokenCompact(
                                                    report.currentEstTokens),
                                                p.success,
                                              ),
                                            ],
                                          ),
                                          const SizedBox(height: 8),
                                          Row(
                                            children: [
                                              statCard(
                                                '对话轮次',
                                                '${report.currentTurns}',
                                                p.text,
                                              ),
                                              const SizedBox(width: 8),
                                              statCard(
                                                '工具调用',
                                                '${report.currentTools}',
                                                const Color(0xFF0EA5E9),
                                              ),
                                            ],
                                          ),
                                          if (report.currentExactTokens) ...[
                                            const SizedBox(height: 8),
                                            Text(
                                              '精确累计 · 输入 ${_formatTokenCompact(report.currentInputTokens)} · 输出 ${_formatTokenCompact(report.currentOutputTokens)} · 缓存命中 ${_formatTokenCompact(report.currentCacheReadTokens)}',
                                              style: TextStyle(
                                                fontSize: 11,
                                                fontFamily: 'monospace',
                                                color: p.muted,
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                              ),

                              const SizedBox(height: 14),
                              // 2. Account / model remaining quotas
                              Text(
                                '账号剩余额度',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                  color: p.muted,
                                ),
                              ),
                              const SizedBox(height: 8),
                              if (report.quotas.isEmpty)
                                Container(
                                  padding: const EdgeInsets.all(12),
                                  decoration: BoxDecoration(
                                    color: p.panel,
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(color: p.border),
                                  ),
                                  child: Text(
                                    '暂无可用实时额度数据（Antigravity 2.0 账户额度由服务端下发，本地不落盘明文余额；宿主机开启 CDP 并在电脑端展开额度弹窗后点右上角刷新可读取）。',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: p.muted,
                                      height: 1.4,
                                    ),
                                  ),
                                )
                              else
                                for (final q in report.quotas) ...[
                                  Builder(
                                    builder: (_) {
                                      final pct = q.remainingPercent ?? 0.0;
                                      final barColor = pct >= 70
                                          ? p.success
                                          : (pct >= 30
                                              ? p.warning
                                              : p.danger);
                                      final sourceTag = switch (q.source) {
                                        'cdp_view_usage' => 'View Usage',
                                        'cdp_live' => 'CDP 实时',
                                        _ => q.isFresh ? '有效缓存' : '近期快照',
                                      };
                                      return Container(
                                        margin:
                                            const EdgeInsets.only(bottom: 8),
                                        padding: const EdgeInsets.all(11),
                                        decoration: BoxDecoration(
                                          color: p.panel,
                                          borderRadius:
                                              BorderRadius.circular(12),
                                          border: Border.all(color: p.border),
                                        ),
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Row(
                                              children: [
                                                Expanded(
                                                  child: Text(
                                                    q.model,
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 13,
                                                      fontWeight:
                                                          FontWeight.w600,
                                                      color: p.text,
                                                    ),
                                                  ),
                                                ),
                                                Container(
                                                  padding: const EdgeInsets
                                                      .symmetric(
                                                      horizontal: 6,
                                                      vertical: 2),
                                                  decoration: BoxDecoration(
                                                    color: p.panelAlt,
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            6),
                                                  ),
                                                  child: Text(
                                                    sourceTag,
                                                    style: TextStyle(
                                                      fontSize: 10.5,
                                                      color: p.muted,
                                                    ),
                                                  ),
                                                ),
                                                const SizedBox(width: 8),
                                                Text(
                                                  q.remainingPercent != null
                                                      ? '${pct.toStringAsFixed(0)}%'
                                                      : '--',
                                                  style: TextStyle(
                                                    fontSize: 13.5,
                                                    fontWeight: FontWeight.w700,
                                                    fontFamily: 'monospace',
                                                    color: barColor,
                                                  ),
                                                ),
                                              ],
                                            ),
                                            const SizedBox(height: 6),
                                            ClipRRect(
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                              child: LinearProgressIndicator(
                                                value: (pct / 100.0)
                                                    .clamp(0.0, 1.0),
                                                minHeight: 6,
                                                backgroundColor: p.panelAlt,
                                                valueColor:
                                                    AlwaysStoppedAnimation(
                                                        barColor),
                                              ),
                                            ),
                                            if (q.resetIn.isNotEmpty ||
                                                q.resetAt.isNotEmpty) ...[
                                              const SizedBox(height: 5),
                                              Text(
                                                [
                                                  if (q.resetIn.isNotEmpty)
                                                    q.resetIn,
                                                  if (q.resetAt.isNotEmpty)
                                                    '(${q.resetAt})',
                                                ].join(' '),
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  color: p.muted,
                                                ),
                                              ),
                                            ],
                                          ],
                                        ),
                                      );
                                    },
                                  ),
                                ],

                              const SizedBox(height: 10),
                              // 3. Machine-wide today summary
                              Text(
                                '今日全机汇总 (${report.todaySessions} 个活跃会话)',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                  color: p.muted,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Row(
                                children: [
                                  statCard('今日轮次', '${report.todayTurns}',
                                      p.accent),
                                  const SizedBox(width: 8),
                                  statCard('工具调用', '${report.todayTools}',
                                      const Color(0xFF0EA5E9)),
                                  const SizedBox(width: 8),
                                  statCard(
                                      '今日 Token',
                                      _formatTokenCompact(
                                          report.todayEstTokens),
                                      p.success),
                                ],
                              ),
                              if (report.byModel.isNotEmpty) ...[
                                const SizedBox(height: 8),
                                Container(
                                  padding: const EdgeInsets.all(10),
                                  decoration: BoxDecoration(
                                    color: p.panel,
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(color: p.border),
                                  ),
                                  child: Column(
                                    children: [
                                      for (int i = 0;
                                          i < report.byModel.length;
                                          i++) ...[
                                        if (i > 0)
                                          Divider(
                                              height: 10, color: p.border),
                                        Row(
                                          children: [
                                            Expanded(
                                              child: Text(
                                                report.byModel[i].model,
                                                maxLines: 1,
                                                overflow:
                                                    TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  color: p.text,
                                                ),
                                              ),
                                            ),
                                            Text(
                                              '${report.byModel[i].turns} 轮 · ${_formatTokenCompact(report.byModel[i].estTokens)} tokens',
                                              style: TextStyle(
                                                fontSize: 11.5,
                                                fontFamily: 'monospace',
                                                color: p.muted,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              ],

                              if (report.note.isNotEmpty) ...[
                                const SizedBox(height: 10),
                                Text(
                                  report.note,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: p.muted,
                                    height: 1.4,
                                  ),
                                ),
                              ],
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
      },
    ),
  );
}
