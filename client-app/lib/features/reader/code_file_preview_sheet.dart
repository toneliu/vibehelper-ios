import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/pinned_http_client.dart';
import '../../core/theme.dart';
import '../miniapps/miniapp_runtime_controller.dart';
import 'code_highlighter.dart';
import 'media_attachments.dart';
import 'vibe_markdown_view.dart';

final Expando<bool> _renderMarkdownExpando = Expando<bool>('render_markdown');

bool _isMarkdownRendered(_CodeFilePreviewSheetState state, String ext) {
  if (!isMarkdownExt(ext)) return false;
  final manual = _renderMarkdownExpando[state];
  if (manual != null) return manual;
  return state.widget.startLine == null;
}

String? _parentDirOf(String filePath) {
  final s = filePath.trim();
  final idx = math.max(s.lastIndexOf('/'), s.lastIndexOf('\\'));
  if (idx > 0) return s.substring(0, idx);
  if (idx == 0) return '/';
  return null;
}

const Set<String> kPreviewImageExts = {
  'png',
  'jpg',
  'jpeg',
  'webp',
  'gif',
  'bmp',
  'ico',
  'wbmp',
  'heic',
  'heif',
};

const Set<String> kPreviewVideoExts = {
  'mp4',
  'mov',
  'm4v',
  'webm',
  'mkv',
  'avi',
  '3gp',
};

const Set<String> kPreviewAudioExts = {
  'mp3',
  'wav',
  'm4a',
  'aac',
  'ogg',
  'oga',
  'opus',
  'flac',
  'amr',
  'caf',
};

const Set<String> kPreviewBinaryExts = {
  'pdf',
  'zip',
  'tar',
  'gz',
  'tgz',
  'bz2',
  'xz',
  '7z',
  'rar',
  'apk',
  'ipa',
  'exe',
  'dll',
  'so',
  'dylib',
  'dmg',
  'iso',
  'doc',
  'docx',
  'xls',
  'xlsx',
  'ppt',
  'pptx',
  'epub',
  'sqlite',
  'db',
  'wasm',
  'pyc',
  'class',
  'jar',
  'ttf',
  'otf',
  'woff',
  'woff2',
};

String _normExt(String ext) {
  final s = ext.trim().toLowerCase();
  return s.startsWith('.') ? s.substring(1) : s;
}

bool isImagePreviewExt(String ext) => kPreviewImageExts.contains(_normExt(ext));

bool isMediaPlayableExt(String ext) {
  final n = _normExt(ext);
  return kPreviewVideoExts.contains(n) || kPreviewAudioExts.contains(n);
}

bool isKnownBinaryExt(String ext) {
  final n = _normExt(ext);
  return kPreviewVideoExts.contains(n) ||
      kPreviewAudioExts.contains(n) ||
      kPreviewBinaryExts.contains(n);
}

String _decodePercentEncodedPath(String path) {
  if (!path.contains('%')) return path;
  try {
    return Uri.decodeFull(path);
  } on ArgumentError {
    return path.replaceAllMapped(RegExp(r'(?:%[0-9A-Fa-f]{2})+'), (m) {
      final token = m.group(0)!;
      try {
        return Uri.decodeComponent(token);
      } on ArgumentError {
        return token;
      }
    });
  }
}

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

  pathPart = _decodePercentEncodedPath(pathPart);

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

final Expando<Map<String, dynamic>> _dirBrowserStateExpando =
    Expando<Map<String, dynamic>>('_dirBrowserState');

bool _isDirPreview(_CodeFilePreviewSheetState state) =>
    _dirBrowserStateExpando[state]?['is_dir'] == true;

List<Map<String, dynamic>> _parseDirEntries(dynamic raw) {
  if (raw is! List) return const <Map<String, dynamic>>[];
  final out = <Map<String, dynamic>>[];
  for (final item in raw) {
    if (item is Map<String, dynamic>) {
      out.add(item);
    } else if (item is Map) {
      out.add(Map<String, dynamic>.from(item));
    }
  }
  return out;
}

IconData _dirEntryIcon(Map<String, dynamic> entry) {
  if (entry['is_dir'] == true) return Icons.folder_rounded;
  final kind = (entry['kind'] as String?) ?? '';
  if (kind == 'image') return Icons.image_rounded;
  if (kind == 'video') return Icons.play_circle_fill_rounded;
  if (kind == 'audio') return Icons.audiotrack_rounded;
  final ext = _CodeFilePreviewSheetState._extensionOf(
    (entry['name'] as String?) ?? '',
  );
  if (ext == 'pdf') return Icons.picture_as_pdf_rounded;
  if (const {'zip', 'tar', 'gz', 'tgz', '7z', 'rar', 'bz2', 'xz'}
      .contains(ext)) {
    return Icons.folder_zip_rounded;
  }
  if (isCodeHighlightExt(ext)) return Icons.code_rounded;
  return Icons.description_outlined;
}

Color _dirEntryColor(VibePalette p, Map<String, dynamic> entry) {
  if (entry['is_dir'] == true) return p.warning;
  final kind = (entry['kind'] as String?) ?? '';
  if (kind == 'image') return p.success;
  if (kind == 'video' || kind == 'audio') return p.accent;
  final ext = _CodeFilePreviewSheetState._extensionOf(
    (entry['name'] as String?) ?? '',
  );
  if (ext == 'pdf') return p.danger;
  if (isCodeHighlightExt(ext)) return p.accent;
  return p.muted;
}

final RegExp _naturalTokenRe = RegExp(r'\d+|\D+');

int compareNaturalNames(String a, String b) {
  final la = a.toLowerCase();
  final lb = b.toLowerCase();
  final ma = _naturalTokenRe.allMatches(la).map((m) => m.group(0)!).toList();
  final mb = _naturalTokenRe.allMatches(lb).map((m) => m.group(0)!).toList();
  final len = math.min(ma.length, mb.length);
  for (int i = 0; i < len; i++) {
    final pa = ma[i];
    final pb = mb[i];
    if (pa == pb) continue;
    final aNum = pa.codeUnitAt(0) >= 48 && pa.codeUnitAt(0) <= 57;
    final bNum = pb.codeUnitAt(0) >= 48 && pb.codeUnitAt(0) <= 57;
    if (aNum && bNum) {
      final cmp = BigInt.parse(pa).compareTo(BigInt.parse(pb));
      if (cmp != 0) return cmp;
    }
    final cmp = pa.compareTo(pb);
    if (cmp != 0) return cmp;
  }
  if (ma.length != mb.length) return ma.length.compareTo(mb.length);
  final lowCmp = la.compareTo(lb);
  return lowCmp != 0 ? lowCmp : a.compareTo(b);
}

const String _kDirSortPrefsKey = 'vh_dir_preview_sort_v1';
const Set<String> _kValidDirSortModes = {
  'name_asc',
  'name_desc',
  'mtime_desc',
  'mtime_asc',
  'size_desc',
  'size_asc',
};
final ValueNotifier<String> dirPreviewSortNotifier =
    ValueNotifier<String>('name_asc');
bool _dirPreviewSortLoaded = false;

Future<String> loadDirPreviewSortMode({bool force = false}) async {
  if (!force && _dirPreviewSortLoaded) {
    return dirPreviewSortNotifier.value;
  }
  try {
    final prefs = await SharedPreferences.getInstance();
    final saved = (prefs.getString(_kDirSortPrefsKey) ?? '').trim();
    if (_kValidDirSortModes.contains(saved)) {
      dirPreviewSortNotifier.value = saved;
    }
  } catch (_) {
  } finally {
    _dirPreviewSortLoaded = true;
  }
  return dirPreviewSortNotifier.value;
}

Future<void> setDirPreviewSortMode(String mode) async {
  final next = _kValidDirSortModes.contains(mode) ? mode : 'name_asc';
  dirPreviewSortNotifier.value = next;
  _dirPreviewSortLoaded = true;
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kDirSortPrefsKey, next);
  } catch (_) {}
}

String _dirSortShortLabel(String mode) {
  return switch (mode) {
    'name_desc' => '名称↓',
    'mtime_desc' => '最新↓',
    'mtime_asc' => '最早↑',
    'size_desc' => '大小↓',
    'size_asc' => '大小↑',
    _ => '名称↑',
  };
}

List<Map<String, dynamic>> sortDirEntries(
  List<Map<String, dynamic>> entries,
  String mode,
) {
  final list = List<Map<String, dynamic>>.of(entries);
  list.sort((a, b) {
    final da = a['is_dir'] == true;
    final db = b['is_dir'] == true;
    if (da != db) return da ? -1 : 1;
    final nameA = (a['name'] as String?) ?? '';
    final nameB = (b['name'] as String?) ?? '';
    int cmp;
    switch (mode) {
      case 'name_desc':
        cmp = -compareNaturalNames(nameA, nameB);
        break;
      case 'mtime_desc':
        final ma = ((a['mtime'] as num?) ?? 0).toDouble();
        final mb = ((b['mtime'] as num?) ?? 0).toDouble();
        cmp = mb.compareTo(ma);
        break;
      case 'mtime_asc':
        final ma = ((a['mtime'] as num?) ?? 0).toDouble();
        final mb = ((b['mtime'] as num?) ?? 0).toDouble();
        cmp = ma.compareTo(mb);
        break;
      case 'size_desc':
        final sa = ((a['size_bytes'] as num?) ?? 0).toInt();
        final sb = ((b['size_bytes'] as num?) ?? 0).toInt();
        cmp = sb.compareTo(sa);
        break;
      case 'size_asc':
        final sa = ((a['size_bytes'] as num?) ?? 0).toInt();
        final sb = ((b['size_bytes'] as num?) ?? 0).toInt();
        cmp = sa.compareTo(sb);
        break;
      default:
        cmp = compareNaturalNames(nameA, nameB);
    }
    if (cmp == 0) {
      cmp = compareNaturalNames(nameA, nameB);
    }
    return cmp;
  });
  return list;
}

String _formatDirEntryMtime(double mtime) {
  if (mtime <= 0) return '';
  final dt = DateTime.fromMillisecondsSinceEpoch((mtime * 1000).round());
  String two(int v) => v.toString().padLeft(2, '0');
  final now = DateTime.now();
  final hhmm = '${two(dt.hour)}:${two(dt.minute)}';
  if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
    return hhmm;
  }
  return '${two(dt.month)}-${two(dt.day)} $hhmm';
}

String _dirEntrySubtitle(Map<String, dynamic> entry) {
  final rawMtime = entry['mtime'];
  final mtimeSec = rawMtime is num ? rawMtime.toDouble() : 0.0;
  final mtimeLabel = _formatDirEntryMtime(mtimeSec);
  if (entry['is_dir'] == true) {
    return mtimeLabel.isNotEmpty ? '文件夹 · $mtimeLabel' : '文件夹';
  }
  final kind = (entry['kind'] as String?) ?? '';
  final kindLabel = switch (kind) {
    'image' => '图片',
    'video' => '视频',
    'audio' => '音频',
    _ => '文件',
  };
  final rawSize = entry['size_bytes'];
  final sizeBytes = rawSize is num ? rawSize.toInt() : 0;
  final sizeLabel = formatFileSize(sizeBytes);
  return [
    kindLabel,
    if (sizeLabel.isNotEmpty) sizeLabel,
    if (mtimeLabel.isNotEmpty) mtimeLabel,
  ].join(' · ');
}

Future<void> _fetchDirectoryListing(
  _CodeFilePreviewSheetState state,
  String dirPath, {
  required bool pushHistory,
  required void Function(VoidCallback) applyState,
}) async {
  final base = state.widget.hostHttpBase.trim().replaceFirst(RegExp(r'/+$'), '');
  final token = state.widget.hostToken.trim();
  if (base.isEmpty || dirPath.trim().isEmpty) return;

  final prevState = _dirBrowserStateExpando[state] ?? <String, dynamic>{};
  final prevCwd = (prevState['cwd'] as String?) ?? '';
  final nextStack = List<String>.from(
    (prevState['stack'] as List<String>?) ?? const <String>[],
  );
  if (pushHistory && prevCwd.isNotEmpty && prevCwd != dirPath) {
    nextStack.add(prevCwd);
  }

  applyState(() {
    state._loading = true;
    state._error = null;
  });

  final client = createPinnedHttpClient(
    pinnedCertSha256: state.widget.tlsCertSha256,
    connectionTimeout: const Duration(seconds: 6),
  );
  try {
    final query = <String, String>{
      'path': dirPath,
      if (token.isNotEmpty) 'token': token,
    };
    final uri = Uri.parse('$base/api/files/list').replace(queryParameters: query);
    final req = await client.getUrl(uri);
    applyAuthHeaders(req, token);
    final resp = await req.close().timeout(const Duration(seconds: 10));
    final bodyStr = await utf8.decoder
        .bind(resp)
        .join()
        .timeout(const Duration(seconds: 10));
    if (!state.mounted) return;

    final decoded = jsonDecode(bodyStr);
    final map = decoded is Map<String, dynamic>
        ? decoded
        : (decoded is Map
            ? Map<String, dynamic>.from(decoded)
            : <String, dynamic>{});

    if (resp.statusCode == 200 && map['ok'] == true) {
      final rawData = map['data'];
      final data = rawData is Map<String, dynamic>
          ? rawData
          : (rawData is Map
              ? Map<String, dynamic>.from(rawData)
              : <String, dynamic>{});
      final cwd = (data['cwd'] as String?)?.trim() ?? dirPath;
      final parent = (data['parent'] as String?)?.trim() ?? '';
      final entries = _parseDirEntries(data['entries']);
      final truncated = (data['truncated'] as bool?) ?? false;
      _dirBrowserStateExpando[state] = <String, dynamic>{
        'is_dir': true,
        'cwd': cwd,
        'parent': parent,
        'entries': entries,
        'truncated': truncated,
        'stack': nextStack,
      };
      applyState(() {
        state._loading = false;
        state._error = null;
        state._isBinaryFile = false;
        state._imageBytes = null;
        state._resolvedPath = cwd;
        state._fileName = _CodeFilePreviewSheetState._basename(cwd);
      });
      if (state._vScrollCtrl.hasClients) {
        state._vScrollCtrl.jumpTo(0);
      }
    } else {
      final msg = (map['message'] as String?)?.trim();
      applyState(() {
        state._loading = false;
        state._error = (msg != null && msg.isNotEmpty)
            ? msg
            : '读取目录失败 (HTTP ${resp.statusCode})';
      });
    }
  } on TimeoutException {
    if (!state.mounted) return;
    applyState(() {
      state._loading = false;
      state._error = '读取目录超时，请检查主机连接';
    });
  } on SocketException catch (e) {
    if (!state.mounted) return;
    applyState(() {
      state._loading = false;
      state._error = '无法连接到主机: ${e.message}';
    });
  } catch (e) {
    if (!state.mounted) return;
    applyState(() {
      state._loading = false;
      state._error = '加载目录失败: $e';
    });
  } finally {
    client.close(force: true);
  }
}

Widget _buildDirHeaderActions(
  BuildContext context,
  _CodeFilePreviewSheetState state,
  VibePalette p,
  void Function(VoidCallback) applyState,
) {
  final dirState = _dirBrowserStateExpando[state] ?? const <String, dynamic>{};
  final cwd = (dirState['cwd'] as String?) ?? state._resolvedPath;
  final parent = (dirState['parent'] as String?) ?? '';
  final stack = (dirState['stack'] as List<String>?) ?? const <String>[];
  final entries = _parseDirEntries(dirState['entries']);
  final truncated = (dirState['truncated'] as bool?) ?? false;
  final canGoBack = stack.isNotEmpty || parent.isNotEmpty;

  return Row(
    children: [
      Expanded(
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              if (canGoBack) ...[
                OutlinedButton.icon(
                  onPressed: () {
                    if (stack.isNotEmpty) {
                      final prev = stack.removeLast();
                      _dirBrowserStateExpando[state] = <String, dynamic>{
                        ...dirState,
                        'stack': List<String>.from(stack),
                      };
                      unawaited(_fetchDirectoryListing(
                        state,
                        prev,
                        pushHistory: false,
                        applyState: applyState,
                      ));
                    } else if (parent.isNotEmpty) {
                      unawaited(_fetchDirectoryListing(
                        state,
                        parent,
                        pushHistory: false,
                        applyState: applyState,
                      ));
                    }
                  },
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    side: BorderSide(color: p.border),
                  ),
                  icon: Icon(Icons.arrow_back_rounded, size: 14, color: p.text),
                  label: Text(
                    stack.isNotEmpty ? '返回上一级' : '上级目录',
                    style: TextStyle(fontSize: 12, color: p.text),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              OutlinedButton.icon(
                onPressed: () => unawaited(_fetchDirectoryListing(
                  state,
                  cwd,
                  pushHistory: false,
                  applyState: applyState,
                )),
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  side: BorderSide(color: p.border),
                ),
                icon: Icon(Icons.refresh_rounded, size: 14, color: p.text),
                label: Text('刷新', style: TextStyle(fontSize: 12, color: p.text)),
              ),
              const SizedBox(width: 8),
              Builder(
                builder: (_) {
                  if (!_dirPreviewSortLoaded) {
                    unawaited(loadDirPreviewSortMode());
                  }
                  return ValueListenableBuilder<String>(
                    valueListenable: dirPreviewSortNotifier,
                    builder: (ctx, sortMode, __) {
                      const sortOptions = <(String, String)>[
                        ('name_asc', '名称（自然升序 1→10）'),
                        ('name_desc', '名称（自然降序 10→1）'),
                        ('mtime_desc', '修改时间（最新优先）'),
                        ('mtime_asc', '修改时间（最早优先）'),
                        ('size_desc', '文件大小（从大到小）'),
                        ('size_asc', '文件大小（从小到大）'),
                      ];
                      return PopupMenuButton<String>(
                        key: const ValueKey('vh_dir_sort_btn'),
                        tooltip: '排序方式',
                        color: p.panel,
                        initialValue: sortMode,
                        onSelected: (val) {
                          HapticFeedback.selectionClick();
                          unawaited(setDirPreviewSortMode(val));
                        },
                        itemBuilder: (_) => sortOptions.map((opt) {
                          final active = opt.$1 == sortMode;
                          return PopupMenuItem<String>(
                            value: opt.$1,
                            child: Row(
                              children: [
                                Icon(
                                  active
                                      ? Icons.check_rounded
                                      : Icons.sort_rounded,
                                  size: 16,
                                  color: active ? p.accent : p.muted,
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  opt.$2,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: active
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: active ? p.accent : p.text,
                                  ),
                                ),
                              ],
                            ),
                          );
                        }).toList(),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 6),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: sortMode != 'name_asc'
                                  ? p.accent.withValues(alpha: 0.6)
                                  : p.border,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.sort_rounded,
                                size: 14,
                                color:
                                    sortMode != 'name_asc' ? p.accent : p.text,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                _dirSortShortLabel(sortMode),
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color:
                                      sortMode != 'name_asc' ? p.accent : p.text,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  );
                },
              ),
              const SizedBox(width: 8),
              Builder(
                builder: (_) {
                  if (!_favoritePathsLoaded) {
                    unawaited(loadFavoritePaths());
                  }
                  return ValueListenableBuilder<List<Map<String, dynamic>>>(
                    valueListenable: favoritePathsNotifier,
                    builder: (ctx, __, ___) {
                      final alreadyFav = isPathFavorited(cwd);
                      final label = _CodeFilePreviewSheetState._basename(cwd);
                      return OutlinedButton.icon(
                        onPressed: () {
                          HapticFeedback.selectionClick();
                          unawaited(() async {
                            if (alreadyFav) {
                              await removeFavoritePath(cwd);
                            } else {
                              await addFavoritePath(cwd);
                            }
                            if (context.mounted) {
                              ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                                SnackBar(
                                  content: Text(
                                    alreadyFav
                                        ? '已从收藏移除：$label'
                                        : '已添加到收藏：$label',
                                  ),
                                  duration:
                                      const Duration(milliseconds: 1100),
                                ),
                              );
                            }
                          }());
                        },
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 6),
                          side: BorderSide(
                            color: alreadyFav
                                ? p.accent.withValues(alpha: 0.6)
                                : p.border,
                          ),
                        ),
                        icon: Icon(
                          alreadyFav
                              ? Icons.check_rounded
                              : Icons.bookmark_add_outlined,
                          size: 14,
                          color: alreadyFav ? p.accent : p.text,
                        ),
                        label: Text(
                          alreadyFav ? '已收藏' : '收藏',
                          style: TextStyle(
                            fontSize: 12,
                            color: alreadyFav ? p.accent : p.text,
                          ),
                        ),
                      );
                    },
                  );
                },
              ),
              const SizedBox(width: 8),
              if (globalOpenStaticMiniAppHandler != null) ...[
                OutlinedButton.icon(
                  onPressed: () {
                    final handler = globalOpenStaticMiniAppHandler;
                    if (handler == null) return;
                    final label = _CodeFilePreviewSheetState._basename(cwd);
                    Navigator.of(context).pop();
                    unawaited(handler(cwd, name: label, pin: false));
                  },
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    side: BorderSide(color: p.accent.withValues(alpha: 0.5)),
                  ),
                  icon: Icon(Icons.apps_rounded, size: 14, color: p.accent),
                  label: Text(
                    '小程序运行',
                    style: TextStyle(fontSize: 12, color: p.accent),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              FilledButton.icon(
                onPressed: state._quoteToChat,
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  backgroundColor: p.accent,
                  foregroundColor: Colors.white,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                ),
                icon: const Icon(Icons.send_rounded, size: 14),
                label: const Text('引用路径', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ),
      ),
      const SizedBox(width: 8),
      Text(
        '${entries.length} 项${truncated ? '+' : ''}',
        style: TextStyle(fontSize: 11, color: p.muted),
      ),
    ],
  );
}

Widget _buildDirBody(
  BuildContext context,
  _CodeFilePreviewSheetState state,
  VibePalette p,
  void Function(VoidCallback) applyState,
) {
  final dirState = _dirBrowserStateExpando[state] ?? const <String, dynamic>{};
  final cwd = (dirState['cwd'] as String?) ?? state._resolvedPath;
  final entries = _parseDirEntries(dirState['entries']);

  if (entries.isEmpty) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.folder_off_outlined, size: 34, color: p.muted),
          const SizedBox(height: 8),
          Text('该目录为空', style: TextStyle(fontSize: 13, color: p.muted)),
        ],
      ),
    );
  }

  if (!_dirPreviewSortLoaded) {
    unawaited(loadDirPreviewSortMode());
  }

  return ValueListenableBuilder<String>(
    valueListenable: dirPreviewSortNotifier,
    builder: (_, sortMode, __) {
      final sortedEntries = sortDirEntries(entries, sortMode);
      return ListView.separated(
        controller: state._vScrollCtrl,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        itemCount: sortedEntries.length,
        separatorBuilder: (_, __) => const SizedBox(height: 6),
        itemBuilder: (ctx, idx) {
          final entry = sortedEntries[idx];
          final name = (entry['name'] as String?) ?? '';
          final entryPath = (entry['path'] as String?) ?? '';
          final isDir = entry['is_dir'] == true;
          final iconColor = _dirEntryColor(p, entry);
          return Material(
            color: p.panel,
            borderRadius: BorderRadius.circular(12),
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () {
                if (entryPath.isEmpty) return;
                if (isDir) {
                  unawaited(_fetchDirectoryListing(
                    state,
                    entryPath,
                    pushHistory: true,
                    applyState: applyState,
                  ));
                } else {
                  unawaited(openCodeFilePreviewSheet(
                    context,
                    hostHttpBase: state.widget.hostHttpBase,
                    hostToken: state.widget.hostToken,
                    tlsCertSha256: state.widget.tlsCertSha256,
                    rawPath: entryPath,
                    baseDir: cwd,
                    onQuoteToChat: state.widget.onQuoteToChat,
                  ));
                }
              },
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: p.border),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: iconColor.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(9),
                      ),
                      child: Icon(_dirEntryIcon(entry), size: 19, color: iconColor),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight:
                                  isDir ? FontWeight.w700 : FontWeight.w600,
                              color: p.text,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _dirEntrySubtitle(entry),
                            style: TextStyle(fontSize: 11, color: p.muted),
                          ),
                        ],
                      ),
                    ),
                    Icon(Icons.chevron_right_rounded, size: 18, color: p.muted),
                  ],
                ),
              ),
            ),
          );
        },
      );
    },
  );
}

final Expando<int> _binaryFileSizeExpando = Expando<int>('binary_file_size');

int? _parseMediaTotalSize(HttpClientResponse resp) {
  final contentRange = resp.headers.value('content-range')?.trim() ?? '';
  if (contentRange.isNotEmpty) {
    final m = RegExp(r'^bytes\s+(?:\d+-\d+|\*)/(\d+)$', caseSensitive: false)
        .firstMatch(contentRange);
    if (m != null) {
      final parsed = int.tryParse(m.group(1)!);
      if (parsed != null && parsed >= 0) return parsed;
    }
  }
  final len = resp.contentLength;
  return len >= 0 ? len : null;
}

Future<void> _fetchBinaryMetaPreview(
  _CodeFilePreviewSheetState state,
  String base,
  void Function(VoidCallback) applyState,
) async {
  _binaryFileSizeExpando[state] = null;
  final token = state.widget.hostToken.trim();
  final candidates = state._candidateMediaPaths();
  final client = createPinnedHttpClient(
    pinnedCertSha256: state.widget.tlsCertSha256,
    connectionTimeout: const Duration(seconds: 8),
  );

  try {
    String? lastErr;
    for (int i = 0; i < candidates.length; i++) {
      final (candPath, baseDir) = candidates[i];
      final baseUri = state._buildMediaUri(
        base,
        candPath,
        baseDir: baseDir,
        includeTokenQuery: true,
      );
      final qp = Map<String, String>.from(baseUri.queryParameters)
        ..['raw'] = '1';
      final uri = baseUri.replace(queryParameters: qp);

      final headReq = await client.headUrl(uri);
      applyAuthHeaders(headReq, token);
      HttpClientResponse resp =
          await headReq.close().timeout(const Duration(seconds: 10));
      await resp.drain<void>().catchError((_) {});

      if (resp.statusCode == 405) {
        final getReq = await client.getUrl(uri);
        applyAuthHeaders(getReq, token);
        getReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
        resp = await getReq.close().timeout(const Duration(seconds: 10));
        await resp.drain<void>().catchError((_) {});
      }

      if (!state.mounted) return;

      if (resp.statusCode == 200 ||
          resp.statusCode == 206 ||
          resp.statusCode == 416) {
        _binaryFileSizeExpando[state] = _parseMediaTotalSize(resp);
        applyState(() {
          state._loading = false;
          state._error = null;
          state._isBinaryFile = true;
          state._resolvedPath = candPath;
          state._fileName = _CodeFilePreviewSheetState._basename(candPath);
        });
        return;
      }

      if (resp.statusCode == 404) {
        if (i + 1 < candidates.length) {
          continue;
        }
        lastErr =
            '文件不存在：$candPath\n该文件可能尚未生成、已被移动或仅为示例路径 (HTTP 404)';
        break;
      }
      if (resp.statusCode == 403) {
        lastErr = '主机拒绝访问受保护路径 (HTTP 403)';
        break;
      }
      if (resp.statusCode == 401) {
        lastErr = '未授权：主机令牌无效 (HTTP 401)';
        break;
      }
      lastErr = '无法访问该文件 (HTTP ${resp.statusCode})';
      break;
    }

    if (!state.mounted) return;
    applyState(() {
      state._loading = false;
      state._error = lastErr ?? '无法访问该文件';
    });
  } on TimeoutException {
    if (!state.mounted) return;
    applyState(() {
      state._loading = false;
      state._error = '检查文件超时，请检查主机连接';
    });
  } on SocketException catch (e) {
    if (!state.mounted) return;
    applyState(() {
      state._loading = false;
      state._error = '无法连接到主机: ${e.message}';
    });
  } catch (e) {
    if (!state.mounted) return;
    applyState(() {
      state._loading = false;
      state._error = '加载文件失败: $e';
    });
  } finally {
    client.close(force: true);
  }
}

const String _kFavoritePathsPrefsKey = 'vh_favorite_paths_v1';
final ValueNotifier<List<Map<String, dynamic>>> favoritePathsNotifier =
    ValueNotifier<List<Map<String, dynamic>>>(const []);
bool _favoritePathsLoaded = false;
String? _activeChatFavoriteBaseDir;
String _activeFavHostHttpBase = '';
String _activeFavHostToken = '';
String _activeFavTlsCertSha256 = '';
String _activeFavHostKey = '';
int _favSyncSeq = 0;

String _favHostKeyFromBase(String base) {
  final uri = Uri.tryParse(base.trim());
  if (uri == null || uri.host.isEmpty) return '';
  final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
  return '${uri.host}_$port'.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
}

String _favPrefsKeyForCurrentHost() {
  return _activeFavHostKey.isEmpty
      ? _kFavoritePathsPrefsKey
      : 'vh_favorite_paths_host_$_activeFavHostKey';
}

String _favMigratedKeyForHost(String hostKey) =>
    'vh_fav_migrated_host_$hostKey';

void setActiveChatFavoriteBaseDir(String? dir) {
  final trimmed = dir?.trim() ?? '';
  _activeChatFavoriteBaseDir = trimmed.isNotEmpty ? trimmed : null;
}

void setActiveChatFavoriteHost({
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
}) {
  final base = hostHttpBase.trim().replaceFirst(RegExp(r'/+$'), '');
  final tok = hostToken.trim();
  final tls = tlsCertSha256.trim();
  if (base == _activeFavHostHttpBase &&
      tok == _activeFavHostToken &&
      tls == _activeFavTlsCertSha256) {
    return;
  }
  _activeFavHostHttpBase = base;
  _activeFavHostToken = tok;
  _activeFavTlsCertSha256 = tls;
  _activeFavHostKey = _favHostKeyFromBase(base);
  _favoritePathsLoaded = false;
  if (base.isNotEmpty) {
    unawaited(
      syncFavoritePathsFromHost(
        hostHttpBase: base,
        hostToken: tok,
        tlsCertSha256: tls,
      ),
    );
  }
}

String normalizeFavoritePath(String rawTarget, {String? baseDir}) {
  final parsed = parseFileLinkTarget(rawTarget);
  String p = parsed.path.trim();
  if (p.isEmpty) return '';
  final effectiveBase =
      (baseDir != null && baseDir.trim().isNotEmpty) ? baseDir.trim() : _activeChatFavoriteBaseDir;
  if (effectiveBase != null &&
      effectiveBase.isNotEmpty &&
      _CodeFilePreviewSheetState._isRelativePath(p)) {
    p = _CodeFilePreviewSheetState._joinBaseDir(effectiveBase, p);
  }
  if (!RegExp(r'^[A-Za-z]:[/\\]?$').hasMatch(p)) {
    while (p.length > 1 && (p.endsWith('/') || p.endsWith('\\'))) {
      p = p.substring(0, p.length - 1);
    }
  }
  return p;
}

List<Map<String, dynamic>> _normalizeFavoriteItemsList(dynamic rawList) {
  final items = <Map<String, dynamic>>[];
  if (rawList is! List) return items;
  final seen = <String>{};
  for (final entry in rawList) {
    if (entry is! Map) continue;
    final map = Map<String, dynamic>.from(entry);
    final entryBase = ((map['base_dir'] as String?) ?? '').trim();
    final rawEntryPath = (map['path'] as String?) ?? '';
    final p = normalizeFavoritePath(
      rawEntryPath,
      baseDir: entryBase.isNotEmpty ? entryBase : null,
    );
    if (p.isEmpty || !seen.add(p)) continue;
    final rawLabel = ((map['label'] as String?) ?? '').trim();
    final baseName = _CodeFilePreviewSheetState._basename(p);
    final decodedLabel = rawLabel.isNotEmpty
        ? _decodePercentEncodedPath(rawLabel)
        : baseName;
    final finalLabel = decodedLabel.isNotEmpty ? decodedLabel : baseName;
    items.add(<String, dynamic>{
      'path': p,
      'label': finalLabel,
      'base_dir': entryBase,
      'added_at': (map['added_at'] is num)
          ? (map['added_at'] as num).toInt()
          : 0,
    });
  }
  return items;
}

Future<List<Map<String, dynamic>>> loadFavoritePaths({bool force = false}) async {
  if (!force && _favoritePathsLoaded) {
    return favoritePathsNotifier.value;
  }
  try {
    final prefs = await SharedPreferences.getInstance();
    final hostKey = _activeFavHostKey;
    final prefsKey = _favPrefsKeyForCurrentHost();
    String? raw = prefs.getString(prefsKey);
    if (raw == null &&
        hostKey.isNotEmpty &&
        prefs.getBool(_favMigratedKeyForHost(hostKey)) != true) {
      raw = prefs.getString(_kFavoritePathsPrefsKey);
    }
    final items = <Map<String, dynamic>>[];
    bool needsPersist = false;
    if (raw != null && raw.trim().isNotEmpty) {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        final seen = <String>{};
        for (final entry in decoded) {
          if (entry is! Map) continue;
          final map = Map<String, dynamic>.from(entry);
          final entryBase = ((map['base_dir'] as String?) ?? '').trim();
          final rawEntryPath = (map['path'] as String?) ?? '';
          final p = normalizeFavoritePath(
            rawEntryPath,
            baseDir: entryBase.isNotEmpty ? entryBase : null,
          );
          if (p.isEmpty || !seen.add(p)) {
            if (rawEntryPath.isNotEmpty) needsPersist = true;
            continue;
          }
          final rawLabel = ((map['label'] as String?) ?? '').trim();
          final baseName = _CodeFilePreviewSheetState._basename(p);
          final decodedLabel = rawLabel.isNotEmpty
              ? _decodePercentEncodedPath(rawLabel)
              : baseName;
          final finalLabel =
              decodedLabel.isNotEmpty ? decodedLabel : baseName;
          if (p != rawEntryPath || finalLabel != rawLabel) {
            needsPersist = true;
          }
          items.add(<String, dynamic>{
            'path': p,
            'label': finalLabel,
            'base_dir': entryBase,
            'added_at': (map['added_at'] is num)
                ? (map['added_at'] as num).toInt()
                : 0,
          });
        }
      }
    }
    _favoritePathsLoaded = true;
    final snapshot = List<Map<String, dynamic>>.unmodifiable(items);
    favoritePathsNotifier.value = snapshot;
    if (needsPersist) {
      await prefs.setString(prefsKey, jsonEncode(snapshot));
    }
    return favoritePathsNotifier.value;
  } catch (_) {
    _favoritePathsLoaded = true;
    return favoritePathsNotifier.value;
  }
}

Future<void> _saveFavoritePaths(List<Map<String, dynamic>> items) async {
  final snapshot = List<Map<String, dynamic>>.unmodifiable(items);
  favoritePathsNotifier.value = snapshot;
  _favoritePathsLoaded = true;
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_favPrefsKeyForCurrentHost(), jsonEncode(snapshot));
  } catch (_) {}
}

Future<List<Map<String, dynamic>>?> _pushFavoriteItemToHost(
  String base,
  String token,
  String tls,
  Map<String, dynamic> item,
) async {
  final client = createPinnedHttpClient(
    pinnedCertSha256: tls,
    connectionTimeout: const Duration(seconds: 5),
  );
  try {
    final uri = Uri.parse('$base/api/files/favorites').replace(
      queryParameters: <String, String>{
        if (token.isNotEmpty) 'token': token,
      },
    );
    final req = await client.postUrl(uri);
    applyAuthHeaders(req, token);
    req.headers.contentType = ContentType.json;
    req.write(
      jsonEncode(<String, dynamic>{
        'path': item['path'],
        'label': item['label'],
        'base_dir': item['base_dir'] ?? '',
        'added_at': item['added_at'] ?? 0,
      }),
    );
    final resp = await req.close().timeout(const Duration(seconds: 6));
    final bodyStr = await utf8.decoder
        .bind(resp)
        .join()
        .timeout(const Duration(seconds: 6));
    if (resp.statusCode == 200) {
      final parsed = jsonDecode(bodyStr);
      if (parsed is Map && parsed['ok'] == true && parsed['data'] is Map) {
        final data = Map<String, dynamic>.from(parsed['data'] as Map);
        return _normalizeFavoriteItemsList(data['items']);
      }
    }
  } catch (_) {
  } finally {
    client.close(force: true);
  }
  return null;
}

Future<List<Map<String, dynamic>>> syncFavoritePathsFromHost({
  String? hostHttpBase,
  String? hostToken,
  String? tlsCertSha256,
}) async {
  final base = (hostHttpBase ?? _activeFavHostHttpBase)
      .trim()
      .replaceFirst(RegExp(r'/+$'), '');
  final token = (hostToken ?? _activeFavHostToken).trim();
  final tls = (tlsCertSha256 ?? _activeFavTlsCertSha256).trim();
  final hostKey =
      base.isNotEmpty ? _favHostKeyFromBase(base) : _activeFavHostKey;
  if (base.isNotEmpty && _activeFavHostHttpBase.isEmpty) {
    _activeFavHostHttpBase = base;
    _activeFavHostToken = token;
    _activeFavTlsCertSha256 = tls;
    _activeFavHostKey = hostKey;
  }

  final seq = ++_favSyncSeq;
  await loadFavoritePaths(force: true);
  if (base.isEmpty) {
    return favoritePathsNotifier.value;
  }

  final client = createPinnedHttpClient(
    pinnedCertSha256: tls,
    connectionTimeout: const Duration(seconds: 5),
  );
  try {
    final uri = Uri.parse('$base/api/files/favorites').replace(
      queryParameters: <String, String>{
        if (token.isNotEmpty) 'token': token,
      },
    );
    final req = await client.getUrl(uri);
    applyAuthHeaders(req, token);
    final resp = await req.close().timeout(const Duration(seconds: 6));
    final bodyStr = await utf8.decoder
        .bind(resp)
        .join()
        .timeout(const Duration(seconds: 6));
    if (seq != _favSyncSeq) {
      return favoritePathsNotifier.value;
    }
    if (resp.statusCode == 200) {
      final decoded = jsonDecode(bodyStr);
      if (decoded is Map && decoded['ok'] == true && decoded['data'] is Map) {
        final data = Map<String, dynamic>.from(decoded['data'] as Map);
        var authoritative = _normalizeFavoriteItemsList(data['items']);
        final prefs = await SharedPreferences.getInstance();
        final migrated = hostKey.isEmpty ||
            (prefs.getBool(_favMigratedKeyForHost(hostKey)) == true);
        if (authoritative.isEmpty && !migrated) {
          final seen = <String>{};
          final toMigrate = <Map<String, dynamic>>[];
          final rawLegacy = prefs.getString(_kFavoritePathsPrefsKey);
          if (rawLegacy != null && rawLegacy.trim().isNotEmpty) {
            try {
              for (final item
                  in _normalizeFavoriteItemsList(jsonDecode(rawLegacy))) {
                final p = (item['path'] as String?) ?? '';
                if (p.isNotEmpty && seen.add(p)) {
                  toMigrate.add(item);
                }
              }
            } catch (_) {}
          }
          for (final item in favoritePathsNotifier.value) {
            final p = (item['path'] as String?) ?? '';
            if (p.isNotEmpty && seen.add(p)) {
              toMigrate.add(item);
            }
          }
          for (final item in toMigrate.reversed) {
            final updated = await _pushFavoriteItemToHost(base, token, tls, item);
            if (seq != _favSyncSeq) {
              return favoritePathsNotifier.value;
            }
            if (updated != null) {
              authoritative = updated;
            }
          }
        }
        if (hostKey.isNotEmpty && !migrated) {
          await prefs.setBool(_favMigratedKeyForHost(hostKey), true);
        }
        if (seq != _favSyncSeq) {
          return favoritePathsNotifier.value;
        }
        await _saveFavoritePaths(authoritative);
      }
    }
  } catch (_) {
  } finally {
    client.close(force: true);
  }
  return favoritePathsNotifier.value;
}

bool isPathFavorited(String rawPath, {String? baseDir}) {
  final norm = normalizeFavoritePath(rawPath, baseDir: baseDir);
  if (norm.isEmpty) return false;
  for (final item in favoritePathsNotifier.value) {
    if ((item['path'] as String?) == norm) return true;
  }
  return false;
}

Future<bool> addFavoritePath(String rawPath, {String? baseDir}) async {
  await loadFavoritePaths();
  final norm = normalizeFavoritePath(rawPath, baseDir: baseDir);
  if (norm.isEmpty) return false;
  for (final item in favoritePathsNotifier.value) {
    if ((item['path'] as String?) == norm) return false;
  }
  final effectiveBase =
      (baseDir != null && baseDir.trim().isNotEmpty) ? baseDir.trim() : (_activeChatFavoriteBaseDir ?? '');
  final newItem = <String, dynamic>{
    'path': norm,
    'label': _CodeFilePreviewSheetState._basename(norm),
    'base_dir': effectiveBase,
    'added_at': DateTime.now().millisecondsSinceEpoch,
  };
  final next = <Map<String, dynamic>>[
    newItem,
    ...favoritePathsNotifier.value,
  ];
  await _saveFavoritePaths(next);

  final base = _activeFavHostHttpBase;
  if (base.isNotEmpty) {
    final synced = await _pushFavoriteItemToHost(
      base,
      _activeFavHostToken,
      _activeFavTlsCertSha256,
      newItem,
    );
    if (synced != null && _activeFavHostHttpBase == base) {
      await _saveFavoritePaths(synced);
    }
  }
  return true;
}

Future<void> removeFavoritePath(String rawPath, {String? baseDir}) async {
  await loadFavoritePaths();
  final rawTrim = rawPath.trim();
  final norm = normalizeFavoritePath(rawPath, baseDir: baseDir);
  final next = favoritePathsNotifier.value
      .where((item) {
        final p = (item['path'] as String?) ?? '';
        return p != rawTrim && (norm.isEmpty || p != norm);
      })
      .toList();
  await _saveFavoritePaths(next);

  final base = _activeFavHostHttpBase;
  final deleteTarget = norm.isNotEmpty ? norm : rawTrim;
  if (base.isNotEmpty && deleteTarget.isNotEmpty) {
    final client = createPinnedHttpClient(
      pinnedCertSha256: _activeFavTlsCertSha256,
      connectionTimeout: const Duration(seconds: 5),
    );
    try {
      final token = _activeFavHostToken;
      final uri = Uri.parse('$base/api/files/favorites').replace(
        queryParameters: <String, String>{
          'path': deleteTarget,
          if (baseDir != null && baseDir.trim().isNotEmpty)
            'base_dir': baseDir.trim(),
          if (token.isNotEmpty) 'token': token,
        },
      );
      final req = await client.deleteUrl(uri);
      applyAuthHeaders(req, token);
      final resp = await req.close().timeout(const Duration(seconds: 6));
      final bodyStr = await utf8.decoder
          .bind(resp)
          .join()
          .timeout(const Duration(seconds: 6));
      if (resp.statusCode == 200 && _activeFavHostHttpBase == base) {
        final parsed = jsonDecode(bodyStr);
        if (parsed is Map && parsed['ok'] == true && parsed['data'] is Map) {
          final data = Map<String, dynamic>.from(parsed['data'] as Map);
          await _saveFavoritePaths(_normalizeFavoriteItemsList(data['items']));
        }
      }
    } catch (_) {
    } finally {
      client.close(force: true);
    }
  }
}

IconData _favoritePathIcon(String path) {
  final ext = _CodeFilePreviewSheetState._extensionOf(path);
  if (ext.isEmpty) return Icons.folder_rounded;
  if (isImagePreviewExt(ext)) return Icons.image_rounded;
  if (isMediaPlayableExt(ext)) return Icons.play_circle_fill_rounded;
  if (isCodeHighlightExt(ext)) return Icons.code_rounded;
  if (kPreviewBinaryExts.contains(ext)) return Icons.folder_zip_rounded;
  return Icons.description_outlined;
}

Future<void> openFavoritePathsSheet(
  BuildContext context, {
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
  String? currentProjectPath,
  ValueChanged<String>? onQuoteToChat,
}) async {
  setActiveChatFavoriteHost(
    hostHttpBase: hostHttpBase,
    hostToken: hostToken,
    tlsCertSha256: tlsCertSha256,
  );
  unawaited(
    syncFavoritePathsFromHost(
      hostHttpBase: hostHttpBase,
      hostToken: hostToken,
      tlsCertSha256: tlsCertSha256,
    ),
  );
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (sheetCtx) {
      final p = VibeTheme.paletteOf(sheetCtx);
      return FractionallySizedBox(
        heightFactor: 0.72,
        child: Container(
          decoration: BoxDecoration(
            color: p.bg,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
            border: Border.all(color: p.border),
          ),
          child: ValueListenableBuilder<List<Map<String, dynamic>>>(
            valueListenable: favoritePathsNotifier,
            builder: (ctx, items, _) {
              final curProj = currentProjectPath?.trim() ?? '';
              final canQuickAddProj =
                  curProj.isNotEmpty && !isPathFavorited(curProj);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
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
                  Container(
                    padding: const EdgeInsets.fromLTRB(14, 4, 10, 10),
                    decoration: BoxDecoration(
                      border: Border(bottom: BorderSide(color: p.border)),
                    ),
                    child: Row(
                      children: [
                        Icon(Icons.folder_open_rounded,
                            size: 19, color: p.accent),
                        const SizedBox(width: 8),
                        Text(
                          '收藏夹',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            color: p.text,
                          ),
                        ),
                        const SizedBox(width: 7),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 7, vertical: 1.5),
                          decoration: BoxDecoration(
                            color: p.accent.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            '${items.length}',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: p.accent,
                            ),
                          ),
                        ),
                        const Spacer(),
                        if (canQuickAddProj)
                          Flexible(
                            child: TextButton.icon(
                              onPressed: () {
                                HapticFeedback.selectionClick();
                                unawaited(() async {
                                  await addFavoritePath(curProj);
                                  if (context.mounted) {
                                    ScaffoldMessenger.maybeOf(context)
                                        ?.showSnackBar(
                                      SnackBar(
                                        content: Text(
                                          '已收藏项目目录：${_CodeFilePreviewSheetState._basename(curProj)}',
                                        ),
                                        duration:
                                            const Duration(milliseconds: 1200),
                                      ),
                                    );
                                  }
                                }());
                              },
                              icon: Icon(Icons.bookmark_add_outlined,
                                  size: 15, color: p.accent),
                              label: Text(
                                '收藏当前项目目录',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: p.accent,
                                ),
                              ),
                            ),
                          ),
                        if (hostHttpBase.trim().isNotEmpty)
                          IconButton(
                            tooltip: '同步收藏',
                            visualDensity: VisualDensity.compact,
                            onPressed: () {
                              HapticFeedback.selectionClick();
                              unawaited(() async {
                                await syncFavoritePathsFromHost(
                                  hostHttpBase: hostHttpBase,
                                  hostToken: hostToken,
                                  tlsCertSha256: tlsCertSha256,
                                );
                                if (context.mounted) {
                                  ScaffoldMessenger.maybeOf(context)
                                      ?.showSnackBar(
                                    const SnackBar(
                                      content: Text('已从主机同步收藏夹'),
                                      duration: Duration(milliseconds: 1000),
                                    ),
                                  );
                                }
                              }());
                            },
                            icon: Icon(Icons.refresh_rounded,
                                size: 19, color: p.muted),
                          ),
                        IconButton(
                          tooltip: '关闭',
                          visualDensity: VisualDensity.compact,
                          onPressed: () => Navigator.of(sheetCtx).pop(),
                          icon: Icon(Icons.close_rounded,
                              size: 20, color: p.muted),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: items.isEmpty
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(24),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.folder_off_outlined,
                                      size: 36, color: p.muted),
                                  const SizedBox(height: 10),
                                  Text(
                                    '暂无收藏的路径',
                                    style: TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w600,
                                      color: p.text,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    '在对话中长按任意目录或文件路径，即可添加到收藏夹快速打开',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: p.muted,
                                      height: 1.45,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 10),
                            itemCount: items.length,
                            separatorBuilder: (_, __) =>
                                const SizedBox(height: 7),
                            itemBuilder: (_, idx) {
                              final item = items[idx];
                              final path = (item['path'] as String?) ?? '';
                              final label = ((item['label'] as String?) ?? '')
                                      .trim()
                                      .isNotEmpty
                                  ? (item['label'] as String).trim()
                                  : _CodeFilePreviewSheetState._basename(path);
                              final itemBaseDir =
                                  ((item['base_dir'] as String?) ?? '').trim();
                              return Material(
                                color: p.panel,
                                borderRadius: BorderRadius.circular(12),
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(12),
                                  onTap: () {
                                    Navigator.of(sheetCtx).pop();
                                    if (!context.mounted) return;
                                    unawaited(
                                      openCodeFilePreviewSheet(
                                        context,
                                        hostHttpBase: hostHttpBase,
                                        hostToken: hostToken,
                                        tlsCertSha256: tlsCertSha256,
                                        rawPath: path,
                                        baseDir: itemBaseDir.isNotEmpty
                                            ? itemBaseDir
                                            : null,
                                        onQuoteToChat: onQuoteToChat,
                                      ),
                                    );
                                  },
                                  child: Container(
                                    padding: const EdgeInsets.fromLTRB(
                                        12, 9, 6, 9),
                                    decoration: BoxDecoration(
                                      borderRadius: BorderRadius.circular(12),
                                      border: Border.all(color: p.border),
                                    ),
                                    child: Row(
                                      children: [
                                        Container(
                                          width: 34,
                                          height: 34,
                                          decoration: BoxDecoration(
                                            color:
                                                p.accent.withValues(alpha: 0.14),
                                            borderRadius:
                                                BorderRadius.circular(9),
                                          ),
                                          child: Icon(
                                            _favoritePathIcon(path),
                                            size: 18,
                                            color: p.accent,
                                          ),
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                label,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 13.5,
                                                  fontWeight: FontWeight.w700,
                                                  color: p.text,
                                                ),
                                              ),
                                              const SizedBox(height: 2),
                                              Text(
                                                path,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  fontFamily: 'monospace',
                                                  color: p.muted,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                        IconButton(
                                          key: ValueKey('vh_fav_delete_$path'),
                                          tooltip: '删除收藏',
                                          visualDensity: VisualDensity.compact,
                                          onPressed: () {
                                            HapticFeedback.lightImpact();
                                            unawaited(removeFavoritePath(path));
                                            if (context.mounted) {
                                              ScaffoldMessenger.maybeOf(context)
                                                  ?.showSnackBar(
                                                SnackBar(
                                                  content:
                                                      Text('已删除收藏：$label'),
                                                  duration: const Duration(
                                                      milliseconds: 1100),
                                                ),
                                              );
                                            }
                                          },
                                          icon: Icon(
                                            Icons.delete_outline_rounded,
                                            size: 18,
                                            color: p.danger,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                  ),
                ],
              );
            },
          ),
        ),
      );
    },
  );
}

Future<void> showChatPathLongPressSheet(
  BuildContext context, {
  required String rawTarget,
  String? baseDir,
  VoidCallback? onOpen,
}) async {
  if (!_favoritePathsLoaded) {
    await loadFavoritePaths();
  }
  final norm = normalizeFavoritePath(rawTarget, baseDir: baseDir);
  if (norm.isEmpty || !context.mounted) return;
  final label = _CodeFilePreviewSheetState._basename(norm);
  final alreadyFav = isPathFavorited(norm);
  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    builder: (sheetCtx) {
      final p = VibeTheme.paletteOf(sheetCtx);
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          child: Material(
            color: p.panel,
            borderRadius: BorderRadius.circular(18),
            clipBehavior: Clip.antiAlias,
            child: Container(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: p.border),
              ),
              child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(_favoritePathIcon(norm), size: 17, color: p.accent),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      norm,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontFamily: 'monospace',
                        color: p.muted,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              ListTile(
                dense: true,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                leading: Icon(
                  alreadyFav
                      ? Icons.delete_outline_rounded
                      : Icons.bookmark_add_rounded,
                  color: alreadyFav ? p.danger : p.accent,
                ),
                title: Text(
                  alreadyFav ? '移出收藏夹' : '添加到收藏',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: alreadyFav ? p.danger : p.text,
                  ),
                ),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  unawaited(() async {
                    if (alreadyFav) {
                      await removeFavoritePath(norm, baseDir: baseDir);
                    } else {
                      await addFavoritePath(norm, baseDir: baseDir);
                    }
                    if (context.mounted) {
                      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                        SnackBar(
                          content: Text(
                            alreadyFav ? '已从收藏移除：$label' : '已添加到收藏：$label',
                          ),
                          duration: const Duration(milliseconds: 1200),
                        ),
                      );
                    }
                  }());
                },
              ),
              if (onOpen != null)
                ListTile(
                  dense: true,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                  leading: Icon(Icons.folder_open_rounded, color: p.text),
                  title: Text(
                    '打开预览 / 浏览目录',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: p.text,
                    ),
                  ),
                  onTap: () {
                    Navigator.of(sheetCtx).pop();
                    onOpen();
                  },
                ),
              ListTile(
                dense: true,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                leading: Icon(Icons.copy_rounded, color: p.text),
                title: Text(
                  '复制路径',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: p.text,
                  ),
                ),
                onTap: () {
                  Clipboard.setData(ClipboardData(text: norm));
                  Navigator.of(sheetCtx).pop();
                  if (context.mounted) {
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      const SnackBar(
                        content: Text('已复制路径'),
                        duration: Duration(milliseconds: 1000),
                      ),
                    );
                  }
                },
              ),
            ],
              ),
            ),
          ),
        ),
      );
    },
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
  static const int _maxImagePreviewBytes = 32 * 1024 * 1024;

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
  Uint8List? _imageBytes;
  bool _isBinaryFile = false;
  bool _downloading = false;
  final TransformationController _zoomCtrl = TransformationController();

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
    _zoomCtrl.dispose();
    super.dispose();
  }

  static String _basename(String path) {
    final segs = path.split(RegExp(r'[\\/]')).where((e) => e.isNotEmpty).toList();
    return segs.isEmpty ? path : segs.last;
  }

  static final RegExp _winDriveRe = RegExp(r'^[A-Za-z]:[/\\]');

  static String _extensionOf(String name) {
    final dot = name.lastIndexOf('.');
    if (dot < 0 || dot + 1 >= name.length) return '';
    return name.substring(dot + 1).toLowerCase();
  }

  static bool _isRelativePath(String path) {
    final p = path.trim();
    if (p.isEmpty) return false;
    return !p.startsWith('/') &&
        !p.startsWith('~') &&
        !p.startsWith(r'\\') &&
        !_winDriveRe.hasMatch(p);
  }

  static String _joinBaseDir(String baseDir, String relPath) {
    final sep = baseDir.contains('\\') && !baseDir.contains('/') ? '\\' : '/';
    final b = baseDir.trim().replaceAll(RegExp(r'[/\\]+$'), '');
    final r = relPath.trim().replaceFirst(RegExp(r'^\.(?:[/\\])'), '');
    if (b.isEmpty) return r;
    if (r.isEmpty) return b;
    return '$b$sep$r';
  }

  List<(String, String?)> _candidateMediaPaths() {
    final raw = widget.filePath.trim();
    final baseDir = widget.baseDir?.trim();
    if (baseDir != null && baseDir.isNotEmpty && _isRelativePath(raw)) {
      return [
        (_joinBaseDir(baseDir, raw), baseDir),
        (raw, baseDir),
      ];
    }
    return [(raw, (baseDir != null && baseDir.isNotEmpty) ? baseDir : null)];
  }

  Uri _buildMediaUri(
    String base,
    String targetPath, {
    String? baseDir,
    bool download = false,
    bool includeTokenQuery = false,
  }) {
    final token = widget.hostToken.trim();
    final query = <String, String>{
      'path': targetPath,
      if (baseDir != null && baseDir.isNotEmpty) 'base_dir': baseDir,
      if (download) 'download': '1',
      if (includeTokenQuery && token.isNotEmpty) 'token': token,
    };
    return Uri.parse('$base/api/media').replace(queryParameters: query);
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
      _imageBytes = null;
      _isBinaryFile = false;
      _zoomCtrl.value = Matrix4.identity();
    });

    final base = widget.hostHttpBase.trim().replaceFirst(RegExp(r'/+$'), '');
    if (base.isEmpty || widget.filePath.trim().isEmpty) {
      setState(() {
        _loading = false;
        _error = base.isEmpty ? '尚未连接主机，无法预览文件' : '文件路径无效';
      });
      return;
    }

    final existingDirCwd = _dirBrowserStateExpando[this]?['cwd'] as String?;
    if (existingDirCwd != null && existingDirCwd.trim().isNotEmpty) {
      await _fetchDirectoryListing(
        this,
        existingDirCwd,
        pushHistory: false,
        applyState: (fn) {
          if (mounted) setState(fn);
        },
      );
      return;
    }

    final ext = _extensionOf(widget.filePath);
    if (isImagePreviewExt(ext)) {
      await _fetchImagePreview(base);
      return;
    }

    if (isKnownBinaryExt(ext)) {
      await _fetchBinaryMetaPreview(this, base, (fn) {
        if (mounted) setState(fn);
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
        if (data['is_dir'] == true) {
          final cwd = ((data['path'] as String?) ?? widget.filePath).trim();
          final parent = ((data['parent'] as String?) ?? '').trim();
          final entries = _parseDirEntries(data['entries']);
          final truncated = (data['truncated'] as bool?) ?? false;
          final name = (data['name'] as String?)?.trim() ?? '';
          _dirBrowserStateExpando[this] = <String, dynamic>{
            'is_dir': true,
            'cwd': cwd,
            'parent': parent,
            'entries': entries,
            'truncated': truncated,
            'stack': <String>[],
          };
          setState(() {
            _loading = false;
            _error = null;
            _resolvedPath = cwd;
            _fileName = name.isNotEmpty ? name : _basename(cwd);
          });
          return;
        }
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
        if (resp.statusCode == 400 &&
            msg != null &&
            msg.contains('二进制文件')) {
          final fallbackPath = _candidateMediaPaths().first.$1;
          setState(() {
            _loading = false;
            _error = null;
            _isBinaryFile = true;
            _resolvedPath = fallbackPath;
            _fileName = _basename(fallbackPath);
          });
          return;
        }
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

  Future<void> _fetchImagePreview(String base) async {
    final token = widget.hostToken.trim();
    final candidates = _candidateMediaPaths();
    final client = createPinnedHttpClient(
      pinnedCertSha256: widget.tlsCertSha256,
      connectionTimeout: const Duration(seconds: 8),
    );

    try {
      String? lastErr;
      for (int i = 0; i < candidates.length; i++) {
        final (candPath, baseDir) = candidates[i];
        final uri = _buildMediaUri(
          base,
          candPath,
          baseDir: baseDir,
          includeTokenQuery: true,
        );
        final req = await client.getUrl(uri);
        applyAuthHeaders(req, token);
        final resp = await req.close().timeout(const Duration(seconds: 20));

        if (resp.statusCode == 200) {
          if (resp.contentLength > _maxImagePreviewBytes) {
            await resp.drain<void>().catchError((_) {});
            if (!mounted) return;
            setState(() {
              _loading = false;
              _error = null;
              _isBinaryFile = true;
              _resolvedPath = candPath;
              _fileName = _basename(candPath);
            });
            return;
          }
          final builder = BytesBuilder(copy: false);
          int total = 0;
          bool overflow = false;
          await for (final chunk
              in resp.timeout(const Duration(seconds: 20))) {
            total += chunk.length;
            if (total > _maxImagePreviewBytes) {
              overflow = true;
              break;
            }
            builder.add(chunk);
          }
          if (!mounted) return;
          if (overflow) {
            setState(() {
              _loading = false;
              _error = null;
              _isBinaryFile = true;
              _resolvedPath = candPath;
              _fileName = _basename(candPath);
            });
            return;
          }
          final bytes = builder.takeBytes();
          if (bytes.isEmpty) {
            lastErr = '图片文件为空';
            continue;
          }
          setState(() {
            _loading = false;
            _error = null;
            _imageBytes = bytes;
            _resolvedPath = candPath;
            _fileName = _basename(candPath);
          });
          return;
        }

        final errBody = await utf8.decoder
            .bind(resp)
            .join()
            .timeout(const Duration(seconds: 5))
            .catchError((_) => '');
        if (!mounted) return;

        if (resp.statusCode == 404 && i + 1 < candidates.length) {
          continue;
        }

        String? detail;
        try {
          final parsed = jsonDecode(errBody);
          if (parsed is Map) {
            detail = (parsed['message'] ?? parsed['detail'])?.toString().trim();
          }
        } catch (_) {}

        lastErr = switch (resp.statusCode) {
          401 => '未授权：主机令牌无效 (HTTP 401)',
          403 => '主机拒绝访问受保护路径 (HTTP 403)',
          404 => '图片文件不存在 (HTTP 404)',
          _ => (detail != null && detail.isNotEmpty)
              ? detail
              : '加载图片失败 (HTTP ${resp.statusCode})',
        };
      }

      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = lastErr ?? '加载图片失败';
      });
    } on TimeoutException {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '加载图片超时，请检查主机连接';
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
        _error = '加载图片失败: $e';
      });
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _downloadAndOpenFile() async {
    if (_downloading) return;
    final base = widget.hostHttpBase.trim().replaceFirst(RegExp(r'/+$'), '');
    if (base.isEmpty) return;

    final candidates = _candidateMediaPaths();
    final targetPath = _resolvedPath.isNotEmpty
        ? _resolvedPath
        : candidates.first.$1;
    final baseDir = widget.baseDir?.trim();
    final displayName =
        _fileName.isNotEmpty ? _fileName : _basename(targetPath);

    if (kIsWeb || (!Platform.isAndroid && !Platform.isIOS)) {
      final url = _buildMediaUri(
        base,
        targetPath,
        baseDir: (baseDir != null && baseDir.isNotEmpty) ? baseDir : null,
        download: true,
        includeTokenQuery: true,
      );
      final ok = await launchUrl(url, mode: LaunchMode.externalApplication)
          .catchError((_) => false);
      if (!ok && mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('无法打开下载链接')),
        );
      }
      return;
    }

    setState(() => _downloading = true);
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.showSnackBar(
      SnackBar(
        content: Text('正在下载 $displayName…'),
        duration: const Duration(seconds: 2),
      ),
    );

    final client = createPinnedHttpClient(
      pinnedCertSha256: widget.tlsCertSha256,
      connectionTimeout: const Duration(seconds: 8),
    );
    try {
      final docs = await getApplicationDocumentsDirectory();
      final dlDir =
          Directory('${docs.path}${Platform.pathSeparator}Downloads');
      if (!await dlDir.exists()) {
        await dlDir.create(recursive: true);
      }
      final cleaned =
          displayName.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_').trim();
      final safeName = cleaned.isEmpty ? 'download.bin' : cleaned;
      final outFile = File('${dlDir.path}${Platform.pathSeparator}$safeName');

      final cachedBytes = _imageBytes;
      if (cachedBytes != null && cachedBytes.isNotEmpty) {
        await outFile.writeAsBytes(cachedBytes, flush: true);
      } else {
        final token = widget.hostToken.trim();
        final pathsToTry = <(String, String?)>[
          (_resolvedPath, (baseDir != null && baseDir.isNotEmpty) ? baseDir : null),
          for (final c in candidates)
            if (c.$1 != _resolvedPath) c,
        ];
        HttpClientResponse? okResp;
        int lastCode = 0;
        for (int i = 0; i < pathsToTry.length; i++) {
          final (candPath, candBase) = pathsToTry[i];
          if (candPath.trim().isEmpty) continue;
          final uri = _buildMediaUri(
            base,
            candPath,
            baseDir: candBase,
            download: true,
            includeTokenQuery: true,
          );
          final req = await client.getUrl(uri);
          applyAuthHeaders(req, token);
          final resp = await req.close().timeout(const Duration(seconds: 30));
          lastCode = resp.statusCode;
          if (resp.statusCode == 200) {
            okResp = resp;
            break;
          }
          await resp.drain<void>().catchError((_) {});
          if (resp.statusCode != 404) break;
        }
        if (okResp == null) {
          throw HttpException('HTTP $lastCode');
        }
        final tmp = File('${outFile.path}.part');
        final sink = tmp.openWrite();
        await okResp.pipe(sink);
        if (await outFile.exists()) await outFile.delete();
        await tmp.rename(outFile.path);
      }

      if (!mounted) return;
      messenger?.hideCurrentSnackBar();
      messenger?.showSnackBar(
        SnackBar(
          content: Text(
            Platform.isIOS
                ? '已保存到「文件」App › VibeHelper › Downloads'
                : '已保存：${outFile.path}',
          ),
          duration: const Duration(seconds: 3),
        ),
      );
      final openRes = await OpenFilex.open(outFile.path);
      if (openRes.type != ResultType.done && mounted) {
        messenger?.showSnackBar(
          SnackBar(content: Text('没有可打开该文件的应用：${openRes.message}')),
        );
      }
    } catch (e) {
      if (mounted) {
        messenger?.hideCurrentSnackBar();
        messenger?.showSnackBar(SnackBar(content: Text('下载失败：$e')));
      }
    } finally {
      client.close(force: true);
      if (mounted) setState(() => _downloading = false);
    }
  }

  Future<void> _openMediaPlayer() async {
    final base = widget.hostHttpBase.trim().replaceFirst(RegExp(r'/+$'), '');
    if (base.isEmpty) return;
    final candidates = _candidateMediaPaths();
    final targetPath = _resolvedPath.isNotEmpty
        ? _resolvedPath
        : candidates.first.$1;
    final baseDir = widget.baseDir?.trim();
    final mediaUrl = _buildMediaUri(
      base,
      targetPath,
      baseDir: (baseDir != null && baseDir.isNotEmpty) ? baseDir : null,
      includeTokenQuery: true,
    ).toString();
    final ext = _extensionOf(_fileName);
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => MediaPlayerPage(
          url: mediaUrl,
          title: _fileName.isNotEmpty ? _fileName : '媒体播放',
          isAudio: kPreviewAudioExts.contains(_normExt(ext)),
          onDownload: (_) => _downloadAndOpenFile(),
        ),
      ),
    );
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

  IconData _headerIcon(String ext, bool isCode) {
    if (_isDirPreview(this)) return Icons.folder_open_rounded;
    if (isImagePreviewExt(ext) || _imageBytes != null) {
      return Icons.image_rounded;
    }
    if (isMediaPlayableExt(ext)) return Icons.play_circle_fill_rounded;
    if (_isBinaryFile) return Icons.folder_zip_rounded;
    return isCode ? Icons.code_rounded : Icons.description_outlined;
  }

  void _toggleDoubleTapZoom() {
    if (_zoomCtrl.value != Matrix4.identity()) {
      _zoomCtrl.value = Matrix4.identity();
    } else {
      _zoomCtrl.value = Matrix4.diagonal3Values(2.4, 2.4, 1.0);
    }
  }

  Widget _buildHeaderActions(VibePalette p) {
    if (_isDirPreview(this)) {
      return _buildDirHeaderActions(
        context,
        this,
        p,
        (fn) {
          if (mounted) setState(fn);
        },
      );
    }
    if (_imageBytes != null) {
      final sizeLabel = formatFileSize(_imageBytes!.length);
      return Row(
        children: [
          OutlinedButton.icon(
            onPressed: _downloading ? null : _downloadAndOpenFile,
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              side: BorderSide(color: p.border),
            ),
            icon: _downloading
                ? SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: p.accent,
                    ),
                  )
                : Icon(Icons.download_rounded, size: 14, color: p.text),
            label: Text(
              _downloading ? '下载中...' : '下载 / 打开',
              style: TextStyle(fontSize: 12, color: p.text),
            ),
          ),
          const SizedBox(width: 8),
          FilledButton.icon(
            onPressed: _quoteToChat,
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              backgroundColor: p.accent,
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
            ),
            icon: const Icon(Icons.send_rounded, size: 14),
            label: const Text('引用到对话', style: TextStyle(fontSize: 12)),
          ),
          const Spacer(),
          Text(
            sizeLabel.isNotEmpty ? '$sizeLabel · 双指缩放' : '双指缩放',
            style: TextStyle(fontSize: 11, color: p.muted),
          ),
        ],
      );
    }
    final ext = _extensionOf(_fileName);
    final isMd = isMarkdownExt(ext);
    final showMd = _isMarkdownRendered(this, ext);
    return Row(
      children: [
        Expanded(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isMd) ...[
                  OutlinedButton.icon(
                    key: const ValueKey('vh_md_render_toggle'),
                    onPressed: () {
                      HapticFeedback.selectionClick();
                      setState(() {
                        _renderMarkdownExpando[this] = !showMd;
                      });
                    },
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 6),
                      side: BorderSide(color: p.accent.withValues(alpha: 0.5)),
                    ),
                    icon: Icon(
                      showMd ? Icons.code_rounded : Icons.article_rounded,
                      size: 14,
                      color: p.accent,
                    ),
                    label: Text(
                      showMd ? '查看源码' : '渲染预览',
                      style: TextStyle(fontSize: 12, color: p.accent),
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
                if ((ext == 'html' || ext == 'htm') &&
                    globalOpenStaticMiniAppHandler != null) ...[
                  OutlinedButton.icon(
                    onPressed: () {
                      final handler = globalOpenStaticMiniAppHandler;
                      if (handler == null) return;
                      final targetPath = _resolvedPath.isNotEmpty
                          ? _resolvedPath
                          : widget.filePath;
                      final label = _fileName.isNotEmpty
                          ? _fileName
                          : _basename(targetPath);
                      Navigator.of(context).pop();
                      unawaited(handler(targetPath, name: label, pin: false));
                    },
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 6),
                      side: BorderSide(color: p.accent.withValues(alpha: 0.5)),
                    ),
                    icon: Icon(Icons.apps_rounded, size: 14, color: p.accent),
                    label: Text(
                      '小程序运行',
                      style: TextStyle(fontSize: 12, color: p.accent),
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
                OutlinedButton.icon(
                  onPressed: _copyAll,
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    side: BorderSide(color: p.border),
                  ),
                  icon: Icon(
                    _copiedAll ? Icons.check_rounded : Icons.copy_rounded,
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
                    padding:
                        const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                  ),
                  icon: const Icon(Icons.send_rounded, size: 14),
                  label: const Text('引用到对话', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(width: 8),
        Text(
          '${_lines.length} 行${_truncated ? ' (已截断)' : ''}',
          style: TextStyle(fontSize: 11, color: p.muted),
        ),
      ],
    );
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
                        _headerIcon(ext, isCode),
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
                  if (!_loading && _error == null && !_isBinaryFile) ...[
                    const SizedBox(height: 8),
                    _buildHeaderActions(p),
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

  Widget _buildImageBody(VibePalette p) {
    final bytes = _imageBytes!;
    return Container(
      color: p.codeBg,
      width: double.infinity,
      child: GestureDetector(
        onDoubleTap: _toggleDoubleTapZoom,
        child: InteractiveViewer(
          transformationController: _zoomCtrl,
          minScale: 0.5,
          maxScale: 6.0,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Image.memory(
                bytes,
                fit: BoxFit.contain,
                errorBuilder: (_, __, ___) => Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.broken_image_outlined, size: 36, color: p.muted),
                    const SizedBox(height: 10),
                    Text(
                      '该图片格式暂无法内置解码渲染，请下载后用系统查看器打开',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12.5, color: p.muted),
                    ),
                    const SizedBox(height: 14),
                    FilledButton.icon(
                      onPressed: _downloading ? null : _downloadAndOpenFile,
                      icon: const Icon(Icons.download_rounded, size: 16),
                      label: const Text('下载并打开'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBinaryBody(VibePalette p, String ext) {
    final canPlayInline = isMediaPlayableExt(ext) &&
        !kIsWeb &&
        (Platform.isAndroid || Platform.isIOS || Platform.isMacOS);
    final fileSize = _binaryFileSizeExpando[this];
    final sizeLabel = fileSize == null
        ? ''
        : (fileSize == 0 ? '0 B' : formatFileSize(fileSize));
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: p.panel,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: p.border),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 52,
                  height: 52,
                  decoration: BoxDecoration(
                    color: p.accent.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Icon(
                    _headerIcon(ext, false),
                    size: 28,
                    color: p.accent,
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  _fileName.isNotEmpty ? _fileName : '二进制文件',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w700,
                    color: p.text,
                  ),
                ),
                if (sizeLabel.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: p.panelAlt,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: p.border),
                    ),
                    child: Text(
                      sizeLabel,
                      style: TextStyle(
                        fontSize: 11,
                        fontFamily: 'monospace',
                        color: p.muted,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 6),
                Text(
                  isMediaPlayableExt(ext)
                      ? '该文件为音视频媒体文件，不支持文本代码预览，你可以直接播放或下载后查看。'
                      : '该文件为二进制/媒体文件，不支持文本代码预览，你可以直接下载并用系统应用打开。',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: p.muted,
                    height: 1.45,
                  ),
                ),
                const SizedBox(height: 18),
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  alignment: WrapAlignment.center,
                  children: [
                    if (canPlayInline)
                      FilledButton.icon(
                        onPressed: _openMediaPlayer,
                        style: FilledButton.styleFrom(
                          backgroundColor: p.accent,
                          foregroundColor: Colors.white,
                        ),
                        icon: const Icon(Icons.play_arrow_rounded, size: 18),
                        label: const Text('在线播放'),
                      ),
                    FilledButton.icon(
                      onPressed: _downloading ? null : _downloadAndOpenFile,
                      style: FilledButton.styleFrom(
                        backgroundColor: canPlayInline ? p.panelAlt : p.accent,
                        foregroundColor: canPlayInline ? p.text : Colors.white,
                      ),
                      icon: _downloading
                          ? SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: canPlayInline ? p.accent : Colors.white,
                              ),
                            )
                          : const Icon(Icons.download_rounded, size: 16),
                      label: Text(_downloading ? '下载中...' : '下载并打开'),
                    ),
                    OutlinedButton.icon(
                      onPressed: _quoteToChat,
                      style: OutlinedButton.styleFrom(
                        side: BorderSide(color: p.border),
                      ),
                      icon: const Icon(Icons.send_rounded, size: 15),
                      label: const Text('引用到对话'),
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
              isImagePreviewExt(ext) ? '正在加载图片...' : '正在读取远程文件...',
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

    if (_imageBytes != null) {
      return _buildImageBody(p);
    }

    if (_isBinaryFile) {
      return _buildBinaryBody(p, ext);
    }

    if (_isDirPreview(this)) {
      return _buildDirBody(
        context,
        this,
        p,
        (fn) {
          if (mounted) setState(fn);
        },
      );
    }

    if (_isMarkdownRendered(this, ext)) {
      final linkBaseDir = _parentDirOf(_resolvedPath) ?? widget.baseDir;
      return Container(
        color: p.bg,
        width: double.infinity,
        child: Scrollbar(
          controller: _vScrollCtrl,
          child: SingleChildScrollView(
            controller: _vScrollCtrl,
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
            child: VibeMarkdownView(
              data: _text,
              baseColor: p.text,
              baseFontSize: 14.5,
              onTapFileLink: (rawTarget) {
                unawaited(
                  openCodeFilePreviewSheet(
                    context,
                    hostHttpBase: widget.hostHttpBase,
                    hostToken: widget.hostToken,
                    tlsCertSha256: widget.tlsCertSha256,
                    rawPath: rawTarget,
                    baseDir: linkBaseDir,
                    onQuoteToChat: widget.onQuoteToChat,
                  ),
                );
              },
            ),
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
          return DefaultSelectionStyle.merge(
            selectionColor: const Color(0x7538BDF8),
            cursorColor: const Color(0xFF38BDF8),
            child: SelectionArea(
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
                                ? const Color(0x2EFACC15)
                                : null,
                            border: isHighlighted
                                ? const Border(
                                    left: BorderSide(
                                        color: Color(0xFFFACC15), width: 3),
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
                                        ? const Color(0xFFFACC15)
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
          ),
          );
        },
      ),
    );
  }
}
