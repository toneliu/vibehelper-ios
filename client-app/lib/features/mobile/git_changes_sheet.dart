import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/pinned_http_client.dart';
import '../../core/theme.dart';
import '../../protocol/messages.dart';

/// A single changed file entry returned by `GET /api/git/status`.
class GitChangedFile {
  const GitChangedFile({
    required this.path,
    required this.status,
    this.staged = false,
    this.additions = 0,
    this.deletions = 0,
    this.oldPath,
  });

  final String path;
  final String status; // 'M' | 'A' | 'D' | 'U' | 'R'
  final bool staged;
  final int additions;
  final int deletions;
  final String? oldPath;

  String get diffCacheKey => '$path::${staged ? '1' : '0'}';

  static String normalizeStatus(String raw) {
    final s = raw.trim().toUpperCase();
    if (s.isEmpty || s == '??' || s == '?' || s == 'UNTRACKED') return 'U';
    if (s == 'MODIFIED' || s.startsWith('M')) return 'M';
    if (s == 'ADDED' || s.startsWith('A')) return 'A';
    if (s == 'DELETED' || s.startsWith('D')) return 'D';
    if (s == 'RENAMED' || s.startsWith('R')) return 'R';
    if (s.startsWith('U')) return 'U';
    return s.substring(0, 1);
  }

  factory GitChangedFile.fromJson(Map<String, dynamic> json) {
    final rawPath = (json['path'] as String?) ??
        (json['file'] as String?) ??
        (json['name'] as String?) ??
        '';
    final idxSt = (json['index_status'] as String?) ?? '';
    final wtSt = (json['worktree_status'] as String?) ?? '';
    final untracked = json['untracked'] == true || (idxSt == '?' && wtSt == '?');
    String? explicitStatus = (json['status'] as String?) ??
        (json['code'] as String?) ??
        (json['state'] as String?);
    if (explicitStatus == null || explicitStatus.trim().isEmpty) {
      if (untracked) {
        explicitStatus = 'U';
      } else {
        final idxTrim = idxSt.trim();
        final wtTrim = wtSt.trim();
        explicitStatus = idxTrim.isNotEmpty
            ? idxTrim
            : (wtTrim.isNotEmpty ? wtTrim : 'M');
      }
    }
    return GitChangedFile(
      path: rawPath,
      status: normalizeStatus(explicitStatus),
      staged: json['staged'] == true || json['is_staged'] == true,
      additions: (json['additions'] as num?)?.toInt() ??
          (json['added'] as num?)?.toInt() ??
          (json['insertions'] as num?)?.toInt() ??
          0,
      deletions: (json['deletions'] as num?)?.toInt() ??
          (json['deleted'] as num?)?.toInt() ??
          (json['removed'] as num?)?.toInt() ??
          0,
      oldPath: (json['old_path'] as String?) ?? (json['oldPath'] as String?),
    );
  }

  Map<String, dynamic> toJson() => {
        'path': path,
        'status': status,
        'staged': staged,
        'additions': additions,
        'deletions': deletions,
        if (oldPath != null && oldPath!.isNotEmpty) 'old_path': oldPath,
      };
}

/// Repository Git status returned by `GET /api/git/status`.
class GitRepoStatus {
  const GitRepoStatus({
    required this.repoPath,
    required this.branch,
    this.ahead = 0,
    this.behind = 0,
    this.stashCount = 0,
    this.isGitRepo = true,
    this.files = const [],
  });

  final String repoPath;
  final String branch;
  final int ahead;
  final int behind;
  final int stashCount;
  final bool isGitRepo;
  final List<GitChangedFile> files;

  bool get isClean => files.isEmpty;
  int get stagedCount => files.where((f) => f.staged).length;

  factory GitRepoStatus.fromJson(Map<String, dynamic> json) {
    final rawData = json['data'] is Map
        ? Map<String, dynamic>.from(json['data'] as Map)
        : json;
    final rawFiles = rawData['files'] ??
        rawData['changes'] ??
        rawData['entries'] ??
        const [];
    final parsedFiles = (rawFiles is List ? rawFiles : const [])
        .whereType<Map>()
        .map((m) => GitChangedFile.fromJson(Map<String, dynamic>.from(m)))
        .where((f) => f.path.isNotEmpty)
        .toList();

    return GitRepoStatus(
      repoPath: (rawData['repo_root'] as String?) ??
          (rawData['repo_path'] as String?) ??
          (rawData['repoPath'] as String?) ??
          (rawData['path'] as String?) ??
          (rawData['root'] as String?) ??
          '',
      branch: (rawData['branch'] as String?) ??
          (rawData['head'] as String?) ??
          'HEAD',
      ahead: (rawData['ahead'] as num?)?.toInt() ?? 0,
      behind: (rawData['behind'] as num?)?.toInt() ?? 0,
      stashCount: (rawData['stash_count'] as num?)?.toInt() ??
          (rawData['stashCount'] as num?)?.toInt() ??
          (rawData['stashes'] as num?)?.toInt() ??
          0,
      isGitRepo: rawData['is_git'] != false && rawData['is_git_repo'] != false,
      files: parsedFiles,
    );
  }

  Map<String, dynamic> toJson() => {
        'repo_path': repoPath,
        'branch': branch,
        'ahead': ahead,
        'behind': behind,
        'stash_count': stashCount,
        'is_git_repo': isGitRepo,
        'files': files.map((f) => f.toJson()).toList(),
      };
}

Uri? _buildHostUri(
  String hostHttpBase,
  String apiPath, [
  Map<String, String>? query,
]) {
  final rawBase = hostHttpBase.trim();
  if (rawBase.isEmpty) return null;
  final parsedBase = Uri.tryParse(rawBase);
  if (parsedBase == null || !parsedBase.hasScheme || parsedBase.host.isEmpty) {
    return null;
  }
  final basePath = parsedBase.path.endsWith('/')
      ? parsedBase.path.substring(0, parsedBase.path.length - 1)
      : parsedBase.path;
  final cleanApi = apiPath.startsWith('/') ? apiPath : '/$apiPath';
  return parsedBase.replace(
    path: '$basePath$cleanApi',
    queryParameters: (query == null || query.isEmpty) ? null : query,
  );
}

Map<String, dynamic>? _tryDecodeMap(String body) {
  try {
    final decoded = jsonDecode(body);
    if (decoded is Map<String, dynamic>) return decoded;
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
  } catch (_) {}
  return null;
}

String _extractErrorMessage(int statusCode, String body, String fallback) {
  final decoded = _tryDecodeMap(body);
  final msg = (decoded?['message'] as String?)?.trim() ?? '';
  if (msg.isNotEmpty) return msg;
  return '$fallback (HTTP $statusCode)';
}

Future<(int, String)> _getHostText({
  required String hostHttpBase,
  required String hostToken,
  required String tlsCertSha256,
  required String apiPath,
  Map<String, String>? query,
  Duration timeout = const Duration(seconds: 10),
}) async {
  final uri = _buildHostUri(hostHttpBase, apiPath, query);
  if (uri == null) {
    throw StateError('宿主机地址无效');
  }
  final client = createPinnedHttpClient(
    pinnedCertSha256: tlsCertSha256,
    connectionTimeout: const Duration(seconds: 5),
  );
  try {
    final req = await client.getUrl(uri);
    applyAuthHeaders(req, hostToken);
    final resp = await req.close().timeout(timeout);
    final body = await utf8.decoder.bind(resp).join().timeout(timeout);
    return (resp.statusCode, body);
  } finally {
    client.close(force: true);
  }
}

Future<(int, String)> _postHostJson({
  required String hostHttpBase,
  required String hostToken,
  required String tlsCertSha256,
  required String apiPath,
  required Map<String, dynamic> payload,
  Duration timeout = const Duration(seconds: 15),
}) async {
  final uri = _buildHostUri(hostHttpBase, apiPath);
  if (uri == null) {
    throw StateError('宿主机地址无效');
  }
  final client = createPinnedHttpClient(
    pinnedCertSha256: tlsCertSha256,
    connectionTimeout: const Duration(seconds: 5),
  );
  try {
    final req = await client.postUrl(uri);
    applyAuthHeaders(req, hostToken);
    req.headers.contentType = ContentType.json;
    final bytes = utf8.encode(jsonEncode(payload));
    req.contentLength = bytes.length;
    req.add(bytes);
    final resp = await req.close().timeout(timeout);
    final body = await utf8.decoder.bind(resp).join().timeout(timeout);
    return (resp.statusCode, body);
  } finally {
    client.close(force: true);
  }
}

/// Fetches registered Git projects from `GET /api/projects`.
Future<List<ProjectItem>> fetchGitProjects({
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
}) async {
  final (status, body) = await _getHostText(
    hostHttpBase: hostHttpBase,
    hostToken: hostToken,
    tlsCertSha256: tlsCertSha256,
    apiPath: '/api/projects',
  );
  final decoded = _tryDecodeMap(body);
  if (status != 200 || decoded == null || decoded['ok'] == false) {
    throw StateError(_extractErrorMessage(status, body, '获取项目列表失败'));
  }
  final rawList = (decoded['projects'] as List?) ??
      ((decoded['data'] as Map?)?['projects'] as List?) ??
      const [];
  return rawList
      .whereType<Map>()
      .map((m) => ProjectItem.fromJson(Map<String, dynamic>.from(m)))
      .where((p) => p.isGit && p.path.trim().isNotEmpty)
      .toList();
}

/// Fetches working tree status from `GET /api/git/status`.
Future<GitRepoStatus> fetchGitStatus({
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
  String? path,
}) async {
  final cleanPath = path?.trim() ?? '';
  final (status, body) = await _getHostText(
    hostHttpBase: hostHttpBase,
    hostToken: hostToken,
    tlsCertSha256: tlsCertSha256,
    apiPath: '/api/git/status',
    query: cleanPath.isNotEmpty ? {'path': cleanPath} : null,
  );
  final decoded = _tryDecodeMap(body);
  if (status != 200 || decoded == null || decoded['ok'] == false) {
    throw StateError(_extractErrorMessage(status, body, '获取 Git 状态失败'));
  }
  return GitRepoStatus.fromJson(decoded);
}

/// Fetches unified diff text for a single file via `GET /api/git/diff`.
Future<String> fetchGitDiff({
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
  String? path,
  required String file,
  bool staged = false,
}) async {
  final cleanPath = path?.trim() ?? '';
  final (status, body) = await _getHostText(
    hostHttpBase: hostHttpBase,
    hostToken: hostToken,
    tlsCertSha256: tlsCertSha256,
    apiPath: '/api/git/diff',
    query: {
      if (cleanPath.isNotEmpty) 'path': cleanPath,
      'file': file,
      'staged': staged ? 'true' : 'false',
    },
  );
  final decoded = _tryDecodeMap(body);
  if (status != 200) {
    throw StateError(_extractErrorMessage(status, body, '获取 Diff 失败'));
  }
  if (decoded != null) {
    if (decoded['ok'] == false) {
      throw StateError(_extractErrorMessage(status, body, '获取 Diff 失败'));
    }
    final dataMap = decoded['data'] is Map ? decoded['data'] as Map : null;
    final diff = (decoded['diff'] as String?) ??
        (decoded['patch'] as String?) ??
        (decoded['text'] as String?) ??
        (dataMap?['diff'] as String?) ??
        (dataMap?['patch'] as String?) ??
        (dataMap?['text'] as String?) ??
        '';
    return diff;
  }
  return body;
}

/// Stages or unstages [files] via `POST /api/git/stage`.
Future<void> stageGitFiles({
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
  String? path,
  required List<String> files,
  bool staged = true,
}) async {
  final cleanPath = path?.trim() ?? '';
  final (status, body) = await _postHostJson(
    hostHttpBase: hostHttpBase,
    hostToken: hostToken,
    tlsCertSha256: tlsCertSha256,
    apiPath: '/api/git/stage',
    payload: {
      if (cleanPath.isNotEmpty) 'path': cleanPath,
      'files': files,
      'stage': staged,
    },
  );
  final decoded = _tryDecodeMap(body);
  if (status != 200 || decoded?['ok'] == false) {
    throw StateError(
      _extractErrorMessage(status, body, staged ? '暂存失败' : '取消暂存失败'),
    );
  }
}

/// Discards working tree changes for [files] via `POST /api/git/discard`.
Future<void> discardGitFiles({
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
  String? path,
  required List<String> files,
}) async {
  final cleanPath = path?.trim() ?? '';
  final (status, body) = await _postHostJson(
    hostHttpBase: hostHttpBase,
    hostToken: hostToken,
    tlsCertSha256: tlsCertSha256,
    apiPath: '/api/git/discard',
    payload: {
      if (cleanPath.isNotEmpty) 'path': cleanPath,
      'files': files,
    },
  );
  final decoded = _tryDecodeMap(body);
  if (status != 200 || decoded?['ok'] == false) {
    throw StateError(_extractErrorMessage(status, body, '回滚文件失败'));
  }
}

/// Commits staged (or all when [stageAll] is true) changes via `POST /api/git/commit`.
Future<String?> commitGitChanges({
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
  String? path,
  required String message,
  bool stageAll = false,
}) async {
  final cleanPath = path?.trim() ?? '';
  final (status, body) = await _postHostJson(
    hostHttpBase: hostHttpBase,
    hostToken: hostToken,
    tlsCertSha256: tlsCertSha256,
    apiPath: '/api/git/commit',
    payload: {
      if (cleanPath.isNotEmpty) 'path': cleanPath,
      'message': message,
      'stage_all': stageAll,
      'all': stageAll,
    },
  );
  final decoded = _tryDecodeMap(body);
  if (status != 200 || decoded?['ok'] == false) {
    throw StateError(_extractErrorMessage(status, body, '提交失败'));
  }
  return (decoded?['message'] as String?) ??
      ((decoded?['data'] as Map?)?['summary'] as String?);
}

/// Pushes or pops a Git stash via `POST /api/git/stash` (or `/api/git/stash/pop` fallback).
Future<String?> stashGitChanges({
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
  String? path,
  bool pop = false,
  String? message,
}) async {
  final cleanPath = path?.trim() ?? '';
  final payload = <String, dynamic>{
    if (cleanPath.isNotEmpty) 'path': cleanPath,
    'action': pop ? 'pop' : 'push',
    if (!pop && message != null && message.trim().isNotEmpty)
      'message': message.trim(),
  };
  var (status, body) = await _postHostJson(
    hostHttpBase: hostHttpBase,
    hostToken: hostToken,
    tlsCertSha256: tlsCertSha256,
    apiPath: '/api/git/stash',
    payload: payload,
  );
  if (pop && (status == 404 || status == 405)) {
    (status, body) = await _postHostJson(
      hostHttpBase: hostHttpBase,
      hostToken: hostToken,
      tlsCertSha256: tlsCertSha256,
      apiPath: '/api/git/stash/pop',
      payload: {
        if (cleanPath.isNotEmpty) 'path': cleanPath,
      },
    );
  }
  final decoded = _tryDecodeMap(body);
  if (status != 200 || decoded?['ok'] == false) {
    throw StateError(
      _extractErrorMessage(status, body, pop ? '恢复 Stash 失败' : '暂存工作区失败'),
    );
  }
  return (decoded?['message'] as String?) ??
      ((decoded?['data'] as Map?)?['summary'] as String?) ??
      ((decoded?['data'] as Map?)?['output'] as String?);
}

/// Opens the interactive Git Changes & Unified Diff bottom sheet.
Future<void> openGitChangesSheet(
  BuildContext context, {
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
  required VibePalette palette,
  String? initialRepoPath,
  ValueChanged<String>? onSendDiffToAi,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: palette.panel,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (_) => _GitChangesSheet(
      hostHttpBase: hostHttpBase,
      hostToken: hostToken,
      tlsCertSha256: tlsCertSha256,
      palette: palette,
      initialRepoPath: initialRepoPath,
      onSendDiffToAi: onSendDiffToAi,
    ),
  );
}

class _GitChangesSheet extends StatefulWidget {
  const _GitChangesSheet({
    required this.hostHttpBase,
    required this.hostToken,
    required this.tlsCertSha256,
    required this.palette,
    this.initialRepoPath,
    this.onSendDiffToAi,
  });

  final String hostHttpBase;
  final String hostToken;
  final String tlsCertSha256;
  final VibePalette palette;
  final String? initialRepoPath;
  final ValueChanged<String>? onSendDiffToAi;

  @override
  State<_GitChangesSheet> createState() => _GitChangesSheetState();
}

class _GitChangesSheetState extends State<_GitChangesSheet> {
  final TextEditingController _commitCtrl = TextEditingController();

  String? _selectedRepoPath;
  List<ProjectItem> _projects = const [];
  GitRepoStatus? _status;
  bool _loading = true;
  bool _busy = false;
  String? _error;
  bool _commitExpanded = false;

  final Set<String> _expandedFiles = <String>{};
  final Map<String, String> _diffCache = <String, String>{};
  final Map<String, String> _diffErrors = <String, String>{};
  final Set<String> _loadingDiffs = <String>{};

  @override
  void initState() {
    super.initState();
    final init = widget.initialRepoPath?.trim();
    _selectedRepoPath = (init != null && init.isNotEmpty) ? init : null;
    unawaited(_initialLoad());
  }

  @override
  void dispose() {
    _commitCtrl.dispose();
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

  String? get _effectiveRepoPath {
    final sel = _selectedRepoPath?.trim() ?? '';
    if (sel.isNotEmpty) return sel;
    final stPath = _status?.repoPath.trim() ?? '';
    if (stPath.isNotEmpty) return stPath;
    return null;
  }

  Future<void> _initialLoad() async {
    await Future.wait([
      _loadProjectsQuietly(),
      _refreshStatus(clearDiffCache: true),
    ]);
    if (!mounted) return;
    if (_status == null &&
        _error != null &&
        _selectedRepoPath != null &&
        _projects.isNotEmpty) {
      // Initial path (e.g. home dir from RemoteFilesPage) wasn't a Git repo;
      // fall back cleanly to the first registered Git project.
      setState(() => _selectedRepoPath = _projects.first.path);
      await _refreshStatus(clearDiffCache: true);
    }
  }

  Future<void> _loadProjectsQuietly() async {
    try {
      final list = await fetchGitProjects(
        hostHttpBase: widget.hostHttpBase,
        hostToken: widget.hostToken,
        tlsCertSha256: widget.tlsCertSha256,
      );
      if (!mounted) return;
      setState(() => _projects = list);
    } catch (_) {
      // Optional project switcher; status still works with initialRepoPath or host default.
    }
  }

  Future<void> _refreshStatus({bool clearDiffCache = false}) async {
    setState(() {
      _loading = true;
      _error = null;
      if (clearDiffCache) {
        _diffCache.clear();
        _diffErrors.clear();
      }
    });
    try {
      final st = await fetchGitStatus(
        hostHttpBase: widget.hostHttpBase,
        hostToken: widget.hostToken,
        tlsCertSha256: widget.tlsCertSha256,
        path: _selectedRepoPath,
      );
      if (!mounted) return;
      setState(() {
        _status = st;
        if ((_selectedRepoPath == null || _selectedRepoPath!.isEmpty) &&
            st.repoPath.isNotEmpty) {
          _selectedRepoPath = st.repoPath;
        }
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e'.replaceFirst('Bad state: ', '');
        _loading = false;
      });
    }
  }

  Future<void> _loadDiffForFile(GitChangedFile file, {bool force = false}) async {
    final key = file.diffCacheKey;
    if (_loadingDiffs.contains(key)) return;
    if (!force && _diffCache.containsKey(key)) return;
    setState(() {
      _loadingDiffs.add(key);
      _diffErrors.remove(key);
    });
    try {
      final diff = await fetchGitDiff(
        hostHttpBase: widget.hostHttpBase,
        hostToken: widget.hostToken,
        tlsCertSha256: widget.tlsCertSha256,
        path: _effectiveRepoPath,
        file: file.path,
        staged: file.staged,
      );
      if (!mounted) return;
      setState(() {
        _diffCache[key] = diff;
        _loadingDiffs.remove(key);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _diffErrors[key] = '$e'.replaceFirst('Bad state: ', '');
        _loadingDiffs.remove(key);
      });
    }
  }

  void _toggleFileExpanded(GitChangedFile file) {
    final key = file.diffCacheKey;
    final willExpand = !_expandedFiles.contains(key);
    setState(() {
      if (willExpand) {
        _expandedFiles.add(key);
      } else {
        _expandedFiles.remove(key);
      }
    });
    if (willExpand) {
      unawaited(_loadDiffForFile(file));
    }
  }

  Future<void> _toggleStage(GitChangedFile file) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await stageGitFiles(
        hostHttpBase: widget.hostHttpBase,
        hostToken: widget.hostToken,
        tlsCertSha256: widget.tlsCertSha256,
        path: _effectiveRepoPath,
        files: [file.path],
        staged: !file.staged,
      );
      if (!mounted) return;
      await _refreshStatus(clearDiffCache: true);
    } catch (e) {
      _snack('$e'.replaceFirst('Bad state: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmDiscard(GitChangedFile file) async {
    if (_busy) return;
    final p = widget.palette;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: p.panel,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            Icon(Icons.undo_rounded, size: 20, color: p.danger),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '回滚该文件',
                style: TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  color: p.text,
                ),
              ),
            ),
          ],
        ),
        content: Text(
          '确定放弃对「${file.path}」的未提交修改吗？此操作无法撤销。',
          style: TextStyle(fontSize: 13, color: p.text, height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: p.danger),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认回滚'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await discardGitFiles(
        hostHttpBase: widget.hostHttpBase,
        hostToken: widget.hostToken,
        tlsCertSha256: widget.tlsCertSha256,
        path: _effectiveRepoPath,
        files: [file.path],
      );
      if (!mounted) return;
      _snack('已回滚 ${file.path}');
      await _refreshStatus(clearDiffCache: true);
    } catch (e) {
      _snack('$e'.replaceFirst('Bad state: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _sendDiffToAi(GitChangedFile file) async {
    if (_busy) return;
    var diff = _diffCache[file.diffCacheKey];
    if (diff == null) {
      setState(() => _busy = true);
      try {
        diff = await fetchGitDiff(
          hostHttpBase: widget.hostHttpBase,
          hostToken: widget.hostToken,
          tlsCertSha256: widget.tlsCertSha256,
          path: _effectiveRepoPath,
          file: file.path,
          staged: file.staged,
        );
        if (mounted) {
          _diffCache[file.diffCacheKey] = diff;
        }
      } catch (_) {
        diff = '';
      } finally {
        if (mounted) setState(() => _busy = false);
      }
    }
    if (!mounted) return;
    final trimmed = diff.trim();
    const maxLen = 6000;
    final clipped = trimmed.length > maxLen
        ? '${trimmed.substring(0, maxLen)}\n... (已截断)'
        : trimmed;
    final payload = clipped.isNotEmpty
        ? '请查看 `${file.path}` (${file.status}) 的变更：\n```diff\n$clipped\n```'
        : '${file.path} (${file.status})';
    if (widget.onSendDiffToAi != null) {
      Navigator.of(context).pop();
      widget.onSendDiffToAi!(payload);
    } else {
      await Clipboard.setData(ClipboardData(text: payload));
      _snack('已复制 Diff 到剪贴板');
    }
  }

  Future<void> _runCommit({required bool stageAll}) async {
    final msg = _commitCtrl.text.trim();
    if (msg.isEmpty) {
      _snack('请输入 Commit 提交说明');
      return;
    }
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final serverMsg = await commitGitChanges(
        hostHttpBase: widget.hostHttpBase,
        hostToken: widget.hostToken,
        tlsCertSha256: widget.tlsCertSha256,
        path: _effectiveRepoPath,
        message: msg,
        stageAll: stageAll,
      );
      if (!mounted) return;
      _commitCtrl.clear();
      setState(() => _commitExpanded = false);
      _snack(serverMsg?.isNotEmpty == true ? serverMsg! : '提交成功');
      await _refreshStatus(clearDiffCache: true);
    } catch (e) {
      _snack('$e'.replaceFirst('Bad state: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _runStash({required bool pop}) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final serverMsg = await stashGitChanges(
        hostHttpBase: widget.hostHttpBase,
        hostToken: widget.hostToken,
        tlsCertSha256: widget.tlsCertSha256,
        path: _effectiveRepoPath,
        pop: pop,
      );
      if (!mounted) return;
      _snack(
        serverMsg?.isNotEmpty == true
            ? serverMsg!
            : (pop ? '已恢复 Stash' : '已暂存工作区到 Stash'),
      );
      await _refreshStatus(clearDiffCache: true);
    } catch (e) {
      _snack('$e'.replaceFirst('Bad state: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  List<({String label, String path})> _repoOptions() {
    final byPath = <String, String>{};
    for (final proj in _projects) {
      final p = proj.path.trim();
      if (p.isEmpty) continue;
      byPath[p] = proj.name.trim().isNotEmpty ? proj.name.trim() : _baseName(p);
    }
    final current = _effectiveRepoPath;
    if (current != null && current.isNotEmpty && !byPath.containsKey(current)) {
      byPath[current] = _baseName(current);
    }
    return byPath.entries
        .map((e) => (label: e.value, path: e.key))
        .toList();
  }

  static String _baseName(String path) {
    final parts = path.split(RegExp(r'[\\/]')).where((s) => s.isNotEmpty).toList();
    return parts.isNotEmpty ? parts.last : path;
  }

  Color _statusColor(VibePalette p, String status) {
    return switch (status) {
      'A' => p.success,
      'D' => p.danger,
      'M' => p.warning,
      'R' => p.accent,
      _ => p.muted,
    };
  }

  Widget _buildRepoSelector(VibePalette p) {
    final options = _repoOptions();
    final activePath = _effectiveRepoPath;
    if (options.isEmpty) return const SizedBox.shrink();

    if (options.length == 1) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Row(
          children: [
            Icon(Icons.folder_rounded, size: 14, color: p.accent),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                options.first.path,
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
      );
    }

    final currentVal = options.any((o) => o.path == activePath)
        ? activePath!
        : options.first.path;

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
        decoration: BoxDecoration(
          color: p.panelAlt,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: p.border),
        ),
        child: DropdownButtonHideUnderline(
          child: DropdownButton<String>(
            value: currentVal,
            isExpanded: true,
            isDense: true,
            dropdownColor: p.panel,
            icon: Icon(Icons.expand_more_rounded, size: 18, color: p.muted),
            style: TextStyle(fontSize: 12.5, color: p.text),
            items: [
              for (final opt in options)
                DropdownMenuItem<String>(
                  value: opt.path,
                  child: Row(
                    children: [
                      Icon(Icons.folder_rounded, size: 14, color: p.accent),
                      const SizedBox(width: 6),
                      Text(
                        opt.label,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: p.text,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          opt.path,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            fontFamily: 'monospace',
                            color: p.muted,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
            onChanged: _busy
                ? null
                : (next) {
                    if (next == null || next == _selectedRepoPath) return;
                    setState(() {
                      _selectedRepoPath = next;
                      _expandedFiles.clear();
                    });
                    unawaited(_refreshStatus(clearDiffCache: true));
                  },
          ),
        ),
      ),
    );
  }

  Widget _buildBranchAndStashBar(VibePalette p, GitRepoStatus st) {
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: p.panelAlt,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.border),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: p.accent.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: p.accent.withValues(alpha: 0.35)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.code_rounded, size: 13, color: p.accent),
                const SizedBox(width: 4),
                Text(
                  st.branch,
                  style: TextStyle(
                    fontSize: 12,
                    fontFamily: 'monospace',
                    fontWeight: FontWeight.w700,
                    color: p.accent,
                  ),
                ),
              ],
            ),
          ),
          if (st.ahead > 0 || st.behind > 0)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
              decoration: BoxDecoration(
                color: p.bg,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: p.border),
              ),
              child: Text(
                '↑${st.ahead} ↓${st.behind}',
                style: TextStyle(
                  fontSize: 11.5,
                  fontFamily: 'monospace',
                  fontWeight: FontWeight.w600,
                  color: p.text,
                ),
              ),
            ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
            decoration: BoxDecoration(
              color: p.bg,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: p.border),
            ),
            child: Text(
              'Stash ${st.stashCount}',
              style: TextStyle(
                fontSize: 11.5,
                fontFamily: 'monospace',
                color: st.stashCount > 0 ? p.warning : p.muted,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          OutlinedButton.icon(
            onPressed: (_busy || st.isClean)
                ? null
                : () => unawaited(_runStash(pop: false)),
            icon: const Icon(Icons.save_rounded, size: 14),
            label: const Text('暂存工作区', style: TextStyle(fontSize: 11.5)),
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
            ),
          ),
          OutlinedButton.icon(
            onPressed: (_busy || st.stashCount <= 0)
                ? null
                : () => unawaited(_runStash(pop: true)),
            icon: const Icon(Icons.replay_rounded, size: 14),
            label: const Text('恢复 Stash', style: TextStyle(fontSize: 11.5)),
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCommitPanel(VibePalette p, GitRepoStatus st) {
    final hasFiles = st.files.isNotEmpty;
    final hasStaged = st.stagedCount > 0;
    return Container(
      decoration: BoxDecoration(
        color: p.panelAlt,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => setState(() => _commitExpanded = !_commitExpanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
              child: Row(
                children: [
                  Icon(Icons.check_rounded, size: 16, color: p.accent),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '提交变更 (已暂存 ${st.stagedCount}/${st.files.length})',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: p.text,
                      ),
                    ),
                  ),
                  Icon(
                    _commitExpanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 19,
                    color: p.muted,
                  ),
                ],
              ),
            ),
          ),
          if (_commitExpanded) ...[
            Divider(height: 1, color: p.border),
            Padding(
              padding: const EdgeInsets.all(10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: _commitCtrl,
                    minLines: 1,
                    maxLines: 3,
                    style: TextStyle(fontSize: 13, color: p.text),
                    decoration: InputDecoration(
                      hintText: '输入 Commit message...',
                      hintStyle: TextStyle(fontSize: 12, color: p.muted),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: (_busy || !hasStaged)
                              ? null
                              : () => unawaited(_runCommit(stageAll: false)),
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          child: const Text(
                            '提交暂存',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: FilledButton(
                          onPressed: (_busy || !hasFiles)
                              ? null
                              : () => unawaited(_runCommit(stageAll: true)),
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          child: const Text(
                            '全部暂存并提交',
                            style: TextStyle(fontSize: 12),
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
      ),
    );
  }

  Widget _buildUnifiedDiffView(VibePalette p, GitChangedFile file) {
    final key = file.diffCacheKey;
    if (_loadingDiffs.contains(key)) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 14),
        child: Center(
          child: SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2, color: p.accent),
          ),
        ),
      );
    }
    final err = _diffErrors[key];
    if (err != null) {
      return Padding(
        padding: const EdgeInsets.all(10),
        child: Row(
          children: [
            Icon(Icons.error_outline_rounded, size: 15, color: p.danger),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                err,
                style: TextStyle(fontSize: 11.5, color: p.danger),
              ),
            ),
            TextButton(
              onPressed: () => unawaited(_loadDiffForFile(file, force: true)),
              child: const Text('重试', style: TextStyle(fontSize: 11.5)),
            ),
          ],
        ),
      );
    }
    final diff = (_diffCache[key] ?? '').trimRight();
    if (diff.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(10),
        child: Text(
          '无文本 Diff（可能是新增未跟踪文件、空改动或二进制文件）',
          style: TextStyle(fontSize: 11.5, color: p.muted),
        ),
      );
    }
    final lines = diff.split('\n');
    const maxLines = 400;
    final visibleLines =
        lines.length > maxLines ? lines.sublist(0, maxLines) : lines;

    return Container(
      margin: const EdgeInsets.fromLTRB(8, 0, 8, 8),
      decoration: BoxDecoration(
        color: p.codeBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: p.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            color: p.codeHeaderBg,
            child: Row(
              children: [
                Text(
                  file.staged ? 'Staged Diff' : 'Working Tree Diff',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: p.codeText.withValues(alpha: 0.78),
                  ),
                ),
                const Spacer(),
                InkWell(
                  onTap: () async {
                    await Clipboard.setData(ClipboardData(text: diff));
                    _snack('已复制 Diff');
                  },
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.copy_rounded,
                        size: 13,
                        color: p.codeText.withValues(alpha: 0.8),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '复制',
                        style: TextStyle(
                          fontSize: 10.5,
                          color: p.codeText.withValues(alpha: 0.8),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 280),
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final line in visibleLines)
                      _buildDiffLine(p, line),
                    if (lines.length > maxLines)
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        child: Text(
                          '... 仅显示前 $maxLines 行（共 ${lines.length} 行）',
                          style: TextStyle(
                            fontSize: 11,
                            color: p.muted,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDiffLine(VibePalette p, String line) {
    Color? bg;
    Color fg = p.codeText;
    if (line.startsWith('+') && !line.startsWith('+++')) {
      bg = p.success.withValues(alpha: 0.18);
      fg = p.isDark ? const Color(0xFF86EFAC) : const Color(0xFF4ADE80);
    } else if (line.startsWith('-') && !line.startsWith('---')) {
      bg = p.danger.withValues(alpha: 0.18);
      fg = p.isDark ? const Color(0xFFFCA5A5) : const Color(0xFFF87171);
    } else if (line.startsWith('@@')) {
      bg = p.accent.withValues(alpha: 0.16);
      fg = const Color(0xFF93C5FD);
    } else if (line.startsWith('diff ') ||
        line.startsWith('index ') ||
        line.startsWith('---') ||
        line.startsWith('+++')) {
      fg = p.codeText.withValues(alpha: 0.62);
    }

    return Container(
      color: bg,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 1.5),
      child: Text(
        line.isEmpty ? ' ' : line,
        style: TextStyle(
          fontSize: 11.2,
          height: 1.38,
          fontFamily: 'monospace',
          color: fg,
        ),
      ),
    );
  }

  Widget _buildFileCard(VibePalette p, GitChangedFile file) {
    final expanded = _expandedFiles.contains(file.diffCacheKey);
    final stColor = _statusColor(p, file.status);

    return Container(
      decoration: BoxDecoration(
        color: p.panelAlt,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: expanded ? p.accent.withValues(alpha: 0.45) : p.border,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => _toggleFileExpanded(file),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(4, 6, 4, 6),
              child: Row(
                children: [
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: file.staged ? '取消暂存' : '暂存',
                    onPressed: _busy ? null : () => unawaited(_toggleStage(file)),
                    icon: Icon(
                      file.staged
                          ? Icons.check_box_rounded
                          : Icons.check_box_outline_blank_rounded,
                      size: 19,
                      color: file.staged ? p.accent : p.muted,
                    ),
                  ),
                  Container(
                    width: 22,
                    height: 22,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: stColor.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: stColor.withValues(alpha: 0.4)),
                    ),
                    child: Text(
                      file.status,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        fontFamily: 'monospace',
                        color: stColor,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          file.path,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: p.text,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Row(
                          children: [
                            if (file.staged)
                              Padding(
                                padding: const EdgeInsets.only(right: 6),
                                child: Text(
                                  '已暂存',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: p.accent,
                                  ),
                                ),
                              ),
                            if (file.additions > 0)
                              Padding(
                                padding: const EdgeInsets.only(right: 5),
                                child: Text(
                                  '+${file.additions}',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontFamily: 'monospace',
                                    fontWeight: FontWeight.w600,
                                    color: p.success,
                                  ),
                                ),
                              ),
                            if (file.deletions > 0)
                              Text(
                                '-${file.deletions}',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontFamily: 'monospace',
                                  fontWeight: FontWeight.w600,
                                  color: p.danger,
                                ),
                              ),
                            if (file.additions == 0 && file.deletions == 0)
                              Text(
                                expanded ? '收起 Diff' : '点击查看 Diff',
                                style: TextStyle(fontSize: 10.5, color: p.muted),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: '回滚该文件',
                    onPressed: _busy ? null : () => unawaited(_confirmDiscard(file)),
                    icon: Icon(Icons.undo_rounded, size: 17, color: p.danger),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: '发给 AI',
                    onPressed: _busy ? null : () => unawaited(_sendDiffToAi(file)),
                    icon: Icon(Icons.send_rounded, size: 16, color: p.accent),
                  ),
                ],
              ),
            ),
          ),
          if (expanded) ...[
            Divider(height: 1, color: p.border),
            const SizedBox(height: 6),
            _buildUnifiedDiffView(p, file),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final mq = MediaQuery.of(context);
    final bottomInset = mq.viewInsets.bottom;
    final availableHeight = math.max(
      260.0,
      (mq.size.height - bottomInset) * 0.88,
    );

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: bottomInset),
        child: SizedBox(
          height: availableHeight,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.difference_outlined, size: 19, color: p.accent),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        'Git 变更与 Diff',
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w700,
                          color: p.text,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: '刷新状态',
                      visualDensity: VisualDensity.compact,
                      onPressed: (_loading || _busy)
                          ? null
                          : () => unawaited(_refreshStatus(clearDiffCache: true)),
                      icon: _loading
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Icon(Icons.refresh_rounded, color: p.accent),
                    ),
                    IconButton(
                      tooltip: '关闭',
                      visualDensity: VisualDensity.compact,
                      onPressed: () => Navigator.of(context).pop(),
                      icon: Icon(Icons.close_rounded, color: p.muted),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                _buildRepoSelector(p),
                if (_busy)
                  const Padding(
                    padding: EdgeInsets.only(bottom: 6),
                    child: LinearProgressIndicator(minHeight: 2),
                  ),
                if (_error != null) ...[
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: p.danger.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: p.danger.withValues(alpha: 0.35)),
                    ),
                    child: Row(
                      children: [
                        Icon(Icons.error_outline_rounded,
                            size: 16, color: p.danger),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _error!,
                            style: TextStyle(fontSize: 12, color: p.danger),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                if (_status != null) ...[
                  _buildBranchAndStashBar(p, _status!),
                  const SizedBox(height: 8),
                  _buildCommitPanel(p, _status!),
                  const SizedBox(height: 8),
                ],
                Expanded(
                  child: _loading && _status == null
                      ? const Center(child: CircularProgressIndicator())
                      : (_status == null || !_status!.isGitRepo)
                          ? Center(
                              child: Text(
                                _status?.isGitRepo == false
                                    ? '当前目录不是 Git 仓库，可在上方切换其他 Git 项目'
                                    : '暂无 Git 状态信息',
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: 13, color: p.muted),
                              ),
                            )
                          : _status!.isClean
                              ? Center(
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.check_circle_outline_rounded,
                                        size: 36,
                                        color: p.success,
                                      ),
                                      const SizedBox(height: 8),
                                      Text(
                                        '工作区干净，暂无未提交变更',
                                        style: TextStyle(
                                          fontSize: 13,
                                          color: p.muted,
                                        ),
                                      ),
                                    ],
                                  ),
                                )
                              : ListView.separated(
                                  itemCount: _status!.files.length,
                                  separatorBuilder: (_, __) =>
                                      const SizedBox(height: 8),
                                  itemBuilder: (_, i) =>
                                      _buildFileCard(p, _status!.files[i]),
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
