import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/app_build_info.dart';
import '../../core/app_settings.dart';
import '../../core/overlay_notifier.dart';
import '../../core/theme.dart';
import '../../core/vibe_socket_client.dart';
import '../../protocol/messages.dart';
import '../connection/connection_controller.dart';
import '../reader/native_chat_view.dart';
import '../update/update_controller.dart';
import 'mobile_shared_widgets.dart';

/// Standalone 「我的」 tab widget extracted from [MobileVibePage].
class MobileMineTab extends ConsumerWidget {
  const MobileMineTab({
    super.key,
    required this.palette,
    required this.connected,
    required this.settings,
    required this.connSnap,
    required this.notifPermGranted,
    required this.overlayPermGranted,
    required this.a11yIslandEnabled,
    required this.onPermissionsUpdated,
    required this.onEditClientName,
    required this.onSyncOverlay,
    required this.onSyncKeepAlive,
    required this.onSwitchTab,
    this.activeHostProbe,
  });

  final VibePalette palette;
  final bool connected;
  final AppSettings settings;
  final SocketSnapshot connSnap;
  final HostHealthProbe? activeHostProbe;
  final bool notifPermGranted;
  final bool overlayPermGranted;
  final bool a11yIslandEnabled;
  final void Function({
    bool? notifPermGranted,
    bool? overlayPermGranted,
    bool? a11yIslandEnabled,
  }) onPermissionsUpdated;
  final VoidCallback onEditClientName;
  final Future<void> Function({bool forceShow, bool expanded}) onSyncOverlay;
  final VoidCallback onSyncKeepAlive;
  final void Function(int tabIndex) onSwitchTab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = palette;
    final settingsCtrl = ref.read(settingsProvider.notifier);
    final hotCfg = ref.watch(appUpdateProvider).hotConfig;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 22),
      children: [
        // Identity & Connection Summary Banner
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: p.panel,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: p.border),
          ),
          child: Row(
            children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [p.accent, const Color(0xFF06B6D4)],
                  ),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: const Icon(Icons.bolt_rounded,
                    size: 26, color: Colors.white),
              ),
              const SizedBox(width: 13),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      settings.clientName,
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: p.text,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      connected
                          ? '已连接至 ${settings.activeHost.name} (${connSnap.hostInfo?.hostname ?? ''})'
                          : '当前未连接 · 默认主机: ${settings.activeHost.name}',
                      style: TextStyle(fontSize: 12, color: p.muted),
                    ),
                  ],
                ),
              ),
              IconButton(
                onPressed: onEditClientName,
                icon: Icon(Icons.edit_outlined, size: 19, color: p.muted),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        vibeSettingsSection(
          p: p,
          title: '外观主题',
          children: [
            SwitchListTile(
              title: Text('深色极客主题',
                  style: TextStyle(fontSize: 14, color: p.text)),
              subtitle: Text('默认关闭即为「灵光」浅色极简毛玻璃风',
                  style: TextStyle(fontSize: 11.5, color: p.muted)),
              value: settings.isDarkTheme,
              onChanged: (v) async {
                await settingsCtrl.update(settings.copyWith(isDarkTheme: v));
                if (settings.overlayMode == 'mini' &&
                    OverlayNotifier.isSupported) {
                  await onSyncOverlay(forceShow: true);
                }
              },
            ),
          ],
        ),
        const SizedBox(height: 12),

        vibeSettingsSection(
          p: p,
          title: OverlayNotifier.isIOS ? '通知与系统灵动岛' : '通知、保活与灵动中岛',
          children: [
            SwitchListTile(
              title: Text(
                OverlayNotifier.isIOS ? 'iOS 系统通知推送' : '系统消息通知（适配小米）',
                style: TextStyle(fontSize: 14, color: p.text),
              ),
              subtitle: Text(
                OverlayNotifier.isNotificationSupported
                    ? (notifPermGranted
                        ? (OverlayNotifier.isIOS
                            ? '后台或切到其他页时推送 iOS 顶部横幅，支持通知栏直接允许/拒绝'
                            : '后台或切到其他页时推送高优先级系统横幅通知')
                        : (OverlayNotifier.isIOS
                            ? '需授权系统通知权限（允许横幅与声音提醒）'
                            : '需授权通知权限（小米请在系统通知设置中开启「悬浮通知」）'))
                    : '当前平台暂不支持移动系统通知栏推送',
                style: TextStyle(fontSize: 11.5, color: p.muted),
              ),
              value: settings.systemNotifications,
              onChanged: (v) async {
                await settingsCtrl
                    .update(settings.copyWith(systemNotifications: v));
                if (v && OverlayNotifier.isNotificationSupported) {
                  final granted = await OverlayNotifier.canPostNotifications();
                  if (!context.mounted) return;
                  onPermissionsUpdated(notifPermGranted: granted);
                  if (!granted) {
                    await OverlayNotifier.requestNotificationPermission();
                  }
                }
              },
            ),
            ListTile(
              dense: true,
              title: Text(
                OverlayNotifier.isNotificationSupported
                    ? (notifPermGranted ? '通知权限：已授权' : '通知权限：未授权')
                    : '通知权限：当前平台不支持',
                style: TextStyle(
                  fontSize: 12.5,
                  color: !OverlayNotifier.isNotificationSupported
                      ? p.muted
                      : (notifPermGranted ? p.success : p.warning),
                ),
              ),
              trailing: Wrap(
                spacing: 4,
                children: [
                  TextButton(
                    onPressed: OverlayNotifier.isNotificationSupported
                        ? () => unawaited(
                              OverlayNotifier.openNotificationSettings(),
                            )
                        : null,
                    child: const Text('通知设置'),
                  ),
                  TextButton(
                    onPressed: OverlayNotifier.isNotificationSupported
                        ? () async {
                            final granted =
                                await OverlayNotifier.canPostNotifications();
                            if (!context.mounted) return;
                            onPermissionsUpdated(notifPermGranted: granted);
                            if (!granted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    OverlayNotifier.isIOS
                                        ? '请先在弹出的系统窗口或「设置 → 通知」允许 VibeHelper 通知'
                                        : '请先授予通知权限，小米建议同时开启悬浮通知',
                                  ),
                                  duration: const Duration(seconds: 3),
                                ),
                              );
                              await OverlayNotifier
                                  .requestNotificationPermission();
                              return;
                            }
                            await OverlayNotifier.showSystemNotification(
                              title: 'Agent 请求授权',
                              body:
                                  '这是一条测试通知：如果能看到顶部横幅和允许/拒绝按钮，说明通知通道正常。',
                              showActions: true,
                            );
                          }
                        : null,
                    child: const Text('测试通知'),
                  ),
                ],
              ),
            ),
            if (!OverlayNotifier.isIOS) ...[
              Divider(height: 1, color: p.border),
              SwitchListTile(
                title: Text('小米后台保活服务',
                    style: TextStyle(fontSize: 14, color: p.text)),
                subtitle: Text(
                  OverlayNotifier.isSupported
                      ? '通过轻量前台服务防止 HyperOS / MIUI 切后台断连，保证中岛实时跳动'
                      : '仅 Android 设备支持后台保活服务',
                  style: TextStyle(fontSize: 11.5, color: p.muted),
                ),
                value: settings.backgroundKeepAlive,
                onChanged: OverlayNotifier.isSupported
                    ? (v) async {
                        await settingsCtrl
                            .update(settings.copyWith(backgroundKeepAlive: v));
                        onSyncKeepAlive();
                      }
                    : null,
              ),
            ],
            Divider(height: 1, color: p.border),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    OverlayNotifier.isIOS ? '系统灵动岛实时活动' : '悬浮窗显示形态',
                    style: TextStyle(fontSize: 14, color: p.text),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: SegmentedButton<String>(
                      showSelectedIcon: false,
                      segments: OverlayNotifier.isIOS
                          ? const [
                              ButtonSegment(value: 'off', label: Text('关闭')),
                              ButtonSegment(
                                  value: 'island', label: Text('系统灵动岛')),
                            ]
                          : const [
                              ButtonSegment(value: 'off', label: Text('关闭')),
                              ButtonSegment(
                                  value: 'island', label: Text('灵动中岛')),
                              ButtonSegment(
                                  value: 'mini', label: Text('简版悬浮')),
                            ],
                      selected: {
                        (OverlayNotifier.isIOS && settings.overlayMode == 'mini')
                            ? 'island'
                            : settings.overlayMode,
                      },
                      onSelectionChanged: (sel) async {
                        final nextMode = sel.first;
                        await settingsCtrl
                            .update(settings.copyWith(overlayMode: nextMode));
                        if (OverlayNotifier.isIOS) {
                          if (nextMode == 'off') {
                            await OverlayNotifier.hideIsland();
                          } else {
                            await onSyncOverlay(forceShow: true);
                          }
                          return;
                        }
                        if (!OverlayNotifier.isOverlaySupported) return;
                        if (nextMode == 'off') {
                          await OverlayNotifier.hideIsland();
                          await OverlayNotifier.hideMiniWindow();
                          return;
                        }
                        final granted = await OverlayNotifier.canDrawOverlays();
                        final a11yEnabled =
                            await OverlayNotifier.isAccessibilityIslandEnabled();
                        if (!context.mounted) return;
                        onPermissionsUpdated(
                          overlayPermGranted: granted,
                          a11yIslandEnabled: a11yEnabled,
                        );
                        final canShow = nextMode == 'island'
                            ? (a11yEnabled || granted)
                            : granted;
                        if (!canShow) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content:
                                  Text('请授予悬浮窗权限，或在下方开启「贴顶挖孔无障碍模式」'),
                              duration: Duration(seconds: 3),
                            ),
                          );
                          await OverlayNotifier.requestOverlayPermission();
                        } else {
                          await onSyncOverlay(forceShow: true);
                        }
                      },
                    ),
                  ),
                  if (OverlayNotifier.isIOS) ...[
                    const SizedBox(height: 6),
                    Text(
                      '应用在前台时不显示中岛；切到后台或锁屏后在 iPhone 灵动岛与锁屏显示实时活动',
                      style: TextStyle(fontSize: 11.5, color: p.muted),
                    ),
                  ],
                ],
              ),
            ),
            if (OverlayNotifier.isSupported)
              ListTile(
                dense: true,
                title: Text(
                  overlayPermGranted ? '悬浮窗权限：已授权' : '悬浮窗权限：未授权',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: overlayPermGranted ? p.success : p.warning,
                  ),
                ),
                trailing: TextButton(
                  onPressed: () async {
                    final granted = await OverlayNotifier.canDrawOverlays();
                    final a11yEnabled =
                        await OverlayNotifier.isAccessibilityIslandEnabled();
                    if (!context.mounted) return;
                    onPermissionsUpdated(
                      overlayPermGranted: granted,
                      a11yIslandEnabled: a11yEnabled,
                    );
                    final nextMode = settings.overlayMode == 'off'
                        ? 'island'
                        : settings.overlayMode;
                    final canShow = nextMode == 'island'
                        ? (a11yEnabled || granted)
                        : granted;
                    if (!canShow) {
                      await OverlayNotifier.requestOverlayPermission();
                      return;
                    }
                    if (nextMode != settings.overlayMode) {
                      await settingsCtrl
                          .update(settings.copyWith(overlayMode: nextMode));
                    }
                    await onSyncOverlay(forceShow: true, expanded: true);
                  },
                  child: Text(
                    (overlayPermGranted ||
                            (settings.overlayMode == 'island' &&
                                a11yIslandEnabled))
                        ? '展开预览'
                        : '去授权',
                  ),
                ),
              ),
            if (settings.overlayMode == 'island' ||
                (OverlayNotifier.isIOS && settings.overlayMode != 'off')) ...[
              Divider(height: 1, color: p.border),
              if (OverlayNotifier.isSupported)
                ListTile(
                  title: Text('贴顶挖孔无障碍模式（推荐）',
                      style: TextStyle(fontSize: 13.5, color: p.text)),
                  subtitle: Text(
                    a11yIslandEnabled
                        ? '已开启 · 中岛显示在状态栏上方，可直接贴挖孔点击展开'
                        : '未开启 · 开启后可像原生灵动岛一样直接贴顶点击（到无障碍→已下载的应用中启用「VibeHelper 灵动中岛」）',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: a11yIslandEnabled ? p.success : p.muted,
                    ),
                  ),
                  trailing: TextButton(
                    onPressed: () =>
                        unawaited(OverlayNotifier.openAccessibilitySettings()),
                    child: Text(a11yIslandEnabled ? '已开启' : '去开启'),
                  ),
                ),
              if (OverlayNotifier.isSupported) Divider(height: 1, color: p.border),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('中岛小宠物形象',
                        style: TextStyle(fontSize: 13.5, color: p.text)),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<String>(
                        showSelectedIcon: false,
                        segments: const [
                          ButtonSegment(value: 'shiba', label: Text('像素柴犬')),
                          ButtonSegment(value: 'cat', label: Text('像素黑猫')),
                          ButtonSegment(value: 'bot', label: Text('机器人')),
                        ],
                        selected: {settings.islandPet},
                        onSelectionChanged: (sel) async {
                          final pet = sel.first;
                          await settingsCtrl
                              .update(settings.copyWith(islandPet: pet));
                          await onSyncOverlay(forceShow: true);
                        },
                      ),
                    ),
                  ],
                ),
              ),
              SwitchListTile(
                title: Text('待审批 / 提问时自动展开中岛',
                    style: TextStyle(fontSize: 13.5, color: p.text)),
                subtitle: Text(
                  settings.islandAutoExpand
                      ? '自动弹出方便直接点允许/拒绝，处理后收起胶囊'
                      : '仅保留顶部胶囊高亮，需手动轻触中岛展开',
                  style: TextStyle(fontSize: 11.5, color: p.muted),
                ),
                value: settings.islandAutoExpand,
                onChanged: (v) async {
                  await settingsCtrl
                      .update(settings.copyWith(islandAutoExpand: v));
                  await onSyncOverlay();
                },
              ),
              if (!OverlayNotifier.isIOS) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text('中岛左右宽度微调',
                              style: TextStyle(fontSize: 13, color: p.text)),
                          Text('${settings.islandWidth} dp',
                              style: TextStyle(
                                  fontSize: 12,
                                  fontFamily: 'monospace',
                                  color: p.accent)),
                        ],
                      ),
                      Slider(
                        value: settings.islandWidth.toDouble().clamp(140, 300),
                        min: 140,
                        max: 300,
                        divisions: 32,
                        onChanged: (v) async {
                          await settingsCtrl.update(
                            settings.copyWith(islandWidth: v.round()),
                          );
                          await onSyncOverlay();
                        },
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text('中岛顶部位置微调（适配挖孔）',
                              style: TextStyle(fontSize: 13, color: p.text)),
                          Text('${settings.islandYOffset} dp',
                              style: TextStyle(
                                  fontSize: 12,
                                  fontFamily: 'monospace',
                                  color: p.accent)),
                        ],
                      ),
                      Slider(
                        value: settings.islandYOffset.toDouble().clamp(0, 60),
                        min: 0,
                        max: 60,
                        divisions: 60,
                        onChanged: (v) async {
                          await settingsCtrl.update(
                            settings.copyWith(islandYOffset: v.round()),
                          );
                          await onSyncOverlay();
                        },
                      ),
                      Text(
                        a11yIslandEnabled
                            ? '无障碍模式已开启，可调至 6–12dp 贴合前置挖孔'
                            : '普通悬浮窗建议 24–36dp；开启上方无障碍模式后可贴顶点击',
                        style: TextStyle(fontSize: 11, color: p.muted),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ],
        ),
        const SizedBox(height: 12),

        vibeSettingsSection(
          p: p,
          title: '语音与远程输入',
          children: [
            SwitchListTile(
              title: Text('输入法语音停顿 1.8s 自动发送',
                  style: TextStyle(fontSize: 14, color: p.text)),
              subtitle: Text('用输入法语音键盘说完后，停顿自动注入远程 IDE',
                  style: TextStyle(fontSize: 11.5, color: p.muted)),
              value: settings.imeAutoSendOnPause,
              onChanged: (v) =>
                  settingsCtrl.update(settings.copyWith(imeAutoSendOnPause: v)),
            ),
            Divider(height: 1, color: p.border),
            SwitchListTile(
              title: Text('粘贴后恢复原剪贴板',
                  style: TextStyle(fontSize: 14, color: p.text)),
              value: settings.restoreClipboard,
              onChanged: (v) =>
                  settingsCtrl.update(settings.copyWith(restoreClipboard: v)),
            ),
            Divider(height: 1, color: p.border),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: Row(
                children: [
                  Expanded(
                    child: Text('粘贴快捷键策略',
                        style: TextStyle(fontSize: 14, color: p.text)),
                  ),
                  DropdownButton<PasteShortcut>(
                    value: settings.pasteShortcut,
                    dropdownColor: p.panel,
                    underline: const SizedBox.shrink(),
                    style: TextStyle(fontSize: 13, color: p.accent),
                    items: const [
                      DropdownMenuItem(
                        value: PasteShortcut.auto,
                        child: Text('自动适配 (IDE/终端)'),
                      ),
                      DropdownMenuItem(
                        value: PasteShortcut.ctrlV,
                        child: Text('Ctrl + V'),
                      ),
                      DropdownMenuItem(
                        value: PasteShortcut.ctrlShiftV,
                        child: Text('Ctrl + Shift + V'),
                      ),
                    ],
                    onChanged: (v) {
                      if (v != null) {
                        settingsCtrl.update(
                          settings.copyWith(pasteShortcut: v),
                        );
                      }
                    },
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: p.border),
            SwitchListTile(
              title: Text('本机自定义语音门限 (VAD)',
                  style: TextStyle(fontSize: 14, color: p.text)),
              subtitle: Text(
                settings.vadUseLocalOverride
                    ? '已启用本机参数（即时生效，不被宿主机热更新覆盖）'
                    : '跟随宿主机热补丁 #${hotCfg.hotVersion}（峰值 ${hotCfg.vadPeakThreshold} · RMS ${hotCfg.vadRmsThreshold.round()} · 尾音 ${hotCfg.vadHangoverMs}ms）',
                style: TextStyle(fontSize: 11.5, color: p.muted),
              ),
              value: settings.vadUseLocalOverride,
              onChanged: (v) {
                settingsCtrl.update(
                  v
                      ? settings.copyWith(
                          vadUseLocalOverride: true,
                          vadPeakThreshold: settings.vadPeakThreshold,
                          vadRmsThreshold: settings.vadRmsThreshold,
                          vadHangoverMs: settings.vadHangoverMs,
                        )
                      : settings.copyWith(vadUseLocalOverride: false),
                );
              },
            ),
            if (settings.vadUseLocalOverride) ...[
              Divider(height: 1, color: p.border),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        for (final (label, peak, rms, hang) in const [
                          ('超灵敏（轻声）', 120, 45, 700),
                          ('标准（推荐）', 220, 75, 600),
                          ('强抗噪（嘈杂）', 520, 180, 450),
                        ])
                          ActionChip(
                            label:
                                Text(label, style: const TextStyle(fontSize: 12)),
                            visualDensity: VisualDensity.compact,
                            backgroundColor: (settings.vadPeakThreshold == peak &&
                                    settings.vadRmsThreshold == rms &&
                                    settings.vadHangoverMs == hang)
                                ? p.accent.withValues(alpha: 0.16)
                                : p.panelAlt,
                            side: BorderSide(
                              color: (settings.vadPeakThreshold == peak &&
                                      settings.vadRmsThreshold == rms &&
                                      settings.vadHangoverMs == hang)
                                  ? p.accent
                                  : p.border,
                            ),
                            onPressed: () {
                              settingsCtrl.update(
                                settings.copyWith(
                                  vadPeakThreshold: peak,
                                  vadRmsThreshold: rms,
                                  vadHangoverMs: hang,
                                ),
                              );
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    for (final (title, valueText, value, minV, maxV, divs, onVal)
                        in [
                      (
                        '峰值门限（越低越灵敏）',
                        '${settings.vadPeakThreshold}',
                        settings.vadPeakThreshold.toDouble().clamp(80.0, 1200.0),
                        80.0,
                        1200.0,
                        112,
                        (double v) => settingsCtrl.update(
                              settings.copyWith(vadPeakThreshold: v.round()),
                            ),
                      ),
                      (
                        'RMS 门限（越低越灵敏）',
                        '${settings.vadRmsThreshold}',
                        settings.vadRmsThreshold.toDouble().clamp(30.0, 500.0),
                        30.0,
                        500.0,
                        94,
                        (double v) => settingsCtrl.update(
                              settings.copyWith(vadRmsThreshold: v.round()),
                            ),
                      ),
                      (
                        '尾音保持（防止吞字）',
                        '${settings.vadHangoverMs} ms',
                        settings.vadHangoverMs.toDouble().clamp(200.0, 1500.0),
                        200.0,
                        1500.0,
                        26,
                        (double v) => settingsCtrl.update(
                              settings.copyWith(vadHangoverMs: v.round()),
                            ),
                      ),
                    ]) ...[
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(title,
                              style: TextStyle(fontSize: 13, color: p.text)),
                          Text(
                            valueText,
                            style: TextStyle(
                              fontSize: 12,
                              fontFamily: 'monospace',
                              color: p.accent,
                            ),
                          ),
                        ],
                      ),
                      Slider(
                        value: value,
                        min: minV,
                        max: maxV,
                        divisions: divs,
                        onChanged: onVal,
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 12),

        vibeSettingsSection(
          p: p,
          title: '多主机与关于',
          children: [
            ListTile(
              leading: Icon(Icons.data_usage_rounded, size: 20, color: p.accent),
              title: Text('使用量与剩余额度查询',
                  style: TextStyle(fontSize: 14, color: p.text)),
              subtitle: Text('查看各模型剩余额度、今日轮次与会话估算消耗',
                  style: TextStyle(fontSize: 11.5, color: p.muted)),
              trailing: Icon(Icons.chevron_right_rounded, color: p.muted),
              onTap: () => showUsageQuotaSheet(context, ref),
            ),
            Divider(height: 1, color: p.border),
            ListTile(
              leading: Icon(Icons.dns_rounded, size: 20, color: p.accent),
              title: Text('管理多 Host 与 IDE (CDP)',
                  style: TextStyle(fontSize: 14, color: p.text)),
              trailing: Icon(Icons.chevron_right_rounded, color: p.muted),
              onTap: () => onSwitchTab(3),
            ),
            Divider(height: 1, color: p.border),
            Consumer(
              builder: (context, ref, _) {
                final upd = ref.watch(appUpdateProvider);
                final hasReinstall = upd.decision?.isReinstall ?? false;
                final needsPatch = upd.hasShorebirdPatchAction;
                final iconColor = hasReinstall
                    ? p.warning
                    : (needsPatch ? p.success : p.accent);
                final String subLabel;
                if (hasReinstall) {
                  subLabel =
                      '发现新版安装包 v${upd.decision!.latestVersion}+${upd.decision!.latestBuild} · 需覆盖安装';
                } else if (upd.shorebirdPatchStatus == 'restartRequired') {
                  final nextNum = upd.shorebirdNextPatchNumber;
                  subLabel =
                      '代码热更补丁${nextNum != null ? ' #$nextNum' : ''} 已就绪 · 重启 App 生效';
                } else if (upd.shorebirdPatchStatus == 'outdated') {
                  subLabel = '发现新代码热更补丁 · 点击免重装升级';
                } else {
                  final patchStr = upd.shorebirdAvailable
                      ? (upd.shorebirdPatchNumber != null
                          ? ' · 代码补丁 #${upd.shorebirdPatchNumber}'
                          : ' · 基础包')
                      : '';
                  subLabel =
                      '基线 v${upd.clientVersion}+${upd.clientBuild}$patchStr · ${AppBuildInfo.buildId}';
                }
                return ListTile(
                  leading: Icon(
                    Icons.system_update_rounded,
                    size: 20,
                    color: iconColor,
                  ),
                  title: Text('应用更新与热补丁',
                      style: TextStyle(fontSize: 14, color: p.text)),
                  subtitle: Text(
                    subLabel,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: hasReinstall
                          ? p.warning
                          : (needsPatch ? p.success : p.muted),
                    ),
                  ),
                  trailing: upd.checking
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Icon(Icons.chevron_right_rounded, color: p.muted),
                  onTap: () => openAppUpdateSheet(
                    context,
                    ref,
                    p,
                    hostProbe: activeHostProbe,
                  ),
                );
              },
            ),
            Divider(height: 1, color: p.border),
            Consumer(
              builder: (context, ref, _) {
                final upd = ref.watch(appUpdateProvider);
                final hostVer = activeHostProbe?.version.trim() ?? '';
                final hostBid = activeHostProbe?.buildId.trim() ?? '';
                final hostLabel = hostVer.isNotEmpty
                    ? 'Host v$hostVer${hostBid.isNotEmpty ? ' ($hostBid)' : ''} · '
                    : '';
                return ListTile(
                  leading: Icon(Icons.info_outline_rounded, size: 20, color: p.accent),
                  title: Text(
                    'VibeHelper v${upd.clientVersion}+${upd.clientBuild} (${AppBuildInfo.buildId})',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: p.text,
                    ),
                  ),
                  subtitle: Text(
                    '${hostLabel}Electron CDP 零抢焦 · 热更新与灵动岛协同',
                    style: TextStyle(fontSize: 11.5, color: p.muted),
                  ),
                );
              },
            ),
          ],
        ),
      ],
    );
  }
}

/// Shared modal sheet for checking updates and applying Shorebird / installer updates.
void openAppUpdateSheet(
  BuildContext context,
  WidgetRef ref,
  VibePalette p, {
  HostHealthProbe? hostProbe,
}) {
  unawaited(ref.read(appUpdateProvider.notifier).checkForUpdates());
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: p.bg,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) => Consumer(
      builder: (ctx, sheetRef, _) {
        final upd = sheetRef.watch(appUpdateProvider);
        final ctrl = sheetRef.read(appUpdateProvider.notifier);
        final dec = upd.decision;
        final (badgeColor, badgeLabel) = switch (upd.badgeStatus) {
          'syncing' => (p.accent, '检查/同步中'),
          'reinstall' => (p.warning, '需更新安装包'),
          'restartRequired' => (p.success, '热更待重启'),
          'outdated' => (p.accent, '有代码热更新'),
          'unreachable' => (p.warning, '热更中转异常'),
          'hotUpdated' => (p.success, '参数已热更'),
          _ => (p.success, '已是最新状态'),
        };
        final nfpShort = AppBuildInfo.nativeFingerprint.length > 8
            ? AppBuildInfo.nativeFingerprint.substring(0, 8)
            : AppBuildInfo.nativeFingerprint;
        final curPatch = upd.shorebirdPatchNumber;
        final nextPatch = upd.shorebirdNextPatchNumber;
        final codePushDetail = !upd.shorebirdAvailable
            ? '未激活（需安装 Shorebird 基础包）'
            : [
                '已启用',
                curPatch != null ? '补丁 #$curPatch' : '基础包',
                '构建 ${AppBuildInfo.buildId}',
                if (upd.shorebirdPatchStatus == 'restartRequired')
                  '→ 待生效${nextPatch != null ? '补丁 #$nextPatch' : '新补丁'}（重启生效）'
                else if (upd.shorebirdPatchStatus == 'outdated')
                  '（有新补丁可拉取）'
                else if (upd.shorebirdUnreachable)
                  '（Host 中转暂不可用）',
              ].join(' · ');
        final hostVer = hostProbe?.version.trim() ?? '';
        final hostBid = hostProbe?.buildId.trim() ?? '';

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 14, 18, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.system_update_rounded,
                        size: 20, color: p.accent),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '客户端更新中心 (Host 直连)',
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w700,
                          color: p.text,
                        ),
                      ),
                    ),
                    vibeMiniTag(p, badgeLabel, badgeColor),
                  ],
                ),
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: p.panel,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: p.border),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '① 安装包基线：v${upd.clientVersion}+${upd.clientBuild} · 原生代 #${AppBuildInfo.nativeVersion}${nfpShort.isNotEmpty ? ' ($nfpShort)' : ''}',
                        style: TextStyle(fontSize: 12, color: p.text),
                      ),
                      const SizedBox(height: 5),
                      Text(
                        '② 代码热更新：$codePushDetail',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: upd.shorebirdUnreachable
                              ? p.warning
                              : (upd.hasShorebirdPatchAction
                                  ? p.success
                                  : p.muted),
                          fontWeight: (upd.hasShorebirdPatchAction ||
                                  upd.shorebirdUnreachable)
                              ? FontWeight.w600
                              : FontWeight.normal,
                        ),
                      ),
                      const SizedBox(height: 5),
                      Text(
                        '③ 动态参数包：配置 v${upd.hotConfig.hotVersion}（VAD 峰值 ${upd.hotConfig.vadPeakThreshold} / RMS ${upd.hotConfig.vadRmsThreshold.round()} / 尾音 ${upd.hotConfig.vadHangoverMs}ms）',
                        style: TextStyle(fontSize: 11.5, color: p.muted),
                      ),
                      if (hostVer.isNotEmpty) ...[
                        const SizedBox(height: 5),
                        Text(
                          '④ 桌面端 Host：v$hostVer${hostBid.isNotEmpty ? ' ($hostBid)' : ''}',
                          style: TextStyle(fontSize: 11.5, color: p.muted),
                        ),
                      ],
                      if (upd.statusMessage != null) ...[
                        const SizedBox(height: 8),
                        Text(
                          upd.statusMessage!,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: p.text,
                          ),
                        ),
                      ],
                      if (dec != null && dec.changelog.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          '更新说明：${dec.changelog}',
                          style: TextStyle(fontSize: 11.5, color: p.muted),
                        ),
                      ],
                      if (upd.error != null) ...[
                        const SizedBox(height: 6),
                        Text(
                          upd.error!,
                          style: TextStyle(fontSize: 12, color: p.danger),
                        ),
                      ],
                      if (upd.downloading && upd.downloadProgress != null) ...[
                        const SizedBox(height: 10),
                        LinearProgressIndicator(value: upd.downloadProgress),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                if (upd.shorebirdAvailable &&
                    (upd.shorebirdPatchStatus == 'outdated' ||
                        upd.shorebirdUnreachable)) ...[
                  FilledButton.icon(
                    onPressed: upd.patchingCodePush
                        ? null
                        : () => unawaited(ctrl.downloadShorebirdPatch()),
                    icon: const Icon(Icons.bolt_rounded, size: 18),
                    label: Text(
                      upd.patchingCodePush
                          ? '正在下载代码热更新补丁...'
                          : (upd.shorebirdUnreachable
                              ? '重试拉取代码热更新补丁'
                              : '下载代码热更新补丁（免重装）'),
                    ),
                  ),
                  const SizedBox(height: 8),
                ] else if (upd.shorebirdAvailable &&
                    upd.shorebirdPatchStatus == 'restartRequired') ...[
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: p.success.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: p.success.withValues(alpha: 0.35),
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.check_circle_rounded,
                          size: 18,
                          color: p.success,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '代码热更新补丁已安装，完全关闭并重启 App 即可生效',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: p.text,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                  if (!OverlayNotifier.isIOS) ...[
                    FilledButton.icon(
                      icon: const Icon(Icons.restart_alt_rounded, size: 18),
                      label: const Text('立即关闭旧进程以生效热更补丁'),
                      onPressed: () => unawaited(ctrl.restartToApplyPatch()),
                    ),
                    const SizedBox(height: 8),
                  ],
                ],
                if (dec != null && dec.isReinstall) ...[
                  if (!OverlayNotifier.isIOS)
                    FilledButton.icon(
                      onPressed: upd.downloading
                          ? null
                          : () => unawaited(ctrl.downloadAndInstallAndroidApk()),
                      icon: const Icon(Icons.download_rounded, size: 18),
                      label: Text(
                        upd.downloading ? '正在下载安装包...' : '下载并安装新版 APK',
                      ),
                    )
                  else ...[
                    FilledButton.icon(
                      onPressed: () => unawaited(ctrl.openIosAltStoreUpdate()),
                      icon: const Icon(Icons.phone_iphone_rounded, size: 18),
                      label: const Text('通过 AltStore 更新安装 IPA'),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: dec.altstoreSourceUrl.isEmpty
                                ? null
                                : () {
                                    Clipboard.setData(
                                      ClipboardData(
                                          text: dec.altstoreSourceUrl),
                                    );
                                    ScaffoldMessenger.of(ctx).showSnackBar(
                                      const SnackBar(
                                        content: Text('已复制 AltStore 源地址'),
                                        duration: Duration(seconds: 2),
                                      ),
                                    );
                                  },
                            icon: const Icon(Icons.copy_rounded, size: 16),
                            label: const Text('复制 AltStore 源'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: dec.downloadUrl.isEmpty
                                ? null
                                : () => unawaited(ctrl.openDirectPackageUrl()),
                            icon: const Icon(Icons.open_in_browser_rounded,
                                size: 16),
                            label: const Text('下载 IPA'),
                          ),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 8),
                ],
                OutlinedButton.icon(
                  onPressed: upd.checking
                      ? null
                      : () => unawaited(ctrl.checkForUpdates()),
                  icon: const Icon(Icons.refresh_rounded, size: 17),
                  label: Text(upd.checking ? '正在检查...' : '重新检查更新'),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
}
