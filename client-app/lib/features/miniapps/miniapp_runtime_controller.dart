import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../core/pinned_http_client.dart';
import '../mobile/dev_ports_sheet.dart';
import 'miniapp_models.dart';

typedef BridgeConfirmPermissionCallback = Future<bool> Function(
  MiniAppEntry app,
  String method,
  String summary,
);

class BridgeHostCallbacks {
  const BridgeHostCallbacks({
    required this.readHostHttpBase,
    required this.readHostToken,
    required this.readTlsCertSha256,
    required this.onToast,
    required this.onSendToAi,
    required this.confirmSensitivePermission,
  });

  final String? Function() readHostHttpBase;
  final String Function() readHostToken;
  final String Function() readTlsCertSha256;
  final void Function(String message, {bool isError}) onToast;
  final Future<bool> Function(String text, {bool autoEnter}) onSendToAi;
  final BridgeConfirmPermissionCallback confirmSensitivePermission;
}

/// Abstract WebView handle so headless tests can run LRU/Bridge logic cleanly.
abstract class MiniAppWebHandle {
  Future<void> loadRequest(Uri uri);
  Future<void> reload();
  Future<bool> canGoBack();
  Future<bool> canGoForward();
  Future<void> goBack();
  Future<void> goForward();
  Future<String?> getTitle();
  Future<void> runJavaScript(String script);
  Widget buildView(Key key);
  void dispose() {}
}

class MiniAppWebDelegateEvents {
  MiniAppWebDelegateEvents({
    required this.onNavigationRequest,
    required this.onPageStarted,
    required this.onPageFinished,
    required this.onProgress,
    required this.onUrlChange,
    required this.onWebResourceError,
    required this.onSslAuthError,
    required this.onBridgeMessage,
  });

  final FutureOr<NavigationDecision> Function(NavigationRequest req)
      onNavigationRequest;
  final void Function(String url) onPageStarted;
  final void Function(String url) onPageFinished;
  final void Function(int progress) onProgress;
  final void Function(String? url) onUrlChange;
  final void Function(WebResourceError err) onWebResourceError;
  final void Function(SslAuthError err) onSslAuthError;
  final void Function(String message) onBridgeMessage;
}

typedef MiniAppWebFactory = MiniAppWebHandle Function(
  MiniAppWebDelegateEvents events,
);

class _RealWebViewHandle implements MiniAppWebHandle {
  _RealWebViewHandle(MiniAppWebDelegateEvents events)
      : controller = WebViewController() {
    controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    controller.addJavaScriptChannel(
      'VibeBridgeChannel',
      onMessageReceived: (JavaScriptMessage msg) {
        events.onBridgeMessage(msg.message);
      },
    );
    controller.setNavigationDelegate(
      NavigationDelegate(
        onNavigationRequest: events.onNavigationRequest,
        onPageStarted: events.onPageStarted,
        onPageFinished: events.onPageFinished,
        onProgress: events.onProgress,
        onUrlChange: (change) => events.onUrlChange(change.url),
        onWebResourceError: events.onWebResourceError,
        onSslAuthError: events.onSslAuthError,
      ),
    );
  }

  final WebViewController controller;

  @override
  Future<void> loadRequest(Uri uri) => controller.loadRequest(uri);

  @override
  Future<void> reload() => controller.reload();

  @override
  Future<bool> canGoBack() => controller.canGoBack();

  @override
  Future<bool> canGoForward() => controller.canGoForward();

  @override
  Future<void> goBack() => controller.goBack();

  @override
  Future<void> goForward() => controller.goForward();

  @override
  Future<String?> getTitle() => controller.getTitle();

  @override
  Future<void> runJavaScript(String script) => controller.runJavaScript(script);

  @override
  Widget buildView(Key key) => WebViewWidget(key: key, controller: controller);

  @override
  void dispose() {}
}

class RunningMiniAppInstance {
  RunningMiniAppInstance({
    required this.entry,
    required this.launchUri,
    required this.web,
    this.currentUrl = '',
    this.pageTitle = '',
    this.progress = 0,
    this.canGoBack = false,
    this.canGoForward = false,
    this.errorMessage,
    this.bridgeInjected = false,
    this.sensitiveBridgeApproved = false,
    DateTime? lastAccessedAt,
  }) : lastAccessedAt = lastAccessedAt ?? DateTime.now();

  MiniAppEntry entry;
  Uri launchUri;
  final MiniAppWebHandle web;
  String currentUrl;
  String pageTitle;
  int progress;
  bool canGoBack;
  bool canGoForward;
  String? errorMessage;
  bool bridgeInjected;
  bool sensitiveBridgeApproved;
  DateTime lastAccessedAt;

  String get displayTitle =>
      pageTitle.trim().isNotEmpty ? pageTitle.trim() : entry.name;
}

final miniAppRuntimeProvider =
    ChangeNotifierProvider<MiniAppRuntimeController>((ref) {
  return MiniAppRuntimeController();
});

/// Static hook allowing nested sheets (e.g. File Preview / Remote Files) to
/// launch a path as a Mini-App without plumbing callbacks through every constructor.
typedef OpenStaticMiniAppHandler = Future<void> Function(
  String path, {
  String? name,
  bool pin,
});

OpenStaticMiniAppHandler? globalOpenStaticMiniAppHandler;

/// Manages keep-alive WebView instances (up to [maxAliveApps] with LRU eviction),
/// WeChat-style minimize/restore/close lifecycle, and origin-isolated JS Bridge.
class MiniAppRuntimeController extends ChangeNotifier {
  MiniAppRuntimeController({MiniAppWebFactory? webFactory})
      : _webFactory = webFactory ?? _defaultFactory;

  static const int maxAliveApps = 3;

  static MiniAppWebHandle _defaultFactory(MiniAppWebDelegateEvents events) =>
      _RealWebViewHandle(events);

  final MiniAppWebFactory _webFactory;
  final List<RunningMiniAppInstance> _instances = [];
  String? _activeAppId;
  BridgeHostCallbacks? _callbacks;

  List<RunningMiniAppInstance> get instances => List.unmodifiable(_instances);

  String? get activeAppId => _activeAppId;

  RunningMiniAppInstance? get activeInstance {
    final id = _activeAppId;
    if (id == null) return null;
    for (final inst in _instances) {
      if (inst.entry.id == id) return inst;
    }
    return null;
  }

  /// Most recently used instance (even while minimized).
  RunningMiniAppInstance? get latestInstance {
    if (_instances.isEmpty) return null;
    RunningMiniAppInstance best = _instances.first;
    for (final inst in _instances.skip(1)) {
      if (inst.lastAccessedAt.isAfter(best.lastAccessedAt)) {
        best = inst;
      }
    }
    return best;
  }

  void attachCallbacks(BridgeHostCallbacks callbacks) {
    _callbacks = callbacks;
  }

  Future<bool> openApp(
    MiniAppEntry entry, {
    required String? hostHttpBase,
    required String hostToken,
    bool forceReload = false,
  }) async {
    final launchUri = buildMiniAppLaunchUri(
      entry,
      hostHttpBase: hostHttpBase,
      hostToken: hostToken,
    );
    if (launchUri == null) {
      _callbacks?.onToast('无法构造小程序访问地址', isError: true);
      return false;
    }

    final existingIdx = _instances.indexWhere((e) => e.entry.id == entry.id);
    if (existingIdx != -1) {
      final inst = _instances[existingIdx];
      inst.entry = entry;
      inst.lastAccessedAt = DateTime.now();
      _activeAppId = entry.id;
      notifyListeners();
      if (forceReload || inst.launchUri.toString() != launchUri.toString()) {
        inst.launchUri = launchUri;
        inst.errorMessage = null;
        unawaited(inst.web.loadRequest(launchUri));
      }
      return true;
    }

    // Evict least-recently-used background instance if at capacity
    if (_instances.length >= maxAliveApps) {
      _evictLruInstance();
    }

    late RunningMiniAppInstance inst;
    final events = MiniAppWebDelegateEvents(
      onNavigationRequest: (NavigationRequest req) {
        final base = _callbacks?.readHostHttpBase() ?? hostHttpBase;
        final tok = _callbacks?.readHostToken() ?? hostToken;
        final redirected = resolveLoopbackRedirectUri(
          req.url,
          hostHttpBase: base,
          hostToken: tok,
        );
        if (redirected != null) {
          inst.currentUrl = redirected.toString();
          unawaited(inst.web.loadRequest(redirected));
          return NavigationDecision.prevent;
        }
        return NavigationDecision.navigate;
      },
      onPageStarted: (String url) {
        inst.currentUrl = url;
        inst.errorMessage = null;
        inst.bridgeInjected = false;
        inst.progress = 10;
        notifyListeners();
      },
      onPageFinished: (String url) {
        inst.currentUrl = url;
        inst.progress = 100;
        unawaited(_refreshNavMeta(inst));
        final base = _callbacks?.readHostHttpBase() ?? hostHttpBase;
        if (isTrustedMiniAppBridgeUrl(url, hostHttpBase: base, app: inst.entry)) {
          inst.bridgeInjected = true;
          unawaited(inst.web.runJavaScript(_buildBridgeInitScript(inst.entry)));
        }
        notifyListeners();
      },
      onProgress: (int progress) {
        inst.progress = progress.clamp(0, 100);
        notifyListeners();
      },
      onUrlChange: (String? url) {
        if (url != null && url.isNotEmpty) {
          inst.currentUrl = url;
          notifyListeners();
        }
      },
      onWebResourceError: (WebResourceError err) {
        if (err.isForMainFrame == true) {
          inst.errorMessage = err.description.isNotEmpty
              ? err.description
              : '页面加载失败 (${err.errorCode})';
          notifyListeners();
        }
      },
      onSslAuthError: (SslAuthError err) {
        final base = _callbacks?.readHostHttpBase() ?? hostHttpBase;
        final pinned = _callbacks?.readTlsCertSha256() ?? '';
        if (_shouldAllowSslError(inst, err, hostHttpBase: base, pinnedSha256: pinned)) {
          unawaited(err.proceed());
        } else {
          unawaited(err.cancel());
          inst.errorMessage = 'HTTPS 证书校验未通过，已阻止不安全连接';
          notifyListeners();
        }
      },
      onBridgeMessage: (String raw) {
        unawaited(_handleBridgeMessage(inst, raw));
      },
    );

    final handle = _webFactory(events);
    inst = RunningMiniAppInstance(
      entry: entry,
      launchUri: launchUri,
      web: handle,
      currentUrl: launchUri.toString(),
    );
    _instances.add(inst);
    _activeAppId = entry.id;
    notifyListeners();
    unawaited(handle.loadRequest(launchUri));
    return true;
  }

  void _evictLruInstance() {
    if (_instances.isEmpty) return;
    RunningMiniAppInstance? victim;
    for (final item in _instances) {
      if (item.entry.id == _activeAppId) continue;
      if (victim == null || item.lastAccessedAt.isBefore(victim.lastAccessedAt)) {
        victim = item;
      }
    }
    victim ??= _instances.first;
    _instances.remove(victim);
    victim.web.dispose();
  }

  bool _shouldAllowSslError(
    RunningMiniAppInstance inst,
    SslAuthError err, {
    required String? hostHttpBase,
    required String pinnedSha256,
  }) {
    if (inst.entry.kind == MiniAppKind.url) {
      return false;
    }
    final cur = Uri.tryParse(inst.currentUrl.isNotEmpty ? inst.currentUrl : inst.launchUri.toString());
    final base = Uri.tryParse((hostHttpBase ?? '').trim());
    if (cur == null || base == null) return false;
    final curPort = cur.hasPort ? cur.port : (cur.scheme == 'https' ? 443 : 80);
    final basePort = base.hasPort ? base.port : (base.scheme == 'https' ? 443 : 80);
    if (cur.host.toLowerCase() != base.host.toLowerCase() || curPort != basePort) {
      return false;
    }

    final normPinned = pinnedSha256.replaceAll(RegExp(r'[^0-9a-fA-F]'), '').toLowerCase();
    final certBytes = err.certificate?.data;
    if (normPinned.length == 64 && certBytes != null && certBytes.isNotEmpty) {
      final digest = sha256Bytes(certBytes);
      final hex = digest.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      return hex == normPinned;
    }
    return true;
  }

  Future<void> _refreshNavMeta(RunningMiniAppInstance inst) async {
    try {
      final back = await inst.web.canGoBack();
      final fwd = await inst.web.canGoForward();
      final title = await inst.web.getTitle();
      inst.canGoBack = back;
      inst.canGoForward = fwd;
      if (title != null && title.trim().isNotEmpty) {
        inst.pageTitle = title.trim();
      }
      notifyListeners();
    } catch (_) {}
  }

  void minimizeActive() {
    if (_activeAppId == null) return;
    _activeAppId = null;
    notifyListeners();
  }

  void restoreApp(String appId) {
    final idx = _instances.indexWhere((e) => e.entry.id == appId);
    if (idx == -1) return;
    _instances[idx].lastAccessedAt = DateTime.now();
    _activeAppId = appId;
    notifyListeners();
  }

  void closeApp(String appId) {
    final idx = _instances.indexWhere((e) => e.entry.id == appId);
    if (idx == -1) return;
    final removed = _instances.removeAt(idx);
    removed.web.dispose();
    if (_activeAppId == appId) {
      _activeAppId = null;
    }
    notifyListeners();
  }

  void closeAll() {
    for (final inst in _instances) {
      inst.web.dispose();
    }
    _instances.clear();
    _activeAppId = null;
    notifyListeners();
  }

  void updateEntryMetadata(MiniAppEntry updated) {
    for (final inst in _instances) {
      if (inst.entry.id == updated.id) {
        inst.entry = updated;
        notifyListeners();
        break;
      }
    }
  }

  Future<bool> handleSystemBack() async {
    final active = activeInstance;
    if (active == null) return false;
    if (await active.web.canGoBack()) {
      await active.web.goBack();
      unawaited(_refreshNavMeta(active));
      return true;
    }
    minimizeActive();
    return true;
  }

  Future<void> reloadActive() async {
    final active = activeInstance;
    if (active == null) return;
    active.errorMessage = null;
    notifyListeners();
    await active.web.reload();
  }

  /// Exposed `@visibleForTesting` so tests can exercise JS Bridge permissions & routing.
  @visibleForTesting
  Future<void> handleBridgeMessageForTest(
    RunningMiniAppInstance inst,
    String rawJson,
  ) =>
      _handleBridgeMessage(inst, rawJson);

  Future<void> _handleBridgeMessage(
    RunningMiniAppInstance inst,
    String rawJson,
  ) async {
    String reqId = '';
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is! Map) return;
      reqId = (decoded['id'] ?? '').toString();
      final method = (decoded['method'] ?? '').toString().trim();
      final params = decoded['params'] is Map
          ? Map<String, dynamic>.from(decoded['params'] as Map)
          : <String, dynamic>{};

      final cb = _callbacks;
      final base = cb?.readHostHttpBase();
      if (!isTrustedMiniAppBridgeUrl(
        inst.currentUrl.isNotEmpty ? inst.currentUrl : inst.launchUri.toString(),
        hostHttpBase: base,
        app: inst.entry,
      )) {
        await _resolveBridge(inst, reqId, false, null, 'Untrusted origin for VibeBridge');
        return;
      }

      switch (method) {
        case 'getInfo':
          await _resolveBridge(inst, reqId, true, {
            'id': inst.entry.id,
            'name': inst.entry.name,
            'kind': inst.entry.kind.wireValue,
            'port': inst.entry.port,
            'bridgeVersion': '1.0',
          }, null);
          return;
        case 'toast':
          final msg = (params['message'] ?? params['text'] ?? '').toString();
          cb?.onToast(msg, isError: params['isError'] == true);
          await _resolveBridge(inst, reqId, true, {'shown': true}, null);
          return;
        case 'copyText':
          final text = (params['text'] ?? '').toString();
          await Clipboard.setData(ClipboardData(text: text));
          await _resolveBridge(inst, reqId, true, {'copied': true}, null);
          return;
        case 'minimize':
          minimizeActive();
          await _resolveBridge(inst, reqId, true, {'minimized': true}, null);
          return;
        case 'close':
          final targetId = inst.entry.id;
          closeApp(targetId);
          return;
        case 'readFile':
          final path = (params['path'] ?? '').toString().trim();
          if (path.isEmpty) {
            await _resolveBridge(inst, reqId, false, null, 'path required');
            return;
          }
          final data = await _hostGetJson(
            cb,
            '/api/files/preview',
            query: {'path': path},
          );
          await _resolveBridge(inst, reqId, true, data['data'] ?? data, null);
          return;
        case 'listDir':
          final path = (params['path'] ?? '').toString().trim();
          final data = await _hostGetJson(
            cb,
            '/api/files/list',
            query: path.isEmpty ? null : {'path': path},
          );
          await _resolveBridge(inst, reqId, true, data['data'] ?? data, null);
          return;
        case 'getProxyErrors':
          final reqPort = (params['port'] as num?)?.toInt() ??
              (inst.entry.kind == MiniAppKind.port ? inst.entry.port : null);
          final errors = await fetchDevProxyErrors(
            hostHttpBase: cb?.readHostHttpBase() ?? '',
            hostToken: cb?.readHostToken() ?? '',
            tlsCertSha256: cb?.readTlsCertSha256() ?? '',
            port: reqPort,
          );
          await _resolveBridge(
            inst,
            reqId,
            true,
            errors.map((e) => e.toJson()).toList(),
            null,
          );
          return;
        case 'sendToAi':
          final text = (params['text'] ?? '').toString().trim();
          final autoEnter = params['autoEnter'] == true;
          if (text.isEmpty) {
            await _resolveBridge(inst, reqId, false, null, 'text required');
            return;
          }
          if (!inst.sensitiveBridgeApproved) {
            final allowed = await cb?.confirmSensitivePermission(
                  inst.entry,
                  'sendToAi',
                  '发送消息给 AI 对话：${text.length > 80 ? '${text.substring(0, 80)}…' : text}',
                ) ??
                false;
            if (!allowed) {
              await _resolveBridge(inst, reqId, false, null, 'User denied permission');
              return;
            }
            inst.sensitiveBridgeApproved = true;
          }
          final ok = await (cb?.onSendToAi(text, autoEnter: autoEnter) ??
              Future.value(false));
          await _resolveBridge(inst, reqId, ok, {'sent': ok}, ok ? null : 'Send failed');
          return;
        case 'writeFile':
          final path = (params['path'] ?? '').toString().trim();
          final text = (params['text'] ?? '').toString();
          if (path.isEmpty) {
            await _resolveBridge(inst, reqId, false, null, 'path required');
            return;
          }
          if (!inst.sensitiveBridgeApproved) {
            final allowed = await cb?.confirmSensitivePermission(
                  inst.entry,
                  'writeFile',
                  '写入宿主机文件：$path (${text.length} 字符)',
                ) ??
                false;
            if (!allowed) {
              await _resolveBridge(inst, reqId, false, null, 'User denied permission');
              return;
            }
            inst.sensitiveBridgeApproved = true;
          }
          final data = await _hostPostJson(
            cb,
            '/api/files/save',
            body: {'path': path, 'text': text},
          );
          await _resolveBridge(inst, reqId, true, data['data'] ?? data, null);
          return;
        default:
          await _resolveBridge(inst, reqId, false, null, 'Unsupported method: $method');
      }
    } catch (e) {
      if (reqId.isNotEmpty) {
        await _resolveBridge(inst, reqId, false, null, '$e');
      }
    }
  }

  Future<Map<String, dynamic>> _hostGetJson(
    BridgeHostCallbacks? cb,
    String apiPath, {
    Map<String, String>? query,
  }) async {
    final base = (cb?.readHostHttpBase() ?? '').trim();
    final tok = (cb?.readHostToken() ?? '').trim();
    final sha = cb?.readTlsCertSha256() ?? '';
    final parsed = Uri.tryParse(base);
    if (parsed == null || !parsed.hasScheme || parsed.host.isEmpty) {
      throw StateError('Host unavailable');
    }
    final basePath = parsed.path.endsWith('/')
        ? parsed.path.substring(0, parsed.path.length - 1)
        : parsed.path;
    final uri = parsed.replace(
      path: '$basePath$apiPath',
      queryParameters: (query == null || query.isEmpty) ? null : query,
    );
    final client = createPinnedHttpClient(
      pinnedCertSha256: sha,
      connectionTimeout: const Duration(seconds: 4),
    );
    try {
      final req = await client.getUrl(uri);
      applyAuthHeaders(req, tok);
      final resp = await req.close().timeout(const Duration(seconds: 6));
      final text = await utf8.decoder.bind(resp).join();
      final decoded = jsonDecode(text);
      if (resp.statusCode != 200 || (decoded is Map && decoded['ok'] == false)) {
        final msg = decoded is Map ? (decoded['message'] as String?) : null;
        throw StateError(msg ?? 'HTTP ${resp.statusCode}');
      }
      return decoded is Map<String, dynamic>
          ? decoded
          : Map<String, dynamic>.from(decoded as Map);
    } finally {
      client.close(force: true);
    }
  }

  Future<Map<String, dynamic>> _hostPostJson(
    BridgeHostCallbacks? cb,
    String apiPath, {
    required Map<String, dynamic> body,
  }) async {
    final base = (cb?.readHostHttpBase() ?? '').trim();
    final tok = (cb?.readHostToken() ?? '').trim();
    final sha = cb?.readTlsCertSha256() ?? '';
    final parsed = Uri.tryParse(base);
    if (parsed == null || !parsed.hasScheme || parsed.host.isEmpty) {
      throw StateError('Host unavailable');
    }
    final basePath = parsed.path.endsWith('/')
        ? parsed.path.substring(0, parsed.path.length - 1)
        : parsed.path;
    final uri = parsed.replace(path: '$basePath$apiPath');
    final client = createPinnedHttpClient(
      pinnedCertSha256: sha,
      connectionTimeout: const Duration(seconds: 4),
    );
    try {
      final req = await client.postUrl(uri);
      applyAuthHeaders(req, tok);
      req.headers.contentType = ContentType.json;
      final bytes = utf8.encode(jsonEncode(body));
      req.contentLength = bytes.length;
      req.add(bytes);
      final resp = await req.close().timeout(const Duration(seconds: 6));
      final text = await utf8.decoder.bind(resp).join();
      final decoded = jsonDecode(text);
      if (resp.statusCode != 200 || (decoded is Map && decoded['ok'] == false)) {
        final msg = decoded is Map ? (decoded['message'] as String?) : null;
        throw StateError(msg ?? 'HTTP ${resp.statusCode}');
      }
      return decoded is Map<String, dynamic>
          ? decoded
          : Map<String, dynamic>.from(decoded as Map);
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _resolveBridge(
    RunningMiniAppInstance inst,
    String reqId,
    bool ok,
    dynamic data,
    String? error,
  ) async {
    if (reqId.isEmpty) return;
    final jsCall =
        'window.__vhBridgeResolve&&window.__vhBridgeResolve(${jsonEncode(reqId)},${jsonEncode(ok)},${jsonEncode(data)},${jsonEncode(error)});';
    try {
      await inst.web.runJavaScript(jsCall);
    } catch (_) {}
  }

  String _buildBridgeInitScript(MiniAppEntry entry) {
    final info = jsonEncode({
      'id': entry.id,
      'name': entry.name,
      'kind': entry.kind.wireValue,
      'port': entry.port,
      'bridgeVersion': '1.0',
    });
    return '''
(() => {
  if (window.VibeBridge && window.VibeBridge.__installed) return;
  const pending = new Map();
  let seq = 0;
  window.__vhBridgeResolve = (id, ok, data, error) => {
    const entry = pending.get(String(id));
    if (!entry) return;
    pending.delete(String(id));
    if (ok) entry.resolve(data);
    else entry.reject(new Error(error || 'VibeBridge error'));
  };
  function call(method, params) {
    return new Promise((resolve, reject) => {
      if (!window.VibeBridgeChannel || typeof window.VibeBridgeChannel.postMessage !== 'function') {
        reject(new Error('VibeBridgeChannel unavailable'));
        return;
      }
      const id = 'vhb_' + (++seq) + '_' + Date.now();
      pending.set(id, { resolve, reject });
      window.VibeBridgeChannel.postMessage(JSON.stringify({ id, method, params: params || {} }));
    });
  }
  window.VibeBridge = {
    __installed: true,
    info: $info,
    call,
    getInfo: () => call('getInfo'),
    toast: (message, isError) => call('toast', { message: String(message || ''), isError: !!isError }),
    copyText: (text) => call('copyText', { text: String(text || '') }),
    minimize: () => call('minimize'),
    close: () => call('close'),
    readFile: (path) => call('readFile', { path: String(path || '') }),
    listDir: (path) => call('listDir', { path: String(path || '') }),
    writeFile: (path, text) => call('writeFile', { path: String(path || ''), text: String(text || '') }),
    sendToAi: (text, autoEnter) => call('sendToAi', { text: String(text || ''), autoEnter: !!autoEnter }),
    getProxyErrors: (port) => call('getProxyErrors', port != null ? { port } : {})
  };
})();
''';
  }
}
