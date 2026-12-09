import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/pinned_http_client.dart';
import 'miniapp_models.dart';

class MiniAppStoreState {
  const MiniAppStoreState({
    this.items = const [],
    this.miniappsDir = '',
    this.loading = false,
    this.syncing = false,
    this.error,
  });

  final List<MiniAppEntry> items;
  final String miniappsDir;
  final bool loading;
  final bool syncing;
  final String? error;

  MiniAppStoreState copyWith({
    List<MiniAppEntry>? items,
    String? miniappsDir,
    bool? loading,
    bool? syncing,
    String? error,
    bool clearError = false,
  }) {
    return MiniAppStoreState(
      items: items ?? this.items,
      miniappsDir: miniappsDir ?? this.miniappsDir,
      loading: loading ?? this.loading,
      syncing: syncing ?? this.syncing,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

final miniAppStoreProvider =
    StateNotifierProvider<MiniAppStore, MiniAppStoreState>((ref) {
  return MiniAppStore();
});

class MiniAppStore extends StateNotifier<MiniAppStoreState> {
  MiniAppStore() : super(const MiniAppStoreState());

  static const String _prefsKey = 'vh_miniapps_cache_v1';
  String _activeHostKey = '';
  String? _loadedHostKey;
  int _syncSeq = 0;

  static String hostKeyForBase(String? hostHttpBase) {
    final uri = Uri.tryParse((hostHttpBase ?? '').trim());
    if (uri == null || uri.host.isEmpty) return '';
    final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
    return '${uri.host.toLowerCase()}_$port'
        .replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
  }

  String _prefsKeyForHost(String hostKey) =>
      hostKey.isEmpty ? _prefsKey : 'vh_miniapps_cache_host_$hostKey';

  String _resolveTargetKey(String? hostHttpBase) {
    final key = hostKeyForBase(hostHttpBase);
    return key.isNotEmpty ? key : _activeHostKey;
  }

  Future<void> switchHost(String? hostHttpBase) =>
      ensureLoaded(hostHttpBase: hostHttpBase);

  Future<void> ensureLoaded({String? hostHttpBase}) async {
    final nextKey = hostKeyForBase(hostHttpBase);
    if (nextKey != _activeHostKey) {
      _activeHostKey = nextKey;
      _loadedHostKey = null;
      ++_syncSeq;
      state = const MiniAppStoreState();
    }
    if (_loadedHostKey == nextKey) return;
    _loadedHostKey = nextKey;
    final seq = _syncSeq;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (seq != _syncSeq) return;
      final raw = prefs.getString(_prefsKeyForHost(nextKey));
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        final list = decoded
            .whereType<Map>()
            .map((m) => MiniAppEntry.fromJson(Map<String, dynamic>.from(m)))
            .where((e) => e.id.isNotEmpty)
            .toList();
        if (seq == _syncSeq && list.isNotEmpty && state.items.isEmpty) {
          state = state.copyWith(items: list);
        }
      }
    } catch (e) {
      debugPrint('Failed loading cached miniapps: $e');
    }
  }

  Future<void> _saveCache(
    List<MiniAppEntry> items, {
    required String hostKey,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final encoded = jsonEncode(items.map((e) => e.toJson()).toList());
      await prefs.setString(_prefsKeyForHost(hostKey), encoded);
    } catch (e) {
      debugPrint('Failed saving miniapps cache: $e');
    }
  }

  Future<void> applyRemoteSync(
    List<Map<String, dynamic>> rawList, {
    String? miniappsDir,
    String? hostHttpBase,
  }) async {
    final targetKey = _resolveTargetKey(hostHttpBase);
    if (targetKey != _activeHostKey) {
      _activeHostKey = targetKey;
      _loadedHostKey = targetKey;
      ++_syncSeq;
    }
    final parsed = rawList
        .map((m) => MiniAppEntry.fromJson(Map<String, dynamic>.from(m)))
        .where((e) => e.id.isNotEmpty)
        .toList();
    state = state.copyWith(
      items: parsed,
      miniappsDir: (miniappsDir != null && miniappsDir.isNotEmpty)
          ? miniappsDir
          : state.miniappsDir,
      clearError: true,
    );
    await _saveCache(parsed, hostKey: targetKey);
  }

  Uri? _buildUri(String hostHttpBase, String path) {
    final base = hostHttpBase.trim();
    if (base.isEmpty) return null;
    final parsed = Uri.tryParse(base);
    if (parsed == null || !parsed.hasScheme || parsed.host.isEmpty) {
      return null;
    }
    final basePath = parsed.path.endsWith('/')
        ? parsed.path.substring(0, parsed.path.length - 1)
        : parsed.path;
    return parsed.replace(path: '$basePath$path');
  }

  Future<void> refreshFromHost({
    required String? hostHttpBase,
    required String hostToken,
    String tlsCertSha256 = '',
  }) async {
    await ensureLoaded(hostHttpBase: hostHttpBase);
    final targetKey = _resolveTargetKey(hostHttpBase);
    final uri = _buildUri(hostHttpBase ?? '', '/api/miniapps');
    if (uri == null) return;

    final seq = ++_syncSeq;
    state = state.copyWith(loading: true, clearError: true);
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
      if (resp.statusCode != 200 || (decoded is Map && decoded['ok'] == false)) {
        final msg = decoded is Map ? (decoded['message'] as String?) : null;
        throw StateError(msg ?? 'HTTP ${resp.statusCode}');
      }
      final rawList = decoded is Map ? decoded['miniapps'] : null;
      final parsed = rawList is List
          ? rawList
              .whereType<Map>()
              .map((m) => MiniAppEntry.fromJson(Map<String, dynamic>.from(m)))
              .where((e) => e.id.isNotEmpty)
              .toList()
          : <MiniAppEntry>[];
      final dir = decoded is Map
          ? ((decoded['miniapps_dir'] as String?) ?? state.miniappsDir)
          : state.miniappsDir;
      await _saveCache(parsed, hostKey: targetKey);
      if (seq != _syncSeq) return;
      state = state.copyWith(
        items: parsed,
        miniappsDir: dir,
        loading: false,
        clearError: true,
      );
    } catch (e) {
      if (seq == _syncSeq) {
        state = state.copyWith(loading: false, error: '获取小程序失败: $e');
      }
    } finally {
      client.close(force: true);
    }
  }

  Future<MiniAppEntry?> upsertToHost({
    required String? hostHttpBase,
    required String hostToken,
    String tlsCertSha256 = '',
    required MiniAppEntry draft,
  }) async {
    final uri = _buildUri(hostHttpBase ?? '', '/api/miniapps');
    if (uri == null) return null;

    state = state.copyWith(syncing: true, clearError: true);
    final client = createPinnedHttpClient(
      pinnedCertSha256: tlsCertSha256,
      connectionTimeout: const Duration(seconds: 4),
    );
    try {
      final req = await client.postUrl(uri);
      applyAuthHeaders(req, hostToken);
      req.headers.contentType = ContentType.json;
      final payload = jsonEncode({
        if (draft.id.isNotEmpty && !draft.id.startsWith('adhoc:')) 'id': draft.id,
        'name': draft.name,
        'kind': draft.kind.wireValue,
        'port': draft.port,
        'path': draft.path,
        if (draft.entry.isNotEmpty) 'entry': draft.entry,
        'subpath': draft.subpath,
        'url': draft.url,
        'icon': draft.icon,
        'color': draft.color,
        'description': draft.description,
        'bridge_enabled': draft.effectiveBridgeEnabled,
        'pinned': draft.pinned,
      });
      final bytes = utf8.encode(payload);
      req.contentLength = bytes.length;
      req.add(bytes);
      final resp = await req.close().timeout(const Duration(seconds: 6));
      final body = await utf8.decoder.bind(resp).join();
      final decoded = jsonDecode(body);
      if (resp.statusCode != 200 || (decoded is Map && decoded['ok'] == false)) {
        final msg = decoded is Map ? (decoded['message'] as String?) : null;
        throw StateError(msg ?? 'HTTP ${resp.statusCode}');
      }
      final rawList = decoded is Map ? decoded['miniapps'] : null;
      final parsed = rawList is List
          ? rawList
              .whereType<Map>()
              .map((m) => MiniAppEntry.fromJson(Map<String, dynamic>.from(m)))
              .where((e) => e.id.isNotEmpty)
              .toList()
          : state.items;
      final savedItemRaw = decoded is Map ? decoded['item'] : null;
      final savedItem = savedItemRaw is Map
          ? MiniAppEntry.fromJson(Map<String, dynamic>.from(savedItemRaw))
          : null;
      state = state.copyWith(items: parsed, syncing: false, clearError: true);
      await _saveCache(parsed, hostKey: _resolveTargetKey(hostHttpBase));
      return savedItem;
    } catch (e) {
      state = state.copyWith(syncing: false, error: '保存小程序失败: $e');
      rethrow;
    } finally {
      client.close(force: true);
    }
  }

  Future<MiniAppEntry?> patchOnHost({
    required String? hostHttpBase,
    required String hostToken,
    String tlsCertSha256 = '',
    required String appId,
    required Map<String, dynamic> fields,
  }) async {
    final encodedId = Uri.encodeComponent(appId);
    final uri = _buildUri(hostHttpBase ?? '', '/api/miniapps/$encodedId');
    if (uri == null) return null;

    final client = createPinnedHttpClient(
      pinnedCertSha256: tlsCertSha256,
      connectionTimeout: const Duration(seconds: 4),
    );
    try {
      final req = await client.patchUrl(uri);
      applyAuthHeaders(req, hostToken);
      req.headers.contentType = ContentType.json;
      final bytes = utf8.encode(jsonEncode(fields));
      req.contentLength = bytes.length;
      req.add(bytes);
      final resp = await req.close().timeout(const Duration(seconds: 6));
      final body = await utf8.decoder.bind(resp).join();
      final decoded = jsonDecode(body);
      if (resp.statusCode != 200 || (decoded is Map && decoded['ok'] == false)) {
        final msg = decoded is Map ? (decoded['message'] as String?) : null;
        throw StateError(msg ?? 'HTTP ${resp.statusCode}');
      }
      final rawList = decoded is Map ? decoded['miniapps'] : null;
      final parsed = rawList is List
          ? rawList
              .whereType<Map>()
              .map((m) => MiniAppEntry.fromJson(Map<String, dynamic>.from(m)))
              .where((e) => e.id.isNotEmpty)
              .toList()
          : state.items;
      state = state.copyWith(items: parsed, clearError: true);
      await _saveCache(parsed, hostKey: _resolveTargetKey(hostHttpBase));
      final itemRaw = decoded is Map ? decoded['item'] : null;
      return itemRaw is Map
          ? MiniAppEntry.fromJson(Map<String, dynamic>.from(itemRaw))
          : null;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> deleteFromHost({
    required String? hostHttpBase,
    required String hostToken,
    String tlsCertSha256 = '',
    required String appId,
  }) async {
    final encodedId = Uri.encodeComponent(appId);
    final uri = _buildUri(hostHttpBase ?? '', '/api/miniapps/$encodedId');
    if (uri == null) return;

    final client = createPinnedHttpClient(
      pinnedCertSha256: tlsCertSha256,
      connectionTimeout: const Duration(seconds: 4),
    );
    try {
      final req = await client.deleteUrl(uri);
      applyAuthHeaders(req, hostToken);
      final resp = await req.close().timeout(const Duration(seconds: 6));
      final body = await utf8.decoder.bind(resp).join();
      final decoded = jsonDecode(body);
      if (resp.statusCode != 200 || (decoded is Map && decoded['ok'] == false)) {
        final msg = decoded is Map ? (decoded['message'] as String?) : null;
        throw StateError(msg ?? 'HTTP ${resp.statusCode}');
      }
      final rawList = decoded is Map ? decoded['miniapps'] : null;
      final parsed = rawList is List
          ? rawList
              .whereType<Map>()
              .map((m) => MiniAppEntry.fromJson(Map<String, dynamic>.from(m)))
              .where((e) => e.id.isNotEmpty)
              .toList()
          : state.items.where((e) => e.id != appId).toList();
      state = state.copyWith(items: parsed, clearError: true);
      await _saveCache(parsed, hostKey: _resolveTargetKey(hostHttpBase));
    } finally {
      client.close(force: true);
    }
  }
}
