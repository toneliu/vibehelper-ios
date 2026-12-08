import 'dart:async';
import 'dart:convert';
import 'dart:io';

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

/// Captured runtime/network error reported by the dev-proxy floating error capsule.
class DevProxyCapturedError {
  const DevProxyCapturedError({
    this.id = '',
    required this.port,
    this.kind = 'error',
    this.status,
    required this.message,
    this.url = '',
    this.stack = '',
    this.timestamp = '',
  });

  final String id;
  final int port;
  final String kind;
  final int? status;
  final String message;
  final String url;
  final String stack;
  final String timestamp;

  String get kindStatusLabel =>
      (status != null && status! > 0) ? '[$kind/$status]' : '[$kind]';

  factory DevProxyCapturedError.fromJson(Map<String, dynamic> json) {
    final rawTs = json['timestamp'] ?? json['ts'] ?? json['time'] ?? json['created_at'];
    final tsStr = rawTs == null ? '' : '$rawTs';
    return DevProxyCapturedError(
      id: (json['id'] as String?) ?? (json['error_id'] as String?) ?? '',
      port: (json['port'] as num?)?.toInt() ?? 0,
      kind: (json['kind'] as String?) ??
          (json['type'] as String?) ??
          'error',
      status: (json['status'] as num?)?.toInt() ??
          (json['status_code'] as num?)?.toInt() ??
          (json['http_status'] as num?)?.toInt(),
      message: (json['message'] as String?) ??
          (json['msg'] as String?) ??
          (json['error'] as String?) ??
          (json['detail'] as String?) ??
          '',
      url: (json['req_url'] as String?) ??
          (json['url'] as String?) ??
          (json['page_url'] as String?) ??
          (json['request_url'] as String?) ??
          (json['source'] as String?) ??
          '',
      stack: (json['stack'] as String?) ??
          (json['traceback'] as String?) ??
          '',
      timestamp: tsStr,
    );
  }

  Map<String, dynamic> toJson() => {
        if (id.isNotEmpty) 'id': id,
        'port': port,
        'kind': kind,
        if (status != null) 'status': status,
        'message': message,
        if (url.isNotEmpty) 'url': url,
        if (stack.isNotEmpty) 'stack': stack,
        if (timestamp.isNotEmpty) 'timestamp': timestamp,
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

Uri? _buildDevApiUri(
  String hostHttpBase,
  String apiPath, [
  Map<String, String>? query,
]) {
  final base = hostHttpBase.trim();
  if (base.isEmpty) return null;
  final parsedBase = Uri.tryParse(base);
  if (parsedBase == null || !parsedBase.hasScheme || parsedBase.host.isEmpty) {
    return null;
  }
  final basePath = parsedBase.path.endsWith('/')
      ? parsedBase.path.substring(0, parsedBase.path.length - 1)
      : parsedBase.path;
  final cleanPath = apiPath.startsWith('/') ? apiPath : '/$apiPath';
  return parsedBase.replace(
    path: '$basePath$cleanPath',
    queryParameters: (query == null || query.isEmpty) ? null : query,
  );
}

/// Fetches captured runtime/network errors from `GET /api/dev-proxy-errors`.
Future<List<DevProxyCapturedError>> fetchDevProxyErrors({
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
  int? port,
}) async {
  final uri = _buildDevApiUri(
    hostHttpBase,
    '/api/dev-proxy-errors',
    port != null ? {'port': '$port'} : null,
  );
  if (uri == null) return const [];

  final client = createPinnedHttpClient(
    pinnedCertSha256: tlsCertSha256,
    connectionTimeout: const Duration(seconds: 4),
  );
  try {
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
        throw StateError((decoded['message'] as String?) ?? '获取代理报错失败');
      }
      final dataMap = decoded['data'] is Map ? decoded['data'] as Map : null;
      final candidate = decoded['errors'] ??
          decoded['items'] ??
          dataMap?['errors'] ??
          dataMap?['items'] ??
          decoded['data'];
      if (candidate is List) {
        rawList = candidate;
      }
    }
    return rawList
        .whereType<Map>()
        .map((m) => DevProxyCapturedError.fromJson(Map<String, dynamic>.from(m)))
        .toList();
  } finally {
    client.close(force: true);
  }
}

/// Clears captured dev-proxy errors via `POST /api/dev-proxy-errors/clear`.
Future<void> clearDevProxyErrors({
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
  int? port,
}) async {
  final uri = _buildDevApiUri(hostHttpBase, '/api/dev-proxy-errors/clear');
  if (uri == null) {
    throw StateError('宿主机地址无效');
  }
  final client = createPinnedHttpClient(
    pinnedCertSha256: tlsCertSha256,
    connectionTimeout: const Duration(seconds: 4),
  );
  try {
    final req = await client.postUrl(uri);
    applyAuthHeaders(req, hostToken);
    req.headers.contentType = ContentType.json;
    final payload = <String, dynamic>{
      if (port != null) 'port': port,
    };
    final bytes = utf8.encode(jsonEncode(payload));
    req.contentLength = bytes.length;
    req.add(bytes);
    final resp = await req.close().timeout(const Duration(seconds: 6));
    final body = await utf8.decoder.bind(resp).join();
    final decoded = jsonDecode(body);
    if (resp.statusCode != 200 || (decoded is Map && decoded['ok'] == false)) {
      final msg = decoded is Map ? (decoded['message'] as String?) : null;
      throw StateError(msg ?? '清空报错失败 (HTTP ${resp.statusCode})');
    }
  } finally {
    client.close(force: true);
  }
}

/// Sends captured errors for [port] to the AI assistant via `POST /api/dev-proxy-report/{port}`.
Future<String> sendDevProxyErrorsToAi({
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
  required int port,
  String? note,
}) async {
  final uri = _buildDevApiUri(hostHttpBase, '/api/dev-proxy-report/$port');
  if (uri == null) {
    throw StateError('宿主机地址无效');
  }
  final client = createPinnedHttpClient(
    pinnedCertSha256: tlsCertSha256,
    connectionTimeout: const Duration(seconds: 4),
  );
  try {
    final req = await client.postUrl(uri);
    applyAuthHeaders(req, hostToken);
    req.headers.contentType = ContentType.json;
    final payload = <String, dynamic>{
      'action': 'send_to_ai',
      if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
    };
    final bytes = utf8.encode(jsonEncode(payload));
    req.contentLength = bytes.length;
    req.add(bytes);
    final resp = await req.close().timeout(const Duration(seconds: 10));
    final body = await utf8.decoder.bind(resp).join();
    final decoded = jsonDecode(body);
    if (resp.statusCode != 200 || (decoded is Map && decoded['ok'] == false)) {
      final msg = decoded is Map ? (decoded['message'] as String?) : null;
      throw StateError(msg ?? '发送报错给 AI 失败 (HTTP ${resp.statusCode})');
    }
    if (decoded is Map) {
      final msg = (decoded['message'] as String?)?.trim() ?? '';
      if (msg.isNotEmpty) return msg;
    }
    return '已将 :$port 捕获的报错发送给 AI 修复';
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
    this.onOpenInAppWebView,
    this.onOpenMiniAppLauncher,
    this.onPinMiniApp,
  });

  final String? hostHttpBase;
  final String hostToken;
  final String tlsCertSha256;
  final bool connected;
  final VibePalette palette;
  final void Function(int port, {String subpath, String? label})?
      onOpenInAppWebView;
  final VoidCallback? onOpenMiniAppLauncher;
  final Future<void> Function(DevPortEntry entry)? onPinMiniApp;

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
        onOpenInAppWebView: widget.onOpenInAppWebView,
        onPinMiniApp: widget.onPinMiniApp,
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
              if (widget.onOpenMiniAppLauncher != null)
                TextButton.icon(
                  onPressed: widget.onOpenMiniAppLauncher,
                  icon: Icon(Icons.apps_rounded, size: 15, color: p.accent),
                  label: Text(
                    '小程序',
                    style: TextStyle(fontSize: 11.5, color: p.accent),
                  ),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 6),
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
                        final openInApp = widget.onOpenInAppWebView;
                        if (openInApp != null) {
                          final label = entry.processName.isNotEmpty
                              ? '${entry.processName} :${entry.port}'
                              : '端口 :${entry.port}';
                          openInApp(
                            entry.port,
                            subpath: entry.previewPath,
                            label: label,
                          );
                          return;
                        }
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
  void Function(int port, {String subpath, String? label})? onOpenInAppWebView,
  Future<void> Function(DevPortEntry entry)? onPinMiniApp,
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
      onOpenInAppWebView: onOpenInAppWebView,
      onPinMiniApp: onPinMiniApp,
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
    this.onOpenInAppWebView,
    this.onPinMiniApp,
  });

  final String hostHttpBase;
  final String hostToken;
  final String tlsCertSha256;
  final VibePalette palette;
  final List<DevPortEntry>? initialPorts;
  final void Function(int port, {String subpath, String? label})?
      onOpenInAppWebView;
  final Future<void> Function(DevPortEntry entry)? onPinMiniApp;

  @override
  State<_DevPortsSheet> createState() => _DevPortsSheetState();
}

class _DevPortsSheetState extends State<_DevPortsSheet> {
  final TextEditingController _portCtrl = TextEditingController();
  final TextEditingController _pathCtrl = TextEditingController(text: '/');

  List<DevPortEntry> _ports = const [];
  Map<int, List<DevProxyCapturedError>> _errorsByPort = const {};
  final Set<int> _expandedErrorPorts = <int>{};
  bool _loading = false;
  bool _busyErrorAction = false;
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

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(msg),
          duration: const Duration(milliseconds: 1800),
        ),
      );
  }

  Map<int, List<DevProxyCapturedError>> _groupErrors(
    List<DevProxyCapturedError> errors,
  ) {
    final grouped = <int, List<DevProxyCapturedError>>{};
    for (final err in errors) {
      grouped.putIfAbsent(err.port, () => <DevProxyCapturedError>[]).add(err);
    }
    return grouped;
  }

  Future<void> _refresh() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final portsFuture = fetchDevPorts(
        hostHttpBase: widget.hostHttpBase,
        hostToken: widget.hostToken,
        tlsCertSha256: widget.tlsCertSha256,
      );
      final errorsFuture = fetchDevProxyErrors(
        hostHttpBase: widget.hostHttpBase,
        hostToken: widget.hostToken,
        tlsCertSha256: widget.tlsCertSha256,
      ).catchError((_) => const <DevProxyCapturedError>[]);

      final results = await Future.wait<dynamic>([portsFuture, errorsFuture]);
      if (!mounted) return;
      final list = results[0] as List<DevPortEntry>;
      final errors = results[1] as List<DevProxyCapturedError>;
      setState(() {
        _ports = list;
        _errorsByPort = _groupErrors(errors);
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

  Future<void> _clearErrors({int? port}) async {
    if (_busyErrorAction) return;
    setState(() => _busyErrorAction = true);
    try {
      await clearDevProxyErrors(
        hostHttpBase: widget.hostHttpBase,
        hostToken: widget.hostToken,
        tlsCertSha256: widget.tlsCertSha256,
        port: port,
      );
      if (!mounted) return;
      setState(() {
        if (port == null) {
          _errorsByPort = const {};
          _expandedErrorPorts.clear();
        } else {
          final next = Map<int, List<DevProxyCapturedError>>.from(_errorsByPort);
          next.remove(port);
          _errorsByPort = next;
          _expandedErrorPorts.remove(port);
        }
      });
      _snack(port == null ? '已清空全部代理报错' : '已清空 :$port 的报错');
    } catch (e) {
      _snack('清空报错失败: $e');
    } finally {
      if (mounted) setState(() => _busyErrorAction = false);
    }
  }

  Future<void> _sendErrorsToAi(int port) async {
    if (_busyErrorAction) return;
    setState(() => _busyErrorAction = true);
    try {
      final msg = await sendDevProxyErrorsToAi(
        hostHttpBase: widget.hostHttpBase,
        hostToken: widget.hostToken,
        tlsCertSha256: widget.tlsCertSha256,
        port: port,
      );
      if (!mounted) return;
      _snack(msg);
    } catch (e) {
      _snack('发送报错给 AI 失败: $e');
    } finally {
      if (mounted) setState(() => _busyErrorAction = false);
    }
  }

  Widget _buildErrorsSummaryBanner(
    VibePalette p,
    int totalErrors,
    List<int> errorPorts,
  ) {
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: p.danger.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.danger.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Icon(Icons.error_outline_rounded, size: 17, color: p.danger),
          const SizedBox(width: 7),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '网页错误监视器 · 捕获 $totalErrors 条报错',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: p.danger,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '涉及端口: ${errorPorts.map((pt) => ':$pt').join('、')}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    fontFamily: 'monospace',
                    color: p.text,
                  ),
                ),
              ],
            ),
          ),
          if (errorPorts.length == 1)
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: '一键发给 AI 修复',
              onPressed: _busyErrorAction
                  ? null
                  : () => unawaited(_sendErrorsToAi(errorPorts.first)),
              icon: Icon(Icons.send_rounded, size: 16, color: p.accent),
            ),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: '清空全部报错',
            onPressed: _busyErrorAction ? null : () => unawaited(_clearErrors()),
            icon: Icon(Icons.delete_outline_rounded, size: 17, color: p.danger),
          ),
        ],
      ),
    );
  }

  Widget _buildPortErrorSection(
    VibePalette p,
    int port,
    List<DevProxyCapturedError> portErrors,
  ) {
    final expanded = _expandedErrorPorts.contains(port);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 6),
        InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () {
            setState(() {
              if (expanded) {
                _expandedErrorPorts.remove(port);
              } else {
                _expandedErrorPorts.add(port);
              }
            });
          },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
            decoration: BoxDecoration(
              color: p.danger.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: p.danger.withValues(alpha: 0.35)),
            ),
            child: Row(
              children: [
                Icon(Icons.error_outline_rounded, size: 14, color: p.danger),
                const SizedBox(width: 5),
                Text(
                  '${portErrors.length} 条报错',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: p.danger,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${portErrors.first.kindStatusLabel} ${portErrors.first.message}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: p.text),
                  ),
                ),
                Icon(
                  expanded
                      ? Icons.expand_less_rounded
                      : Icons.expand_more_rounded,
                  size: 16,
                  color: p.danger,
                ),
              ],
            ),
          ),
        ),
        if (expanded) ...[
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: p.bg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: p.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var idx = 0; idx < portErrors.length; idx++) ...[
                  if (idx > 0) Divider(height: 10, color: p.border),
                  _buildSingleErrorRow(p, portErrors[idx]),
                ],
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.tonalIcon(
                        onPressed: _busyErrorAction
                            ? null
                            : () => unawaited(_sendErrorsToAi(port)),
                        icon: const Icon(Icons.send_rounded, size: 14),
                        label: const Text(
                          '一键发给 AI 修复',
                          style: TextStyle(fontSize: 11.5),
                        ),
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    OutlinedButton.icon(
                      onPressed: _busyErrorAction
                          ? null
                          : () => unawaited(_clearErrors(port: port)),
                      icon: Icon(
                        Icons.delete_outline_rounded,
                        size: 14,
                        color: p.danger,
                      ),
                      label: Text(
                        '清空报错',
                        style: TextStyle(fontSize: 11.5, color: p.danger),
                      ),
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        side: BorderSide(
                          color: p.danger.withValues(alpha: 0.45),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSingleErrorRow(VibePalette p, DevProxyCapturedError err) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: p.danger.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(5),
              ),
              child: Text(
                err.kindStatusLabel,
                style: TextStyle(
                  fontSize: 10.5,
                  fontFamily: 'monospace',
                  fontWeight: FontWeight.w700,
                  color: p.danger,
                ),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                err.message.isNotEmpty ? err.message : '(无报错描述)',
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  color: p.text,
                  height: 1.35,
                ),
              ),
            ),
          ],
        ),
        if (err.url.isNotEmpty) ...[
          const SizedBox(height: 3),
          Text(
            err.url,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10.5,
              fontFamily: 'monospace',
              color: p.muted,
            ),
          ),
        ],
      ],
    );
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
    final totalErrors = _errorsByPort.values.fold<int>(0, (s, l) => s + l.length);
    final errorPorts = _errorsByPort.keys.toList()..sort();
    final portSet = _ports.map((e) => e.port).toSet();
    final orphanErrorPorts =
        errorPorts.where((pt) => !portSet.contains(pt)).toList();

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: bottomInset),
        child: SizedBox(
          height: MediaQuery.of(context).size.height * 0.82,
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
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '宿主机开发端口预览',
                            style: TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w700,
                              color: p.text,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '代理网页自动注入悬浮报错捕获胶囊，可查看异常并一键发给 AI 修复',
                            style: TextStyle(fontSize: 11, color: p.muted),
                          ),
                        ],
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
                if (totalErrors > 0)
                  _buildErrorsSummaryBanner(p, totalErrors, errorPorts),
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
                                final portNum =
                                    int.tryParse(_portCtrl.text.trim()) ?? 0;
                                final subRaw = _pathCtrl.text.trim().isEmpty
                                    ? '/'
                                    : _pathCtrl.text.trim();
                                final openInApp = widget.onOpenInAppWebView;
                                if (portNum >= 1 &&
                                    portNum <= 65535 &&
                                    openInApp != null) {
                                  Navigator.of(context).pop();
                                  openInApp(
                                    portNum,
                                    subpath:
                                        subRaw.startsWith('/') ? subRaw : '/$subRaw',
                                    label: '端口 :$portNum',
                                  );
                                  return;
                                }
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
                  child: (_ports.isEmpty && orphanErrorPorts.isEmpty)
                      ? Center(
                          child: Text(
                            _loading ? '正在扫描宿主机监听端口…' : '暂无发现的监听端口',
                            style: TextStyle(fontSize: 13, color: p.muted),
                          ),
                        )
                      : ListView.separated(
                          itemCount: _ports.length + orphanErrorPorts.length,
                          separatorBuilder: (_, __) =>
                              const SizedBox(height: 8),
                          itemBuilder: (ctx, i) {
                            if (i >= _ports.length) {
                              final orphanPort =
                                  orphanErrorPorts[i - _ports.length];
                              final orphanErrors =
                                  _errorsByPort[orphanPort] ?? const [];
                              return Container(
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: p.panelAlt,
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: p.danger.withValues(alpha: 0.45),
                                  ),
                                ),
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    Row(
                                      children: [
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 7,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: p.bg,
                                            borderRadius:
                                                BorderRadius.circular(6),
                                            border: Border.all(color: p.border),
                                          ),
                                          child: Text(
                                            ':$orphanPort',
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontFamily: 'monospace',
                                              fontWeight: FontWeight.w700,
                                              color: p.text,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: Text(
                                            '已捕获报错的代理端口（未在当前扫描列表）',
                                            style: TextStyle(
                                              fontSize: 12,
                                              color: p.muted,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    if (orphanErrors.isNotEmpty)
                                      _buildPortErrorSection(
                                        p,
                                        orphanPort,
                                        orphanErrors,
                                      ),
                                  ],
                                ),
                              );
                            }
                            final entry = _ports[i];
                            final portErrors =
                                _errorsByPort[entry.port] ?? const [];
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
                                  color: portErrors.isNotEmpty
                                      ? p.danger.withValues(alpha: 0.5)
                                      : (entry.isCommonWeb
                                          ? p.accent.withValues(alpha: 0.45)
                                          : p.border),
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
                                  if (portErrors.isNotEmpty)
                                    _buildPortErrorSection(
                                      p,
                                      entry.port,
                                      portErrors,
                                    ),
                                  const SizedBox(height: 8),
                                  Row(
                                    children: [
                                      FilledButton.tonalIcon(
                                        onPressed: uri == null
                                            ? null
                                            : () {
                                                final openInApp =
                                                    widget.onOpenInAppWebView;
                                                if (openInApp != null) {
                                                  final label = entry
                                                          .processName.isNotEmpty
                                                      ? '${entry.processName} :${entry.port}'
                                                      : '端口 :${entry.port}';
                                                  Navigator.of(context).pop();
                                                  openInApp(
                                                    entry.port,
                                                    subpath: entry.previewPath,
                                                    label: label,
                                                  );
                                                  return;
                                                }
                                                unawaited(
                                                  _openDevPreview(
                                                    context,
                                                    uri,
                                                    inApp: true,
                                                  ),
                                                );
                                              },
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
                                      if (widget.onPinMiniApp != null) ...[
                                        const SizedBox(width: 4),
                                        IconButton(
                                          tooltip: '固定为小程序',
                                          visualDensity: VisualDensity.compact,
                                          onPressed: () => unawaited(
                                            widget.onPinMiniApp!(entry),
                                          ),
                                          icon: Icon(
                                            Icons.push_pin_outlined,
                                            size: 16,
                                            color: p.accent,
                                          ),
                                        ),
                                      ],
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
