import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme.dart';
import '../mobile/dev_ports_sheet.dart';
import 'miniapp_models.dart';
import 'miniapp_runtime_controller.dart';
import 'miniapp_store.dart';
import 'miniapp_window_bridge.dart';

/// Shows the WeChat-style Mini-App Launcher, Quick URL/Port Bar, Running Keep-Alive strip,
/// Pinned/Auto-Discovered Mini-Apps Grid, and Active Host Dev Ports list.
Future<void> showMiniAppLauncherSheet({
  required BuildContext context,
  required WidgetRef ref,
  required VibePalette palette,
  required String? hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
  required void Function(String msg, {bool isError}) onNotice,
}) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: palette.panel,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
    ),
    builder: (ctx) => _MiniAppLauncherSheet(
      palette: palette,
      hostHttpBase: hostHttpBase,
      hostToken: hostToken,
      tlsCertSha256: tlsCertSha256,
      onNotice: onNotice,
    ),
  );
}

Future<MiniAppEntry?> showMiniAppEditorDialog({
  required BuildContext context,
  required VibePalette palette,
  MiniAppEntry? initial,
}) async {
  final nameCtrl = TextEditingController(text: initial?.name ?? '');
  final portCtrl = TextEditingController(
    text: initial != null && initial.port > 0 ? '${initial.port}' : '',
  );
  final subpathCtrl = TextEditingController(text: initial?.subpath ?? '/');
  final pathCtrl = TextEditingController(text: initial?.path ?? '');
  final urlCtrl = TextEditingController(text: initial?.url ?? '');
  var kind = initial?.kind ?? MiniAppKind.port;
  var bridgeEnabled = initial?.effectiveBridgeEnabled ?? true;
  String? errorText;

  return showDialog<MiniAppEntry>(
    context: context,
    builder: (dlgCtx) {
      return StatefulBuilder(
        builder: (ctx, setState) {
          final p = palette;
          return AlertDialog(
            backgroundColor: p.panel,
            title: Text(
              initial == null ? '添加小程序 / 网页' : '编辑小程序',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: p.text),
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SegmentedButton<MiniAppKind>(
                    segments: const [
                      ButtonSegment(value: MiniAppKind.port, label: Text('本机端口')),
                      ButtonSegment(value: MiniAppKind.staticApp, label: Text('本地目录')),
                      ButtonSegment(value: MiniAppKind.url, label: Text('网页 URL')),
                    ],
                    selected: {kind},
                    onSelectionChanged: (sel) {
                      setState(() {
                        kind = sel.first;
                        errorText = null;
                        if (kind == MiniAppKind.url) bridgeEnabled = false;
                      });
                    },
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      labelText: '名称（留空自动生成）',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (kind == MiniAppKind.port) ...[
                    TextField(
                      controller: portCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: '端口号（如 5173、8000）',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: subpathCtrl,
                      decoration: const InputDecoration(
                        labelText: '初始路径（默认 /）',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ] else if (kind == MiniAppKind.staticApp) ...[
                    TextField(
                      controller: pathCtrl,
                      decoration: const InputDecoration(
                        labelText: '宿主机目录或 HTML 文件路径',
                        hintText: '/path/to/dist 或 index.html',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ] else ...[
                    TextField(
                      controller: urlCtrl,
                      keyboardType: TextInputType.url,
                      decoration: const InputDecoration(
                        labelText: '网页地址（http:// 或 https://）',
                        hintText: 'https://example.com',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ],
                  if (kind != MiniAppKind.url) ...[
                    const SizedBox(height: 6),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        '启用 VibeBridge 能力',
                        style: TextStyle(fontSize: 13, color: p.text),
                      ),
                      subtitle: Text(
                        '允许读取主机文件、错误日志或发消息给 AI（需确认）',
                        style: TextStyle(fontSize: 11, color: p.muted),
                      ),
                      value: bridgeEnabled,
                      onChanged: (v) => setState(() => bridgeEnabled = v),
                    ),
                  ],
                  if (errorText != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        errorText!,
                        style: TextStyle(fontSize: 12, color: p.danger),
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dlgCtx).pop(),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () {
                  final rawName = nameCtrl.text.trim();
                  if (kind == MiniAppKind.port) {
                    final port = int.tryParse(portCtrl.text.trim()) ?? 0;
                    if (port < 1 || port > 65535) {
                      setState(() => errorText = '请输入有效端口号 (1-65535)');
                      return;
                    }
                    final sp = subpathCtrl.text.trim().isEmpty ? '/' : subpathCtrl.text.trim();
                    Navigator.of(dlgCtx).pop(
                      MiniAppEntry(
                        id: initial?.id ?? '',
                        name: rawName.isNotEmpty ? rawName : '端口 :$port',
                        kind: MiniAppKind.port,
                        port: port,
                        subpath: sp.startsWith('/') ? sp : '/$sp',
                        bridgeEnabled: bridgeEnabled,
                        pinned: true,
                      ),
                    );
                  } else if (kind == MiniAppKind.staticApp) {
                    final pStr = pathCtrl.text.trim();
                    if (pStr.isEmpty) {
                      setState(() => errorText = '请输入本地目录或 HTML 文件路径');
                      return;
                    }
                    Navigator.of(dlgCtx).pop(
                      MiniAppEntry(
                        id: initial?.id ?? '',
                        name: rawName,
                        kind: MiniAppKind.staticApp,
                        path: pStr,
                        bridgeEnabled: bridgeEnabled,
                        pinned: true,
                      ),
                    );
                  } else {
                    final u = urlCtrl.text.trim();
                    if (!u.startsWith('http://') && !u.startsWith('https://')) {
                      setState(() => errorText = '网址需以 http:// 或 https:// 开头');
                      return;
                    }
                    Navigator.of(dlgCtx).pop(
                      MiniAppEntry(
                        id: initial?.id ?? '',
                        name: rawName.isNotEmpty ? rawName : (Uri.tryParse(u)?.host ?? u),
                        kind: MiniAppKind.url,
                        url: u,
                        bridgeEnabled: false,
                        pinned: true,
                      ),
                    );
                  }
                },
                child: const Text('保存'),
              ),
            ],
          );
        },
      );
    },
  );
}

class _MiniAppLauncherSheet extends ConsumerStatefulWidget {
  const _MiniAppLauncherSheet({
    required this.palette,
    required this.hostHttpBase,
    required this.hostToken,
    required this.tlsCertSha256,
    required this.onNotice,
  });

  final VibePalette palette;
  final String? hostHttpBase;
  final String hostToken;
  final String tlsCertSha256;
  final void Function(String msg, {bool isError}) onNotice;

  @override
  ConsumerState<_MiniAppLauncherSheet> createState() => _MiniAppLauncherSheetState();
}

class _MiniAppLauncherSheetState extends ConsumerState<_MiniAppLauncherSheet> {
  final TextEditingController _quickCtrl = TextEditingController();
  List<DevPortEntry> _ports = const [];
  bool _loadingPorts = false;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshAll());
  }

  @override
  void dispose() {
    _quickCtrl.dispose();
    super.dispose();
  }

  Future<void> _refreshAll() async {
    final base = widget.hostHttpBase;
    if (base == null || base.trim().isEmpty) return;
    unawaited(
      ref.read(miniAppStoreProvider.notifier).refreshFromHost(
            hostHttpBase: base,
            hostToken: widget.hostToken,
            tlsCertSha256: widget.tlsCertSha256,
          ),
    );
    setState(() => _loadingPorts = true);
    try {
      final list = await fetchDevPorts(
        hostHttpBase: base,
        hostToken: widget.hostToken,
        tlsCertSha256: widget.tlsCertSha256,
      );
      if (mounted) {
        setState(() {
          _ports = list;
          _loadingPorts = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loadingPorts = false);
    }
  }

  Future<void> _launchEntry(MiniAppEntry entry) async {
    Navigator.of(context).pop();
    await ref.read(miniAppRuntimeProvider).openApp(
          entry,
          hostHttpBase: widget.hostHttpBase,
          hostToken: widget.hostToken,
        );
  }

  void _quickLaunch() {
    final entry = parseQuickLaunchInput(_quickCtrl.text);
    if (entry == null) {
      widget.onNotice('请输入有效端口（如 :5173）、127.0.0.1 地址或网址', isError: true);
      return;
    }
    unawaited(_launchEntry(entry));
  }

  Future<void> _quickPin() async {
    final entry = parseQuickLaunchInput(_quickCtrl.text);
    if (entry == null) {
      widget.onNotice('请输入有效端口（如 :5173）、127.0.0.1 地址或网址', isError: true);
      return;
    }
    try {
      await ref.read(miniAppStoreProvider.notifier).upsertToHost(
            hostHttpBase: widget.hostHttpBase,
            hostToken: widget.hostToken,
            tlsCertSha256: widget.tlsCertSha256,
            draft: entry.copyWith(id: '', pinned: true),
          );
      if (mounted) _quickCtrl.clear();
      widget.onNotice('已添加到我的小程序');
    } catch (e) {
      widget.onNotice('添加失败: $e', isError: true);
    }
  }

  Future<void> _createOrEditApp({MiniAppEntry? existing}) async {
    final draft = await showMiniAppEditorDialog(
      context: context,
      palette: widget.palette,
      initial: existing,
    );
    if (draft == null) return;
    try {
      await ref.read(miniAppStoreProvider.notifier).upsertToHost(
            hostHttpBase: widget.hostHttpBase,
            hostToken: widget.hostToken,
            tlsCertSha256: widget.tlsCertSha256,
            draft: draft,
          );
      widget.onNotice(existing == null ? '已添加小程序：${draft.name}' : '已更新小程序');
    } catch (e) {
      widget.onNotice('保存失败: $e', isError: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final store = ref.watch(miniAppStoreProvider);
    final runtime = ref.watch(miniAppRuntimeProvider);
    final mq = MediaQuery.of(context);

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: mq.size.height * 0.85),
        child: Padding(
          padding: EdgeInsets.fromLTRB(16, 10, 16, mq.viewInsets.bottom + 14),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: p.border,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Icon(Icons.apps_rounded, size: 19, color: p.accent),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '小程序与 App 内网页',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: p.text,
                        ),
                      ),
                    ),
                    if (MiniAppWindowBridge.isMultiWindowSupported)
                      Padding(
                        padding: const EdgeInsets.only(right: 4),
                        child: FilterChip(
                          visualDensity: VisualDensity.compact,
                          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          selected: runtime.preferSeparateWindow,
                          showCheckmark: false,
                          avatar: Icon(
                            Icons.open_in_new_rounded,
                            size: 14,
                            color: runtime.preferSeparateWindow ? p.accent : p.muted,
                          ),
                          label: Text(
                            '多窗口',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: runtime.preferSeparateWindow ? p.accent : p.muted,
                            ),
                          ),
                          selectedColor: p.accent.withValues(alpha: 0.14),
                          backgroundColor: p.panelAlt,
                          side: BorderSide(
                            color: runtime.preferSeparateWindow
                                ? p.accent.withValues(alpha: 0.5)
                                : p.border,
                          ),
                          onSelected: (v) => runtime.setPreferSeparateWindow(v),
                        ),
                      ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: '刷新',
                      onPressed: _refreshAll,
                      icon: Icon(Icons.refresh_rounded, size: 18, color: p.muted),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: '关闭',
                      onPressed: () => Navigator.of(context).pop(),
                      icon: Icon(Icons.close_rounded, size: 19, color: p.muted),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                // Quick URL / Port bar
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const ValueKey('vh_miniapp_quick_input'),
                        controller: _quickCtrl,
                        textInputAction: TextInputAction.go,
                        onSubmitted: (_) => _quickLaunch(),
                        style: TextStyle(fontSize: 13, color: p.text),
                        decoration: InputDecoration(
                          hintText: '输入网址、:5173 或 127.0.0.1:8000/docs',
                          hintStyle: TextStyle(fontSize: 12, color: p.muted),
                          prefixIcon: Icon(Icons.search_rounded, size: 18, color: p.muted),
                          filled: true,
                          fillColor: p.panelAlt,
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(vertical: 10, horizontal: 10),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: p.border),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: p.border),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: _quickLaunch,
                      style: FilledButton.styleFrom(
                        backgroundColor: p.accent,
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                      child: const Text('打开', style: TextStyle(fontSize: 13)),
                    ),
                    const SizedBox(width: 6),
                    IconButton.filledTonal(
                      key: const ValueKey('vh_miniapp_quick_pin'),
                      tooltip: '添加到我的小程序',
                      onPressed: () => unawaited(_quickPin()),
                      style: IconButton.styleFrom(
                        backgroundColor: p.panelAlt,
                        foregroundColor: p.accent,
                        side: BorderSide(color: p.border),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                      icon: const Icon(Icons.push_pin_outlined, size: 18),
                    ),
                  ],
                ),

                // Running keep-alive apps
                if (runtime.instances.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  Text(
                    '正在运行 (${runtime.instances.length})',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: p.muted),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    height: 36,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: runtime.instances.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 8),
                      itemBuilder: (_, idx) {
                        final inst = runtime.instances[idx];
                        return InputChip(
                          avatar: Icon(
                            inst.isNativeWindow ? Icons.open_in_new_rounded : inst.entry.iconData,
                            size: 15,
                            color: inst.entry.tintColor,
                          ),
                          label: Text(
                            inst.isNativeWindow ? '${inst.displayTitle} · 窗口' : inst.displayTitle,
                            style: TextStyle(fontSize: 12, color: p.text),
                          ),
                          backgroundColor: p.panelAlt,
                          side: BorderSide(color: inst.entry.tintColor.withValues(alpha: 0.45)),
                          onPressed: () {
                            Navigator.of(context).pop();
                            runtime.restoreApp(inst.entry.id);
                          },
                          onDeleted: () => runtime.closeApp(inst.entry.id),
                        );
                      },
                    ),
                  ),
                ],

                // Saved & auto-discovered mini-apps grid
                const SizedBox(height: 16),
                Row(
                  children: [
                    Text(
                      '我的小程序',
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: p.text),
                    ),
                    const SizedBox(width: 6),
                    if (store.miniappsDir.isNotEmpty)
                      Expanded(
                        child: Text(
                          '支持自动发现 ${store.miniappsDir}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 10.5, color: p.muted),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 4,
                    mainAxisSpacing: 12,
                    crossAxisSpacing: 10,
                    childAspectRatio: 0.84,
                  ),
                  itemCount: store.items.length + 1,
                  itemBuilder: (_, idx) {
                    if (idx == store.items.length) {
                      return InkWell(
                        key: const ValueKey('vh_miniapp_add_tile'),
                        borderRadius: BorderRadius.circular(14),
                        onTap: () => unawaited(_createOrEditApp()),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Container(
                              width: 50,
                              height: 50,
                              decoration: BoxDecoration(
                                color: p.panelAlt,
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(color: p.border),
                              ),
                              child: Icon(Icons.add_rounded, size: 24, color: p.accent),
                            ),
                            const SizedBox(height: 5),
                            Text(
                              '添加',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.5, color: p.muted),
                            ),
                          ],
                        ),
                      );
                    }

                    final app = store.items[idx];
                    return InkWell(
                      borderRadius: BorderRadius.circular(14),
                      onTap: () => unawaited(_launchEntry(app)),
                      onLongPress: () => _showAppTileActions(app),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Stack(
                            clipBehavior: Clip.none,
                            children: [
                              Container(
                                width: 50,
                                height: 50,
                                decoration: BoxDecoration(
                                  color: app.tintColor.withValues(alpha: 0.14),
                                  borderRadius: BorderRadius.circular(16),
                                  border: Border.all(color: app.tintColor.withValues(alpha: 0.3)),
                                ),
                                child: Icon(app.iconData, size: 24, color: app.tintColor),
                              ),
                              if (app.autoDiscovered)
                                Positioned(
                                  right: -4,
                                  top: -4,
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                    decoration: BoxDecoration(
                                      color: p.success,
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: const Text(
                                      '自动',
                                      style: TextStyle(fontSize: 8.5, color: Colors.white, fontWeight: FontWeight.w700),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 5),
                          Text(
                            app.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: p.text),
                          ),
                        ],
                      ),
                    );
                  },
                ),

                // Active Host Dev Ports
                const SizedBox(height: 16),
                Row(
                  children: [
                    Text(
                      '本机活跃服务端口',
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: p.text),
                    ),
                    const SizedBox(width: 8),
                    if (_loadingPorts)
                      const SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                if (_ports.isEmpty && !_loadingPorts)
                  Text(
                    '暂无发现本机监听中的 Web 服务端口',
                    style: TextStyle(fontSize: 11.5, color: p.muted),
                  )
                else
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final entry in _ports)
                        InputChip(
                          avatar: Icon(Icons.developer_board_rounded, size: 15, color: p.accent),
                          label: Text(
                            entry.processName.isNotEmpty
                                ? ':${entry.port} · ${entry.processName}'
                                : ':${entry.port}',
                            style: TextStyle(fontSize: 12, color: p.text),
                          ),
                          deleteIcon: Icon(Icons.push_pin_outlined, size: 15, color: p.accent),
                          deleteButtonTooltipMessage: '固定为小程序',
                          backgroundColor: p.panelAlt,
                          side: BorderSide(color: p.border),
                          onPressed: () {
                            unawaited(
                              _launchEntry(
                                MiniAppEntry(
                                  id: 'adhoc:port:${entry.port}/',
                                  name: entry.processName.isNotEmpty
                                      ? '${entry.processName} :${entry.port}'
                                      : '端口 :${entry.port}',
                                  kind: MiniAppKind.port,
                                  port: entry.port,
                                  bridgeEnabled: true,
                                  pinned: false,
                                ),
                              ),
                            );
                          },
                          onDeleted: () async {
                            try {
                              await ref.read(miniAppStoreProvider.notifier).upsertToHost(
                                    hostHttpBase: widget.hostHttpBase,
                                    hostToken: widget.hostToken,
                                    tlsCertSha256: widget.tlsCertSha256,
                                    draft: MiniAppEntry(
                                      id: '',
                                      name: entry.processName.isNotEmpty
                                          ? '${entry.processName} :${entry.port}'
                                          : '端口 :${entry.port}',
                                      kind: MiniAppKind.port,
                                      port: entry.port,
                                      bridgeEnabled: true,
                                      pinned: true,
                                    ),
                                  );
                              widget.onNotice('已固定 :${entry.port} 到小程序');
                            } catch (e) {
                              widget.onNotice('固定失败: $e', isError: true);
                            }
                          },
                        ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _showAppTileActions(MiniAppEntry app) async {
    final p = widget.palette;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: p.panel,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(Icons.open_in_browser_rounded, color: p.accent),
              title: Text('打开 ${app.name}', style: TextStyle(color: p.text)),
              onTap: () {
                Navigator.of(ctx).pop();
                unawaited(_launchEntry(app));
              },
            ),
            if (!app.autoDiscovered)
              ListTile(
                leading: Icon(Icons.edit_outlined, color: p.accent),
                title: Text('编辑配置', style: TextStyle(color: p.text)),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(_createOrEditApp(existing: app));
                },
              ),
            ListTile(
              leading: Icon(Icons.delete_outline_rounded, color: p.danger),
              title: Text(
                app.autoDiscovered ? '从列表中隐藏' : '删除小程序',
                style: TextStyle(color: p.danger),
              ),
              onTap: () async {
                Navigator.of(ctx).pop();
                try {
                  await ref.read(miniAppStoreProvider.notifier).deleteFromHost(
                        hostHttpBase: widget.hostHttpBase,
                        hostToken: widget.hostToken,
                        tlsCertSha256: widget.tlsCertSha256,
                        appId: app.id,
                      );
                  widget.onNotice('已移除 ${app.name}');
                } catch (e) {
                  widget.onNotice('删除失败: $e', isError: true);
                }
              },
            ),
          ],
        ),
      ),
    );
  }
}
