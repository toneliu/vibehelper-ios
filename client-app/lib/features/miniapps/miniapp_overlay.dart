import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/theme.dart';
import '../mobile/dev_ports_sheet.dart';
import 'miniapp_models.dart';
import 'miniapp_runtime_controller.dart';
import 'miniapp_store.dart';

/// Mounts the WeChat-style Mini-App WebView container (with keep-alive IndexedStack
/// and minimized floating switcher pill) inside [MobileVibePage]'s root [Stack].
class MiniAppOverlayHost extends ConsumerStatefulWidget {
  const MiniAppOverlayHost({
    super.key,
    required this.palette,
    required this.hostHttpBase,
    required this.hostToken,
    this.tlsCertSha256 = '',
    required this.onOpenLauncher,
    required this.onNotice,
  });

  final VibePalette palette;
  final String? hostHttpBase;
  final String hostToken;
  final String tlsCertSha256;
  final VoidCallback onOpenLauncher;
  final void Function(String msg, {bool isError}) onNotice;

  @override
  ConsumerState<MiniAppOverlayHost> createState() => _MiniAppOverlayHostState();
}

class _MiniAppOverlayHostState extends ConsumerState<MiniAppOverlayHost> {
  double? _pillRight;
  double? _pillBottom;
  double _headerDragDy = 0;

  @override
  Widget build(BuildContext context) {
    final runtime = ref.watch(miniAppRuntimeProvider);
    final instances = runtime.instances;
    if (instances.isEmpty) {
      return const SizedBox.shrink();
    }

    final active = runtime.activeInstance;
    final embeddedInstances =
        instances.where((e) => !e.isNativeWindow).toList(growable: false);
    final activeIndex = active == null || embeddedInstances.isEmpty
        ? 0
        : embeddedInstances
            .indexWhere((e) => e.entry.id == active.entry.id)
            .clamp(0, embeddedInstances.length - 1);
    final p = widget.palette;

    return Stack(
      children: [
        // Keep-alive Offstage container preserving all running embedded WebView states
        Positioned.fill(
          child: Offstage(
            offstage: active == null || embeddedInstances.isEmpty,
            child: Material(
              color: p.bg,
              child: Column(
                children: [
                  if (active != null) _buildTopChrome(context, p, runtime, active),
                  if (active != null && active.progress > 0 && active.progress < 100)
                    LinearProgressIndicator(
                      value: active.progress / 100.0,
                      minHeight: 2,
                      color: active.entry.tintColor,
                      backgroundColor: p.border.withValues(alpha: 0.4),
                    ),
                  if (active != null && active.errorMessage != null)
                    _buildErrorBanner(p, runtime, active),
                  Expanded(
                    child: IndexedStack(
                      index: activeIndex,
                      children: [
                        for (final inst in embeddedInstances)
                          inst.web.buildView(ValueKey('vh_miniapp_web_${inst.entry.id}')),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (active == null) _buildFloatingPill(context, p, runtime),
      ],
    );
  }

  Widget _buildTopChrome(
    BuildContext context,
    VibePalette p,
    MiniAppRuntimeController runtime,
    RunningMiniAppInstance active,
  ) {
    final trustedBridge = isTrustedMiniAppBridgeUrl(
      active.currentUrl.isNotEmpty ? active.currentUrl : active.launchUri.toString(),
      hostHttpBase: widget.hostHttpBase,
      app: active.entry,
    );
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onVerticalDragStart: (_) => _headerDragDy = 0,
      onVerticalDragUpdate: (d) => _headerDragDy += d.delta.dy,
      onVerticalDragEnd: (_) {
        if (_headerDragDy >= 44) {
          unawaited(runtime.reloadActive());
        }
        _headerDragDy = 0;
      },
      onVerticalDragCancel: () => _headerDragDy = 0,
      child: Container(
        decoration: BoxDecoration(
          color: p.panel,
          border: Border(bottom: BorderSide(color: p.border)),
        ),
        child: SafeArea(
          bottom: false,
          child: SizedBox(
            height: 48,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Row(
                children: [
                  if (active.canGoBack)
                  IconButton(
                    tooltip: '后退',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => unawaited(active.web.goBack()),
                    icon: Icon(Icons.arrow_back_ios_new_rounded, size: 17, color: p.text),
                  ),
                IconButton(
                  key: const ValueKey('vh_miniapp_minimize_btn'),
                  tooltip: '最小化并返回对话',
                  visualDensity: VisualDensity.compact,
                  onPressed: runtime.minimizeActive,
                  icon: Icon(Icons.keyboard_arrow_down_rounded, size: 22, color: p.muted),
                ),
                Expanded(
                  child: InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => _showRunningSwitcherSheet(context, p, runtime),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                      child: Row(
                        children: [
                          Container(
                            width: 24,
                            height: 24,
                            decoration: BoxDecoration(
                              color: active.entry.tintColor.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(7),
                            ),
                            child: Icon(
                              active.entry.iconData,
                              size: 14,
                              color: active.entry.tintColor,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  active.displayTitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w700,
                                    color: p.text,
                                  ),
                                ),
                                Row(
                                  children: [
                                    if (trustedBridge) ...[
                                      Icon(Icons.verified_user_outlined,
                                          size: 10, color: p.success),
                                      const SizedBox(width: 3),
                                    ] else if (active.entry.kind == MiniAppKind.url) ...[
                                      Icon(Icons.public_rounded,
                                          size: 10, color: p.muted),
                                      const SizedBox(width: 3),
                                    ],
                                    Expanded(
                                      child: Text(
                                        active.entry.subtitle,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 10.5,
                                          color: p.muted,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                          if (active.isRefreshing)
                            Padding(
                              padding: const EdgeInsets.only(right: 6),
                              child: SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: p.accent,
                                ),
                              ),
                            ),
                          if (runtime.instances.length > 1)
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                              margin: const EdgeInsets.only(right: 4),
                              decoration: BoxDecoration(
                                color: p.accent.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                '${runtime.instances.length}',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  color: p.accent,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                // WeChat-style Capsule Bar: [ ··· | ○ ]
                Container(
                  height: 30,
                  decoration: BoxDecoration(
                    color: p.panelAlt,
                    borderRadius: BorderRadius.circular(15),
                    border: Border.all(color: p.border),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      InkWell(
                        key: const ValueKey('vh_miniapp_capsule_menu'),
                        borderRadius: const BorderRadius.horizontal(
                          left: Radius.circular(15),
                        ),
                        onTap: () => _showCapsuleMenu(context, p, runtime, active),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4),
                          child: Icon(Icons.more_horiz_rounded, size: 17, color: p.text),
                        ),
                      ),
                      Container(width: 1, height: 15, color: p.border),
                      InkWell(
                        key: const ValueKey('vh_miniapp_capsule_close'),
                        borderRadius: const BorderRadius.horizontal(
                          right: Radius.circular(15),
                        ),
                        onTap: () => runtime.closeApp(active.entry.id),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4),
                          child: Icon(Icons.adjust_rounded, size: 16, color: p.text),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
    );
  }

  Widget _buildErrorBanner(
    VibePalette p,
    MiniAppRuntimeController runtime,
    RunningMiniAppInstance active,
  ) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      color: p.danger.withValues(alpha: 0.12),
      child: Row(
        children: [
          Icon(Icons.error_outline_rounded, size: 16, color: p.danger),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              active.errorMessage ?? '加载出错',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: p.danger),
            ),
          ),
          TextButton(
            onPressed: () => unawaited(runtime.reloadActive()),
            style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
            child: const Text('重试', style: TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }

  Widget _buildFloatingPill(
    BuildContext context,
    VibePalette p,
    MiniAppRuntimeController runtime,
  ) {
    final latest = runtime.latestInstance;
    if (latest == null) return const SizedBox.shrink();
    final mq = MediaQuery.of(context);
    final maxW = mq.size.width;
    final maxH = mq.size.height;
    final right = (_pillRight ?? 14.0).clamp(8.0, (maxW - 170).clamp(8.0, maxW));
    final bottom = (_pillBottom ?? 96.0).clamp(mq.padding.bottom + 12, (maxH - 120).clamp(80.0, maxH));

    return Positioned(
      right: right,
      bottom: bottom,
      child: GestureDetector(
        onPanUpdate: (details) {
          setState(() {
            _pillRight = (right - details.delta.dx).clamp(8.0, (maxW - 160).clamp(8.0, maxW));
            _pillBottom = (bottom - details.delta.dy).clamp(
              mq.padding.bottom + 12,
              (maxH - 120).clamp(80.0, maxH),
            );
          });
        },
        child: Material(
          key: const ValueKey('vh_miniapp_floating_pill'),
          color: p.panel.withValues(alpha: 0.96),
          elevation: 5,
          borderRadius: BorderRadius.circular(22),
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(22),
              border: Border.all(color: latest.entry.tintColor.withValues(alpha: 0.45)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                InkWell(
                  borderRadius: const BorderRadius.horizontal(left: Radius.circular(22)),
                  onTap: () => runtime.restoreApp(latest.entry.id),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(10, 7, 8, 7),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 22,
                          height: 22,
                          decoration: BoxDecoration(
                            color: latest.entry.tintColor.withValues(alpha: 0.16),
                            shape: BoxShape.circle,
                          ),
                          child: Icon(
                            latest.isNativeWindow
                                ? Icons.open_in_new_rounded
                                : latest.entry.iconData,
                            size: 13,
                            color: latest.entry.tintColor,
                          ),
                        ),
                        const SizedBox(width: 6),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 96),
                          child: Text(
                            latest.displayTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: p.text,
                            ),
                          ),
                        ),
                        if (runtime.instances.length > 1) ...[
                          const SizedBox(width: 4),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(
                              color: p.accent,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              '${runtime.instances.length}',
                              style: const TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w700,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                InkWell(
                  onTap: () => _showRunningSwitcherSheet(context, p, runtime),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
                    child: Icon(Icons.layers_outlined, size: 15, color: p.muted),
                  ),
                ),
                InkWell(
                  borderRadius: const BorderRadius.horizontal(right: Radius.circular(22)),
                  onTap: () => runtime.closeApp(latest.entry.id),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(4, 7, 10, 7),
                    child: Icon(Icons.close_rounded, size: 15, color: p.muted),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _showCapsuleMenu(
    BuildContext context,
    VibePalette p,
    MiniAppRuntimeController runtime,
    RunningMiniAppInstance active,
  ) async {
    final store = ref.read(miniAppStoreProvider);
    final isPinned = store.items.any((e) {
      if (!e.pinned) return false;
      if (e.id == active.entry.id) return true;
      if (e.kind == MiniAppKind.port && active.entry.kind == MiniAppKind.port) {
        return e.port == active.entry.port && e.subpath == active.entry.subpath;
      }
      if (e.kind == MiniAppKind.url && active.entry.kind == MiniAppKind.url) {
        return e.url == active.entry.url;
      }
      return false;
    });
    final trustedBridge = isTrustedMiniAppBridgeUrl(
      active.currentUrl.isNotEmpty ? active.currentUrl : active.launchUri.toString(),
      hostHttpBase: widget.hostHttpBase,
      app: active.entry,
    );

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: p.panel,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(active.entry.iconData, size: 18, color: active.entry.tintColor),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            active.displayTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: p.text,
                            ),
                          ),
                          Text(
                            active.currentUrl.isNotEmpty
                                ? active.currentUrl.replaceAll(RegExp(r'vh_token=[^&]+'), 'vh_token=***')
                                : active.launchUri.toString(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11, color: p.muted),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                if (runtime.instances.length > 1) ...[
                  Text(
                    '切换运行中的小程序 (${runtime.instances.length})',
                    style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: p.muted),
                  ),
                  const SizedBox(height: 6),
                  SizedBox(
                    height: 36,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: runtime.instances.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 8),
                      itemBuilder: (_, idx) {
                        final inst = runtime.instances[idx];
                        final selected = inst.entry.id == active.entry.id;
                        return ChoiceChip(
                          selected: selected,
                          label: Text(inst.displayTitle, style: const TextStyle(fontSize: 12)),
                          onSelected: (_) {
                            Navigator.of(sheetCtx).pop();
                            runtime.restoreApp(inst.entry.id);
                          },
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    _menuActionChip(
                      p,
                      icon: Icons.refresh_rounded,
                      label: '刷新页面',
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        unawaited(runtime.reloadActive());
                      },
                    ),
                    _menuActionChip(
                      p,
                      icon: Icons.picture_in_picture_alt_rounded,
                      label: '浮窗最小化',
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        runtime.minimizeActive();
                      },
                    ),
                    _menuActionChip(
                      p,
                      icon: isPinned ? Icons.push_pin_rounded : Icons.push_pin_outlined,
                      label: isPinned ? '已在小程序列表' : '固定到小程序',
                      onTap: isPinned
                          ? null
                          : () async {
                              Navigator.of(sheetCtx).pop();
                              try {
                                final saved = await ref
                                    .read(miniAppStoreProvider.notifier)
                                    .upsertToHost(
                                      hostHttpBase: widget.hostHttpBase,
                                      hostToken: widget.hostToken,
                                      tlsCertSha256: widget.tlsCertSha256,
                                      draft: active.entry.copyWith(
                                        name: active.displayTitle,
                                        pinned: true,
                                      ),
                                    );
                                if (saved != null) {
                                  runtime.updateEntryMetadata(saved);
                                }
                                widget.onNotice('已固定到小程序桌面');
                              } catch (e) {
                                widget.onNotice('固定失败: $e', isError: true);
                              }
                            },
                    ),
                    _menuActionChip(
                      p,
                      icon: Icons.copy_rounded,
                      label: '复制链接',
                      onTap: () async {
                        Navigator.of(sheetCtx).pop();
                        final target = active.launchUri.toString();
                        await Clipboard.setData(ClipboardData(text: target));
                        widget.onNotice('已复制链接');
                      },
                    ),
                    _menuActionChip(
                      p,
                      icon: Icons.open_in_new_rounded,
                      label: '系统浏览器打开',
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        unawaited(launchUrl(active.launchUri, mode: LaunchMode.externalApplication));
                      },
                    ),
                    _menuActionChip(
                      p,
                      icon: Icons.apps_rounded,
                      label: '全部小程序',
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        runtime.minimizeActive();
                        widget.onOpenLauncher();
                      },
                    ),
                    if (active.entry.kind == MiniAppKind.port && active.entry.port > 0)
                      _menuActionChip(
                        p,
                        icon: Icons.bug_report_outlined,
                        label: '发送 :${active.entry.port} 报错给 AI',
                        onTap: () async {
                          Navigator.of(sheetCtx).pop();
                          final base = widget.hostHttpBase;
                          if (base == null || base.trim().isEmpty) return;
                          try {
                            final msg = await sendDevProxyErrorsToAi(
                              hostHttpBase: base,
                              hostToken: widget.hostToken,
                              tlsCertSha256: widget.tlsCertSha256,
                              port: active.entry.port,
                            );
                            widget.onNotice(msg);
                          } catch (e) {
                            widget.onNotice('发送失败: $e', isError: true);
                          }
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  decoration: BoxDecoration(
                    color: p.panelAlt,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: p.border),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        trustedBridge ? Icons.verified_user_rounded : Icons.shield_outlined,
                        size: 15,
                        color: trustedBridge ? p.success : p.muted,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          trustedBridge
                              ? 'VibeBridge 已启用（仅限受信任宿主机来源）'
                              : '外部网页/未授权来源，VibeBridge 已物理隔离禁用',
                          style: TextStyle(fontSize: 11.5, color: p.muted),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _menuActionChip(
    VibePalette p, {
    required IconData icon,
    required String label,
    VoidCallback? onTap,
  }) {
    return ActionChip(
      avatar: Icon(icon, size: 15, color: onTap == null ? p.muted : p.accent),
      label: Text(label, style: TextStyle(fontSize: 12, color: p.text)),
      backgroundColor: p.panelAlt,
      side: BorderSide(color: p.border),
      onPressed: onTap,
    );
  }

  Future<void> _showRunningSwitcherSheet(
    BuildContext context,
    VibePalette p,
    MiniAppRuntimeController runtime,
  ) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: p.panel,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.layers_rounded, size: 18, color: p.accent),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '运行中的小程序 (${runtime.instances.length})',
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                          color: p.text,
                        ),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () {
                        Navigator.of(sheetCtx).pop();
                        runtime.minimizeActive();
                        widget.onOpenLauncher();
                      },
                      icon: const Icon(Icons.apps_rounded, size: 16),
                      label: const Text('小程序桌', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                for (final inst in runtime.instances)
                  ListTile(
                    dense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    leading: CircleAvatar(
                      radius: 16,
                      backgroundColor: inst.entry.tintColor.withValues(alpha: 0.16),
                      child: Icon(inst.entry.iconData, size: 16, color: inst.entry.tintColor),
                    ),
                    title: Row(
                      children: [
                        Expanded(
                          child: Text(
                            inst.displayTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: p.text),
                          ),
                        ),
                        if (inst.isNativeWindow) ...[
                          const SizedBox(width: 6),
                          Icon(Icons.open_in_new_rounded, size: 13, color: p.accent),
                        ],
                      ],
                    ),
                    subtitle: Text(
                      inst.isNativeWindow ? '${inst.entry.subtitle} · 独立系统窗口' : inst.entry.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: p.muted),
                    ),
                    trailing: IconButton(
                      icon: Icon(Icons.close_rounded, size: 17, color: p.muted),
                      onPressed: () {
                        runtime.closeApp(inst.entry.id);
                        if (runtime.instances.isEmpty && sheetCtx.mounted) {
                          Navigator.of(sheetCtx).pop();
                        }
                      },
                    ),
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      runtime.restoreApp(inst.entry.id);
                    },
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}
