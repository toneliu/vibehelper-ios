import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme.dart';
import '../../protocol/messages.dart';
import '../reader/native_chat_view.dart';
import '../reader/window_content_controller.dart';
import '../windows/window_controller.dart';
import 'project_sheets.dart';

/// Left-hand navigation drawer showing projects and grouped AI sessions.
class MobileSessionDrawer extends ConsumerWidget {
  const MobileSessionDrawer({
    super.key,
    required this.palette,
    required this.contentState,
    required this.connected,
    required this.winState,
    required this.projects,
    required this.defaultProjectRoot,
    required this.selectedProjectFilterId,
    required this.onSelectProjectFilter,
    required this.onReloadProjects,
    required this.onStartNewSession,
    required this.onOpenProjectIde,
    required this.onConfirmDeleteProject,
    this.onNavigateToChat,
  });

  final VibePalette palette;
  final WindowContentState contentState;
  final bool connected;
  final WindowListState winState;
  final List<ProjectItem> projects;
  final String defaultProjectRoot;
  final String? selectedProjectFilterId;
  final ValueChanged<String?> onSelectProjectFilter;
  final Future<void> Function() onReloadProjects;
  final VoidCallback onStartNewSession;
  final Future<void> Function(ProjectItem proj) onOpenProjectIde;
  final Future<void> Function(ProjectItem proj) onConfirmDeleteProject;
  final VoidCallback? onNavigateToChat;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = palette;
    final content = contentState.content;
    final sessions = content?.sessions ?? const <AgentSessionItem>[];
    final activeId = content?.activeSessionId;
    final blocks = content?.dialogBlocks ?? const <DialogBlockItem>[];
    final unreadCounts = contentState.unreadCounts;

    final mergedProjects = mergeProjectsWithSessions(projects, sessions);
    final sessionCounts = <String, int>{};
    final unreadByProject = <String, int>{};
    int unassignedCount = 0;
    int unassignedUnread = 0;
    for (final s in sessions) {
      final isUnread = s.id != activeId && (unreadCounts[s.id] ?? 0) > 0;
      if (s.projectId.isNotEmpty) {
        sessionCounts[s.projectId] = (sessionCounts[s.projectId] ?? 0) + 1;
        if (isUnread) {
          unreadByProject[s.projectId] =
              (unreadByProject[s.projectId] ?? 0) + 1;
        }
      } else {
        unassignedCount++;
        if (isUnread) {
          unassignedUnread++;
        }
      }
    }
    String? effectiveFilterId = selectedProjectFilterId;
    if (effectiveFilterId != null &&
        effectiveFilterId != '__unassigned__' &&
        !mergedProjects.any((proj) => proj.id == effectiveFilterId)) {
      effectiveFilterId = null;
    }
    if (effectiveFilterId == '__unassigned__' && unassignedCount == 0) {
      effectiveFilterId = null;
    }
    final activeProjFilter = effectiveFilterId != null &&
            effectiveFilterId != '__unassigned__'
        ? mergedProjects
            .where((proj) => proj.id == effectiveFilterId)
            .firstOrNull
        : null;

    String activeModel = content?.activeModel ?? '';
    if (activeModel.isEmpty) {
      for (final b in blocks.reversed) {
        if (b.model.isNotEmpty) {
          activeModel = b.model;
          break;
        }
      }
    }

    return Drawer(
      backgroundColor: p.bg,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        colors: [p.accent, const Color(0xFF06B6D4)],
                      ),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: const Icon(Icons.forum_rounded,
                        size: 18, color: Colors.white),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '项目与对话历史',
                          style: TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w700,
                            color: p.text,
                          ),
                        ),
                        Text(
                          '按项目归类 · 点击同步宿主机窗口',
                          style: TextStyle(fontSize: 11, color: p.muted),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '刷新项目与会话',
                    onPressed: connected
                        ? () {
                            unawaited(ref
                                .read(windowContentProvider.notifier)
                                .fetchContent());
                            unawaited(onReloadProjects());
                          }
                        : null,
                    icon: Icon(Icons.refresh_rounded, size: 19, color: p.muted),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: connected
                          ? () {
                              Navigator.of(context).pop();
                              HapticFeedback.lightImpact();
                              onStartNewSession();
                              ref
                                  .read(windowContentProvider.notifier)
                                  .startNewSession();
                              onNavigateToChat?.call();
                            }
                          : null,
                      icon: const Icon(Icons.add_comment_outlined, size: 15),
                      label: const Text(
                        '新建会话',
                        maxLines: 1,
                        softWrap: false,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      style: FilledButton.styleFrom(
                        backgroundColor: p.accent,
                        foregroundColor: Colors.white,
                        minimumSize: const Size(0, 38),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 8),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton.tonalIcon(
                      onPressed: connected
                          ? () => unawaited(
                                showCreateProjectSheet(
                                  context,
                                  ref,
                                  defaultRootDir: defaultProjectRoot,
                                  onCreated: () => unawaited(onReloadProjects()),
                                ),
                              )
                          : null,
                      icon: const Icon(Icons.create_new_folder_outlined,
                          size: 15),
                      label: const Text(
                        '新建项目',
                        maxLines: 1,
                        softWrap: false,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 38),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 8),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: connected
                    ? () {
                        Navigator.of(context).pop();
                        openModelPickerSheet(
                          context,
                          ref,
                          activeModel,
                          content?.availableModels ?? const <String>[],
                          winState.selectedWindowId,
                        );
                      }
                    : null,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 36),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  side: BorderSide(color: p.border),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(Icons.auto_awesome_rounded,
                        size: 15, color: p.accent),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        activeModel.isNotEmpty
                            ? '当前模型：$activeModel'
                            : '选择模型',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: p.text),
                      ),
                    ),
                    Icon(Icons.expand_more_rounded, size: 16, color: p.muted),
                  ],
                ),
              ),
              if (mergedProjects.isNotEmpty || unassignedCount > 0) ...[
                const SizedBox(height: 10),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _buildFilterChip(
                        p,
                        label: '全部',
                        count: sessions.length,
                        hasUnread: contentState.totalUnreadSessions > 0,
                        selected: effectiveFilterId == null,
                        onTap: () {
                          HapticFeedback.selectionClick();
                          onSelectProjectFilter(null);
                        },
                      ),
                      for (final proj in mergedProjects)
                        _buildFilterChip(
                          p,
                          label: proj.name,
                          icon: Icons.folder_rounded,
                          iconColor: const Color(0xFFF59E0B),
                          count: sessionCounts[proj.id] ?? proj.sessionCount,
                          hasUnread: (unreadByProject[proj.id] ?? 0) > 0,
                          selected: effectiveFilterId == proj.id,
                          onTap: () {
                            HapticFeedback.selectionClick();
                            onSelectProjectFilter(proj.id);
                          },
                        ),
                      if (unassignedCount > 0)
                        _buildFilterChip(
                          p,
                          label: '未归类',
                          icon: Icons.folder_off_outlined,
                          count: unassignedCount,
                          hasUnread: unassignedUnread > 0,
                          selected: effectiveFilterId == '__unassigned__',
                          onTap: () {
                            HapticFeedback.selectionClick();
                            onSelectProjectFilter('__unassigned__');
                          },
                        ),
                    ],
                  ),
                ),
              ],
              if (activeProjFilter != null) ...[
                const SizedBox(height: 8),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  decoration: BoxDecoration(
                    color: p.panelAlt,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: p.border),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    activeProjFilter.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                      color: p.text,
                                    ),
                                  ),
                                ),
                                if (activeProjFilter.isGit) ...[
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 5, vertical: 1),
                                    decoration: BoxDecoration(
                                      color:
                                          p.success.withValues(alpha: 0.14),
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      'Git',
                                      style: TextStyle(
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.w700,
                                        color: p.success,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            if (activeProjFilter.path.isNotEmpty)
                              Text(
                                activeProjFilter.path,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 10,
                                  fontFamily: 'monospace',
                                  color: p.muted,
                                ),
                              ),
                          ],
                        ),
                      ),
                      if (connected && activeProjFilter.path.isNotEmpty)
                        TextButton.icon(
                          onPressed: () =>
                              unawaited(onOpenProjectIde(activeProjFilter)),
                          icon: const Icon(Icons.open_in_new_rounded, size: 13),
                          label: const Text('IDE 打开',
                              style: TextStyle(fontSize: 11)),
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            minimumSize: const Size(0, 28),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                        ),
                      if (activeProjFilter.isCustom && connected)
                        IconButton(
                          tooltip: '移除项目记录',
                          onPressed: () => unawaited(
                              onConfirmDeleteProject(activeProjFilter)),
                          icon: Icon(Icons.delete_outline_rounded,
                              size: 16, color: p.muted),
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                              minWidth: 26, minHeight: 26),
                        ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 10),
              Divider(height: 1, color: p.border),
              if (contentState.totalUnreadSessions > 0) ...[
                const SizedBox(height: 6),
                Row(
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: p.danger,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '有 ${contentState.totalUnreadSessions} 个未读对话',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: p.text,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: () {
                        HapticFeedback.selectionClick();
                        ref
                            .read(windowContentProvider.notifier)
                            .markAllSessionsRead();
                      },
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: const Size(0, 26),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: const Text(
                        '全部已读',
                        style: TextStyle(fontSize: 11.5),
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 8),
              Expanded(
                child: (sessions.isEmpty && mergedProjects.isEmpty)
                    ? Center(
                        child: Text(
                          connected
                              ? '未读取到历史会话\n点击右上角切换目标 AI IDE 窗口后刷新'
                              : '请先在「主机」页连接 PC / 服务器',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                              fontSize: 12.5, color: p.muted, height: 1.6),
                        ),
                      )
                    : ListView(
                        children: _buildGroupedItems(
                          context,
                          ref,
                          p,
                          sessions: sessions,
                          mergedProjects: mergedProjects,
                          activeId: activeId,
                          effectiveFilterId: effectiveFilterId,
                          unreadCounts: unreadCounts,
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFilterChip(
    VibePalette p, {
    required String label,
    required bool selected,
    required VoidCallback onTap,
    IconData? icon,
    Color? iconColor,
    int? count,
    bool hasUnread = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: selected ? p.accent.withValues(alpha: 0.16) : p.panel,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: selected ? p.accent : p.border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(
                  icon,
                  size: 13,
                  color: selected ? p.accent : (iconColor ?? p.muted),
                ),
                const SizedBox(width: 4),
              ],
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 112),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected ? p.accent : p.text,
                  ),
                ),
              ),
              if (count != null) ...[
                const SizedBox(width: 4),
                Text(
                  '$count',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w600,
                    color: selected ? p.accent : p.muted,
                  ),
                ),
              ],
              if (hasUnread) ...[
                const SizedBox(width: 4),
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: p.danger,
                    shape: BoxShape.circle,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildProjectHeader(
    VibePalette p, {
    required ProjectItem? project,
    required String title,
    required int count,
  }) {
    final canOpenIde = connected && project != null && project.path.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 8, 2, 4),
      child: Row(
        children: [
          Icon(
            project != null
                ? Icons.folder_rounded
                : Icons.folder_off_outlined,
            size: 14,
            color: project != null ? const Color(0xFFF59E0B) : p.muted,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '$title ($count)',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: p.muted,
              ),
            ),
          ),
          if (canOpenIde)
            InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () => unawaited(onOpenProjectIde(project)),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.open_in_new_rounded, size: 12, color: p.accent),
                    const SizedBox(width: 3),
                    Text(
                      'IDE',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: p.accent,
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildSessionTile(
    BuildContext context,
    WidgetRef ref,
    VibePalette p,
    AgentSessionItem s,
    bool selected,
    List<ProjectItem> mergedProjects, {
    int unreadCount = 0,
  }) {
    Future<void> openAssign() async {
      await showAssignProjectSheet(
        context,
        ref,
        session: s,
        projects: mergedProjects,
        defaultRootDir: defaultProjectRoot,
        onAssigned: onReloadProjects,
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () {
          Navigator.of(context).pop();
          ref
              .read(windowContentProvider.notifier)
              .selectSession(s.id, title: s.title);
          onNavigateToChat?.call();
        },
        onLongPress: connected ? () => unawaited(openAssign()) : null,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          decoration: BoxDecoration(
            color: selected ? p.accent.withValues(alpha: 0.13) : p.panel,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected
                  ? p.accent
                  : (unreadCount > 0
                      ? p.danger.withValues(alpha: 0.45)
                      : p.border),
            ),
          ),
          child: Row(
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: p.accent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  s.agent.toUpperCase(),
                  style: TextStyle(
                    fontSize: 9.5,
                    fontWeight: FontWeight.w700,
                    color: p.accent,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: (selected || unreadCount > 0)
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: p.text,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${s.turnCount} 条消息${s.updatedAt.isNotEmpty ? ' · ${s.updatedAt}' : ''}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 10.5, color: p.muted),
                    ),
                  ],
                ),
              ),
              if (unreadCount > 0)
                Container(
                  margin: const EdgeInsets.only(right: 4),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5.5,
                    vertical: 1.5,
                  ),
                  decoration: BoxDecoration(
                    color: p.danger,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    unreadCount > 99 ? '99+' : '$unreadCount',
                    style: const TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                      height: 1.1,
                    ),
                  ),
                ),
              if (connected)
                IconButton(
                  tooltip: '归类到项目',
                  onPressed: () => unawaited(openAssign()),
                  icon: Icon(
                    Icons.drive_file_move_outlined,
                    size: 16,
                    color: p.muted,
                  ),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 28, minHeight: 28),
                ),
              if (connected && !s.id.startsWith('cdp:'))
                IconButton(
                  tooltip: '删除对话',
                  onPressed: () => unawaited(
                    confirmAndDeleteSession(
                      context,
                      ref,
                      session: s,
                      activeSessionId: selected ? s.id : null,
                    ).then((deleted) {
                      if (deleted) {
                        unawaited(onReloadProjects());
                      }
                    }),
                  ),
                  icon: Icon(
                    Icons.delete_outline_rounded,
                    size: 16,
                    color: p.muted,
                  ),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 28, minHeight: 28),
                ),
              if (selected)
                Icon(Icons.check_circle_rounded, size: 16, color: p.accent),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _buildGroupedItems(
    BuildContext context,
    WidgetRef ref,
    VibePalette p, {
    required List<AgentSessionItem> sessions,
    required List<ProjectItem> mergedProjects,
    required String? activeId,
    required String? effectiveFilterId,
    Map<String, int> unreadCounts = const <String, int>{},
  }) {
    final projectById = {for (final proj in mergedProjects) proj.id: proj};
    if (effectiveFilterId == null) {
      final grouped = <String, List<AgentSessionItem>>{};
      final groupOrder = <String>[];
      for (final s in sessions) {
        final key = s.projectId.isNotEmpty ? s.projectId : '__unassigned__';
        if (!grouped.containsKey(key)) {
          grouped[key] = <AgentSessionItem>[];
          if (key != '__unassigned__') {
            groupOrder.add(key);
          }
        }
        grouped[key]!.add(s);
      }
      if (grouped.containsKey('__unassigned__')) {
        groupOrder.add('__unassigned__');
      }

      final widgets = <Widget>[];
      for (final gid in groupOrder) {
        final items = grouped[gid]!;
        final proj = gid == '__unassigned__' ? null : projectById[gid];
        final title = gid == '__unassigned__'
            ? '未归类对话'
            : (proj?.name ??
                (items.first.projectName.isNotEmpty
                    ? items.first.projectName
                    : gid));
        widgets.add(
          _buildProjectHeader(
            p,
            project: proj,
            title: title,
            count: items.length,
          ),
        );
        for (final s in items) {
          final isSel = s.id == activeId;
          widgets.add(
            _buildSessionTile(
              context,
              ref,
              p,
              s,
              isSel,
              mergedProjects,
              unreadCount: isSel ? 0 : (unreadCounts[s.id] ?? 0),
            ),
          );
        }
      }

      final emptyProjects = mergedProjects
          .where((proj) => !grouped.containsKey(proj.id))
          .toList();
      if (emptyProjects.isNotEmpty) {
        widgets.add(
          Padding(
            padding: const EdgeInsets.fromLTRB(2, 10, 2, 4),
            child: Text(
              '其他项目 (${emptyProjects.length})',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: p.muted,
              ),
            ),
          ),
        );
        for (final proj in emptyProjects) {
          widgets.add(
            Padding(
              padding: const EdgeInsets.only(bottom: 7),
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () {
                  HapticFeedback.selectionClick();
                  onSelectProjectFilter(proj.id);
                },
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                  decoration: BoxDecoration(
                    color: p.panel,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: p.border),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.folder_rounded,
                          size: 17, color: Color(0xFFF59E0B)),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              proj.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: p.text,
                              ),
                            ),
                            Text(
                              '暂无关联对话 · 点击查看或右上打开 IDE',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 10.5, color: p.muted),
                            ),
                          ],
                        ),
                      ),
                      if (connected && proj.path.isNotEmpty)
                        IconButton(
                          tooltip: '在 IDE 打开',
                          onPressed: () => unawaited(onOpenProjectIde(proj)),
                          icon: Icon(Icons.open_in_new_rounded,
                              size: 15, color: p.accent),
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                              minWidth: 28, minHeight: 28),
                        ),
                      if (proj.isCustom && connected)
                        IconButton(
                          tooltip: '移除项目记录',
                          onPressed: () =>
                              unawaited(onConfirmDeleteProject(proj)),
                          icon: Icon(Icons.delete_outline_rounded,
                              size: 15, color: p.muted),
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                              minWidth: 28, minHeight: 28),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          );
        }
      }
      return widgets;
    }

    final filtered = sessions.where((s) {
      if (effectiveFilterId == '__unassigned__') return s.projectId.isEmpty;
      return s.projectId == effectiveFilterId;
    }).toList();

    if (filtered.isEmpty) {
      return [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 8),
          child: Text(
            connected
                ? '当前项目暂无历史对话\n可在上方「新建会话」或「IDE 打开」开始工作'
                : '暂无匹配的历史对话',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.5, color: p.muted, height: 1.6),
          ),
        ),
      ];
    }

    return [
      for (final s in filtered)
        _buildSessionTile(
          context,
          ref,
          p,
          s,
          s.id == activeId,
          mergedProjects,
          unreadCount: s.id == activeId ? 0 : (unreadCounts[s.id] ?? 0),
        ),
    ];
  }
}
