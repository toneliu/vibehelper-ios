import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/pinned_http_client.dart';
import '../../core/theme.dart';

/// Lightweight remote filesystem browser backed by `/api/files/*` and `/api/media`.
class RemoteFilesPage extends StatefulWidget {
  const RemoteFilesPage({
    super.key,
    required this.hostHttpBase,
    required this.hostToken,
    this.tlsCertSha256 = '',
    required this.palette,
    this.initialPath,
  });

  final String hostHttpBase;
  final String hostToken;
  final String tlsCertSha256;
  final VibePalette palette;
  final String? initialPath;

  @override
  State<RemoteFilesPage> createState() => _RemoteFilesPageState();
}

class _RemoteFilesPageState extends State<RemoteFilesPage> {
  final TextEditingController _filterCtrl = TextEditingController();
  String _cwd = '';
  String _parent = '';
  List<Map<String, String>> _roots = const [];
  List<Map<String, dynamic>> _entries = const [];
  bool _loading = true;
  bool _busyAction = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_loadDir(widget.initialPath));
  }

  @override
  void dispose() {
    _filterCtrl.dispose();
    super.dispose();
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '${bytes}B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)}KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)}MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)}GB';
  }

  Future<void> _loadDir(String? targetPath) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final client = createPinnedHttpClient(
      pinnedCertSha256: widget.tlsCertSha256,
      connectionTimeout: const Duration(seconds: 5),
    );
    try {
      final baseUri = Uri.parse('${widget.hostHttpBase}/api/files/list');
      final uri = (targetPath != null && targetPath.trim().isNotEmpty)
          ? baseUri.replace(queryParameters: {'path': targetPath.trim()})
          : baseUri;
      final req = await client.getUrl(uri);
      applyAuthHeaders(req, widget.hostToken);
      final resp = await req.close().timeout(const Duration(seconds: 8));
      final body = await utf8.decoder.bind(resp).join();
      final decoded = jsonDecode(body) as Map<String, dynamic>;
      if (!mounted) return;
      if (resp.statusCode == 200 && decoded['ok'] == true) {
        final data = decoded['data'] as Map<String, dynamic>;
        final rawRoots = (data['roots'] as List?) ?? const [];
        final rawEntries = (data['entries'] as List?) ?? const [];
        setState(() {
          _cwd = (data['cwd'] as String?) ?? '';
          _parent = (data['parent'] as String?) ?? '';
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
          _error = (decoded['message'] as String?) ??
              '加载失败 (HTTP ${resp.statusCode})';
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
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _openEntry(Map<String, dynamic> entry) async {
    final isDir = entry['is_dir'] == true;
    final path = (entry['path'] as String?) ?? '';
    final name = (entry['name'] as String?) ?? path;
    final kind = (entry['kind'] as String?) ?? 'file';
    if (isDir) {
      await _loadDir(path);
      return;
    }
    if (kind == 'image') {
      await _showImagePreview(path: path, name: name);
      return;
    }
    await _showTextPreview(path: path, name: name);
  }

  Future<void> _showImagePreview({
    required String path,
    required String name,
  }) async {
    final p = widget.palette;
    final mediaUri = Uri.parse('${widget.hostHttpBase}/api/media').replace(
      queryParameters: {
        'path': path,
        if (widget.hostToken.isNotEmpty) 'token': widget.hostToken,
      },
    );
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
    final client = createPinnedHttpClient(
      pinnedCertSha256: widget.tlsCertSha256,
      connectionTimeout: const Duration(seconds: 5),
    );
    try {
      final uri = Uri.parse('${widget.hostHttpBase}/api/files/preview')
          .replace(queryParameters: {'path': path});
      final req = await client.getUrl(uri);
      applyAuthHeaders(req, widget.hostToken);
      final resp = await req.close().timeout(const Duration(seconds: 8));
      final body = await utf8.decoder.bind(resp).join();
      final decoded = jsonDecode(body) as Map<String, dynamic>;
      if (!mounted) return;
      setState(() => _busyAction = false);
      if (resp.statusCode != 200 || decoded['ok'] != true) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              (decoded['message'] as String?) ?? '无法预览该文件',
            ),
          ),
        );
        return;
      }
      final data = decoded['data'] as Map<String, dynamic>;
      final text = (data['text'] as String?) ?? '';
      final truncated = data['truncated'] == true;
      await showDialog<void>(
        context: context,
        builder: (ctx) => Dialog(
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
                      IconButton(
                        tooltip: '复制全文',
                        icon: Icon(Icons.copy_rounded, size: 18, color: p.accent),
                        onPressed: () async {
                          await Clipboard.setData(ClipboardData(text: text));
                          if (ctx.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('已复制文件内容')),
                            );
                          }
                        },
                      ),
                      IconButton(
                        tooltip: '下载并用系统打开',
                        icon: Icon(Icons.download_rounded, size: 19, color: p.accent),
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          unawaited(_downloadAndOpen(path: path, name: name));
                        },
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
                    padding: const EdgeInsets.all(12),
                    child: SelectableText(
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
      );
    } catch (e) {
      if (mounted) {
        setState(() => _busyAction = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('预览失败: $e')),
        );
      }
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _downloadAndOpen({
    required String path,
    required String name,
  }) async {
    setState(() => _busyAction = true);
    final client = createPinnedHttpClient(
      pinnedCertSha256: widget.tlsCertSha256,
      connectionTimeout: const Duration(seconds: 6),
    );
    try {
      final uri = Uri.parse('${widget.hostHttpBase}/api/media').replace(
        queryParameters: {'path': path, 'download': 'true'},
      );
      final req = await client.getUrl(uri);
      applyAuthHeaders(req, widget.hostToken);
      final resp = await req.close().timeout(const Duration(seconds: 60));
      if (resp.statusCode != 200) {
        await resp.drain<void>();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('下载失败 (HTTP ${resp.statusCode})')),
          );
        }
        return;
      }
      final tmpDir = await getTemporaryDirectory();
      final outPath = '${tmpDir.path}/$name';
      final sink = File(outPath).openWrite();
      await resp.pipe(sink);
      await sink.close();
      await OpenFilex.open(outPath);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('下载异常: $e')),
        );
      }
    } finally {
      client.close(force: true);
      if (mounted) setState(() => _busyAction = false);
    }
  }

  Future<void> _uploadFileHere() async {
    if (_cwd.isEmpty) return;
    final picked = await FilePicker.platform.pickFiles(withData: true);
    if (picked == null || picked.files.isEmpty) return;
    final file = picked.files.first;
    final bytes = file.bytes ??
        (file.path != null ? await File(file.path!).readAsBytes() : null);
    if (bytes == null) return;

    setState(() => _busyAction = true);
    final client = createPinnedHttpClient(
      pinnedCertSha256: widget.tlsCertSha256,
      connectionTimeout: const Duration(seconds: 6),
    );
    try {
      final uri = Uri.parse('${widget.hostHttpBase}/api/files/upload').replace(
        queryParameters: {'dir': _cwd, 'filename': file.name},
      );
      final req = await client.postUrl(uri);
      applyAuthHeaders(req, widget.hostToken);
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
      req.contentLength = bytes.length;
      req.add(bytes);
      final resp = await req.close().timeout(const Duration(seconds: 60));
      final body = await utf8.decoder.bind(resp).join();
      final decoded = jsonDecode(body) as Map<String, dynamic>;
      if (mounted) {
        if (resp.statusCode == 200 && decoded['ok'] == true) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('已上传 ${file.name}')),
          );
          await _loadDir(_cwd);
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text((decoded['message'] as String?) ?? '上传失败')),
          );
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('上传失败: $e')),
        );
      }
    } finally {
      client.close(force: true);
      if (mounted) setState(() => _busyAction = false);
    }
  }

  Future<void> _promptMkdir() async {
    if (_cwd.isEmpty) return;
    final p = widget.palette;
    final nameCtrl = TextEditingController();
    final created = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: p.panel,
        title: Text('新建文件夹', style: TextStyle(fontSize: 15, color: p.text)),
        content: TextField(
          controller: nameCtrl,
          autofocus: true,
          style: TextStyle(color: p.text),
          decoration: InputDecoration(
            hintText: '输入文件夹名称',
            hintStyle: TextStyle(color: p.muted),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(nameCtrl.text.trim()),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    nameCtrl.dispose();
    if (created == null || created.isEmpty) return;

    final client = createPinnedHttpClient(
      pinnedCertSha256: widget.tlsCertSha256,
      connectionTimeout: const Duration(seconds: 5),
    );
    try {
      final uri = Uri.parse('${widget.hostHttpBase}/api/files/mkdir');
      final req = await client.postUrl(uri);
      applyAuthHeaders(req, widget.hostToken);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({'path': _cwd, 'name': created}));
      final resp = await req.close().timeout(const Duration(seconds: 5));
      if (resp.statusCode == 200) {
        await _loadDir(_cwd);
      }
    } finally {
      client.close(force: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final query = _filterCtrl.text.trim().toLowerCase();
    final visible = query.isEmpty
        ? _entries
        : _entries
            .where((e) =>
                ((e['name'] as String?) ?? '').toLowerCase().contains(query))
            .toList();

    return Scaffold(
      backgroundColor: p.bg,
      appBar: AppBar(
        backgroundColor: p.panel,
        foregroundColor: p.text,
        elevation: 0,
        title: Text(
          '远程文件管理',
          style: TextStyle(
              fontSize: 16, fontWeight: FontWeight.w700, color: p.text),
        ),
        actions: [
          IconButton(
            tooltip: '上传到当前目录',
            onPressed: _busyAction ? null : _uploadFileHere,
            icon: Icon(Icons.upload_file_rounded, color: p.accent),
          ),
          IconButton(
            tooltip: '新建文件夹',
            onPressed: _busyAction ? null : _promptMkdir,
            icon: Icon(Icons.create_new_folder_outlined, color: p.accent),
          ),
          IconButton(
            tooltip: '刷新',
            onPressed: _loading ? null : () => unawaited(_loadDir(_cwd)),
            icon: Icon(Icons.refresh_rounded, color: p.text),
          ),
        ],
      ),
      body: Column(
        children: [
          if (_roots.isNotEmpty)
            SizedBox(
              height: 42,
              child: ListView.separated(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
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
                      padding: const EdgeInsets.symmetric(
                          horizontal: 11, vertical: 4),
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
                    icon: Icon(Icons.arrow_upward_rounded,
                        size: 18, color: p.accent),
                  ),
                Expanded(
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
          if (_busyAction) const LinearProgressIndicator(minHeight: 2),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                    ? Center(
                        child: Text(
                          _error!,
                          style: TextStyle(color: p.danger, fontSize: 13),
                        ),
                      )
                    : visible.isEmpty
                        ? Center(
                            child: Text(
                              '当前目录为空',
                              style: TextStyle(color: p.muted, fontSize: 13),
                            ),
                          )
                        : ListView.separated(
                            itemCount: visible.length,
                            separatorBuilder: (_, __) =>
                                Divider(height: 1, color: p.border),
                            itemBuilder: (_, idx) {
                              final item = visible[idx];
                              final isDir = item['is_dir'] == true;
                              final name = (item['name'] as String?) ?? '';
                              final path = (item['path'] as String?) ?? '';
                              final size =
                                  (item['size_bytes'] as num?)?.toInt() ?? 0;
                              final kind = (item['kind'] as String?) ?? 'file';
                              final icon = isDir
                                  ? Icons.folder_rounded
                                  : switch (kind) {
                                      'image' => Icons.image_rounded,
                                      'audio' => Icons.audiotrack_rounded,
                                      'video' => Icons.movie_rounded,
                                      _ => Icons.description_outlined,
                                    };
                              return ListTile(
                                dense: true,
                                leading: Icon(
                                  icon,
                                  color: isDir ? p.warning : p.accent,
                                  size: 20,
                                ),
                                title: Text(
                                  name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    color: p.text,
                                    fontWeight: isDir
                                        ? FontWeight.w600
                                        : FontWeight.w400,
                                  ),
                                ),
                                subtitle: isDir
                                    ? null
                                    : Text(
                                        _formatSize(size),
                                        style: TextStyle(
                                            fontSize: 11, color: p.muted),
                                      ),
                                trailing: isDir
                                    ? Icon(Icons.chevron_right_rounded,
                                        color: p.muted)
                                    : IconButton(
                                        tooltip: '下载/打开',
                                        icon: Icon(Icons.download_rounded,
                                            size: 18, color: p.muted),
                                        onPressed: () => unawaited(
                                          _downloadAndOpen(
                                              path: path, name: name),
                                        ),
                                      ),
                                onTap: () => unawaited(_openEntry(item)),
                              );
                            },
                          ),
          ),
        ],
      ),
    );
  }
}
