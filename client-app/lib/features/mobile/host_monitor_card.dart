import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/pinned_http_client.dart';
import '../../core/theme.dart';

/// Live Host CPU / RAM / Disk / GPU resource card + journalctl live log viewer.
class HostMonitorCard extends StatefulWidget {
  const HostMonitorCard({
    super.key,
    required this.hostHttpBase,
    required this.hostToken,
    this.tlsCertSha256 = '',
    required this.connected,
    required this.palette,
    required this.onOpenFiles,
  });

  final String? hostHttpBase;
  final String hostToken;
  final String tlsCertSha256;
  final bool connected;
  final VibePalette palette;
  final VoidCallback onOpenFiles;

  @override
  State<HostMonitorCard> createState() => _HostMonitorCardState();
}

class _HostMonitorCardState extends State<HostMonitorCard> {
  Map<String, dynamic>? _metrics;
  bool _loading = false;
  bool _autoRefresh = false;
  Timer? _timer;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (widget.connected && widget.hostHttpBase != null) {
      unawaited(_fetchMetrics());
    }
  }

  @override
  void didUpdateWidget(covariant HostMonitorCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.connected &&
        (!oldWidget.connected || widget.hostHttpBase != oldWidget.hostHttpBase)) {
      unawaited(_fetchMetrics());
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _toggleAutoRefresh() {
    _timer?.cancel();
    final next = !_autoRefresh;
    setState(() => _autoRefresh = next);
    if (next) {
      unawaited(_fetchMetrics());
      _timer = Timer.periodic(const Duration(seconds: 5), (_) {
        if (mounted && widget.connected) {
          unawaited(_fetchMetrics());
        }
      });
    }
  }

  Future<void> _fetchMetrics() async {
    final base = widget.hostHttpBase;
    if (!widget.connected || base == null || _loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    final client = createPinnedHttpClient(
      pinnedCertSha256: widget.tlsCertSha256,
      connectionTimeout: const Duration(seconds: 4),
    );
    try {
      final uri = Uri.parse('$base/api/system/metrics');
      final req = await client.getUrl(uri);
      applyAuthHeaders(req, widget.hostToken);
      final resp = await req.close().timeout(const Duration(seconds: 5));
      final body = await utf8.decoder.bind(resp).join();
      final decoded = jsonDecode(body) as Map<String, dynamic>;
      if (!mounted) return;
      if (resp.statusCode == 200 && decoded['ok'] == true) {
        setState(() {
          _metrics = decoded['data'] as Map<String, dynamic>?;
          _loading = false;
        });
      } else {
        setState(() {
          _error = (decoded['message'] as String?) ?? '获取状态失败';
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '读取宿主机资源失败: $e';
          _loading = false;
        });
      }
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _openLogsSheet() async {
    final base = widget.hostHttpBase;
    if (base == null) return;
    final p = widget.palette;
    List<String> lines = const [];
    bool loading = true;
    String? err;

    Future<void> loadLogs(StateSetter setModalState, BuildContext ctx) async {
      setModalState(() {
        loading = true;
        err = null;
      });
      final client = createPinnedHttpClient(
        pinnedCertSha256: widget.tlsCertSha256,
        connectionTimeout: const Duration(seconds: 4),
      );
      try {
        final uri = Uri.parse('$base/api/system/logs')
            .replace(queryParameters: {'lines': '100'});
        final req = await client.getUrl(uri);
        applyAuthHeaders(req, widget.hostToken);
        final resp = await req.close().timeout(const Duration(seconds: 6));
        final body = await utf8.decoder.bind(resp).join();
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        if (!ctx.mounted) return;
        if (resp.statusCode == 200 && decoded['ok'] == true) {
          lines = ((decoded['lines'] as List?) ?? const [])
              .map((e) => '$e')
              .toList();
        } else {
          err = (decoded['message'] as String?) ?? '读取日志失败';
        }
      } catch (e) {
        if (ctx.mounted) err = '读取日志失败: $e';
      } finally {
        client.close(force: true);
        if (ctx.mounted) {
          setModalState(() => loading = false);
        }
      }
    }

    var started = false;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: p.panel,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          if (!started) {
            started = true;
            unawaited(loadLogs(setModalState, ctx));
          }
          return SafeArea(
            child: SizedBox(
              height: MediaQuery.of(ctx).size.height * 0.72,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.article_outlined, size: 18, color: p.accent),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Host 实时运行日志',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: p.text,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: '复制日志',
                          icon: Icon(Icons.copy_rounded, size: 18, color: p.muted),
                          onPressed: lines.isEmpty
                              ? null
                              : () async {
                                  await Clipboard.setData(
                                      ClipboardData(text: lines.join('\n')));
                                },
                        ),
                        IconButton(
                          tooltip: '刷新',
                          icon: Icon(Icons.refresh_rounded,
                              size: 19, color: p.accent),
                          onPressed: loading
                              ? null
                              : () => unawaited(loadLogs(setModalState, ctx)),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFF0D1117),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: p.border),
                        ),
                        child: loading
                            ? const Center(child: CircularProgressIndicator())
                            : err != null
                                ? Text(err!,
                                    style: TextStyle(
                                        color: p.danger, fontSize: 12))
                                : SingleChildScrollView(
                                    reverse: true,
                                    child: SelectableText(
                                      lines.isEmpty
                                          ? '(暂无日志)'
                                          : lines.join('\n'),
                                      style: const TextStyle(
                                        color: Color(0xFFD0D7DE),
                                        fontSize: 11,
                                        height: 1.38,
                                        fontFamily: 'monospace',
                                      ),
                                    ),
                                  ),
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

  String _formatUptime(int seconds) {
    final days = seconds ~/ 86400;
    final hours = (seconds % 86400) ~/ 3600;
    final mins = (seconds % 3600) ~/ 60;
    if (days > 0) return '$days天$hours小时';
    if (hours > 0) return '$hours小时$mins分';
    return '$mins分钟';
  }

  Widget _metricBar(VibePalette p, String label, double pct, String tail) {
    final ratio = (pct / 100.0).clamp(0.0, 1.0);
    final barColor = pct >= 85
        ? p.danger
        : (pct >= 65 ? p.warning : p.accent);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              label,
              style: TextStyle(
                  fontSize: 11.5, fontWeight: FontWeight.w600, color: p.text),
            ),
            const Spacer(),
            Text(
              tail,
              style: TextStyle(
                  fontSize: 11, fontFamily: 'monospace', color: p.muted),
            ),
          ],
        ),
        const SizedBox(height: 3),
        ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: LinearProgressIndicator(
            value: ratio,
            minHeight: 5,
            backgroundColor: p.bg,
            valueColor: AlwaysStoppedAnimation<Color>(barColor),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final m = _metrics;
    final cpuPct = (m?['cpu_percent'] as num?)?.toDouble() ?? 0.0;
    final cpuCores = (m?['cpu_cores'] as num?)?.toInt() ?? 0;
    final memPct = (m?['mem_percent'] as num?)?.toDouble() ?? 0.0;
    final memUsedGb =
        ((m?['mem_used_bytes'] as num?)?.toDouble() ?? 0.0) / (1024 * 1024 * 1024);
    final memTotGb =
        ((m?['mem_total_bytes'] as num?)?.toDouble() ?? 0.0) / (1024 * 1024 * 1024);
    final diskPct = (m?['disk_percent'] as num?)?.toDouble() ?? 0.0;
    final diskUsedGb =
        ((m?['disk_used_bytes'] as num?)?.toDouble() ?? 0.0) / (1024 * 1024 * 1024);
    final diskTotGb =
        ((m?['disk_total_bytes'] as num?)?.toDouble() ?? 0.0) / (1024 * 1024 * 1024);
    final uptimeSec = (m?['uptime_sec'] as num?)?.toInt() ?? 0;
    final gpus = ((m?['gpus'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();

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
              Icon(Icons.monitor_heart_rounded, size: 18, color: p.accent),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  m == null
                      ? '宿主机资源监控'
                      : '宿主机资源 · 运行 ${_formatUptime(uptimeSec)}',
                  style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: p.text),
                ),
              ),
              InkWell(
                borderRadius: BorderRadius.circular(999),
                onTap: widget.connected ? _toggleAutoRefresh : null,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: _autoRefresh
                        ? p.accent.withValues(alpha: 0.16)
                        : p.bg,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                        color: _autoRefresh ? p.accent : p.border),
                  ),
                  child: Text(
                    _autoRefresh ? '实时 5s' : '自动刷新',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: _autoRefresh ? p.accent : p.muted,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: '刷新状态',
                onPressed: widget.connected && !_loading ? _fetchMetrics : null,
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
                '连接宿主机后查看 CPU / 内存 / 磁盘 / 显卡与运行日志',
                style: TextStyle(fontSize: 11.5, color: p.muted),
              ),
            )
          else if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                _error!,
                style: TextStyle(fontSize: 11.5, color: p.danger),
              ),
            )
          else if (m != null) ...[
            const SizedBox(height: 8),
            _metricBar(
              p,
              'CPU ($cpuCores核)',
              cpuPct,
              '${cpuPct.toStringAsFixed(1)}%',
            ),
            const SizedBox(height: 7),
            _metricBar(
              p,
              '内存',
              memPct,
              '${memUsedGb.toStringAsFixed(1)} / ${memTotGb.toStringAsFixed(1)} GB (${memPct.toStringAsFixed(0)}%)',
            ),
            const SizedBox(height: 7),
            _metricBar(
              p,
              '磁盘',
              diskPct,
              '${diskUsedGb.toStringAsFixed(0)} / ${diskTotGb.toStringAsFixed(0)} GB (${diskPct.toStringAsFixed(0)}%)',
            ),
            for (final gpu in gpus) ...[
              const SizedBox(height: 7),
              _metricBar(
                p,
                'GPU · ${gpu['name'] ?? ''}',
                (gpu['util_percent'] as num?)?.toDouble() ?? 0.0,
                '${((gpu['mem_used_mb'] as num?)?.toDouble() ?? 0) ~/ 1024}G/${((gpu['mem_total_mb'] as num?)?.toDouble() ?? 0) ~/ 1024}G · ${((gpu['temp_c'] as num?)?.toInt() ?? 0)}°C',
              ),
            ],
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: widget.connected ? _openLogsSheet : null,
                  icon: const Icon(Icons.article_outlined, size: 15),
                  label: const Text('实时日志', style: TextStyle(fontSize: 12)),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: FilledButton.tonalIcon(
                  onPressed: widget.connected ? widget.onOpenFiles : null,
                  icon: const Icon(Icons.folder_open_rounded, size: 15),
                  label: const Text('远程文件管理', style: TextStyle(fontSize: 12)),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
