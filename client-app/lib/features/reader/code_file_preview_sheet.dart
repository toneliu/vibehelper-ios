import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/pinned_http_client.dart';
import '../../core/theme.dart';
import 'code_highlighter.dart';

/// Parses file link targets such as:
/// - `file:///path/to/file#L10-L20`
/// - `file:///path/to/file#L10`
/// - `path/to/file#L10`
/// - `path/to/file:10-20`
/// - `path/to/file:10:5`
/// - `path/to/file`
({String path, int? startLine, int? endLine}) parseFileLinkTarget(String raw) {
  var s = raw.trim();
  if (s.isEmpty) {
    return (path: '', startLine: null, endLine: null);
  }
  if (s.startsWith('<') && s.endsWith('>') && s.length >= 2) {
    s = s.substring(1, s.length - 1).trim();
  }

  int? startLine;
  int? endLine;
  String pathPart = s;

  if (s.toLowerCase().startsWith('file://')) {
    final uri = Uri.tryParse(s);
    if (uri != null && uri.scheme.toLowerCase() == 'file') {
      var decodedPath = uri.path;
      // Strip leading slash on Windows drive paths like `/C:/foo/bar.dart`
      if (RegExp(r'^/[A-Za-z]:/').hasMatch(decodedPath)) {
        decodedPath = decodedPath.substring(1);
      }
      pathPart = decodedPath;
      if (uri.fragment.isNotEmpty) {
        final fragMatch = RegExp(
          r'^[Ll]?(\d+)(?:-[Ll]?(\d+))?$',
        ).firstMatch(uri.fragment.trim());
        if (fragMatch != null) {
          startLine = int.tryParse(fragMatch.group(1)!);
          if (fragMatch.group(2) != null) {
            endLine = int.tryParse(fragMatch.group(2)!);
          }
        }
      }
    } else {
      pathPart = s.substring('file://'.length);
      if (pathPart.toLowerCase().startsWith('localhost/')) {
        pathPart = pathPart.substring('localhost'.length);
      }
      if (RegExp(r'^/[A-Za-z]:[/\\]').hasMatch(pathPart)) {
        pathPart = pathPart.substring(1);
      }
    }
  }

  // Handle `#L10` or `#L10-L20` or `#L10-20` when not already extracted via URI
  final hashIdx = pathPart.lastIndexOf('#');
  if (hashIdx > 0) {
    final frag = pathPart.substring(hashIdx + 1).trim();
    final fragMatch = RegExp(
      r'^[Ll]?(\d+)(?:-[Ll]?(\d+))?$',
    ).firstMatch(frag);
    if (fragMatch != null) {
      startLine ??= int.tryParse(fragMatch.group(1)!);
      if (fragMatch.group(2) != null) {
        endLine ??= int.tryParse(fragMatch.group(2)!);
      }
      pathPart = pathPart.substring(0, hashIdx);
    }
  }

  // Handle trailing `:10-20`, `:10:5`, or `:10` (avoiding Windows drive colon at index 1)
  if (startLine == null) {
    final rangeMatch = RegExp(r':(\d+)-(\d+)$').firstMatch(pathPart);
    if (rangeMatch != null && rangeMatch.start > 1) {
      startLine = int.tryParse(rangeMatch.group(1)!);
      endLine = int.tryParse(rangeMatch.group(2)!);
      pathPart = pathPart.substring(0, rangeMatch.start);
    } else {
      final lineColMatch = RegExp(r':(\d+):(\d+)$').firstMatch(pathPart);
      if (lineColMatch != null && lineColMatch.start > 1) {
        startLine = int.tryParse(lineColMatch.group(1)!);
        pathPart = pathPart.substring(0, lineColMatch.start);
      } else {
        final singleLineMatch = RegExp(r':(\d+)$').firstMatch(pathPart);
        if (singleLineMatch != null && singleLineMatch.start > 1) {
          startLine = int.tryParse(singleLineMatch.group(1)!);
          pathPart = pathPart.substring(0, singleLineMatch.start);
        }
      }
    }
  }

  if (startLine != null && endLine != null && endLine < startLine) {
    final tmp = startLine;
    startLine = endLine;
    endLine = tmp;
  }

  return (path: pathPart.trim(), startLine: startLine, endLine: endLine);
}

/// Opens a bottom sheet showing line-numbered code preview for a tapped file path.
Future<void> openCodeFilePreviewSheet(
  BuildContext context, {
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
  required String rawPath,
  String? baseDir,
  int? startLine,
  int? endLine,
  ValueChanged<String>? onQuoteToChat,
}) {
  final parsed = parseFileLinkTarget(rawPath);
  final effectivePath = parsed.path.isNotEmpty ? parsed.path : rawPath.trim();
  final effectiveStart = startLine ?? parsed.startLine;
  final rawEnd = endLine ?? parsed.endLine;
  final effectiveEnd = (effectiveStart != null &&
          rawEnd != null &&
          rawEnd < effectiveStart)
      ? effectiveStart
      : rawEnd;

  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => _CodeFilePreviewSheet(
      hostHttpBase: hostHttpBase,
      hostToken: hostToken,
      tlsCertSha256: tlsCertSha256,
      filePath: effectivePath,
      baseDir: baseDir,
      startLine: effectiveStart,
      endLine: effectiveEnd,
      onQuoteToChat: onQuoteToChat,
    ),
  );
}

class _CodeFilePreviewSheet extends StatefulWidget {
  const _CodeFilePreviewSheet({
    required this.hostHttpBase,
    required this.hostToken,
    required this.tlsCertSha256,
    required this.filePath,
    this.baseDir,
    this.startLine,
    this.endLine,
    this.onQuoteToChat,
  });

  final String hostHttpBase;
  final String hostToken;
  final String tlsCertSha256;
  final String filePath;
  final String? baseDir;
  final int? startLine;
  final int? endLine;
  final ValueChanged<String>? onQuoteToChat;

  @override
  State<_CodeFilePreviewSheet> createState() => _CodeFilePreviewSheetState();
}

class _CodeFilePreviewSheetState extends State<_CodeFilePreviewSheet> {
  static const double _lineHeight = 21.0;

  final ScrollController _vScrollCtrl = ScrollController();
  final ScrollController _hScrollCtrl = ScrollController();

  bool _loading = true;
  String? _error;
  String _resolvedPath = '';
  String _fileName = '';
  String _text = '';
  List<String> _lines = const [];
  bool _truncated = false;
  int _maxDisplayCols = 80;
  bool _copiedAll = false;

  @override
  void initState() {
    super.initState();
    _resolvedPath = widget.filePath;
    _fileName = _basename(widget.filePath);
    unawaited(_fetchPreview());
  }

  @override
  void dispose() {
    _vScrollCtrl.dispose();
    _hScrollCtrl.dispose();
    super.dispose();
  }

  static String _basename(String path) {
    final segs = path.split(RegExp(r'[\\/]')).where((e) => e.isNotEmpty).toList();
    return segs.isEmpty ? path : segs.last;
  }

  static String _extensionOf(String name) {
    final dot = name.lastIndexOf('.');
    if (dot < 0 || dot + 1 >= name.length) return '';
    return name.substring(dot + 1).toLowerCase();
  }

  static int _estimateCols(String line) {
    int cols = 0;
    for (final rune in line.runes) {
      cols += rune > 0x7F ? 2 : 1;
    }
    return cols;
  }

  Future<void> _fetchPreview() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });

    final base = widget.hostHttpBase.trim().replaceFirst(RegExp(r'/+$'), '');
    if (base.isEmpty || widget.filePath.trim().isEmpty) {
      setState(() {
        _loading = false;
        _error = base.isEmpty ? '尚未连接主机，无法预览文件' : '文件路径无效';
      });
      return;
    }

    final token = widget.hostToken.trim();
    final query = <String, String>{
      'path': widget.filePath.trim(),
      if (widget.baseDir != null && widget.baseDir!.trim().isNotEmpty)
        'base_dir': widget.baseDir!.trim(),
      if (token.isNotEmpty) 'token': token,
    };

    final client = createPinnedHttpClient(
      pinnedCertSha256: widget.tlsCertSha256,
      connectionTimeout: const Duration(seconds: 6),
    );
    try {
      final uri = Uri.parse('$base/api/files/preview').replace(
        queryParameters: query,
      );
      final req = await client.getUrl(uri);
      applyAuthHeaders(req, token);
      final resp = await req.close().timeout(const Duration(seconds: 10));
      final bodyStr = await utf8.decoder
          .bind(resp)
          .join()
          .timeout(const Duration(seconds: 10));
      if (!mounted) return;

      final decoded = jsonDecode(bodyStr);
      final map = decoded is Map<String, dynamic>
          ? decoded
          : (decoded is Map ? Map<String, dynamic>.from(decoded) : <String, dynamic>{});

      if (resp.statusCode == 200 && map['ok'] == true) {
        final rawData = map['data'];
        final data = rawData is Map<String, dynamic>
            ? rawData
            : (rawData is Map
                ? Map<String, dynamic>.from(rawData)
                : <String, dynamic>{});
        final text = (data['text'] as String?) ?? '';
        final normalized = text.replaceAll('\r\n', '\n');
        final lines = normalized.split('\n');
        int maxCols = 40;
        for (final l in lines) {
          final c = _estimateCols(l);
          if (c > maxCols) maxCols = c;
        }
        final resolvedPath = (data['path'] as String?)?.trim() ?? '';
        final name = (data['name'] as String?)?.trim() ?? '';
        setState(() {
          _loading = false;
          _error = null;
          _resolvedPath =
              resolvedPath.isNotEmpty ? resolvedPath : widget.filePath;
          _fileName = name.isNotEmpty ? name : _basename(_resolvedPath);
          _text = normalized;
          _lines = lines;
          _truncated = (data['truncated'] as bool?) ?? false;
          _maxDisplayCols = maxCols;
        });
        _scheduleJumpToTargetLine();
      } else {
        final msg = (map['message'] as String?)?.trim();
        setState(() {
          _loading = false;
          _error = (msg != null && msg.isNotEmpty)
              ? msg
              : '加载文件失败 (HTTP ${resp.statusCode})';
        });
      }
    } on TimeoutException {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '读取文件超时，请检查主机连接';
      });
    } on SocketException catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '无法连接到主机: ${e.message}';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '加载文件失败: $e';
      });
    } finally {
      client.close(force: true);
    }
  }

  void _scheduleJumpToTargetLine() {
    final target = widget.startLine;
    if (target == null || target <= 1 || _lines.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_vScrollCtrl.hasClients) return;
      final jumpLineIdx = math.max(0, math.min(_lines.length - 1, target - 4));
      final maxExtent = _vScrollCtrl.position.maxScrollExtent;
      final offset = (jumpLineIdx * _lineHeight).clamp(0.0, maxExtent);
      _vScrollCtrl.jumpTo(offset);
    });
  }

  String _buildQuotePayload() {
    final s = widget.startLine;
    final e = widget.endLine;
    final ext = _extensionOf(_fileName);
    final displayPath = _resolvedPath.isNotEmpty ? _resolvedPath : widget.filePath;
    if (s == null || _lines.isEmpty) {
      return '请查看 `$displayPath`';
    }
    final clampedStart = s.clamp(1, _lines.length);
    final clampedEnd = (e ?? clampedStart).clamp(clampedStart, _lines.length);
    final lineTag = clampedEnd > clampedStart
        ? '#L$clampedStart-L$clampedEnd'
        : '#L$clampedStart';
    final cappedEnd = math.min(clampedEnd, clampedStart + 39);
    final snippet = _lines.sublist(clampedStart - 1, cappedEnd).join('\n');
    return '请查看 `$displayPath$lineTag`：\n```$ext\n$snippet\n```';
  }

  void _copyAll() {
    if (_text.isEmpty) return;
    HapticFeedback.selectionClick();
    Clipboard.setData(ClipboardData(text: _text));
    setState(() => _copiedAll = true);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已复制 $_fileName 全文 (${_lines.length} 行)'),
        duration: const Duration(milliseconds: 1100),
      ),
    );
    Future<void>.delayed(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copiedAll = false);
    });
  }

  void _quoteToChat() {
    HapticFeedback.lightImpact();
    final quote = _buildQuotePayload();
    if (widget.onQuoteToChat != null) {
      Navigator.of(context).pop();
      widget.onQuoteToChat!(quote);
    } else {
      Clipboard.setData(ClipboardData(text: quote));
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('已复制代码引用到剪贴板'),
          duration: Duration(milliseconds: 1200),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = VibeTheme.paletteOf(context);
    final ext = _extensionOf(_fileName);
    final isCode = isCodeHighlightExt(ext) && !isMarkdownExt(ext);
    final sLine = widget.startLine;
    final eLine = widget.endLine ?? sLine;
    final lineBadge = sLine == null
        ? null
        : (eLine != null && eLine > sLine ? 'L$sLine-$eLine' : 'L$sLine');

    return FractionallySizedBox(
      heightFactor: 0.86,
      child: Container(
        decoration: BoxDecoration(
          color: p.bg,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          border: Border.all(color: p.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Drag handle
            Center(
              child: Container(
                width: 38,
                height: 4,
                margin: const EdgeInsets.only(top: 10, bottom: 6),
                decoration: BoxDecoration(
                  color: p.muted.withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),

            // Header bar
            Container(
              padding: const EdgeInsets.fromLTRB(14, 4, 10, 10),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: p.border)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        isCode
                            ? Icons.code_rounded
                            : Icons.description_outlined,
                        size: 18,
                        color: p.accent,
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          _fileName.isNotEmpty ? _fileName : '文件预览',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                            color: p.text,
                          ),
                        ),
                      ),
                      if (lineBadge != null) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 7, vertical: 2),
                          decoration: BoxDecoration(
                            color: p.accent.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: p.accent.withValues(alpha: 0.38),
                            ),
                          ),
                          child: Text(
                            lineBadge,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              fontFamily: 'monospace',
                              color: p.accent,
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(width: 4),
                      IconButton(
                        tooltip: '关闭',
                        visualDensity: VisualDensity.compact,
                        onPressed: () => Navigator.of(context).pop(),
                        icon: Icon(Icons.close_rounded, size: 20, color: p.muted),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _resolvedPath,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      fontFamily: 'monospace',
                      color: p.muted,
                    ),
                  ),
                  if (!_loading && _error == null) ...[
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        OutlinedButton.icon(
                          onPressed: _copyAll,
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 6),
                            side: BorderSide(color: p.border),
                          ),
                          icon: Icon(
                            _copiedAll
                                ? Icons.check_rounded
                                : Icons.copy_rounded,
                            size: 14,
                            color: _copiedAll ? p.success : p.text,
                          ),
                          label: Text(
                            _copiedAll ? '已复制' : '复制全文',
                            style: TextStyle(
                              fontSize: 12,
                              color: _copiedAll ? p.success : p.text,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.icon(
                          onPressed: _quoteToChat,
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            backgroundColor: p.accent,
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(
                                horizontal: 11, vertical: 6),
                          ),
                          icon: const Icon(Icons.send_rounded, size: 14),
                          label: const Text(
                            '引用到对话',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                        const Spacer(),
                        Text(
                          '${_lines.length} 行${_truncated ? ' (已截断)' : ''}',
                          style: TextStyle(fontSize: 11, color: p.muted),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),

            // Body
            Expanded(
              child: _buildBody(p, ext, sLine, eLine),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(
    VibePalette p,
    String ext,
    int? sLine,
    int? eLine,
  ) {
    if (_loading) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(strokeWidth: 2.2, color: p.accent),
            const SizedBox(height: 10),
            Text(
              '正在读取远程文件...',
              style: TextStyle(fontSize: 12.5, color: p.muted),
            ),
          ],
        ),
      );
    }

    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline_rounded, size: 32, color: p.danger),
              const SizedBox(height: 10),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: p.text, height: 1.45),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _fetchPreview,
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }

    final gutterDigits = math.max(3, '${_lines.length}'.length);
    final gutterWidth = gutterDigits * 8.0 + 18.0;
    final highlightEnabled = isCodeHighlightExt(ext);

    return Container(
      color: p.codeBg,
      child: LayoutBuilder(
        builder: (ctx, constraints) {
          final contentWidth = math.max(
            constraints.maxWidth,
            gutterWidth + _maxDisplayCols * 7.6 + 32.0,
          );
          return SelectionArea(
            child: Scrollbar(
              controller: _vScrollCtrl,
              child: SingleChildScrollView(
                controller: _hScrollCtrl,
                scrollDirection: Axis.horizontal,
                child: SizedBox(
                  width: contentWidth,
                  height: constraints.maxHeight,
                  child: ListView.builder(
                    controller: _vScrollCtrl,
                    itemExtent: _lineHeight,
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    itemCount: _lines.length,
                    itemBuilder: (ctx, idx) {
                      final lineNum = idx + 1;
                      final lineText = _lines[idx];
                      final isHighlighted = sLine != null &&
                          lineNum >= sLine &&
                          lineNum <= (eLine ?? sLine);

                      return Container(
                        height: _lineHeight,
                        decoration: BoxDecoration(
                          color: isHighlighted
                              ? p.accent.withValues(alpha: 0.22)
                              : null,
                          border: isHighlighted
                              ? Border(
                                  left: BorderSide(color: p.accent, width: 3),
                                )
                              : null,
                        ),
                        padding: EdgeInsets.only(
                          left: isHighlighted ? 5 : 8,
                          right: 12,
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            SizedBox(
                              width: gutterWidth,
                              child: Text(
                                '$lineNum',
                                textAlign: TextAlign.right,
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 11.5,
                                  color: isHighlighted
                                      ? p.accent
                                      : const Color(0xFF64748B),
                                  fontWeight: isHighlighted
                                      ? FontWeight.w700
                                      : FontWeight.w400,
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: highlightEnabled
                                  ? Text.rich(
                                      buildHighlightedCodeSpan(
                                        lineText,
                                        ext,
                                        fontSize: 12.0,
                                      ),
                                      maxLines: 1,
                                      softWrap: false,
                                      overflow: TextOverflow.visible,
                                    )
                                  : Text(
                                      lineText,
                                      maxLines: 1,
                                      softWrap: false,
                                      overflow: TextOverflow.visible,
                                      style: TextStyle(
                                        fontFamily: 'monospace',
                                        fontSize: 12.0,
                                        color: p.codeText,
                                      ),
                                    ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
