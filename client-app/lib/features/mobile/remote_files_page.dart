import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/pinned_http_client.dart';
import '../../core/platform_file_picker.dart';
import '../../core/theme.dart';
import '../miniapps/miniapp_runtime_controller.dart';
import '../reader/code_file_preview_sheet.dart';
import '../reader/code_highlighter.dart';
import '../reader/vibe_markdown_view.dart';
import 'git_changes_sheet.dart';

const String _kSortPrefsKey = 'vh_files_sort_v1';
const int _kMaxUploadBytes = 100 * 1024 * 1024;
const int _kMaxEditBytes = 1024 * 1024;

String _formatBytes(int bytes) {
  if (bytes < 1024) return '${bytes}B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)}KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)}MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)}GB';
}

String _formatMtime(double mtime) {
  if (mtime <= 0) return '';
  final dt = DateTime.fromMillisecondsSinceEpoch((mtime * 1000).round());
  String two(int v) => v.toString().padLeft(2, '0');
  final now = DateTime.now();
  final time = '${two(dt.hour)}:${two(dt.minute)}';
  if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
    return '今天 $time';
  }
  if (dt.year == now.year) return '${two(dt.month)}-${two(dt.day)} $time';
  return '${dt.year}-${two(dt.month)}-${two(dt.day)}';
}

Map<String, dynamic> _decodeJsonMap(String body) {
  try {
    final decoded = jsonDecode(body);
    if (decoded is Map<String, dynamic>) return decoded;
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
  } catch (_) {}
  return <String, dynamic>{};
}

String _httpErrorMessage(int status, Map<String, dynamic> decoded, String fallback) {
  final msg = (decoded['message'] as String?)?.trim() ?? '';
  if (msg.isNotEmpty) return msg;
  return switch (status) {
    401 => '未授权：主机令牌无效 (HTTP 401)',
    403 => '主机拒绝操作：目标受保护 (HTTP 403)',
    404 => '目标不存在 (HTTP 404)',
    409 => '目标已存在或已被修改 (HTTP 409)',
    413 => '文件超过主机允许的大小上限 (HTTP 413)',
    _ => '$fallback (HTTP $status)',
  };
}

/// Small JSON/HTTP helper shared by the browser page and the text editor page.
class _FilesApi {
  _FilesApi({
    required this.hostHttpBase,
    required this.hostToken,
    required this.tlsCertSha256,
  });

  final String hostHttpBase;
  final String hostToken;
  final String tlsCertSha256;

  HttpClient newClient({int connectSec = 6}) => createPinnedHttpClient(
        pinnedCertSha256: tlsCertSha256,
        connectionTimeout: Duration(seconds: connectSec),
      );

  Uri uri(String path, [Map<String, String>? query]) {
    final base = Uri.parse('$hostHttpBase$path');
    return (query == null || query.isEmpty) ? base : base.replace(queryParameters: query);
  }

  Future<(int, Map<String, dynamic>)> getJson(
    String path,
    Map<String, String> query, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final client = newClient();
    try {
      final req = await client.getUrl(uri(path, query));
      applyAuthHeaders(req, hostToken);
      final resp = await req.close().timeout(timeout);
      final body = await utf8.decoder.bind(resp).join().timeout(timeout);
      return (resp.statusCode, _decodeJsonMap(body));
    } finally {
      client.close(force: true);
    }
  }

  Future<(int, Map<String, dynamic>)> postJson(
    String path,
    Map<String, dynamic> payload, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final client = newClient();
    try {
      final req = await client.postUrl(uri(path));
      applyAuthHeaders(req, hostToken);
      req.headers.contentType = ContentType.json;
      final bytes = utf8.encode(jsonEncode(payload));
      req.contentLength = bytes.length;
      req.add(bytes);
      final resp = await req.close().timeout(timeout);
      final body = await utf8.decoder.bind(resp).join().timeout(timeout);
      return (resp.statusCode, _decodeJsonMap(body));
    } finally {
      client.close(force: true);
    }
  }
}

class _TransferState {
  _TransferState({
    required this.title,
    required this.name,
    required this.index,
    required this.count,
    required this.totalBytes,
  });

  final String title;
  final String name;
  final int index;
  final int count;
  final int totalBytes;
  int doneBytes = 0;

  double? get fraction =>
      totalBytes > 0 ? (doneBytes / totalBytes).clamp(0.0, 1.0) : null;
}

class _UploadPlanItem {
  _UploadPlanItem(this.file, this.conflict);
  final PlatformFile file;
  final String conflict; // rename | overwrite
}

enum _ConflictChoice { overwrite, keepBoth, skip }

/// Remote filesystem browser backed by `/api/files/*` and `/api/media`.
class RemoteFilesPage extends StatefulWidget {
  const RemoteFilesPage({
    super.key,
    required this.hostHttpBase,
    required this.hostToken,
    this.tlsCertSha256 = '',
    required this.palette,
    this.initialPath,
    this.onInsertPath,
    this.onOpenTerminalHere,
  });

  final String hostHttpBase;
  final String hostToken;
  final String tlsCertSha256;
  final VibePalette palette;
  final String? initialPath;

  /// When non-null, entries offer "引用到当前会话" which calls this then pops back.
  final void Function(String path)? onInsertPath;

  /// When non-null, directories offer "在终端打开此目录" which calls this then pops back.
  final void Function(String dirPath)? onOpenTerminalHere;

  @override
  State<RemoteFilesPage> createState() => _RemoteFilesPageState();
}

class _RemoteFilesPageState extends State<RemoteFilesPage> {
  final TextEditingController _filterCtrl = TextEditingController();
  late final _FilesApi _api = _FilesApi(
    hostHttpBase: widget.hostHttpBase,
    hostToken: widget.hostToken,
    tlsCertSha256: widget.tlsCertSha256,
  );
  String _cwd = '';
  String _parent = '';
  List<Map<String, String>> _roots = const [];
  List<Map<String, dynamic>> _entries = const [];
  bool _loading = true;
  bool _busyAction = false;
  bool _truncatedListing = false;
  String? _error;

  String _sortKey = 'name'; // name | mtime | size
  bool _sortAsc = true;

  _TransferState? _transfer;
  HttpClient? _transferClient;
  bool _transferCancelled = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadSortPrefs());
    unawaited(_loadDir(widget.initialPath));
  }

  @override
  void dispose() {
    _filterCtrl.dispose();
    _transferClient?.close(force: true);
    super.dispose();
  }

  // ------------------------------------------------------------------ helpers

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  String _entryName(Map<String, dynamic> e) => (e['name'] as String?) ?? '';
  String _entryPath(Map<String, dynamic> e) => (e['path'] as String?) ?? '';
  bool _entryIsDir(Map<String, dynamic> e) => e['is_dir'] == true;

  Future<void> _loadSortPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_kSortPrefsKey);
      if (raw == null || raw.isEmpty) return;
      final m = _decodeJsonMap(raw);
      final key = m['key'] as String?;
      if (!mounted) return;
      setState(() {
        if (key == 'name' || key == 'mtime' || key == 'size') _sortKey = key!;
        _sortAsc = m['asc'] != false;
      });
    } catch (_) {}
  }

  Future<void> _setSort(String key) async {
    setState(() {
      if (_sortKey == key) {
        _sortAsc = !_sortAsc;
      } else {
        _sortKey = key;
        // Newest / largest first is the more useful default for these keys.
        _sortAsc = key == 'name';
      }
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _kSortPrefsKey,
        jsonEncode({'key': _sortKey, 'asc': _sortAsc}),
      );
    } catch (_) {}
  }

  List<Map<String, dynamic>> _sortedVisible() {
    final query = _filterCtrl.text.trim().toLowerCase();
    final list = query.isEmpty
        ? List<Map<String, dynamic>>.of(_entries)
        : _entries
            .where((e) => _entryName(e).toLowerCase().contains(query))
            .toList();
    int byName(Map<String, dynamic> a, Map<String, dynamic> b) =>
        compareNaturalNames(_entryName(a), _entryName(b));
    list.sort((a, b) {
      final da = _entryIsDir(a), db = _entryIsDir(b);
      if (da != db) return da ? -1 : 1; // dirs always first
      int cmp;
      switch (_sortKey) {
        case 'mtime':
          cmp = ((a['mtime'] as num?) ?? 0).compareTo((b['mtime'] as num?) ?? 0);
          break;
        case 'size':
          cmp = ((a['size_bytes'] as num?) ?? 0)
              .compareTo((b['size_bytes'] as num?) ?? 0);
          break;
        default:
          cmp = byName(a, b);
      }
      if (cmp == 0) cmp = byName(a, b);
      return _sortAsc ? cmp : -cmp;
    });
    return list;
  }

  // ------------------------------------------------------------------ listing

  Future<void> _loadDir(String? targetPath) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final query = <String, String>{
        if (targetPath != null && targetPath.trim().isNotEmpty)
          'path': targetPath.trim(),
      };
      final (status, decoded) = await _api.getJson('/api/files/list', query);
      if (!mounted) return;
      if (status == 200 && decoded['ok'] == true) {
        final data = (decoded['data'] as Map?) ?? const {};
        final rawRoots = (data['roots'] as List?) ?? const [];
        final rawEntries = (data['entries'] as List?) ?? const [];
        setState(() {
          _cwd = (data['cwd'] as String?) ?? '';
          _parent = (data['parent'] as String?) ?? '';
          _truncatedListing = data['truncated'] == true;
          _roots = rawRoots
              .whereType<Map>()
              .map((r) => <String, String>{
                    'name': (r['name'] as String?) ?? '',
                    'path': (r['path'] as String?) ?? '',
                  })
              .toList();
          _entries = rawEntries
              .whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList();
          _loading = false;
        });
      } else {
        setState(() {
          _error = _httpErrorMessage(status, decoded, '加载失败');
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '加载失败: $e';
          _loading = false;
        });
      }
    }
  }

  Future<void> _openEntry(Map<String, dynamic> entry) async {
    final path = _entryPath(entry);
    final name = _entryName(entry);
    if (_entryIsDir(entry)) {
      await _loadDir(path);
      return;
    }
    if ((entry['kind'] as String?) == 'image') {
      await _showImagePreview(path: path, name: name);
      return;
    }
    await _showTextPreview(path: path, name: name);
  }

  // ------------------------------------------------------------------ preview

  Future<void> _showImagePreview({
    required String path,
    required String name,
  }) async {
    final p = widget.palette;
    final mediaUri = _api.uri('/api/media', {
      'path': path,
      if (widget.hostToken.isNotEmpty) 'token': widget.hostToken,
    });
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: p.panel,
        title: Text(name, style: TextStyle(fontSize: 14, color: p.text)),
        content: SizedBox(
          width: 340,
          height: 360,
          child: InteractiveViewer(
            child: Image.network(mediaUri.toString(), fit: BoxFit.contain),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              unawaited(_downloadAndOpen(path: path, name: name));
            },
            child: const Text('下载并打开'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _showTextPreview({
    required String path,
    required String name,
  }) async {
    final p = widget.palette;
    setState(() => _busyAction = true);
    Map<String, dynamic> data;
    try {
      final (status, decoded) =
          await _api.getJson('/api/files/preview', {'path': path});
      if (!mounted) return;
      setState(() => _busyAction = false);
      if (status != 200 || decoded['ok'] != true) {
        final msg = _httpErrorMessage(status, decoded, '无法预览该文件');
        if (status == 400 && msg.contains('二进制文件')) {
          final shouldDownload = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              backgroundColor: p.panel,
              title: Text(name, style: TextStyle(fontSize: 15, color: p.text)),
              content: Text(
                '该文件为二进制/媒体文件，不支持文本预览。是否下载并用系统应用打开？',
                style: TextStyle(fontSize: 13, color: p.text, height: 1.4),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: const Text('取消'),
                ),
                FilledButton.icon(
                  onPressed: () => Navigator.of(ctx).pop(true),
                  icon: const Icon(Icons.download_rounded, size: 16),
                  label: const Text('下载并打开'),
                ),
              ],
            ),
          );
          if (shouldDownload == true && mounted) {
            await _downloadAndOpen(path: path, name: name);
          }
          return;
        }
        _snack(msg);
        return;
      }
      data = Map<String, dynamic>.from((decoded['data'] as Map?) ?? const {});
    } catch (e) {
      if (mounted) {
        setState(() => _busyAction = false);
        _snack('预览失败: $e');
      }
      return;
    }
    final text = (data['text'] as String?) ?? '';
    final truncated = data['truncated'] == true;
    final editable = data['editable'] == true;
    final canEdit = editable || data['can_edit_full'] == true;
    final realPath = (data['path'] as String?) ?? path;
    final mtime = (data['mtime'] as num?)?.toDouble();
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    final isMd = isMarkdownExt(ext);
    var renderMd = isMd;

    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => Dialog(
          backgroundColor: p.panel,
          insetPadding: const EdgeInsets.all(14),
          child: SizedBox(
            width: double.maxFinite,
            height: MediaQuery.of(ctx).size.height * 0.72,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 10, 8, 6),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          truncated ? '$name (仅显示前128KB)' : name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color: p.text,
                          ),
                        ),
                      ),
                      if (isMd)
                        IconButton(
                          tooltip: renderMd ? '查看源码' : '渲染预览',
                          icon: Icon(
                            renderMd ? Icons.code_rounded : Icons.article_rounded,
                            size: 19,
                            color: p.accent,
                          ),
                          onPressed: () =>
                              setDialogState(() => renderMd = !renderMd),
                        ),
                      if ((ext == 'html' || ext == 'htm') &&
                          globalOpenStaticMiniAppHandler != null)
                        IconButton(
                          tooltip: '作为小程序运行',
                          icon: Icon(Icons.apps_rounded, size: 19, color: p.accent),
                          onPressed: () {
                            final handler = globalOpenStaticMiniAppHandler;
                            if (handler == null) return;
                            Navigator.of(ctx).pop();
                            unawaited(handler(realPath, name: name, pin: false));
                          },
                        ),
                      if (canEdit)
                        IconButton(
                          tooltip: '编辑',
                          icon: Icon(Icons.edit_note_rounded,
                              size: 21, color: p.accent),
                          onPressed: () => Navigator.of(ctx).pop('edit'),
                        ),
                      IconButton(
                        tooltip: '复制全文',
                        icon: Icon(Icons.copy_rounded, size: 18, color: p.accent),
                        onPressed: () async {
                          await Clipboard.setData(ClipboardData(text: text));
                          if (ctx.mounted) _snack('已复制文件内容');
                        },
                      ),
                      IconButton(
                        tooltip: '下载并用系统打开',
                        icon: Icon(Icons.download_rounded,
                            size: 19, color: p.accent),
                        onPressed: () => Navigator.of(ctx).pop('download'),
                      ),
                      IconButton(
                        icon: Icon(Icons.close_rounded, size: 19, color: p.muted),
                        onPressed: () => Navigator.of(ctx).pop(),
                      ),
                    ],
                  ),
                ),
                Divider(height: 1, color: p.border),
                Expanded(
                  child: SingleChildScrollView(
                    padding: EdgeInsets.all(renderMd ? 14 : 12),
                    child: renderMd
                        ? VibeMarkdownView(
                            data: text,
                            baseColor: p.text,
                            baseFontSize: 14.0,
                          )
                        : SelectableText(
                            text,
                            style: TextStyle(
                              fontSize: 12,
                              height: 1.4,
                              fontFamily: 'monospace',
                              color: p.text,
                            ),
                          ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (!mounted) return;
    if (action == 'download') {
      await _downloadAndOpen(path: path, name: name);
    } else if (action == 'edit') {
      await _openEditor(
        path: realPath,
        name: name,
        initialText: editable ? text : null,
        initialMtime: editable ? mtime : null,
      );
    }
  }

  Future<void> _openEditor({
    required String path,
    required String name,
    String? initialText,
    double? initialMtime,
  }) async {
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => _RemoteTextEditorPage(
          api: _api,
          palette: widget.palette,
          path: path,
          name: name,
          initialText: initialText,
          initialMtime: initialMtime,
        ),
      ),
    );
    if (saved == true && mounted) await _loadDir(_cwd);
  }

  // ------------------------------------------------------------------ download

  String _safeLocalName(String name) {
    final cleaned = name.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_').trim();
    return cleaned.isEmpty ? 'download.bin' : cleaned;
  }

  Future<void> _downloadAndOpen({
    required String path,
    required String name,
  }) async {
    if (_transfer != null) {
      _snack('已有传输任务进行中');
      return;
    }
    final client = _api.newClient();
    _transferClient = client;
    _transferCancelled = false;
    IOSink? sink;
    String? outPath;
    var completed = false;
    try {
      final req = await client.getUrl(
        _api.uri('/api/media', {'path': path, 'download': 'true'}),
      );
      applyAuthHeaders(req, widget.hostToken);
      final resp = await req.close().timeout(const Duration(seconds: 30));
      if (resp.statusCode != 200) {
        final body = await utf8.decoder.bind(resp).join().catchError((_) => '');
        _snack(_httpErrorMessage(resp.statusCode, _decodeJsonMap(body), '下载失败'));
        return;
      }
      final baseDir = await getTemporaryDirectory();
      final dlDir = Directory('${baseDir.path}${Platform.pathSeparator}vh_downloads');
      await dlDir.create(recursive: true);
      outPath = '${dlDir.path}${Platform.pathSeparator}${_safeLocalName(name)}';
      final state = _TransferState(
        title: '下载',
        name: name,
        index: 1,
        count: 1,
        totalBytes: resp.contentLength,
      );
      if (mounted) setState(() => _transfer = state);
      sink = File(outPath).openWrite();
      final sw = Stopwatch()..start();
      await for (final chunk in resp.timeout(const Duration(seconds: 60))) {
        if (_transferCancelled) throw const _TransferCancelled();
        sink.add(chunk);
        state.doneBytes += chunk.length;
        if (sw.elapsedMilliseconds > 120 && mounted) {
          sw.reset();
          setState(() {});
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;
      completed = true;
      if (mounted) setState(() => _transfer = null);
      final result = await OpenFilex.open(outPath);
      if (result.type != ResultType.done) {
        _snack('已下载到 $outPath（${result.message}）');
      }
    } on _TransferCancelled {
      _snack('已取消下载');
    } catch (e) {
      _snack(_transferCancelled ? '已取消下载' : '下载异常: $e');
    } finally {
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      if (!completed && outPath != null) {
        try {
          await File(outPath).delete();
        } catch (_) {}
      }
      client.close(force: true);
      _transferClient = null;
      if (mounted) setState(() => _transfer = null);
    }
  }

  void _cancelTransfer() {
    _transferCancelled = true;
    _transferClient?.close(force: true);
  }

  // ------------------------------------------------------------------ upload

  Future<(_ConflictChoice, bool)?> _askConflict(String name, {required bool showApplyAll}) {
    final p = widget.palette;
    var applyAll = false;
    return showDialog<(_ConflictChoice, bool)>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          backgroundColor: p.panel,
          title: Text('文件已存在', style: TextStyle(fontSize: 15, color: p.text)),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '当前目录已存在「$name」，要如何处理？',
                style: TextStyle(fontSize: 13, color: p.text),
              ),
              if (showApplyAll)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: applyAll,
                  onChanged: (v) => setLocal(() => applyAll = v ?? false),
                  title: Text(
                    '对其余同名文件执行相同操作',
                    style: TextStyle(fontSize: 12.5, color: p.muted),
                  ),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop((_ConflictChoice.skip, applyAll)),
              child: const Text('跳过'),
            ),
            TextButton(
              onPressed: () =>
                  Navigator.of(ctx).pop((_ConflictChoice.keepBoth, applyAll)),
              child: const Text('保留两者'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: p.danger),
              onPressed: () =>
                  Navigator.of(ctx).pop((_ConflictChoice.overwrite, applyAll)),
              child: const Text('覆盖'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _uploadFilesHere() async {
    if (_cwd.isEmpty || _transfer != null) return;
    final targetDir = _cwd;
    FilePickerResult? picked;
    try {
      picked = await pickUploadFiles(
        context,
        allowMultiple: true,
        withReadStream: true,
        allowMediaOption: true,
        palette: widget.palette,
      );
    } catch (e) {
      _snack('无法打开文件选择器: $e');
      return;
    }
    if (picked == null || picked.files.isEmpty || !mounted) return;

    final existing = _entries.map(_entryName).toSet();
    final conflicting = picked.files.where((f) => existing.contains(f.name)).length;
    var remainingConflicts = conflicting;
    _ConflictChoice? sticky;
    final plan = <_UploadPlanItem>[];
    final skipped = <String>[];
    for (final f in picked.files) {
      if (f.size > _kMaxUploadBytes) {
        skipped.add('${f.name}（超过 100MB 上限）');
        continue;
      }
      var conflict = 'rename';
      if (existing.contains(f.name)) {
        var choice = sticky;
        if (choice == null) {
          final res = await _askConflict(f.name, showApplyAll: remainingConflicts > 1);
          if (!mounted) return;
          choice = res?.$1 ?? _ConflictChoice.skip;
          if (res != null && res.$2) sticky = choice;
        }
        remainingConflicts--;
        if (choice == _ConflictChoice.skip) {
          skipped.add(f.name);
          continue;
        }
        conflict = choice == _ConflictChoice.overwrite ? 'overwrite' : 'rename';
      }
      plan.add(_UploadPlanItem(f, conflict));
    }
    if (plan.isEmpty) {
      if (skipped.isNotEmpty) _snack('已跳过: ${skipped.join('、')}');
      return;
    }

    var okCount = 0;
    final failures = <String>[];
    final renamedNotes = <String>[];
    _transferCancelled = false;
    for (var i = 0; i < plan.length; i++) {
      if (_transferCancelled || !mounted) break;
      final item = plan[i];
      final res = await _uploadOne(item, targetDir, i + 1, plan.length);
      if (res.$1) {
        okCount++;
        if (res.$2 != null) renamedNotes.add(res.$2!);
      } else if (res.$2 != null) {
        failures.add('${item.file.name}: ${res.$2}');
      }
    }
    if (!mounted) return;
    setState(() => _transfer = null);
    final parts = <String>[
      if (okCount > 0) '已上传 $okCount 个文件',
      if (renamedNotes.isNotEmpty) '重命名为 ${renamedNotes.join('、')}',
      if (skipped.isNotEmpty) '跳过 ${skipped.length} 个',
      if (_transferCancelled) '已取消剩余上传',
      if (failures.isNotEmpty) '失败 ${failures.length} 个：${failures.first}',
    ];
    _snack(parts.isEmpty ? '没有文件被上传' : parts.join('；'));
    if (okCount > 0 && _cwd == targetDir) await _loadDir(_cwd);
  }

  /// Returns (ok, note): note is the renamed final name on success or an error message on failure.
  Future<(bool, String?)> _uploadOne(
    _UploadPlanItem item,
    String targetDir,
    int index,
    int count,
  ) async {
    final f = item.file;
    Stream<List<int>>? source = f.readStream;
    if (source == null && f.path != null && f.path!.isNotEmpty) {
      source = File(f.path!).openRead();
    }
    if (source == null && f.bytes != null) {
      source = Stream<List<int>>.value(f.bytes!);
    }
    if (source == null) return (false, '无法读取文件内容');

    final state = _TransferState(
      title: '上传',
      name: f.name,
      index: index,
      count: count,
      totalBytes: f.size,
    );
    if (mounted) setState(() => _transfer = state);
    final client = _api.newClient();
    _transferClient = client;
    try {
      final req = await client.postUrl(_api.uri('/api/files/upload', {
        'dir': targetDir,
        'filename': f.name,
        'conflict': item.conflict,
      }));
      applyAuthHeaders(req, widget.hostToken);
      req.headers.contentType = ContentType.binary;
      if (f.size > 0) {
        req.contentLength = f.size;
      } else {
        req.bufferOutput = false;
      }
      final sw = Stopwatch()..start();
      final counted = source.transform(
        StreamTransformer<List<int>, List<int>>.fromHandlers(
          handleData: (data, sink) {
            if (_transferCancelled) {
              sink.addError(const _TransferCancelled());
              return;
            }
            state.doneBytes += data.length;
            if (sw.elapsedMilliseconds > 120 && mounted) {
              sw.reset();
              setState(() {});
            }
            sink.add(data);
          },
        ),
      );
      await req.addStream(counted);
      final resp = await req.close().timeout(const Duration(minutes: 2));
      final body = await utf8.decoder.bind(resp).join();
      final decoded = _decodeJsonMap(body);
      if (resp.statusCode == 200 && decoded['ok'] == true) {
        final data = (decoded['data'] as Map?) ?? const {};
        final renamed = data['renamed'] == true;
        return (true, renamed ? (data['name'] as String?) : null);
      }
      return (false, _httpErrorMessage(resp.statusCode, decoded, '上传失败'));
    } on _TransferCancelled {
      return (false, '已取消');
    } catch (e) {
      return (false, _transferCancelled ? '已取消' : '$e');
    } finally {
      client.close(force: true);
      _transferClient = null;
    }
  }

  // ------------------------------------------------------------------ mkdir / rename / trash

  Future<void> _promptMkdir() async {
    if (_cwd.isEmpty) return;
    final name = await _promptText(title: '新建文件夹', hint: '输入文件夹名称', confirm: '创建');
    if (name == null || name.isEmpty) return;
    try {
      final (status, decoded) =
          await _api.postJson('/api/files/mkdir', {'path': _cwd, 'name': name});
      if (status == 200 && decoded['ok'] == true) {
        await _loadDir(_cwd);
      } else {
        _snack(_httpErrorMessage(status, decoded, '新建文件夹失败'));
      }
    } catch (e) {
      _snack('新建文件夹失败: $e');
    }
  }

  Future<String?> _promptText({
    required String title,
    required String hint,
    required String confirm,
    String initial = '',
    TextSelection? selection,
  }) async {
    final p = widget.palette;
    final ctrl = TextEditingController(text: initial);
    if (selection != null) ctrl.selection = selection;
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: p.panel,
        title: Text(title, style: TextStyle(fontSize: 15, color: p.text)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: TextStyle(color: p.text),
          decoration: InputDecoration(
            hintText: hint,
            hintStyle: TextStyle(color: p.muted),
          ),
          onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: Text(confirm),
          ),
        ],
      ),
    );
    ctrl.dispose();
    return result;
  }

  Future<void> _renameEntry(Map<String, dynamic> entry) async {
    final name = _entryName(entry);
    final dot = name.lastIndexOf('.');
    final stemEnd = (!_entryIsDir(entry) && dot > 0) ? dot : name.length;
    final newName = await _promptText(
      title: '重命名',
      hint: '输入新名称',
      confirm: '确定',
      initial: name,
      selection: TextSelection(baseOffset: 0, extentOffset: stemEnd),
    );
    if (newName == null || newName.isEmpty || newName == name) return;
    setState(() => _busyAction = true);
    try {
      final (status, decoded) = await _api.postJson('/api/files/rename', {
        'path': _entryPath(entry),
        'new_name': newName,
      });
      if (status == 200 && decoded['ok'] == true) {
        _snack('已重命名为 ${(decoded['data'] as Map?)?['name'] ?? newName}');
        await _loadDir(_cwd);
      } else {
        _snack(_httpErrorMessage(status, decoded, '重命名失败'));
      }
    } catch (e) {
      _snack('重命名失败: $e');
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
  }

  Future<void> _trashEntry(Map<String, dynamic> entry) async {
    final p = widget.palette;
    final name = _entryName(entry);
    final isDir = _entryIsDir(entry);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: p.panel,
        title: Text('移到回收站', style: TextStyle(fontSize: 15, color: p.text)),
        content: Text(
          isDir
              ? '确定将文件夹「$name」及其全部内容移到主机回收站吗？'
              : '确定将「$name」移到主机回收站吗？',
          style: TextStyle(fontSize: 13, color: p.text),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: p.danger),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('移到回收站'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busyAction = true);
    try {
      final (status, decoded) = await _api.postJson(
        '/api/files/trash',
        {'path': _entryPath(entry)},
        timeout: const Duration(seconds: 40),
      );
      if (status == 200 && decoded['ok'] == true) {
        _snack('已将「$name」移到回收站');
        await _loadDir(_cwd);
      } else {
        _snack(_httpErrorMessage(status, decoded, '移到回收站失败'));
      }
    } catch (e) {
      _snack('移到回收站失败: $e');
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
  }

  void _insertPath(String path) {
    final cb = widget.onInsertPath;
    if (cb == null) return;
    cb(path);
    Navigator.of(context).pop();
  }

  void _openTerminalHere(String dirPath) {
    final cb = widget.onOpenTerminalHere;
    if (cb == null) return;
    cb(dirPath);
    Navigator.of(context).pop();
  }

  Future<void> _copyPath(String path) async {
    await Clipboard.setData(ClipboardData(text: path));
    _snack('已复制路径');
  }

  // ------------------------------------------------------------------ entry actions sheet

  Future<void> _showEntryActions(Map<String, dynamic> entry) async {
    final p = widget.palette;
    final isDir = _entryIsDir(entry);
    final name = _entryName(entry);
    final path = _entryPath(entry);
    final kind = (entry['kind'] as String?) ?? 'file';

    Widget tile(String value, IconData icon, String label, {Color? color}) {
      return ListTile(
        dense: true,
        leading: Icon(icon, size: 20, color: color ?? p.accent),
        title: Text(label, style: TextStyle(fontSize: 14, color: color ?? p.text)),
        onTap: () => Navigator.of(context).pop(value),
      );
    }

    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: p.panel,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text(
                  name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: p.text,
                  ),
                ),
              ),
              Divider(height: 1, color: p.border),
              if (isDir) tile('open', Icons.folder_open_rounded, '打开'),
              if (!isDir)
                tile(
                  'preview',
                  kind == 'image' ? Icons.image_rounded : Icons.edit_note_rounded,
                  kind == 'image' ? '预览' : '预览/编辑',
                ),
              if (!isDir) tile('download', Icons.download_rounded, '下载并打开'),
              if (isDir && widget.onOpenTerminalHere != null)
                tile('terminal', Icons.terminal_rounded, '在终端打开此目录'),
              if (widget.onInsertPath != null)
                tile('insert', Icons.alternate_email_rounded, '引用到当前会话'),
              tile('rename', Icons.drive_file_rename_outline_rounded, '重命名'),
              tile('copy', Icons.copy_rounded, '复制路径'),
              tile('trash', Icons.delete_outline_rounded, '移到回收站', color: p.danger),
              const SizedBox(height: 6),
            ],
          ),
        ),
      ),
    );
    if (action == null || !mounted) return;
    switch (action) {
      case 'open':
        await _loadDir(path);
      case 'preview':
        await _openEntry(entry);
      case 'download':
        await _downloadAndOpen(path: path, name: name);
      case 'terminal':
        _openTerminalHere(path);
      case 'insert':
        _insertPath(path);
      case 'rename':
        await _renameEntry(entry);
      case 'copy':
        await _copyPath(path);
      case 'trash':
        await _trashEntry(entry);
    }
  }

  // ------------------------------------------------------------------ UI

  Widget _buildTransferBar() {
    final p = widget.palette;
    final t = _transfer!;
    final sizeText = t.totalBytes > 0
        ? '${_formatBytes(t.doneBytes)} / ${_formatBytes(t.totalBytes)}'
        : _formatBytes(t.doneBytes);
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
      decoration: BoxDecoration(
        color: p.panel,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.border),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${t.title} ${t.index}/${t.count} · ${t.name}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: p.text,
                  ),
                ),
                const SizedBox(height: 6),
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: LinearProgressIndicator(
                    value: t.fraction,
                    minHeight: 5,
                    color: p.accent,
                    backgroundColor: p.border,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  t.fraction != null
                      ? '$sizeText · ${(t.fraction! * 100).toStringAsFixed(0)}%'
                      : sizeText,
                  style: TextStyle(fontSize: 11, color: p.muted),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: '取消',
            onPressed: _cancelTransfer,
            icon: Icon(Icons.close_rounded, size: 18, color: p.muted),
          ),
        ],
      ),
    );
  }

  String get _sortLabel => switch (_sortKey) {
        'mtime' => '修改时间',
        'size' => '大小',
        _ => '名称',
      };

  Widget _buildSortMenu() {
    final p = widget.palette;
    PopupMenuItem<String> item(String key, String label) {
      final active = _sortKey == key;
      return PopupMenuItem<String>(
        value: key,
        child: Row(
          children: [
            Icon(
              active
                  ? (_sortAsc ? Icons.arrow_upward_rounded : Icons.arrow_downward_rounded)
                  : Icons.sort_rounded,
              size: 17,
              color: active ? p.accent : p.muted,
            ),
            const SizedBox(width: 10),
            Text(
              label,
              style: TextStyle(
                color: active ? p.accent : p.text,
                fontWeight: active ? FontWeight.w700 : FontWeight.w400,
              ),
            ),
          ],
        ),
      );
    }

    return PopupMenuButton<String>(
      tooltip: '排序：$_sortLabel${_sortAsc ? '升序' : '降序'}',
      color: p.panel,
      icon: Icon(Icons.sort_rounded, color: p.text),
      onSelected: (k) => unawaited(_setSort(k)),
      itemBuilder: (_) => [
        item('name', '按名称'),
        item('mtime', '按修改时间'),
        item('size', '按大小'),
      ],
    );
  }

  Widget _buildMoreMenu() {
    final p = widget.palette;
    return PopupMenuButton<String>(
      tooltip: '更多',
      color: p.panel,
      icon: Icon(Icons.more_vert_rounded, color: p.text),
      onSelected: (v) {
        switch (v) {
          case 'refresh':
            unawaited(_loadDir(_cwd));
          case 'mkdir':
            unawaited(_promptMkdir());
          case 'terminal':
            _openTerminalHere(_cwd);
          case 'insert':
            _insertPath(_cwd);
          case 'copy':
            unawaited(_copyPath(_cwd));
        }
      },
      itemBuilder: (_) => [
        PopupMenuItem(
          value: 'refresh',
          child: Text('刷新', style: TextStyle(color: p.text)),
        ),
        PopupMenuItem(
          value: 'mkdir',
          enabled: _cwd.isNotEmpty,
          child: Text('新建文件夹', style: TextStyle(color: p.text)),
        ),
        if (widget.onOpenTerminalHere != null)
          PopupMenuItem(
            value: 'terminal',
            enabled: _cwd.isNotEmpty,
            child: Text('在终端打开此目录', style: TextStyle(color: p.text)),
          ),
        if (widget.onInsertPath != null)
          PopupMenuItem(
            value: 'insert',
            enabled: _cwd.isNotEmpty,
            child: Text('引用当前目录到会话', style: TextStyle(color: p.text)),
          ),
        PopupMenuItem(
          value: 'copy',
          enabled: _cwd.isNotEmpty,
          child: Text('复制当前路径', style: TextStyle(color: p.text)),
        ),
      ],
    );
  }

  Widget _buildEntryTile(Map<String, dynamic> item) {
    final p = widget.palette;
    final isDir = _entryIsDir(item);
    final name = _entryName(item);
    final size = (item['size_bytes'] as num?)?.toInt() ?? 0;
    final mtime = (item['mtime'] as num?)?.toDouble() ?? 0;
    final kind = (item['kind'] as String?) ?? 'file';
    final icon = isDir
        ? Icons.folder_rounded
        : switch (kind) {
            'image' => Icons.image_rounded,
            'audio' => Icons.audiotrack_rounded,
            'video' => Icons.movie_rounded,
            _ => Icons.description_outlined,
          };
    final subtitleParts = <String>[
      if (!isDir) _formatBytes(size),
      if (mtime > 0) _formatMtime(mtime),
    ];
    return ListTile(
      dense: true,
      leading: Icon(icon, color: isDir ? p.warning : p.accent, size: 20),
      title: Text(
        name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 13.5,
          color: p.text,
          fontWeight: isDir ? FontWeight.w600 : FontWeight.w400,
        ),
      ),
      subtitle: subtitleParts.isEmpty
          ? null
          : Text(
              subtitleParts.join(' · '),
              style: TextStyle(fontSize: 11, color: p.muted),
            ),
      trailing: IconButton(
        tooltip: '更多操作',
        icon: Icon(Icons.more_horiz_rounded, size: 19, color: p.muted),
        onPressed: () => unawaited(_showEntryActions(item)),
      ),
      onTap: () => unawaited(_openEntry(item)),
      onLongPress: () => unawaited(_showEntryActions(item)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final visible = _sortedVisible();
    final transferring = _transfer != null;

    return Scaffold(
      backgroundColor: p.bg,
      appBar: AppBar(
        backgroundColor: p.panel,
        foregroundColor: p.text,
        elevation: 0,
        title: Text(
          '远程文件管理',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: p.text),
        ),
        actions: [
          IconButton(
            icon: Icon(Icons.difference_outlined, color: p.accent),
            tooltip: 'Git 变更与 Diff',
            onPressed: () => unawaited(
              openGitChangesSheet(
                context,
                hostHttpBase: widget.hostHttpBase,
                hostToken: widget.hostToken,
                tlsCertSha256: widget.tlsCertSha256,
                palette: p,
                initialRepoPath: _cwd.isNotEmpty ? _cwd : widget.initialPath,
                onSendDiffToAi: widget.onInsertPath == null
                    ? null
                    : (diffText) {
                        widget.onInsertPath!(diffText);
                        if (mounted && Navigator.of(context).canPop()) {
                          Navigator.of(context).pop();
                        }
                      },
              ).then((_) {
                if (mounted && _cwd.isNotEmpty) {
                  unawaited(_loadDir(_cwd));
                }
              }),
            ),
          ),
          IconButton(
            tooltip: '上传到当前目录',
            onPressed: (_busyAction || transferring || _cwd.isEmpty)
                ? null
                : () => unawaited(_uploadFilesHere()),
            icon: Icon(Icons.upload_file_rounded, color: p.accent),
          ),
          IconButton(
            tooltip: '新建文件夹',
            onPressed: _busyAction ? null : () => unawaited(_promptMkdir()),
            icon: Icon(Icons.create_new_folder_outlined, color: p.accent),
          ),
          _buildSortMenu(),
          _buildMoreMenu(),
        ],
      ),
      body: Column(
        children: [
          if (_roots.isNotEmpty)
            SizedBox(
              height: 42,
              child: ListView.separated(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                scrollDirection: Axis.horizontal,
                itemCount: _roots.length,
                separatorBuilder: (_, __) => const SizedBox(width: 6),
                itemBuilder: (_, idx) {
                  final r = _roots[idx];
                  final rp = r['path'] ?? '';
                  final active = rp == _cwd;
                  return InkWell(
                    borderRadius: BorderRadius.circular(999),
                    onTap: () => unawaited(_loadDir(rp)),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4),
                      decoration: BoxDecoration(
                        color: active ? p.accent : p.panel,
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: active ? p.accent : p.border),
                      ),
                      alignment: Alignment.center,
                      child: Text(
                        r['name'] ?? rp,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: active ? Colors.white : p.text,
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
            child: Row(
              children: [
                if (_parent.isNotEmpty)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: '上一级',
                    onPressed: () => unawaited(_loadDir(_parent)),
                    icon: Icon(Icons.arrow_upward_rounded, size: 18, color: p.accent),
                  ),
                Expanded(
                  child: GestureDetector(
                    onLongPress: _cwd.isEmpty ? null : () => unawaited(_copyPath(_cwd)),
                    child: Text(
                      _cwd.isEmpty ? '...' : _cwd,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontFamily: 'monospace',
                        color: p.muted,
                      ),
                    ),
                  ),
                ),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => unawaited(_setSort(_sortKey)),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _sortLabel,
                          style: TextStyle(fontSize: 11, color: p.muted),
                        ),
                        Icon(
                          _sortAsc
                              ? Icons.arrow_upward_rounded
                              : Icons.arrow_downward_rounded,
                          size: 13,
                          color: p.muted,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: TextField(
              controller: _filterCtrl,
              onChanged: (_) => setState(() {}),
              style: TextStyle(fontSize: 13, color: p.text),
              decoration: InputDecoration(
                isDense: true,
                prefixIcon: Icon(Icons.search_rounded, size: 18, color: p.muted),
                hintText: '筛选当前目录文件或文件夹...',
                hintStyle: TextStyle(fontSize: 12.5, color: p.muted),
                filled: true,
                fillColor: p.panel,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: p.border),
                ),
              ),
            ),
          ),
          if (transferring) _buildTransferBar(),
          if (_busyAction) const LinearProgressIndicator(minHeight: 2),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(20),
                          child: Text(
                            _error!,
                            textAlign: TextAlign.center,
                            style: TextStyle(color: p.danger, fontSize: 13),
                          ),
                        ),
                      )
                    : RefreshIndicator(
                        onRefresh: () => _loadDir(_cwd),
                        child: visible.isEmpty
                            ? ListView(
                                physics: const AlwaysScrollableScrollPhysics(),
                                children: [
                                  const SizedBox(height: 120),
                                  Center(
                                    child: Text(
                                      '当前目录为空',
                                      style: TextStyle(color: p.muted, fontSize: 13),
                                    ),
                                  ),
                                ],
                              )
                            : ListView.separated(
                                physics: const AlwaysScrollableScrollPhysics(),
                                itemCount: visible.length + (_truncatedListing ? 1 : 0),
                                separatorBuilder: (_, __) =>
                                    Divider(height: 1, color: p.border),
                                itemBuilder: (_, idx) {
                                  if (idx >= visible.length) {
                                    return Padding(
                                      padding: const EdgeInsets.all(14),
                                      child: Text(
                                        '目录条目过多，仅显示前 ${_entries.length} 项',
                                        textAlign: TextAlign.center,
                                        style: TextStyle(fontSize: 11.5, color: p.muted),
                                      ),
                                    );
                                  }
                                  return _buildEntryTile(visible[idx]);
                                },
                              ),
                      ),
          ),
        ],
      ),
    );
  }
}

class _TransferCancelled implements Exception {
  const _TransferCancelled();
}

/// Full-screen monospace text editor saving through `/api/files/save` with mtime conflict checks.
class _RemoteTextEditorPage extends StatefulWidget {
  const _RemoteTextEditorPage({
    required this.api,
    required this.palette,
    required this.path,
    required this.name,
    this.initialText,
    this.initialMtime,
  });

  final _FilesApi api;
  final VibePalette palette;
  final String path;
  final String name;
  final String? initialText;
  final double? initialMtime;

  @override
  State<_RemoteTextEditorPage> createState() => _RemoteTextEditorPageState();
}

class _RemoteTextEditorPageState extends State<_RemoteTextEditorPage> {
  final TextEditingController _ctrl = TextEditingController();
  String _savedText = '';
  double? _mtime;
  bool _loading = true;
  bool _saving = false;
  bool _savedOnce = false;
  String? _error;

  bool get _dirty => !_loading && _ctrl.text != _savedText;

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_onChanged);
    if (widget.initialText != null && widget.initialMtime != null) {
      _applyLoaded(widget.initialText!, widget.initialMtime);
    } else {
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    _ctrl.removeListener(_onChanged);
    _ctrl.dispose();
    super.dispose();
  }

  bool _lastDirty = false;
  void _onChanged() {
    final d = _dirty;
    if (d != _lastDirty && mounted) {
      setState(() => _lastDirty = d);
    }
  }

  void _applyLoaded(String text, double? mtime) {
    _savedText = text;
    _mtime = mtime;
    _loading = false;
    _ctrl.text = text;
    _lastDirty = false;
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final (status, decoded) = await widget.api.getJson(
        '/api/files/preview',
        {'path': widget.path, 'max_bytes': '$_kMaxEditBytes'},
      );
      if (!mounted) return;
      final data = (decoded['data'] as Map?) ?? const {};
      if (status == 200 && decoded['ok'] == true) {
        if (data['editable'] != true) {
          setState(() {
            _loading = false;
            _error = '该文件不可在线编辑（超过 1MB、非 UTF-8 文本或受保护）';
          });
          return;
        }
        setState(() => _applyLoaded(
              (data['text'] as String?) ?? '',
              (data['mtime'] as num?)?.toDouble(),
            ));
      } else {
        setState(() {
          _loading = false;
          _error = _httpErrorMessage(status, decoded, '加载失败');
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '加载失败: $e';
        });
      }
    }
  }

  Future<bool> _save({bool force = false}) async {
    if (_saving || _loading || _error != null) return false;
    setState(() => _saving = true);
    final text = _ctrl.text;
    try {
      final (status, decoded) = await widget.api.postJson('/api/files/save', {
        'path': widget.path,
        'text': text,
        'expected_mtime': force ? null : _mtime,
      });
      if (!mounted) return false;
      if (status == 200 && decoded['ok'] == true) {
        final data = (decoded['data'] as Map?) ?? const {};
        setState(() {
          _savedText = text;
          _mtime = (data['mtime'] as num?)?.toDouble() ?? _mtime;
          _savedOnce = true;
          _lastDirty = _dirty;
        });
        _snack('已保存');
        return true;
      }
      if (status == 409 && decoded['conflict'] == true) {
        setState(() => _saving = false);
        final overwrite = await _askOverwrite(
          deleted: decoded['exists'] == false,
        );
        if (overwrite == true && mounted) return await _save(force: true);
        return false;
      }
      _snack(_httpErrorMessage(status, decoded, '保存失败'));
      return false;
    } catch (e) {
      _snack('保存失败: $e');
      return false;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<bool?> _askOverwrite({required bool deleted}) {
    final p = widget.palette;
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: p.panel,
        title: Text('保存冲突', style: TextStyle(fontSize: 15, color: p.text)),
        content: Text(
          deleted
              ? '该文件在你打开后已在主机上被删除或移动。是否仍按当前内容保存？'
              : '该文件在你打开后已在主机上被修改。覆盖保存将丢弃主机上的改动。',
          style: TextStyle(fontSize: 13, color: p.text),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: p.danger),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('覆盖保存'),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmLeave() async {
    final p = widget.palette;
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: p.panel,
        title: Text('有未保存的修改', style: TextStyle(fontSize: 15, color: p.text)),
        content: Text(
          '离开前要保存「${widget.name}」吗？',
          style: TextStyle(fontSize: 13, color: p.text),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop('stay'),
            child: const Text('继续编辑'),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: p.danger),
            onPressed: () => Navigator.of(ctx).pop('discard'),
            child: const Text('放弃修改'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop('save'),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (choice == 'discard') {
      Navigator.of(context).pop(_savedOnce);
    } else if (choice == 'save') {
      final ok = await _save();
      if (ok && mounted) Navigator.of(context).pop(true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final dirty = _dirty;
    return PopScope<bool>(
      canPop: !dirty,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        unawaited(_confirmLeave());
      },
      child: Scaffold(
        backgroundColor: p.bg,
        appBar: AppBar(
          backgroundColor: p.panel,
          foregroundColor: p.text,
          elevation: 0,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back_rounded),
            onPressed: () {
              if (dirty) {
                unawaited(_confirmLeave());
              } else {
                Navigator.of(context).pop(_savedOnce);
              }
            },
          ),
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                dirty ? '● ${widget.name}' : widget.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: p.text),
              ),
              Text(
                widget.path,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10.5, fontFamily: 'monospace', color: p.muted),
              ),
            ],
          ),
          actions: [
            if (_saving)
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 16),
                child: Center(
                  child: SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              )
            else
              TextButton.icon(
                onPressed: (_loading || _error != null || !dirty)
                    ? null
                    : () => unawaited(_save()),
                icon: Icon(Icons.save_rounded, size: 18, color: dirty ? p.accent : p.muted),
                label: Text(
                  '保存',
                  style: TextStyle(color: dirty ? p.accent : p.muted),
                ),
              ),
          ],
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : _error != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        _error!,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: p.danger, fontSize: 13),
                      ),
                    ),
                  )
                : Container(
                    color: p.panel,
                    child: TextField(
                      controller: _ctrl,
                      expands: true,
                      maxLines: null,
                      minLines: null,
                      keyboardType: TextInputType.multiline,
                      textAlignVertical: TextAlignVertical.top,
                      autocorrect: false,
                      enableSuggestions: false,
                      smartDashesType: SmartDashesType.disabled,
                      smartQuotesType: SmartQuotesType.disabled,
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.45,
                        fontFamily: 'monospace',
                        color: p.text,
                      ),
                      cursorColor: p.accent,
                      decoration: const InputDecoration(
                        border: InputBorder.none,
                        contentPadding: EdgeInsets.fromLTRB(12, 10, 12, 24),
                      ),
                    ),
                  ),
      ),
    );
  }
}
