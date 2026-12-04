import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/pinned_http_client.dart';
import '../../core/theme.dart';

/// Human-readable byte size (B / KB / MB / GB / TB).
String formatHostBytes(num bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var v = bytes.toDouble();
  var i = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  final digits = i == 0 ? 0 : (v >= 100 ? 0 : 1);
  return '${v.toStringAsFixed(digits)} ${units[i]}';
}

/// Human-readable transfer rate (B/s, KB/s, MB/s, GB/s).
String formatHostRate(num bytesPerSec) => '${formatHostBytes(bytesPerSec)}/s';

class HostHttpResult {
  const HostHttpResult(this.statusCode, this.json);
  final int statusCode;
  final Map<String, dynamic> json;

  bool get ok => statusCode == 200 && json['ok'] == true;
  String? get message => json['message'] as String?;
}

/// Small JSON helper for authenticated Host HTTP calls (TLS pinned).
Future<HostHttpResult> hostJsonRequest({
  required String base,
  required String path,
  required String token,
  String tlsCertSha256 = '',
  String method = 'GET',
  Map<String, String>? query,
  Map<String, dynamic>? body,
  Duration timeout = const Duration(seconds: 6),
}) async {
  final client = createPinnedHttpClient(
    pinnedCertSha256: tlsCertSha256,
    connectionTimeout: const Duration(seconds: 4),
  );
  try {
    var uri = Uri.parse('$base$path');
    if (query != null && query.isNotEmpty) {
      uri = uri.replace(queryParameters: query);
    }
    final HttpClientRequest req =
        method == 'POST' ? await client.postUrl(uri) : await client.getUrl(uri);
    applyAuthHeaders(req, token);
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode(body)));
    }
    final resp = await req.close().timeout(timeout);
    final text = await utf8.decoder.bind(resp).join();
    Map<String, dynamic> decoded;
    try {
      final d = jsonDecode(text);
      decoded = d is Map<String, dynamic> ? d : <String, dynamic>{};
    } catch (_) {
      decoded = <String, dynamic>{'ok': false, 'message': 'HTTP ${resp.statusCode}'};
    }
    return HostHttpResult(resp.statusCode, decoded);
  } finally {
    client.close(force: true);
  }
}

Future<void> showHostProcessSheet({
  required BuildContext context,
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
  required VibePalette palette,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: palette.panel,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (_) => HostProcessSheet(
      hostHttpBase: hostHttpBase,
      hostToken: hostToken,
      tlsCertSha256: tlsCertSha256,
      palette: palette,
    ),
  );
}

/// Bottom sheet listing top Host processes with sort toggle and terminate / force-kill actions.
class HostProcessSheet extends StatefulWidget {
  const HostProcessSheet({
    super.key,
    required this.hostHttpBase,
    required this.hostToken,
    this.tlsCertSha256 = '',
    required this.palette,
  });

  final String hostHttpBase;
  final String hostToken;
  final String tlsCertSha256;
  final VibePalette palette;

  @override
  State<HostProcessSheet> createState() => _HostProcessSheetState();
}

class _HostProcessSheetState extends State<HostProcessSheet> {
  String _sort = 'cpu';
  bool _loading = false;
  String? _error;
  String? _notice;
  bool _noticeIsError = false;
  int _cpuCores = 1;
  List<Map<String, dynamic>> _procs = const [];

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await hostJsonRequest(
        base: widget.hostHttpBase,
        path: '/api/system/processes',
        token: widget.hostToken,
        tlsCertSha256: widget.tlsCertSha256,
        query: {'sort': _sort, 'limit': '30'},
        timeout: const Duration(seconds: 8),
      );
      if (!mounted) return;
      if (res.ok) {
        final data = (res.json['data'] as Map?) ?? const {};
        setState(() {
          _cpuCores = (data['cpu_cores'] as num?)?.toInt() ?? 1;
          _procs = ((data['processes'] as List?) ?? const [])
              .whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList();
        });
      } else {
        setState(() => _error = res.message ?? '读取进程列表失败 (HTTP ${res.statusCode})');
      }
    } catch (e) {
      if (mounted) setState(() => _error = '读取进程列表失败: $e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _setSort(String sort) {
    if (_sort == sort) return;
    setState(() => _sort = sort);
    unawaited(_load());
  }

  Future<void> _confirmKill(Map<String, dynamic> proc) async {
    final p = widget.palette;
    final name = '${proc['name'] ?? ''}';
    final pid = (proc['pid'] as num?)?.toInt() ?? 0;
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: p.panel,
        title: Text('结束进程', style: TextStyle(color: p.text, fontSize: 16)),
        content: Text(
          '确定结束 $name (PID $pid) 吗？\n\n“结束进程”会发送 SIGTERM 让程序正常退出；'
          '“强制结束”会立即杀死进程 (SIGKILL)，未保存的数据将丢失。',
          style: TextStyle(color: p.muted, fontSize: 13, height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop('force'),
            child: Text('强制结束', style: TextStyle(color: p.danger)),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop('term'),
            child: const Text('结束进程'),
          ),
        ],
      ),
    );
    if (choice == null || !mounted) return;
    await _kill(pid, name, force: choice == 'force');
  }

  Future<void> _kill(int pid, String name, {required bool force}) async {
    try {
      final res = await hostJsonRequest(
        base: widget.hostHttpBase,
        path: '/api/system/processes/kill',
        token: widget.hostToken,
        tlsCertSha256: widget.tlsCertSha256,
        method: 'POST',
        body: {'pid': pid, 'force': force},
      );
      if (!mounted) return;
      if (res.ok) {
        final data = (res.json['data'] as Map?) ?? const {};
        final exited = data['exited'] == true;
        setState(() {
          _noticeIsError = false;
          _notice = exited
              ? '已结束 $name (PID $pid)'
              : '已向 $name (PID $pid) 发送${force ? '强制结束' : '结束'}信号，进程可能需要片刻退出';
        });
        await Future<void>.delayed(const Duration(milliseconds: 400));
        if (mounted) unawaited(_load());
      } else {
        final msg = res.message ??
            (res.statusCode == 403
                ? '该进程受保护，拒绝结束'
                : '结束进程失败 (HTTP ${res.statusCode})');
        setState(() {
          _noticeIsError = true;
          _notice = msg;
        });
        if (res.statusCode == 403 && mounted) {
          final p = widget.palette;
          await showDialog<void>(
            context: context,
            builder: (ctx) => AlertDialog(
              backgroundColor: p.panel,
              title: Text('无法结束进程', style: TextStyle(color: p.text, fontSize: 16)),
              content: Text(msg, style: TextStyle(color: p.muted, fontSize: 13)),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('知道了'),
                ),
              ],
            ),
          );
        } else if (res.statusCode == 404) {
          unawaited(_load());
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _noticeIsError = true;
          _notice = '结束进程失败: $e';
        });
      }
    }
  }

  Widget _sortChip(String value, String label) {
    final p = widget.palette;
    final selected = _sort == value;
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: () => _setSort(value),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? p.accent.withValues(alpha: 0.16) : p.bg,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: selected ? p.accent : p.border),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: selected ? p.accent : p.muted,
          ),
        ),
      ),
    );
  }

  Widget _procTile(Map<String, dynamic> proc) {
    final p = widget.palette;
    final name = '${proc['name'] ?? ''}';
    final pid = (proc['pid'] as num?)?.toInt() ?? 0;
    final user = '${proc['username'] ?? ''}';
    final cpu = (proc['cpu_percent'] as num?)?.toDouble() ?? 0.0;
    final memPct = (proc['mem_percent'] as num?)?.toDouble() ?? 0.0;
    final rss = (proc['rss_bytes'] as num?) ?? 0;
    final cmd = '${proc['cmdline'] ?? ''}';
    final killable = proc['killable'] == true;
    final cpuColor = cpu >= 80
        ? p.danger
        : (cpu >= 40 ? p.warning : p.text);
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(10, 7, 4, 7),
      decoration: BoxDecoration(
        color: p.bg,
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
                        name.isEmpty ? '(未知)' : name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: p.text,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      'PID $pid',
                      style: TextStyle(
                          fontSize: 10.5, fontFamily: 'monospace', color: p.muted),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  'CPU ${cpu.toStringAsFixed(1)}% · 内存 ${formatHostBytes(rss)} (${memPct.toStringAsFixed(1)}%)'
                  '${user.isNotEmpty ? ' · $user' : ''}',
                  style: TextStyle(
                      fontSize: 11, fontFamily: 'monospace', color: cpuColor),
                ),
                if (cmd.isNotEmpty)
                  Text(
                    cmd,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 10.5, color: p.muted),
                  ),
              ],
            ),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: killable ? '结束进程' : '受保护进程',
            onPressed: killable ? () => unawaited(_confirmKill(proc)) : null,
            icon: Icon(
              killable ? Icons.stop_circle_outlined : Icons.lock_outline_rounded,
              size: 20,
              color: killable ? p.danger : p.muted,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.78,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.memory_rounded, size: 18, color: p.accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '宿主机进程',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: p.text,
                      ),
                    ),
                  ),
                  _sortChip('cpu', 'CPU'),
                  const SizedBox(width: 6),
                  _sortChip('mem', '内存'),
                  IconButton(
                    tooltip: '刷新',
                    onPressed: _loading ? null : () => unawaited(_load()),
                    icon: _loading
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(Icons.refresh_rounded, size: 19, color: p.accent),
                  ),
                ],
              ),
              if (_notice != null)
                Container(
                  margin: const EdgeInsets.only(bottom: 6, top: 2),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: (_noticeIsError ? p.danger : p.accent)
                        .withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _notice!,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: _noticeIsError ? p.danger : p.accent,
                          ),
                        ),
                      ),
                      InkWell(
                        onTap: () => setState(() => _notice = null),
                        child: Icon(Icons.close_rounded, size: 15, color: p.muted),
                      ),
                    ],
                  ),
                ),
              Expanded(
                child: RefreshIndicator(
                  onRefresh: _load,
                  child: _error != null
                      ? ListView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 24),
                              child: Text(
                                _error!,
                                textAlign: TextAlign.center,
                                style: TextStyle(color: p.danger, fontSize: 12),
                              ),
                            ),
                          ],
                        )
                      : (_procs.isEmpty && _loading)
                          ? ListView(
                              physics: const AlwaysScrollableScrollPhysics(),
                              children: const [
                                Padding(
                                  padding: EdgeInsets.only(top: 40),
                                  child: Center(child: CircularProgressIndicator()),
                                ),
                              ],
                            )
                          : ListView.builder(
                              physics: const AlwaysScrollableScrollPhysics(),
                              itemCount: _procs.length,
                              itemBuilder: (_, i) => _procTile(_procs[i]),
                            ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  'CPU% 为单核百分比（$_cpuCores 核满载 = ${_cpuCores * 100}%）；系统 / 桌面关键进程与其他用户的进程受保护。',
                  style: TextStyle(fontSize: 10, color: p.muted),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
