import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/host_alert_notifier.dart';
import '../../core/pinned_http_client.dart';
import '../../core/theme.dart';
import 'host_process_sheet.dart';

/// Live Host CPU / RAM / Disk / GPU / network resource card with sparklines, process manager,
/// resource-alert toggle and journalctl live log viewer.
///
/// Auto-refresh only polls while [isVisible] && [connected] && auto-refresh is on && the app is resumed.
class HostMonitorCard extends StatefulWidget {
  const HostMonitorCard({
    super.key,
    required this.hostHttpBase,
    required this.hostToken,
    this.tlsCertSha256 = '',
    required this.connected,
    required this.palette,
    required this.onOpenFiles,
    this.isVisible = true,
  });

  final String? hostHttpBase;
  final String hostToken;
  final String tlsCertSha256;
  final bool connected;
  final VibePalette palette;
  final VoidCallback onOpenFiles;

  /// Whether the card is currently on screen (e.g. its tab is selected inside an IndexedStack).
  final bool isVisible;

  @override
  State<HostMonitorCard> createState() => _HostMonitorCardState();
}

/// Fixed-size ring of recent samples for sparklines.
class _SampleHistory {
  static const int capacity = 60;
  final List<double> values = <double>[];

  void add(double v) {
    values.add(v);
    if (values.length > capacity) values.removeAt(0);
  }

  void clear() => values.clear();
}

class _HostMonitorCardState extends State<HostMonitorCard>
    with WidgetsBindingObserver {
  static const String _autoRefreshPrefKey = 'vh_host_monitor_auto_refresh_v1';
  static const Duration _refreshInterval = Duration(seconds: 5);

  Map<String, dynamic>? _metrics;
  bool _loading = false;
  bool _autoRefresh = true;
  bool _alertsEnabled = true;
  bool _appResumed = true;
  Timer? _timer;
  String? _error;

  final _SampleHistory _cpuHist = _SampleHistory();
  final _SampleHistory _memHist = _SampleHistory();
  final _SampleHistory _gpuUtilHist = _SampleHistory();
  final _SampleHistory _gpuTempHist = _SampleHistory();

  bool get _shouldPoll =>
      _autoRefresh &&
      _appResumed &&
      widget.isVisible &&
      widget.connected &&
      widget.hostHttpBase != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    _appResumed = state == null || state == AppLifecycleState.resumed;
    unawaited(_loadPrefs());
    if (widget.isVisible && widget.connected && widget.hostHttpBase != null) {
      unawaited(_fetchMetrics());
    }
    _syncTimer();
  }

  Future<void> _loadPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final auto = prefs.getBool(_autoRefreshPrefKey) ?? true;
      final alerts = prefs.getBool(HostAlertNotifier.prefKey) ?? true;
      if (!mounted) return;
      setState(() {
        _autoRefresh = auto;
        _alertsEnabled = alerts;
      });
      _syncTimer();
    } catch (_) {}
  }

  @override
  void didUpdateWidget(covariant HostMonitorCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.hostHttpBase != oldWidget.hostHttpBase) {
      _clearHistory();
    }
    final becameReachable = widget.connected &&
        (!oldWidget.connected || widget.hostHttpBase != oldWidget.hostHttpBase);
    final becameVisible = widget.isVisible && !oldWidget.isVisible;
    if (widget.isVisible && (becameReachable || becameVisible)) {
      unawaited(_fetchMetrics());
    }
    _syncTimer();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (resumed == _appResumed) return;
    _appResumed = resumed;
    if (resumed && _shouldPoll) {
      unawaited(_fetchMetrics());
    }
    _syncTimer();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  /// Start or stop the periodic poll so it only runs while it is useful.
  void _syncTimer() {
    if (_shouldPoll) {
      _timer ??= Timer.periodic(_refreshInterval, (_) {
        if (!mounted || !_shouldPoll) {
          _syncTimer();
          return;
        }
        unawaited(_fetchMetrics());
      });
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  void _clearHistory() {
    _cpuHist.clear();
    _memHist.clear();
    _gpuUtilHist.clear();
    _gpuTempHist.clear();
  }

  void _toggleAutoRefresh() {
    final next = !_autoRefresh;
    setState(() => _autoRefresh = next);
    unawaited(SharedPreferences.getInstance()
        .then((prefs) => prefs.setBool(_autoRefreshPrefKey, next))
        .catchError((_) => false));
    if (next) unawaited(_fetchMetrics());
    _syncTimer();
  }

  void _setAlertsEnabled(bool enabled) {
    setState(() => _alertsEnabled = enabled);
    unawaited(HostAlertNotifier.setEnabled(enabled));
  }

  void _recordSample(Map<String, dynamic> data) {
    _cpuHist.add((data['cpu_percent'] as num?)?.toDouble() ?? 0.0);
    _memHist.add((data['mem_percent'] as num?)?.toDouble() ?? 0.0);
    final gpus = ((data['gpus'] as List?) ?? const []).whereType<Map>().toList();
    if (gpus.isNotEmpty) {
      var util = 0.0;
      var temp = 0.0;
      for (final g in gpus) {
        final u = (g['util_percent'] as num?)?.toDouble() ?? 0.0;
        final t = (g['temp_c'] as num?)?.toDouble() ?? 0.0;
        if (u > util) util = u;
        if (t > temp) temp = t;
      }
      _gpuUtilHist.add(util);
      _gpuTempHist.add(temp);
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
        final data = decoded['data'] as Map<String, dynamic>?;
        setState(() {
          _metrics = data;
          if (data != null) _recordSample(data);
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

  Future<void> _openProcessSheet() async {
    final base = widget.hostHttpBase;
    if (base == null) return;
    await showHostProcessSheet(
      context: context,
      hostHttpBase: base,
      hostToken: widget.hostToken,
      tlsCertSha256: widget.tlsCertSha256,
      palette: widget.palette,
    );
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

  Color _levelColor(VibePalette p, double pct) =>
      pct >= 85 ? p.danger : (pct >= 65 ? p.warning : p.accent);

  Widget _metricBar(VibePalette p, String label, double pct, String tail) {
    final ratio = (pct / 100.0).clamp(0.0, 1.0);
    final barColor = _levelColor(p, pct);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 11.5, fontWeight: FontWeight.w600, color: p.text),
              ),
            ),
            const SizedBox(width: 8),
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

  Widget _sparkTile(
    VibePalette p, {
    required String label,
    required _SampleHistory hist,
    required String valueText,
    required Color color,
    double maxValue = 100,
  }) {
    return Container(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
      decoration: BoxDecoration(
        color: p.bg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: p.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                label,
                style: TextStyle(
                    fontSize: 10.5, fontWeight: FontWeight.w600, color: p.muted),
              ),
              const Spacer(),
              Text(
                valueText,
                style: TextStyle(
                  fontSize: 11,
                  fontFamily: 'monospace',
                  fontWeight: FontWeight.w700,
                  color: color,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          SizedBox(
            height: 26,
            child: CustomPaint(
              painter: SparklinePainter(
                values: List<double>.of(hist.values),
                color: color,
                gridColor: p.border,
                maxValue: maxValue,
                capacity: _SampleHistory.capacity,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _sparkGrid(VibePalette p, bool hasGpu) {
    final cpu = _cpuHist.values.isEmpty ? 0.0 : _cpuHist.values.last;
    final mem = _memHist.values.isEmpty ? 0.0 : _memHist.values.last;
    final tiles = <Widget>[
      _sparkTile(p,
          label: 'CPU',
          hist: _cpuHist,
          valueText: '${cpu.toStringAsFixed(0)}%',
          color: _levelColor(p, cpu)),
      _sparkTile(p,
          label: '内存',
          hist: _memHist,
          valueText: '${mem.toStringAsFixed(0)}%',
          color: _levelColor(p, mem)),
    ];
    if (hasGpu && _gpuUtilHist.values.isNotEmpty) {
      final util = _gpuUtilHist.values.last;
      final temp = _gpuTempHist.values.isEmpty ? 0.0 : _gpuTempHist.values.last;
      final tempColor =
          temp >= 85 ? p.danger : (temp >= 75 ? p.warning : p.accent);
      tiles.addAll([
        _sparkTile(p,
            label: 'GPU',
            hist: _gpuUtilHist,
            valueText: '${util.toStringAsFixed(0)}%',
            color: _levelColor(p, util)),
        _sparkTile(p,
            label: 'GPU 温度',
            hist: _gpuTempHist,
            valueText: '${temp.toStringAsFixed(0)}°C',
            color: tempColor,
            maxValue: 100),
      ]);
    }
    final rows = <Widget>[];
    for (var i = 0; i < tiles.length; i += 2) {
      if (rows.isNotEmpty) rows.add(const SizedBox(height: 6));
      rows.add(Row(
        children: [
          Expanded(child: tiles[i]),
          const SizedBox(width: 6),
          Expanded(
              child: i + 1 < tiles.length ? tiles[i + 1] : const SizedBox()),
        ],
      ));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: rows,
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
    final netRx = (m?['net_rx_bps'] as num?)?.toDouble();
    final netTx = (m?['net_tx_bps'] as num?)?.toDouble();
    final gpus = ((m?['gpus'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
    final polling = _shouldPoll;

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
                    !_autoRefresh
                        ? '自动刷新'
                        : (polling || !widget.connected ? '实时 5s' : '已暂停'),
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
                '连接宿主机后查看 CPU / 内存 / 磁盘 / 显卡 / 网络、进程与运行日志',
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
            ),
          if (widget.connected && m != null) ...[
            const SizedBox(height: 8),
            if (_cpuHist.values.length >= 2) ...[
              _sparkGrid(p, gpus.isNotEmpty),
              const SizedBox(height: 8),
            ],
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
            if (netRx != null || netTx != null) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Icon(Icons.swap_vert_rounded, size: 15, color: p.muted),
                  const SizedBox(width: 4),
                  Text(
                    '网络',
                    style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: p.text),
                  ),
                  const Spacer(),
                  Text(
                    '↓ ${formatHostRate(netRx ?? 0)}   ↑ ${formatHostRate(netTx ?? 0)}',
                    style: TextStyle(
                        fontSize: 11, fontFamily: 'monospace', color: p.muted),
                  ),
                ],
              ),
            ],
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: widget.connected ? _openProcessSheet : null,
                  icon: const Icon(Icons.memory_rounded, size: 15),
                  label: const Text('进程', style: TextStyle(fontSize: 12)),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: () => _setAlertsEnabled(!_alertsEnabled),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      Icon(
                        _alertsEnabled
                            ? Icons.notifications_active_outlined
                            : Icons.notifications_off_outlined,
                        size: 15,
                        color: _alertsEnabled ? p.accent : p.muted,
                      ),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          '资源告警通知',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: p.text),
                        ),
                      ),
                      Transform.scale(
                        scale: 0.78,
                        child: Switch(
                          value: _alertsEnabled,
                          onChanged: _setAlertsEnabled,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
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

/// Minimal sparkline (line + soft fill) for the last N samples; no external chart packages.
class SparklinePainter extends CustomPainter {
  SparklinePainter({
    required this.values,
    required this.color,
    required this.gridColor,
    this.maxValue = 100,
    this.capacity = 60,
  });

  final List<double> values;
  final Color color;
  final Color gridColor;
  final double maxValue;
  final int capacity;

  @override
  void paint(Canvas canvas, Size size) {
    final grid = Paint()
      ..color = gridColor.withValues(alpha: 0.5)
      ..strokeWidth = 0.6;
    canvas.drawLine(
        Offset(0, size.height / 2), Offset(size.width, size.height / 2), grid);
    if (values.length < 2 || size.width <= 0 || size.height <= 0) return;

    final peak = values.fold<double>(maxValue, (a, b) => b > a ? b : a);
    final top = peak <= 0 ? 1.0 : peak;
    final slots = (capacity < values.length ? values.length : capacity) - 1;
    final dx = size.width / (slots <= 0 ? 1 : slots);
    final startX = size.width - dx * (values.length - 1);

    final line = Path();
    final fill = Path();
    for (var i = 0; i < values.length; i++) {
      final x = startX + dx * i;
      final y = size.height - (values[i].clamp(0, top) / top) * size.height;
      if (i == 0) {
        line.moveTo(x, y);
        fill.moveTo(x, size.height);
        fill.lineTo(x, y);
      } else {
        line.lineTo(x, y);
        fill.lineTo(x, y);
      }
    }
    fill
      ..lineTo(size.width, size.height)
      ..close();

    canvas.drawPath(
      fill,
      Paint()
        ..style = PaintingStyle.fill
        ..color = color.withValues(alpha: 0.16),
    );
    canvas.drawPath(
      line,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..strokeJoin = StrokeJoin.round
        ..color = color,
    );
  }

  @override
  bool shouldRepaint(covariant SparklinePainter old) =>
      old.color != color ||
      old.gridColor != gridColor ||
      old.maxValue != maxValue ||
      !_sameList(old.values, values);

  static bool _sameList(List<double> a, List<double> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
