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
import 'miniapp_window_bridge.dart';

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
    this.readIsDark,
    required this.onToast,
    required this.onSendToAi,
    required this.confirmSensitivePermission,
    this.onPinMiniApp,
  });

  final String? Function() readHostHttpBase;
  final String Function() readHostToken;
  final String Function() readTlsCertSha256;
  final bool Function()? readIsDark;
  final void Function(String message, {bool isError}) onToast;
  final Future<bool> Function(String text, {bool autoEnter}) onSendToAi;
  final BridgeConfirmPermissionCallback confirmSensitivePermission;
  final Future<MiniAppEntry?> Function(MiniAppEntry draft)? onPinMiniApp;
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
    this.onPullRefresh,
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
  final VoidCallback? onPullRefresh;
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
    controller.addJavaScriptChannel(
      'VibePullRefreshChannel',
      onMessageReceived: (JavaScriptMessage msg) {
        if (msg.message.trim() == 'refresh') {
          events.onPullRefresh?.call();
        }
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

class _NativeWindowHandle implements MiniAppWebHandle {
  _NativeWindowHandle(this.appId);

  final String appId;

  @override
  Future<void> loadRequest(Uri uri) async {}

  @override
  Future<void> reload() => MiniAppWindowBridge.reloadWindow(appId);

  @override
  Future<bool> canGoBack() async => false;

  @override
  Future<bool> canGoForward() async => false;

  @override
  Future<void> goBack() async {}

  @override
  Future<void> goForward() async {}

  @override
  Future<String?> getTitle() async => null;

  @override
  Future<void> runJavaScript(String script) async {}

  @override
  Widget buildView(Key key) => SizedBox.shrink(key: key);

  @override
  void dispose() {
    unawaited(MiniAppWindowBridge.closeWindow(appId));
  }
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
    this.isRefreshing = false,
    this.isNativeWindow = false,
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
  bool isRefreshing;
  bool isNativeWindow;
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
      : _hasCustomFactory = webFactory != null,
        _webFactory = webFactory ?? _defaultFactory;

  static const int maxAliveApps = 3;

  static MiniAppWebHandle _defaultFactory(MiniAppWebDelegateEvents events) =>
      _RealWebViewHandle(events);

  final bool _hasCustomFactory;
  final MiniAppWebFactory _webFactory;
  final List<RunningMiniAppInstance> _instances = [];
  String? _activeAppId;
  BridgeHostCallbacks? _callbacks;
  bool _preferSeparateWindow = true;

  bool get preferSeparateWindow => _preferSeparateWindow;

  void setPreferSeparateWindow(bool value) {
    if (_preferSeparateWindow == value) return;
    _preferSeparateWindow = value;
    notifyListeners();
  }

  List<RunningMiniAppInstance> get instances => List.unmodifiable(_instances);

  String? get activeAppId => _activeAppId;

  RunningMiniAppInstance? get activeInstance {
    final id = _activeAppId;
    if (id == null) return null;
    for (final inst in _instances) {
      if (inst.entry.id == id && !inst.isNativeWindow) return inst;
    }
    return null;
  }

  /// Most recently used embedded instance (for floating pill).
  RunningMiniAppInstance? get latestEmbeddedInstance {
    RunningMiniAppInstance? best;
    for (final inst in _instances) {
      if (inst.isNativeWindow) continue;
      if (best == null || inst.lastAccessedAt.isAfter(best.lastAccessedAt)) {
        best = inst;
      }
    }
    return best;
  }

  /// Most recently used instance across both embedded and native windows.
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
    if (!_hasCustomFactory) {
      MiniAppWindowBridge.setEventHandler(_onNativeWindowEvent);
    }
  }

  void _onNativeWindowEvent(String method, Map<String, dynamic> args) {
    final appId = (args['appId'] ?? '').toString().trim();
    if (appId.isEmpty) return;
    final idx = _instances.indexWhere((e) => e.entry.id == appId);
    switch (method) {
      case 'onWindowClosed':
        if (idx != -1) {
          _instances.removeAt(idx);
          if (_activeAppId == appId) _activeAppId = null;
          notifyListeners();
        }
        return;
      case 'onWindowTitleChanged':
        if (idx != -1) {
          final title = (args['title'] ?? '').toString().trim();
          if (title.isNotEmpty) {
            _instances[idx].pageTitle = title;
            notifyListeners();
          }
        }
        return;
      case 'onWindowAction':
        final action = (args['action'] ?? '').toString().trim();
        if (action == 'pin') {
          final pinFn = _callbacks?.onPinMiniApp;
          if (pinFn == null) return;
          final incomingTitle = (args['title'] ?? '').toString().trim();
          final MiniAppEntry draft;
          if (idx != -1) {
            final inst = _instances[idx];
            final baseName =
                incomingTitle.isNotEmpty ? incomingTitle : inst.displayTitle;
            draft = inst.entry.copyWith(name: baseName, pinned: true);
          } else {
            final kindWire = (args['kind'] ?? 'port').toString().trim();
            final kind = MiniAppKind.fromWire(kindWire);
            final port = (args['port'] as num?)?.toInt() ?? 0;
            final url = (args['url'] ?? '').toString().trim();
            final fallbackName = incomingTitle.isNotEmpty
                ? incomingTitle
                : (kind == MiniAppKind.port && port > 0
                    ? '端口 :$port'
                    : (url.isNotEmpty ? url : appId));
            draft = MiniAppEntry(
              id: '',
              name: fallbackName,
              kind: kind,
              port: port,
              url: kind == MiniAppKind.url ? url : '',
              bridgeEnabled: kind != MiniAppKind.url,
              pinned: true,
            );
          }
          unawaited(
            pinFn(draft).then((saved) {
              if (saved != null) {
                updateEntryMetadata(saved);
              }
              _callbacks?.onToast('已固定到小程序桌面');
            }).catchError((e) {
              _callbacks?.onToast('固定失败: $e', isError: true);
            }),
          );
          return;
        }
        if (action == 'sendErrorsToAi') {
          final port = (args['port'] as num?)?.toInt() ??
              (idx != -1 ? _instances[idx].entry.port : 0);
          final base = _callbacks?.readHostHttpBase() ?? '';
          if (base.isNotEmpty && port > 0) {
            unawaited(
              sendDevProxyErrorsToAi(
                hostHttpBase: base,
                hostToken: _callbacks?.readHostToken() ?? '',
                tlsCertSha256: _callbacks?.readTlsCertSha256() ?? '',
                port: port,
              ).then((msg) => _callbacks?.onToast(msg)).catchError((e) {
                _callbacks?.onToast('发送报错失败: $e', isError: true);
              }),
            );
          }
        }
        return;
      case 'onBridgeRequest':
        if (idx == -1) return;
        final inst = _instances[idx];
        final curUrl = (args['currentUrl'] ?? '').toString();
        if (curUrl.isNotEmpty) inst.currentUrl = curUrl;
        final rawJson = (args['rawJson'] ?? '').toString();
        if (rawJson.isNotEmpty) {
          unawaited(_handleBridgeMessage(inst, rawJson));
        }
        return;
    }
  }

  Future<bool> openApp(
    MiniAppEntry entry, {
    required String? hostHttpBase,
    required String hostToken,
    bool forceReload = false,
    bool? separateWindow,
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

    final useNativeWindow = (separateWindow ?? _preferSeparateWindow) &&
        !_hasCustomFactory &&
        MiniAppWindowBridge.isMultiWindowSupported;

    if (useNativeWindow) {
      final tintHex =
          '#${(entry.tintColor.toARGB32() & 0x00FFFFFF).toRadixString(16).padLeft(6, '0')}';
      final opened = await MiniAppWindowBridge.openWindow(
        appId: entry.id,
        title: entry.name,
        subtitle: entry.subtitle,
        kind: entry.kind.wireValue,
        port: entry.port,
        launchUrl: launchUri.toString(),
        hostHttpBase: (hostHttpBase ?? '').trim(),
        hostToken: hostToken.trim(),
        tlsCertSha256: _callbacks?.readTlsCertSha256() ?? '',
        bridgeEnabled: entry.effectiveBridgeEnabled,
        tintColor: tintHex,
        pinned: entry.pinned,
        isDark: _callbacks?.readIsDark?.call() ?? false,
        forceReload: forceReload,
      );
      if (opened) {
        final existingIdx = _instances.indexWhere((e) => e.entry.id == entry.id);
        if (existingIdx != -1) {
          final prev = _instances[existingIdx];
          if (!prev.isNativeWindow) {
            prev.web.dispose();
            _instances[existingIdx] = RunningMiniAppInstance(
              entry: entry,
              launchUri: launchUri,
              web: _NativeWindowHandle(entry.id),
              currentUrl: launchUri.toString(),
              isNativeWindow: true,
            );
          } else {
            prev.entry = entry;
            prev.launchUri = launchUri;
            prev.lastAccessedAt = DateTime.now();
          }
        } else {
          _instances.add(
            RunningMiniAppInstance(
              entry: entry,
              launchUri: launchUri,
              web: _NativeWindowHandle(entry.id),
              currentUrl: launchUri.toString(),
              isNativeWindow: true,
            ),
          );
        }
        if (_activeAppId == entry.id) {
          _activeAppId = null;
        }
        notifyListeners();
        return true;
      }
    }

    final existingIdx = _instances.indexWhere((e) => e.entry.id == entry.id);
    if (existingIdx != -1) {
      final inst = _instances[existingIdx];
      if (inst.isNativeWindow) {
        // Switching from native window to embedded Flutter mode cleanly
        await MiniAppWindowBridge.closeWindow(entry.id);
        _instances.removeAt(existingIdx);
      } else {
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
    }

    // Evict least-recently-used background embedded instance if at capacity
    final embeddedCount = _instances.where((e) => !e.isNativeWindow).length;
    if (embeddedCount >= maxAliveApps) {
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
        inst.isRefreshing = false;
        unawaited(_refreshNavMeta(inst));
        unawaited(inst.web.runJavaScript(buildPullToRefreshScript()));
        final base = _callbacks?.readHostHttpBase() ?? hostHttpBase;
        if (isTrustedMiniAppBridgeUrl(url, hostHttpBase: base, app: inst.entry)) {
          inst.bridgeInjected = true;
          unawaited(inst.web.runJavaScript(_buildBridgeInitScript(inst.entry)));
        }
        notifyListeners();
      },
      onProgress: (int progress) {
        inst.progress = progress.clamp(0, 100);
        if (inst.progress >= 100) {
          inst.isRefreshing = false;
        }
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
          inst.isRefreshing = false;
          inst.errorMessage = err.errorCode == -1022
              ? 'iOS ATS 安全策略拦截了 HTTP 连接，请更新重装最新版 IPA (Native #13)'
              : (err.description.isNotEmpty
                  ? err.description
                  : '页面加载失败 (${err.errorCode})');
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
          inst.isRefreshing = false;
          inst.errorMessage = 'HTTPS 证书校验未通过，已阻止不安全连接';
          notifyListeners();
        }
      },
      onBridgeMessage: (String raw) {
        unawaited(_handleBridgeMessage(inst, raw));
      },
      onPullRefresh: () {
        unawaited(reloadInstance(inst));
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
    RunningMiniAppInstance? victim;
    for (final item in _instances) {
      if (item.isNativeWindow || item.entry.id == _activeAppId) continue;
      if (victim == null || item.lastAccessedAt.isBefore(victim.lastAccessedAt)) {
        victim = item;
      }
    }
    if (victim == null) {
      for (final item in _instances) {
        if (!item.isNativeWindow) {
          victim = item;
          break;
        }
      }
    }
    if (victim == null) return;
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
    final inst = _instances[idx];
    inst.lastAccessedAt = DateTime.now();
    if (inst.isNativeWindow) {
      unawaited(MiniAppWindowBridge.focusWindow(appId));
      notifyListeners();
      return;
    }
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

  Uri? _buildReauthReloadUri(RunningMiniAppInstance inst) {
    if (inst.isNativeWindow || inst.entry.kind == MiniAppKind.url) return null;
    final cb = _callbacks;
    final baseRaw = (cb?.readHostHttpBase() ?? '').trim();
    final tok = (cb?.readHostToken() ?? '').trim();
    if (baseRaw.isEmpty || tok.isEmpty) return null;

    final curRaw =
        inst.currentUrl.isNotEmpty ? inst.currentUrl : inst.launchUri.toString();
    final cur = Uri.tryParse(curRaw);
    final base = Uri.tryParse(baseRaw);
    if (cur == null || base == null || cur.host.isEmpty || base.host.isEmpty) {
      return null;
    }
    final curScheme = cur.scheme.toLowerCase();
    final baseScheme = base.scheme.toLowerCase();
    if (curScheme != baseScheme ||
        cur.host.toLowerCase() != base.host.toLowerCase()) {
      return null;
    }
    final curPort = cur.hasPort ? cur.port : (curScheme == 'https' ? 443 : 80);
    final basePort =
        base.hasPort ? base.port : (baseScheme == 'https' ? 443 : 80);
    if (curPort != basePort) return null;

    final basePath = base.path.endsWith('/')
        ? base.path.substring(0, base.path.length - 1)
        : base.path;
    if (!cur.path.startsWith('$basePath/api/dev-proxy/') &&
        !cur.path.startsWith('$basePath/api/miniapps/static/')) {
      return null;
    }
    if ((cur.queryParameters['vh_token'] ?? '').isNotEmpty) return null;

    final nextParams = Map<String, String>.from(cur.queryParameters)
      ..['vh_token'] = tok;
    return cur.replace(queryParameters: nextParams);
  }

  Future<void> reloadInstance(RunningMiniAppInstance inst) async {
    inst.errorMessage = null;
    inst.isRefreshing = true;
    notifyListeners();
    try {
      final reauthUri = _buildReauthReloadUri(inst);
      if (reauthUri != null) {
        await inst.web.loadRequest(reauthUri);
      } else {
        await inst.web.reload();
      }
    } finally {
      Future<void>.delayed(const Duration(seconds: 6), () {
        if (inst.isRefreshing) {
          inst.isRefreshing = false;
          notifyListeners();
        }
      });
    }
  }

  Future<void> reloadActive() async {
    final active = activeInstance;
    if (active == null) return;
    await reloadInstance(active);
  }

  /// Exposed `@visibleForTesting` so tests can exercise JS Bridge permissions & routing.
  @visibleForTesting
  Future<void> handleBridgeMessageForTest(
    RunningMiniAppInstance inst,
    String rawJson,
  ) =>
      _handleBridgeMessage(inst, rawJson);

  /// Exposed `@visibleForTesting` so unit tests can simulate native Android window callbacks.
  @visibleForTesting
  void onNativeWindowEventForTest(String method, Map<String, dynamic> args) =>
      _onNativeWindowEvent(method, args);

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
    if (inst.isNativeWindow) {
      await MiniAppWindowBridge.resolveBridge(
        appId: inst.entry.id,
        reqId: reqId,
        ok: ok,
        dataJson: jsonEncode(data),
        error: error,
      );
      return;
    }
    final jsCall =
        'window.__vhBridgeResolve&&window.__vhBridgeResolve(${jsonEncode(reqId)},${jsonEncode(ok)},${jsonEncode(data)},${jsonEncode(error)});';
    try {
      await inst.web.runJavaScript(jsCall);
    } catch (_) {}
  }

  /// Injects an isolated Shadow DOM pull-to-refresh touch handler for embedded WebViews.
  /// Uses a dedicated channel (`VibePullRefreshChannel`) and never exposes `VibeBridge`.
  @visibleForTesting
  String buildPullToRefreshScript() {
    return r'''
(() => {
  if (window.__vhPullRefreshInstalled) return;
  window.__vhPullRefreshInstalled = true;
  const TRIGGER_PX = 72;
  const MAX_PX = 108;
  let startX = 0, startY = 0, pulling = false, dist = 0;
  let pill = null, textEl = null;

  function ensurePill() {
    if (pill || !document.body) return;
    const host = document.createElement('div');
    host.id = '__vh_pull_refresh_host';
    host.style.cssText = 'position:fixed;top:10px;left:50%;transform:translate(-50%,-80px);z-index:2147483647;pointer-events:none;transition:transform 0.16s ease,opacity 0.16s ease;opacity:0;';
    const shadow = host.attachShadow({ mode: 'open' });
    shadow.innerHTML = '<style>.p{display:flex;align-items:center;gap:6px;padding:6px 14px;border-radius:999px;background:rgba(15,23,42,0.88);color:#f8fafc;font:600 12px/1.2 system-ui,-apple-system,sans-serif;box-shadow:0 6px 20px rgba(0,0,0,0.28);backdrop-filter:blur(8px);}</style><div class="p"><span id="t">下拉刷新</span></div>';
    document.body.appendChild(host);
    pill = host;
    textEl = shadow.getElementById('t');
  }

  function isScrolledToTop(target) {
    if ((window.scrollY || document.documentElement.scrollTop || document.body.scrollTop || 0) > 1) {
      return false;
    }
    let el = target;
    while (el && el !== document && el !== document.documentElement) {
      if (el.nodeType === 1 && el.scrollTop > 1 && el.scrollHeight > el.clientHeight + 2) {
        return false;
      }
      el = el.parentNode;
    }
    return true;
  }

  document.addEventListener('touchstart', (e) => {
    if (!e.touches || e.touches.length !== 1) { pulling = false; return; }
    if (!isScrolledToTop(e.target)) { pulling = false; return; }
    startX = e.touches[0].clientX;
    startY = e.touches[0].clientY;
    dist = 0;
    pulling = true;
  }, { passive: true });

  document.addEventListener('touchmove', (e) => {
    if (!pulling || !e.touches || e.touches.length !== 1) return;
    const dx = e.touches[0].clientX - startX;
    const dy = e.touches[0].clientY - startY;
    if (dy <= 6 || Math.abs(dx) > dy * 0.85) {
      if (dy < -4) pulling = false;
      return;
    }
    if (!isScrolledToTop(e.target)) { pulling = false; return; }
    ensurePill();
    dist = Math.min(MAX_PX, dy * 0.52);
    if (pill && textEl) {
      pill.style.transition = 'none';
      pill.style.opacity = String(Math.min(1, dist / 36));
      pill.style.transform = 'translate(-50%, ' + Math.round(dist - 22) + 'px)';
      textEl.textContent = dist >= TRIGGER_PX ? '松开刷新' : '下拉刷新';
    }
  }, { passive: true });

  function resetPill() {
    if (!pill) return;
    pill.style.transition = 'transform 0.18s ease,opacity 0.18s ease';
    pill.style.transform = 'translate(-50%,-80px)';
    pill.style.opacity = '0';
  }

  document.addEventListener('touchend', () => {
    if (!pulling) return;
    pulling = false;
    if (dist >= TRIGGER_PX) {
      if (pill && textEl) {
        textEl.textContent = '刷新中...';
        pill.style.transform = 'translate(-50%, 6px)';
        pill.style.opacity = '1';
      }
      if (window.VibePullRefreshChannel && typeof window.VibePullRefreshChannel.postMessage === 'function') {
        window.VibePullRefreshChannel.postMessage('refresh');
      } else {
        location.reload();
      }
      setTimeout(resetPill, 900);
    } else {
      resetPill();
    }
    dist = 0;
  }, { passive: true });

  document.addEventListener('touchcancel', () => {
    pulling = false;
    dist = 0;
    resetPill();
  }, { passive: true });
})();
''';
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
