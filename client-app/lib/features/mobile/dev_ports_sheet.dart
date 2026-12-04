import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/pinned_http_client.dart';
import '../../core/theme.dart';

/// Discovered listening TCP port on the Host machine.
class DevPortEntry {
  const DevPortEntry({
    required this.port,
    required this.bind,
    this.pid,
    required this.processName,
    required this.cmdline,
    required this.isCommonWeb,
    this.previewPath = '/',
  });

  final int port;
  final String bind;
  final int? pid;
  final String processName;
  final String cmdline;
  final bool isCommonWeb;
  final String previewPath;

  factory DevPortEntry.fromJson(Map<String, dynamic> json) {
    final rawPath = (json['preview_path'] as String?) ??
        (json['previewPath'] as String?) ??
        '/';
    return DevPortEntry(
      port: (json['port'] as num?)?.toInt() ?? 0,
      bind: (json['bind'] as String?) ??
          (json['host'] as String?) ??
          '127.0.0.1',
      pid: (json['pid'] as num?)?.toInt(),
      processName: (json['process_name'] as String?) ??
          (json['processName'] as String?) ??
          (json['process'] as String?) ??
          '',
      cmdline: (json['cmdline'] as String?) ??
          (json['command'] as String?) ??
          '',
      isCommonWeb: (json['is_common_web'] as bool?) ??
          (json['isCommonWeb'] as bool?) ??
          false,
      previewPath: rawPath.trim().isEmpty ? '/' : rawPath.trim(),
    );
  }

  Map<String, dynamic> toJson() => {
        'port': port,
        'bind': bind,
        if (pid != null) 'pid': pid,
        'process_name': processName,
        'cmdline': cmdline,
        'is_common_web': isCommonWeb,
        'preview_path': previewPath,
      };
}

/// Builds the proxied preview URI `$hostHttpBase/api/dev-proxy/$port/<subpath>`
/// with `vh_token` appended when [hostToken] is non-empty.
Uri? buildDevProxyPreviewUri({
  required String? hostHttpBase,
  required String hostToken,
  required int port,
  String subpath = '/',
}) {
  final rawBase = hostHttpBase?.trim() ?? '';
  if (rawBase.isEmpty || port <= 0 || port > 65535) return null;
  final base = Uri.tryParse(rawBase);
  if (base == null || !base.hasScheme || base.host.isEmpty) return null;

  var cleanSub = subpath.trim();
  while (cleanSub.startsWith('/')) {
    cleanSub = cleanSub.substring(1);
  }
  final proxyPrefix = 'api/dev-proxy/$port';
  if (cleanSub == proxyPrefix) {
    cleanSub = '';
  } else if (cleanSub.startsWith('$proxyPrefix/')) {
    cleanSub = cleanSub.substring(proxyPrefix.length + 1);
  }
  final parsedSub = Uri.tryParse('/$cleanSub');
  final rawPath = parsedSub?.path ?? '/$cleanSub';
  final normalizedSub = rawPath.startsWith('/') ? rawPath : '/$rawPath';
  final basePath = base.path.endsWith('/')
      ? base.path.substring(0, base.path.length - 1)
      : base.path;
  final fullPath = '$basePath/api/dev-proxy/$port$normalizedSub';

  final qp = <String, String>{
    ...?parsedSub?.queryParameters,
  };
  final tok = hostToken.trim();
  if (tok.isNotEmpty) {
    qp['vh_token'] = tok;
  }

  return base.replace(
    path: fullPath,
    queryParameters: qp.isEmpty ? null : qp,
    fragment: (parsedSub != null && parsedSub.fragment.isNotEmpty)
        ? parsedSub.fragment
        : null,
  );
}

/// Fetches currently listening dev ports from `GET /api/dev-ports`.
Future<List<DevPortEntry>> fetchDevPorts({
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
}) async {
  final base = hostHttpBase.trim();
  if (base.isEmpty) return const [];
  final parsedBase = Uri.tryParse(base);
  if (parsedBase == null || !parsedBase.hasScheme || parsedBase.host.isEmpty) {
    return const [];
  }

  final client = createPinnedHttpClient(
    pinnedCertSha256: tlsCertSha256,
    connectionTimeout: const Duration(seconds: 4),
  );
  try {
    final basePath = parsedBase.path.endsWith('/')
        ? parsedBase.path.substring(0, parsedBase.path.length - 1)
        : parsedBase.path;
    final uri = parsedBase.replace(path: '$basePath/api/dev-ports');
    final req = await client.getUrl(uri);
    applyAuthHeaders(req, hostToken);
    final resp = await req.close().timeout(const Duration(seconds: 6));
    final body = await utf8.decoder.bind(resp).join();
    final decoded = jsonDecode(body);
    if (resp.statusCode != 200) {
      final msg = decoded is Map ? (decoded['message'] as String?) : null;
      throw StateError(msg ?? 'HTTP ${resp.statusCode}');
    }
    List rawList = const [];
    if (decoded is List) {
      rawList = decoded;
    } else if (decoded is Map) {
      if (decoded['ok'] == false) {
        throw StateError((decoded['message'] as String?) ?? '获取端口失败');
      }
      final dataMap = decoded['data'] is Map ? decoded['data'] as Map : null;
      final candidate = decoded['ports'] ??
          decoded['items'] ??
          dataMap?['ports'] ??
          dataMap?['items'] ??
          decoded['data'];
      if (candidate is List) {
        rawList = candidate;
      }
    }
    return rawList
        .whereType<Map>()
        .map((m) => DevPortEntry.fromJson(Map<String, dynamic>.from(m)))
        .where((e) => e.port > 0)
        .toList();
  } finally {
    client.close(force: true);
  }
}

Future<void> _openDevPreview(
  BuildContext context,
  Uri uri, {
  required bool inApp,
}) async {
  var launched = false;
  if (inApp) {
    try {
      launched = await launchUrl(uri, mode: LaunchMode.inAppBrowserView);
    } catch (_) {
      launched = false;
    }
  }
  if (!launched) {
    try {
      launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      launched = false;
    }
  }
  if (!launched && context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text('无法打开预览链接: $uri')),
    );
  }
}

Future<void> _copyDevPreviewLink(
  BuildContext context,
  Uri uri,
) async {
  await Clipboard.setData(ClipboardData(text: uri.toString()));
  if (context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(
        content: Text('已复制预览链接'),
        duration: Duration(milliseconds: 1400),
      ),
    );
  }
}

/// Compact Host-tab card showing quick web dev port chips and manual sheet trigger.
class DevPortsCard extends StatefulWidget {
  const DevPortsCard({
    super.key,
    required this.hostHttpBase,
    required this.hostToken,
    this.tlsCertSha256 = '',
    required this.connected,
    required this.palette,
  });

  final String? hostHttpBase;
  final String hostToken;
  final String tlsCertSha256;
  final bool connected;
  final VibePalette palette;

  @override
  State<DevPortsCard> createState() => _DevPortsCardState();
}

class _DevPortsCardState extends State<DevPortsCard> {
  List<DevPortEntry> _ports = const [];
  bool _loading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (widget.connected && widget.hostHttpBase != null) {
      unawaited(_refresh());
    }
  }

  @override
  void didUpdateWidget(covariant DevPortsCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final becameReachable = widget.connected &&
        widget.hostHttpBase != null &&
        (!oldWidget.connected || widget.hostHttpBase != oldWidget.hostHttpBase);
    if (becameReachable) {
      unawaited(_refresh());
    } else if (!widget.connected && oldWidget.connected) {
      setState(() {
        _ports = const [];
        _error = null;
      });
    }
  }

  Future<void> _refresh() async {
    final base = widget.hostHttpBase;
    if (!widget.connected || base == null || base.trim().isEmpty || _loading) {
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await fetchDevPorts(
        hostHttpBase: base,
        hostToken: widget.hostToken,
        tlsCertSha256: widget.tlsCertSha256,
      );
      if (!mounted) return;
      setState(() {
        _ports = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '获取端口失败: $e';
        _loading = false;
      });
    }
  }

  void _openAllSheet() {
    final base = widget.hostHttpBase;
    if (base == null || base.trim().isEmpty) return;
    unawaited(
      showDevPortsSheet(
        context: context,
        hostHttpBase: base,
        hostToken: widget.hostToken,
        tlsCertSha256: widget.tlsCertSha256,
        palette: widget.palette,
        initialPorts: _ports,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final quickPorts = _ports.where((e) => e.isCommonWeb).take(3).toList();

    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: p.panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: p.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.public_rounded, size: 18, color: p.accent),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  '开发服务端口预览',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: p.text,
                  ),
                ),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: '刷新端口',
                onPressed: widget.connected && !_loading ? _refresh : null,
                icon: _loading
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Icon(Icons.refresh_rounded, size: 17, color: p.muted),
              ),
            ],
          ),
          if (!widget.connected)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '连接宿主机后可发现并代理预览本机 localhost 开发端口',
                style: TextStyle(fontSize: 11.5, color: p.muted),
              ),
            )
          else ...[
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  _error!,
                  style: TextStyle(fontSize: 11.5, color: p.danger),
                ),
              )
            else if (quickPorts.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final entry in quickPorts)
                    ActionChip(
                      avatar: Icon(
                        Icons.open_in_browser_rounded,
                        size: 14,
                        color: p.accent,
                      ),
                      label: Text(
                        entry.processName.isNotEmpty
                            ? ':${entry.port} · ${entry.processName}'
                            : ':${entry.port}',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: p.text,
                        ),
                      ),
                      visualDensity: VisualDensity.compact,
                      backgroundColor: p.panelAlt,
                      side: BorderSide(color: p.border),
                      onPressed: () {
                        final uri = buildDevProxyPreviewUri(
                          hostHttpBase: widget.hostHttpBase,
                          hostToken: widget.hostToken,
                          port: entry.port,
                          subpath: entry.previewPath,
                        );
                        if (uri != null) {
                          unawaited(_openDevPreview(context, uri, inApp: true));
                        }
                      },
                    ),
                ],
              ),
            ] else if (!_loading)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  _ports.isEmpty
                      ? '未检测到常见 Web 端口，可手动输入端口代理预览'
                      : '已发现 ${_ports.length} 个监听端口，点击下方查看或手动输入',
                  style: TextStyle(fontSize: 11.5, color: p.muted),
                ),
              ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: widget.hostHttpBase != null ? _openAllSheet : null,
              icon: const Icon(Icons.lan_outlined, size: 15),
              label: const Text(
                '查看全部 / 自定义端口',
                style: TextStyle(fontSize: 12),
              ),
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Opens a modal bottom sheet listing discovered dev ports plus custom port preview.
Future<void> showDevPortsSheet({
  required BuildContext context,
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
  required VibePalette palette,
  List<DevPortEntry>? initialPorts,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: palette.panel,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (_) => _DevPortsSheet(
      hostHttpBase: hostHttpBase,
      hostToken: hostToken,
      tlsCertSha256: tlsCertSha256,
      palette: palette,
      initialPorts: initialPorts,
    ),
  );
}

class _DevPortsSheet extends StatefulWidget {
  const _DevPortsSheet({
    required this.hostHttpBase,
    required this.hostToken,
    required this.tlsCertSha256,
    required this.palette,
    this.initialPorts,
  });

  final String hostHttpBase;
  final String hostToken;
  final String tlsCertSha256;
  final VibePalette palette;
  final List<DevPortEntry>? initialPorts;

  @override
  State<_DevPortsSheet> createState() => _DevPortsSheetState();
}

class _DevPortsSheetState extends State<_DevPortsSheet> {
  final TextEditingController _portCtrl = TextEditingController();
  final TextEditingController _pathCtrl = TextEditingController(text: '/');

  List<DevPortEntry> _ports = const [];
  bool _loading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ports = widget.initialPorts ?? const [];
    unawaited(_refresh());
  }

  @override
  void dispose() {
    _portCtrl.dispose();
    _pathCtrl.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await fetchDevPorts(
        hostHttpBase: widget.hostHttpBase,
        hostToken: widget.hostToken,
        tlsCertSha256: widget.tlsCertSha256,
      );
      if (!mounted) return;
      setState(() {
        _ports = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '刷新端口失败: $e';
        _loading = false;
      });
    }
  }

  Uri? _buildManualUri() {
    final port = int.tryParse(_portCtrl.text.trim());
    if (port == null || port <= 0 || port > 65535) return null;
    final sub = _pathCtrl.text.trim().isEmpty ? '/' : _pathCtrl.text.trim();
    return buildDevProxyPreviewUri(
      hostHttpBase: widget.hostHttpBase,
      hostToken: widget.hostToken,
      port: port,
      subpath: sub,
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: bottomInset),
        child: SizedBox(
          height: MediaQuery.of(context).size.height * 0.78,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.public_rounded, size: 19, color: p.accent),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        '宿主机开发端口预览',
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w700,
                          color: p.text,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: '刷新',
                      onPressed: _loading ? null : _refresh,
                      icon: _loading
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Icon(Icons.refresh_rounded, color: p.accent),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: p.panelAlt,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: p.border),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        '自定义端口代理',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: p.text,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          SizedBox(
                            width: 112,
                            child: TextField(
                              controller: _portCtrl,
                              keyboardType: TextInputType.number,
                              style: TextStyle(fontSize: 13, color: p.text),
                              decoration: InputDecoration(
                                hintText: '端口如 5173',
                                hintStyle:
                                    TextStyle(fontSize: 12, color: p.muted),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: TextField(
                              controller: _pathCtrl,
                              style: TextStyle(fontSize: 13, color: p.text),
                              decoration: InputDecoration(
                                hintText: '路径如 /',
                                hintStyle:
                                    TextStyle(fontSize: 12, color: p.muted),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: FilledButton.tonalIcon(
                              onPressed: () {
                                final uri = _buildManualUri();
                                if (uri == null) {
                                  ScaffoldMessenger.maybeOf(context)
                                      ?.showSnackBar(
                                    const SnackBar(
                                      content: Text('请输入有效端口号 (1-65535)'),
                                    ),
                                  );
                                  return;
                                }
                                unawaited(
                                  _openDevPreview(context, uri, inApp: true),
                                );
                              },
                              icon: const Icon(
                                Icons.open_in_browser_rounded,
                                size: 15,
                              ),
                              label: const Text(
                                '内置预览',
                                style: TextStyle(fontSize: 12),
                              ),
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          OutlinedButton.icon(
                            onPressed: () {
                              final uri = _buildManualUri();
                              if (uri != null) {
                                unawaited(
                                  _openDevPreview(context, uri, inApp: false),
                                );
                              }
                            },
                            icon:
                                const Icon(Icons.open_in_new_rounded, size: 15),
                            label: const Text(
                              '外部打开',
                              style: TextStyle(fontSize: 12),
                            ),
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                            ),
                          ),
                          const SizedBox(width: 6),
                          IconButton(
                            tooltip: '复制链接',
                            visualDensity: VisualDensity.compact,
                            onPressed: () {
                              final uri = _buildManualUri();
                              if (uri != null) {
                                unawaited(_copyDevPreviewLink(context, uri));
                              }
                            },
                            icon: Icon(
                              Icons.copy_rounded,
                              size: 17,
                              color: p.muted,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      _error!,
                      style: TextStyle(fontSize: 12, color: p.danger),
                    ),
                  ),
                const SizedBox(height: 10),
                Expanded(
                  child: _ports.isEmpty
                      ? Center(
                          child: Text(
                            _loading ? '正在扫描宿主机监听端口…' : '暂无发现的监听端口',
                            style: TextStyle(fontSize: 13, color: p.muted),
                          ),
                        )
                      : ListView.separated(
                          itemCount: _ports.length,
                          separatorBuilder: (_, __) =>
                              const SizedBox(height: 8),
                          itemBuilder: (ctx, i) {
                            final entry = _ports[i];
                            final uri = buildDevProxyPreviewUri(
                              hostHttpBase: widget.hostHttpBase,
                              hostToken: widget.hostToken,
                              port: entry.port,
                              subpath: entry.previewPath,
                            );
                            return Container(
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: p.panelAlt,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: entry.isCommonWeb
                                      ? p.accent.withValues(alpha: 0.45)
                                      : p.border,
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Row(
                                    children: [
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 7,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: entry.isCommonWeb
                                              ? p.accent.withValues(alpha: 0.16)
                                              : p.bg,
                                          borderRadius:
                                              BorderRadius.circular(6),
                                          border: Border.all(color: p.border),
                                        ),
                                        child: Text(
                                          ':${entry.port}',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontFamily: 'monospace',
                                            fontWeight: FontWeight.w700,
                                            color: entry.isCommonWeb
                                                ? p.accent
                                                : p.text,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: Text(
                                          entry.processName.isNotEmpty
                                              ? entry.processName
                                              : entry.bind,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w700,
                                            color: p.text,
                                          ),
                                        ),
                                      ),
                                      Text(
                                        entry.pid != null
                                            ? '${entry.bind} · PID ${entry.pid}'
                                            : entry.bind,
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontFamily: 'monospace',
                                          color: p.muted,
                                        ),
                                      ),
                                    ],
                                  ),
                                  if (entry.cmdline.isNotEmpty) ...[
                                    const SizedBox(height: 4),
                                    Text(
                                      entry.cmdline,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontFamily: 'monospace',
                                        color: p.muted,
                                      ),
                                    ),
                                  ],
                                  const SizedBox(height: 8),
                                  Row(
                                    children: [
                                      FilledButton.tonalIcon(
                                        onPressed: uri == null
                                            ? null
                                            : () => unawaited(
                                                  _openDevPreview(
                                                    context,
                                                    uri,
                                                    inApp: true,
                                                  ),
                                                ),
                                        icon: const Icon(
                                          Icons.open_in_browser_rounded,
                                          size: 14,
                                        ),
                                        label: const Text(
                                          '内置预览',
                                          style: TextStyle(fontSize: 11.5),
                                        ),
                                        style: FilledButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      OutlinedButton.icon(
                                        onPressed: uri == null
                                            ? null
                                            : () => unawaited(
                                                  _openDevPreview(
                                                    context,
                                                    uri,
                                                    inApp: false,
                                                  ),
                                                ),
                                        icon: const Icon(
                                          Icons.open_in_new_rounded,
                                          size: 14,
                                        ),
                                        label: const Text(
                                          '外部打开',
                                          style: TextStyle(fontSize: 11.5),
                                        ),
                                        style: OutlinedButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                        ),
                                      ),
                                      const Spacer(),
                                      TextButton.icon(
                                        onPressed: uri == null
                                            ? null
                                            : () => unawaited(
                                                  _copyDevPreviewLink(
                                                    context,
                                                    uri,
                                                  ),
                                                ),
                                        icon: Icon(
                                          Icons.copy_rounded,
                                          size: 14,
                                          color: p.muted,
                                        ),
                                        label: Text(
                                          '复制链接',
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: p.muted,
                                          ),
                                        ),
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                        ),
                                      ),
                                    ],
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
      ),
    );
  }
}
