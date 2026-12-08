import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/app_settings.dart';
import '../../core/theme.dart';
import '../../protocol/messages.dart';
import '../connection/connection_controller.dart';
import '../reader/window_content_controller.dart';
import '../windows/window_controller.dart';
import 'access_log_sheet.dart';
import 'dev_ports_sheet.dart';
import 'host_monitor_card.dart';
import 'host_security_sheet.dart';
import 'mobile_shared_widgets.dart';

IconData ideIconFor(String ideId) {
  return switch (ideId.toLowerCase()) {
    'antigravity' => Icons.auto_awesome_rounded,
    'chatgpt' => Icons.chat_bubble_outline_rounded,
    'claude' => Icons.psychology_rounded,
    'vscode' => Icons.code_rounded,
    'cursor' => Icons.edit_note_rounded,
    'workbuddy' => Icons.smart_toy_outlined,
    _ => Icons.terminal_rounded,
  };
}

List<HostIdeApp> sortIdeApps(List<HostIdeApp> apps) {
  final list = List<HostIdeApp>.from(apps);
  int rank(HostIdeApp a) {
    if (a.running && a.cdpActive) return 0;
    if (a.running) return 1;
    if (a.installed) return 2;
    return 3;
  }

  list.sort((a, b) => rank(a).compareTo(rank(b)));
  return list;
}

/// Standalone 「主机」 tab widget extracted from [MobileVibePage].
class MobileHostTab extends ConsumerWidget {
  const MobileHostTab({
    super.key,
    required this.palette,
    required this.connected,
    required this.settings,
    required this.winState,
    this.liveHostInfo,
    required this.isVisible,
    required this.hostProbes,
    required this.probingHosts,
    required this.ideApps,
    required this.loadingApps,
    this.busyIdeId,
    required this.onProbeAllHosts,
    required this.onLoadHostApps,
    required this.onEditHost,
    required this.onConnectHost,
    required this.onOpenRemoteFiles,
    required this.onOpenWindowPicker,
    required this.onOpenIdeAccount,
    required this.onLaunchIde,
    required this.onFocusIde,
    required this.onSwitchTab,
    required this.onNotice,
    this.onOpenInAppPort,
    this.onOpenMiniApps,
    this.onPinDevPortMiniApp,
  });

  final VibePalette palette;
  final bool connected;
  final AppSettings settings;
  final WindowListState winState;
  final HostInfo? liveHostInfo;
  final bool isVisible;
  final Map<String, HostHealthProbe> hostProbes;
  final bool probingHosts;
  final List<HostIdeApp> ideApps;
  final bool loadingApps;
  final String? busyIdeId;
  final Future<void> Function() onProbeAllHosts;
  final Future<void> Function() onLoadHostApps;
  final void Function({HostProfile? existing}) onEditHost;
  final Future<void> Function(HostProfile profile) onConnectHost;
  final VoidCallback onOpenRemoteFiles;
  final VoidCallback onOpenWindowPicker;
  final Future<void> Function({required String ideId, required String ideName})
      onOpenIdeAccount;
  final Future<void> Function(HostIdeApp app, {required bool restart})
      onLaunchIde;
  final Future<void> Function(HostIdeApp app) onFocusIde;
  final void Function(int tabIndex) onSwitchTab;
  final void Function(String msg, {bool isError}) onNotice;
  final void Function(int port, {String subpath, String? label})?
      onOpenInAppPort;
  final VoidCallback? onOpenMiniApps;
  final Future<void> Function(DevPortEntry entry)? onPinDevPortMiniApp;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = palette;
    final winCtrl = ref.read(windowControllerProvider.notifier);
    final hostBase = httpBaseFromWsUrl(settings.wsUrl);
    final sortedApps = sortIdeApps(ideApps);

    return RefreshIndicator(
      onRefresh: () async {
        await onProbeAllHosts();
        if (connected) {
          await onLoadHostApps();
          await winCtrl.refresh();
        }
      },
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
        children: [
          // Section 1: Multi-Host Dashboard Header
          Row(
            children: [
              Icon(Icons.dns_rounded, size: 18, color: p.accent),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  '多主机实时监测',
                  style: TextStyle(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w700,
                    color: p.text,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: probingHosts ? null : onProbeAllHosts,
                icon: probingHosts
                    ? const SizedBox(
                        width: 13,
                        height: 13,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh_rounded, size: 16),
                label: const Text('探测', style: TextStyle(fontSize: 12)),
              ),
              FilledButton.icon(
                onPressed: () => onEditHost(),
                icon: const Icon(Icons.add_rounded, size: 16),
                label: const Text('新增', style: TextStyle(fontSize: 12)),
                style: FilledButton.styleFrom(
                  backgroundColor: p.accent,
                  foregroundColor: Colors.white,
                  visualDensity: VisualDensity.compact,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),

          for (final profile in settings.hostProfiles) ...[
            _buildHostHealthCard(
              ref,
              p: p,
              profile: profile,
              isActive: profile.id == settings.activeHostId,
              connected: connected && profile.id == settings.activeHostId,
              probe: hostProbes[profile.id],
              liveHostInfo: connected && profile.id == settings.activeHostId
                  ? liveHostInfo
                  : null,
              canDelete: settings.hostProfiles.length > 1,
            ),
            const SizedBox(height: 10),
          ],

          // Host Resource Monitor, Live Logs & Remote Files
          HostMonitorCard(
            hostHttpBase: hostBase,
            hostToken: settings.token,
            tlsCertSha256: settings.activeHost.tlsCertSha256,
            connected: connected,
            palette: p,
            onOpenFiles: onOpenRemoteFiles,
            isVisible: isVisible,
          ),
          const SizedBox(height: 10),

          // Dev Server Ports Discovery & Authenticated Preview Card
          DevPortsCard(
            hostHttpBase: hostBase,
            hostToken: settings.token,
            tlsCertSha256: settings.activeHost.tlsCertSha256,
            connected: connected,
            palette: p,
            onOpenInAppWebView: onOpenInAppPort,
            onOpenMiniAppLauncher: onOpenMiniApps,
            onPinMiniApp: onPinDevPortMiniApp,
          ),
          const SizedBox(height: 10),

          // Host Security & Device Pairing Card
          InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () {
              if (!connected) {
                onNotice('请先连接到目标宿主机再管理安全配置', isError: true);
                return;
              }
              final active = settings.activeHost;
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => HostSecurityPage(
                    hostName: active.name.trim().isNotEmpty
                        ? active.name.trim()
                        : inferHostLabel(active.wsUrl),
                  ),
                ),
              );
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: p.panel,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: p.border),
              ),
              child: Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: p.success.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(Icons.verified_user_rounded,
                        size: 20, color: p.success),
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '主机安全、配对码与 TLS 加密',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color: p.text,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '生成 6 位配对码、设置主密码、开关 HTTPS/WSS、吊销设备',
                          style: TextStyle(fontSize: 11.5, color: p.muted),
                        ),
                      ],
                    ),
                  ),
                  Icon(Icons.chevron_right_rounded, color: p.muted),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),

          // Security & Audit Log Card
          InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () {
              final active = settings.activeHost;
              final base = httpBaseFromWsUrl(active.wsUrl);
              if (base == null) {
                onNotice('当前主机地址无效，无法读取访问日志', isError: true);
                return;
              }
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => AccessLogPage(
                    hostHttpBase: base,
                    hostToken: active.token,
                    tlsCertSha256: active.tlsCertSha256,
                    hostName: active.name.trim().isNotEmpty
                        ? active.name.trim()
                        : inferHostLabel(active.wsUrl),
                  ),
                ),
              );
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: p.panel,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: p.border),
              ),
              child: Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: p.accent.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(Icons.policy_rounded,
                        size: 20, color: p.accent),
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'IP 访问与终端审计日志',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color: p.text,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '查看所有连接过宿主机的 IP、语音/注入、终端命令与异常访问',
                          style: TextStyle(fontSize: 11.5, color: p.muted),
                        ),
                      ],
                    ),
                  ),
                  Icon(Icons.chevron_right_rounded, color: p.muted),
                ],
              ),
            ),
          ),

          const SizedBox(height: 10),

          // Section 2: AI IDE CDP Launcher & Switcher
          Row(
            children: [
              Icon(Icons.rocket_launch_rounded, size: 18, color: p.accent),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  'AI IDE 启动与切换 (CDP 零抢焦)',
                  style: TextStyle(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w700,
                    color: p.text,
                  ),
                ),
              ),
              IconButton(
                tooltip: '刷新 IDE 列表',
                onPressed: connected && !loadingApps ? onLoadHostApps : null,
                icon: loadingApps
                    ? const SizedBox(
                        width: 15,
                        height: 15,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Icon(Icons.refresh_rounded, size: 18, color: p.muted),
              ),
            ],
          ),
          const SizedBox(height: 6),
          if (!connected)
            vibeEmptyHintCard(p,
                '连接任意主机后，自动扫描并支持一键启动 Antigravity / ChatGPT / Claude / VS Code / Cursor / WorkBuddy')
          else if (ideApps.isEmpty)
            vibeEmptyHintCard(p,
                loadingApps ? '正在扫描宿主机已安装的 AI 应用...' : '点击右上角刷新扫描宿主机 AI 应用')
          else
            for (final app in sortedApps) ...[
              _buildIdeAppCard(p, app),
              const SizedBox(height: 8),
            ],

          const SizedBox(height: 10),

          // Section 3: Target Window Quick Lock
          Row(
            children: [
              Icon(Icons.desktop_windows_rounded, size: 18, color: p.accent),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  '目标窗口锁定 (${winState.windows.length})',
                  style: TextStyle(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w700,
                    color: p.text,
                  ),
                ),
              ),
              TextButton(
                onPressed: connected ? onOpenWindowPicker : null,
                child: const Text('展开全部', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          const SizedBox(height: 6),
          if (!connected)
            vibeEmptyHintCard(p, '连接主机后可在此选择注入目标窗口')
          else if (winState.windows.isEmpty)
            vibeEmptyHintCard(p, '暂未发现窗口，可点击顶部「焦点窗口」或下拉刷新')
          else
            for (final w in winState.windows.take(6)) ...[
              InkWell(
                borderRadius: BorderRadius.circular(13),
                onTap: () {
                  HapticFeedback.selectionClick();
                  winCtrl.selectWindow(w.id);
                  unawaited(ref
                      .read(windowContentProvider.notifier)
                      .fetchContent(resetSession: true));
                  onSwitchTab(0);
                },
                child: Container(
                  margin: const EdgeInsets.only(bottom: 7),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: w.id == winState.selectedWindowId
                        ? p.accent.withValues(alpha: 0.12)
                        : p.panel,
                    borderRadius: BorderRadius.circular(13),
                    border: Border.all(
                      color: w.id == winState.selectedWindowId
                          ? p.accent
                          : p.border,
                    ),
                  ),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: p.panelAlt,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          w.app,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: p.accent,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          w.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 13, color: p.text),
                        ),
                      ),
                      if (w.id == winState.selectedWindowId)
                        Icon(Icons.check_circle_rounded,
                            size: 16, color: p.accent),
                    ],
                  ),
                ),
              ),
            ],
        ],
      ),
    );
  }

  Widget _buildHostHealthCard(
    WidgetRef ref, {
    required VibePalette p,
    required HostProfile profile,
    required bool isActive,
    required bool connected,
    required HostHealthProbe? probe,
    HostInfo? liveHostInfo,
    required bool canDelete,
  }) {
    final online = connected || (probe?.online ?? false);
    final agentStatusLabel = switch (probe?.agentStatus ?? 'idle') {
      'working' => '执行中',
      'waiting_approval' => '待审批',
      _ => '空闲',
    };
    final agentColor = switch (probe?.agentStatus ?? 'idle') {
      'working' => p.accent,
      'waiting_approval' => p.warning,
      _ => p.muted,
    };

    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: p.panel,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: isActive ? p.accent : p.border,
          width: isActive ? 1.5 : 1.0,
        ),
        boxShadow: p.isDark
            ? null
            : [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.03),
                  blurRadius: 10,
                  offset: const Offset(0, 2),
                ),
              ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 9,
                height: 9,
                decoration: BoxDecoration(
                  color: online
                      ? p.success
                      : (probe == null ? p.warning : p.danger),
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  profile.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w700,
                    color: p.text,
                  ),
                ),
              ),
              if (connected)
                vibeMiniTag(p, '当前已连', p.success)
              else if (isActive)
                vibeMiniTag(p, '默认', p.accent),
              if (probe?.rttMs != null) ...[
                const SizedBox(width: 5),
                vibeMiniTag(p, '${probe!.rttMs}ms', p.muted),
              ],
            ],
          ),
          const SizedBox(height: 5),
          Text(
            profile.wsUrl,
            style: TextStyle(
                fontSize: 11.5, color: p.muted, fontFamily: 'monospace'),
          ),
          if (probe != null && probe.online) ...[
            const SizedBox(height: 7),
            Wrap(
              spacing: 6,
              runSpacing: 5,
              children: [
                vibeMiniTag(
                  p,
                  '${probe.osName.toUpperCase()} · ${probe.displayServer}',
                  p.text,
                ),
                if (probe.version.isNotEmpty)
                  vibeMiniTag(
                    p,
                    probe.buildId.isNotEmpty
                        ? 'v${probe.version} · ${probe.buildId}'
                        : 'v${probe.version}',
                    p.muted,
                  ),
                vibeMiniTag(p, '窗口 ${probe.windowCount}', p.text),
                vibeMiniTag(p, 'Agent $agentStatusLabel', agentColor),
                if (probe.cdpActiveCount > 0)
                  vibeMiniTag(p, 'CDP ${probe.cdpActiveCount} 激活', p.success),
              ],
            ),
            if (probe.activeSessionTitle.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                '当前会话: ${probe.activeSessionTitle}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: p.muted),
              ),
            ],
          ] else if (connected) ...[
            const SizedBox(height: 7),
            Wrap(
              spacing: 6,
              runSpacing: 5,
              children: [
                if (liveHostInfo != null)
                  vibeMiniTag(
                    p,
                    '${liveHostInfo.os.toUpperCase()} · ${liveHostInfo.displayServer}',
                    p.text,
                  ),
                vibeMiniTag(p, 'WS 已连接', p.success),
              ],
            ),
          ] else if (probe != null && probe.error != null) ...[
            const SizedBox(height: 5),
            Text(
              '离线 (${probe.error})',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: p.danger),
            ),
          ],
          const SizedBox(height: 9),
          Row(
            children: [
              FilledButton.tonal(
                onPressed: () => onConnectHost(profile),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  backgroundColor: p.accent.withValues(alpha: 0.14),
                  foregroundColor: p.accent,
                ),
                child: Text(connected ? '重连并刷新' : '连接并切换',
                    style: const TextStyle(fontSize: 12)),
              ),
              const Spacer(),
              IconButton(
                tooltip: '编辑主机',
                onPressed: () => onEditHost(existing: profile),
                icon: Icon(Icons.edit_outlined, size: 18, color: p.muted),
              ),
              if (canDelete)
                IconButton(
                  tooltip: '删除主机',
                  onPressed: () async {
                    await ref
                        .read(settingsProvider.notifier)
                        .deleteHostProfile(profile.id);
                    unawaited(onProbeAllHosts());
                  },
                  icon:
                      Icon(Icons.delete_outline_rounded, size: 18, color: p.danger),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildIdeAppCard(VibePalette p, HostIdeApp app) {
    final isBusy = busyIdeId == app.id;
    final isCli = app.isCli;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: p.panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: (app.cdpActive || (isCli && app.running))
              ? p.success.withValues(alpha: 0.45)
              : p.border,
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: (app.installed ? p.accent : p.muted).withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(
              ideIconFor(app.id),
              size: 20,
              color: app.installed ? p.accent : p.muted,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 5,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      app.name,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        color: p.text,
                      ),
                    ),
                    if (!app.installed)
                      vibeMiniTag(p, '未检测到', p.muted)
                    else ...[
                      vibeMiniTag(
                        p,
                        app.running ? '运行中' : '未启动',
                        app.running ? p.success : p.muted,
                      ),
                      if (isCli)
                        vibeMiniTag(p, 'CLI', p.accent)
                      else if (app.cdpActive)
                        vibeMiniTag(p, 'CDP :${app.cdpPort}', p.success)
                      else if (app.running)
                        vibeMiniTag(p, '需重启开CDP', p.warning),
                      if (app.supportsAccounts)
                        vibeMiniTag(
                          p,
                          app.activeAccountLabel.isNotEmpty
                              ? '👤 ${app.activeAccountLabel}'
                              : (app.currentUsername.isNotEmpty
                                  ? '👤 ${app.currentUsername}'
                                  : '未保存账号'),
                          (app.activeAccountLabel.isNotEmpty ||
                                  app.currentUsername.isNotEmpty)
                              ? p.accent
                              : p.muted,
                        ),
                    ],
                  ],
                ),
                if (app.exePath.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    app.exePath,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 10.5, color: p.muted),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 6),
          if (app.installed)
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 168),
              child: Wrap(
                spacing: 4,
                runSpacing: 4,
                alignment: WrapAlignment.end,
                children: [
                  if (app.supportsAccounts)
                    OutlinedButton(
                      onPressed: isBusy
                          ? null
                          : () => unawaited(onOpenIdeAccount(
                                ideId: app.id,
                                ideName: app.name,
                              )),
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 4),
                      ),
                      child: Text(
                        app.accountCount > 0
                            ? '切号(${app.accountCount})'
                            : '账号',
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                  if (!app.running)
                    OutlinedButton(
                      onPressed:
                          isBusy ? null : () => onLaunchIde(app, restart: false),
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                      ),
                      child: Text(isCli ? '启动终端' : '启动 CDP',
                          style: const TextStyle(fontSize: 11.5)),
                    )
                  else ...[
                    if (!isCli && !app.cdpActive)
                      OutlinedButton(
                        onPressed: isBusy
                            ? null
                            : () => onLaunchIde(app, restart: true),
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 4),
                        ),
                        child: const Text('重启 CDP',
                            style: TextStyle(fontSize: 11)),
                      ),
                    FilledButton.tonal(
                      onPressed: isBusy ? null : () => onFocusIde(app),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        backgroundColor: p.accent.withValues(alpha: 0.14),
                        foregroundColor: p.accent,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                      ),
                      child: const Text('切换', style: TextStyle(fontSize: 11.5)),
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }
}
