import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vibehelper_client/core/platform_file_picker.dart';
import 'package:vibehelper_client/features/miniapps/miniapp_models.dart';
import 'package:vibehelper_client/features/miniapps/miniapp_runtime_controller.dart';
import 'package:vibehelper_client/features/miniapps/miniapp_store.dart';
import 'package:vibehelper_client/features/reader/native_chat_view.dart';
import 'package:vibehelper_client/features/reader/window_content_controller.dart';
import 'package:vibehelper_client/protocol/messages.dart';
import 'package:webview_flutter/webview_flutter.dart';

class _FakeWebHandle implements MiniAppWebHandle {
  _FakeWebHandle(this.events);

  final MiniAppWebDelegateEvents events;
  final List<Uri> loadedUris = [];
  final List<String> executedJs = [];
  int reloadCount = 0;
  bool canGoBackValue = false;
  bool disposed = false;

  @override
  Future<void> loadRequest(Uri uri) async {
    loadedUris.add(uri);
  }

  @override
  Future<void> reload() async {
    reloadCount++;
  }

  @override
  Future<bool> canGoBack() async => canGoBackValue;

  @override
  Future<bool> canGoForward() async => false;

  @override
  Future<void> goBack() async {}

  @override
  Future<void> goForward() async {}

  @override
  Future<String?> getTitle() async => 'Fake Title';

  @override
  Future<void> runJavaScript(String script) async {
    executedJs.add(script);
  }

  @override
  Widget buildView(Key key) => SizedBox.shrink(key: key);

  @override
  void dispose() {
    disposed = true;
  }
}

void main() {
  test('parseQuickLaunchInput parses ports, loopback URLs, and web URLs', () {
    final p1 = parseQuickLaunchInput('5173');
    expect(p1?.kind, MiniAppKind.port);
    expect(p1?.port, 5173);
    expect(p1?.subpath, '/');

    final p2 = parseQuickLaunchInput(':8000/docs');
    expect(p2?.kind, MiniAppKind.port);
    expect(p2?.port, 8000);
    expect(p2?.subpath, '/docs');

    final p3 = parseQuickLaunchInput('http://127.0.0.1:3001/app?tab=1');
    expect(p3?.kind, MiniAppKind.port);
    expect(p3?.port, 3001);
    expect(p3?.subpath, '/app?tab=1');

    final p4 = parseQuickLaunchInput('localhost:9000');
    expect(p4?.kind, MiniAppKind.port);
    expect(p4?.port, 9000);

    final w1 = parseQuickLaunchInput('https://example.com/guide');
    expect(w1?.kind, MiniAppKind.url);
    expect(w1?.url, 'https://example.com/guide');
    expect(w1?.effectiveBridgeEnabled, isFalse);
  });

  test('buildMiniAppLaunchUri never leaks vh_token to external URLs', () {
    const base = 'https://host.example:8765';
    const token = 'secret-tok-123';

    const portApp = MiniAppEntry(
      id: 'app-port',
      name: 'Vite',
      kind: MiniAppKind.port,
      port: 5173,
      subpath: '/home',
    );
    final portUri = buildMiniAppLaunchUri(
      portApp,
      hostHttpBase: base,
      hostToken: token,
    );
    expect(portUri.toString(), 'https://host.example:8765/api/dev-proxy/5173/home?vh_token=secret-tok-123');

    const staticApp = MiniAppEntry(
      id: 'auto:clock',
      name: 'Clock',
      kind: MiniAppKind.staticApp,
      path: '/tmp/clock',
    );
    final staticUri = buildMiniAppLaunchUri(
      staticApp,
      hostHttpBase: base,
      hostToken: token,
    );
    expect(
      staticUri.toString(),
      'https://host.example:8765/api/miniapps/static/auto%3Aclock/?vh_token=secret-tok-123',
    );

    const webApp = MiniAppEntry(
      id: 'app-url',
      name: 'Docs',
      kind: MiniAppKind.url,
      url: 'https://flutter.dev/docs',
    );
    final webUri = buildMiniAppLaunchUri(
      webApp,
      hostHttpBase: base,
      hostToken: token,
    );
    expect(webUri.toString(), 'https://flutter.dev/docs');
    expect(webUri.toString(), isNot(contains('secret-tok-123')));
  });

  test('resolveLoopbackRedirectUri rewrites 127.0.0.1/localhost to Host proxy', () {
    final redir = resolveLoopbackRedirectUri(
      'http://127.0.0.1:8000/v1/health?ok=1',
      hostHttpBase: 'http://192.168.1.10:8765',
      hostToken: 'tok',
    );
    expect(
      redir.toString(),
      'http://192.168.1.10:8765/api/dev-proxy/8000/v1/health?ok=1&vh_token=tok',
    );

    final ext = resolveLoopbackRedirectUri(
      'https://github.com/',
      hostHttpBase: 'http://192.168.1.10:8765',
      hostToken: 'tok',
    );
    expect(ext, isNull);
  });

  test('isTrustedMiniAppBridgeUrl isolates Bridge strictly to trusted Host routes', () {
    const base = 'https://192.168.1.20:8765';
    const portApp = MiniAppEntry(
      id: 'p1',
      name: 'Port',
      kind: MiniAppKind.port,
      port: 5173,
      bridgeEnabled: true,
    );
    const staticApp = MiniAppEntry(
      id: 's1',
      name: 'Static',
      kind: MiniAppKind.staticApp,
      path: '/tmp/app',
      bridgeEnabled: true,
    );
    const extApp = MiniAppEntry(
      id: 'u1',
      name: 'Ext',
      kind: MiniAppKind.url,
      url: 'https://192.168.1.20:8765/api/dev-proxy/5173/',
      bridgeEnabled: true,
    );

    expect(
      isTrustedMiniAppBridgeUrl(
        'https://192.168.1.20:8765/api/dev-proxy/5173/index.html',
        hostHttpBase: base,
        app: portApp,
      ),
      isTrue,
    );
    expect(
      isTrustedMiniAppBridgeUrl(
        'https://192.168.1.20:8765/api/miniapps/static/s1/',
        hostHttpBase: base,
        app: staticApp,
      ),
      isTrue,
    );
    // Wrong origin/path/kind must be rejected
    expect(
      isTrustedMiniAppBridgeUrl(
        'https://evil.example/api/dev-proxy/5173/',
        hostHttpBase: base,
        app: portApp,
      ),
      isFalse,
    );
    expect(
      isTrustedMiniAppBridgeUrl(
        'https://192.168.1.20:8765/api/host/info',
        hostHttpBase: base,
        app: portApp,
      ),
      isFalse,
    );
    expect(
      isTrustedMiniAppBridgeUrl(
        'https://192.168.1.20:8765/api/dev-proxy/5173/',
        hostHttpBase: base,
        app: extApp,
      ),
      isFalse,
    );
  });

  test('MiniAppRuntimeController enforces LRU keep-alive=3 and Bridge permissions', () async {
    final handles = <String, _FakeWebHandle>{};
    var seq = 0;
    final ctrl = MiniAppRuntimeController(
      webFactory: (events) {
        final h = _FakeWebHandle(events);
        handles['h${++seq}'] = h;
        return h;
      },
    );

    final sentToAi = <String>[];
    var denyNextPermission = true;
    ctrl.attachCallbacks(
      BridgeHostCallbacks(
        readHostHttpBase: () => 'http://192.168.1.10:8765',
        readHostToken: () => 'tok',
        readTlsCertSha256: () => '',
        onToast: (_, {bool isError = false}) {},
        onSendToAi: (text, {bool autoEnter = false}) async {
          sentToAi.add(text);
          return true;
        },
        confirmSensitivePermission: (_, __, ___) async => !denyNextPermission,
      ),
    );

    MiniAppEntry portApp(int port) => MiniAppEntry(
          id: 'app-$port',
          name: 'Port $port',
          kind: MiniAppKind.port,
          port: port,
        );

    await ctrl.openApp(portApp(3001), hostHttpBase: 'http://192.168.1.10:8765', hostToken: 'tok');
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await ctrl.openApp(portApp(3002), hostHttpBase: 'http://192.168.1.10:8765', hostToken: 'tok');
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await ctrl.openApp(portApp(3003), hostHttpBase: 'http://192.168.1.10:8765', hostToken: 'tok');
    await Future<void>.delayed(const Duration(milliseconds: 5));

    // Touch 3001 so 3002 becomes LRU victim
    ctrl.restoreApp('app-3001');
    await Future<void>.delayed(const Duration(milliseconds: 5));

    await ctrl.openApp(portApp(3004), hostHttpBase: 'http://192.168.1.10:8765', hostToken: 'tok');
    expect(ctrl.instances.map((e) => e.entry.id).toList(), ['app-3001', 'app-3003', 'app-3004']);
    expect(ctrl.activeAppId, 'app-3004');
    expect(handles['h2']?.disposed, isTrue);

    // Bridge checks: denied first, then allowed on approval
    final inst4 = ctrl.activeInstance!;
    final fake4 = inst4.web as _FakeWebHandle;
    await ctrl.handleBridgeMessageForTest(
      inst4,
      jsonEncode({'id': 'r1', 'method': 'sendToAi', 'params': {'text': 'fix bug'}}),
    );
    expect(sentToAi, isEmpty);
    expect(fake4.executedJs.last, contains('User denied permission'));

    denyNextPermission = false;
    await ctrl.handleBridgeMessageForTest(
      inst4,
      jsonEncode({'id': 'r2', 'method': 'sendToAi', 'params': {'text': 'fix bug'}}),
    );
    expect(sentToAi, ['fix bug']);
    expect(fake4.executedJs.last, contains('"sent":true'));

    // Untrusted external navigation blocks Bridge completely
    inst4.currentUrl = 'https://evil.example/phish';
    await ctrl.handleBridgeMessageForTest(
      inst4,
      jsonEncode({'id': 'r3', 'method': 'getInfo', 'params': {}}),
    );
    expect(fake4.executedJs.last, contains('Untrusted origin'));

    // Minimize keeps instances alive, close removes active
    ctrl.minimizeActive();
    expect(ctrl.activeAppId, isNull);
    expect(ctrl.instances.length, 3);
    ctrl.closeApp('app-3004');
    expect(ctrl.instances.map((e) => e.entry.id).toList(), ['app-3001', 'app-3003']);
  });

  testWidgets('NativeChatView renders vh_chat_miniapps_fab below vh_chat_favorites_fab',
      (tester) async {
    var tappedMiniApps = false;
    const contentState = WindowContentState(
      content: WindowContentMessage(
        activeSessionId: 's1',
        sessions: [
          AgentSessionItem(id: 's1', title: 'MiniAppChat', projectPath: '/tmp/ws'),
        ],
        dialogBlocks: [
          DialogBlockItem(role: 'assistant', text: 'hello world'),
        ],
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: NativeChatView(
              contentState: contentState,
              connected: true,
              compactHeader: true,
              onOpenMiniApps: () => tappedMiniApps = true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final favFab = find.byKey(const ValueKey('vh_chat_favorites_fab'));
    final miniFab = find.byKey(const ValueKey('vh_chat_miniapps_fab'));
    expect(favFab, findsOneWidget);
    expect(miniFab, findsOneWidget);
    expect(
      tester.getTopLeft(miniFab).dy,
      greaterThan(tester.getTopLeft(favFab).dy),
    );

    await tester.tap(miniFab);
    await tester.pump();
    expect(tappedMiniApps, isTrue);
  });

  test('MiniApp pull-to-refresh script, reload lifecycle, and native window events', () async {
    final ctrl = MiniAppRuntimeController(
      webFactory: (events) => _FakeWebHandle(events),
    );
    ctrl.attachCallbacks(
      BridgeHostCallbacks(
        readHostHttpBase: () => 'http://127.0.0.1:8765',
        readHostToken: () => 'tok',
        readTlsCertSha256: () => '',
        readIsDark: () => true,
        onToast: (_, {bool isError = false}) {},
        onSendToAi: (_, {bool autoEnter = false}) async => true,
        confirmSensitivePermission: (_, __, ___) async => true,
      ),
    );
    expect(ctrl.preferSeparateWindow, isTrue);
    ctrl.setPreferSeparateWindow(false);
    expect(ctrl.preferSeparateWindow, isFalse);
    ctrl.setPreferSeparateWindow(true);
    expect(ctrl.preferSeparateWindow, isTrue);

    final script = ctrl.buildPullToRefreshScript();
    expect(script, contains('VibePullRefreshChannel'));
    expect(script, contains('__vhPullRefreshInstalled'));

    const app = MiniAppEntry(
      id: 'app-5173',
      name: 'Vite',
      kind: MiniAppKind.port,
      port: 5173,
    );
    await ctrl.openApp(app, hostHttpBase: 'http://127.0.0.1:8765', hostToken: 'tok');
    final inst = ctrl.activeInstance!;
    final fake = inst.web as _FakeWebHandle;

    // Trigger pull-to-refresh event from delegate -> increments reload & sets isRefreshing
    fake.events.onPullRefresh?.call();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(fake.reloadCount, 1);
    expect(inst.isRefreshing, isTrue);

    // Page finished clears isRefreshing and injects both VibeBridge + pull-to-refresh scripts
    fake.events.onPageFinished('http://127.0.0.1:8765/api/dev-proxy/5173/');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(inst.isRefreshing, isFalse);
    expect(fake.executedJs.any((s) => s.contains('__vhBridgeResolve')), isTrue);
    expect(fake.executedJs.any((s) => s.contains('VibePullRefreshChannel')), isTrue);

    // Pull-to-refresh on token-stripped Host proxy URL re-attaches vh_token via loadRequest
    final loadedBeforeRefresh = fake.loadedUris.length;
    fake.events.onPullRefresh?.call();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(fake.loadedUris.length, loadedBeforeRefresh + 1);
    expect(fake.loadedUris.last.queryParameters['vh_token'], 'tok');

    // External URL never leaks vh_token on reload
    fake.events.onPageFinished('https://example.com/public');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    fake.events.onPullRefresh?.call();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(fake.reloadCount, 2);
    expect(fake.loadedUris.length, loadedBeforeRefresh + 1);

    // Native window events update title and cleanly unregister closed windows
    ctrl.onNativeWindowEventForTest('onWindowTitleChanged', {
      'appId': 'app-5173',
      'title': 'Dev Studio Window',
    });
    expect(ctrl.instances.single.pageTitle, 'Dev Studio Window');

    ctrl.onNativeWindowEventForTest('onWindowClosed', {'appId': 'app-5173'});
    expect(ctrl.instances, isEmpty);
  });

  test('MiniAppsUpdatedMessage parses cleanly & MiniAppStore isolates per-host cache',
      () async {
    SharedPreferences.setMockInitialValues({});
    final parsed = parseHostMessage(jsonEncode({
      'type': 'miniapps_updated',
      'miniapps_dir': '/home/u/.vibehelper/miniapps',
      'miniapps': [
        {
          'id': 'app-a1',
          'name': 'Host A App',
          'kind': 'port',
          'port': 8899,
          'subpath': '/',
        },
      ],
    }));
    expect(parsed, isA<MiniAppsUpdatedMessage>());
    final msg = parsed! as MiniAppsUpdatedMessage;
    expect(msg.miniappsDir, '/home/u/.vibehelper/miniapps');
    expect(msg.miniapps.single['id'], 'app-a1');

    final store = MiniAppStore();
    await store.ensureLoaded(hostHttpBase: 'http://host-a:8765');
    expect(store.state.items, isEmpty);

    // Real-time push on Host A updates state & Host A cache
    await store.applyRemoteSync(
      msg.miniapps,
      miniappsDir: msg.miniappsDir,
      hostHttpBase: 'http://host-a:8765',
    );
    expect(store.state.items.map((e) => e.id).toList(), ['app-a1']);
    expect(store.state.miniappsDir, '/home/u/.vibehelper/miniapps');

    // Switching to Host B immediately clears Host A items and writes only to Host B cache
    await store.switchHost('https://host-b:9443');
    expect(store.state.items, isEmpty);
    await store.applyRemoteSync([
      {
        'id': 'app-b1',
        'name': 'Host B App',
        'kind': 'url',
        'url': 'https://example.org',
      },
    ], hostHttpBase: 'https://host-b:9443');
    expect(store.state.items.map((e) => e.id).toList(), ['app-b1']);

    // Switching back to Host A restores Host A cache cleanly without Host B leaking
    await store.switchHost('http://host-a:8765');
    expect(store.state.items.map((e) => e.id).toList(), ['app-a1']);
  });

  test('Native multi-window onWindowAction pin invokes onPinMiniApp and updates metadata',
      () async {
    final ctrl = MiniAppRuntimeController(
      webFactory: (events) => _FakeWebHandle(events),
    );
    MiniAppEntry? pinnedDraft;
    ctrl.attachCallbacks(
      BridgeHostCallbacks(
        readHostHttpBase: () => 'http://127.0.0.1:8765',
        readHostToken: () => 'tok',
        readTlsCertSha256: () => '',
        onToast: (_, {bool isError = false}) {},
        onSendToAi: (_, {bool autoEnter = false}) async => true,
        confirmSensitivePermission: (_, __, ___) async => true,
        onPinMiniApp: (draft) async {
          pinnedDraft = draft;
          return draft.copyWith(id: 'app-saved-8899');
        },
      ),
    );

    ctrl.onNativeWindowEventForTest('onWindowAction', {
      'appId': 'adhoc:port:8899/',
      'action': 'pin',
      'title': 'OmniStudio V2',
      'kind': 'port',
      'port': 8899,
    });
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(pinnedDraft, isNotNull);
    expect(pinnedDraft!.pinned, isTrue);
    expect(pinnedDraft!.port, 8899);
    expect(pinnedDraft!.name, 'OmniStudio V2');
  });

  test('iOS -1022 ATS WebResourceError surfaces Native #13 update guidance', () async {
    final ctrl = MiniAppRuntimeController(
      webFactory: (events) => _FakeWebHandle(events),
    );
    const app = MiniAppEntry(
      id: 'app-8899',
      name: 'OmniStudio',
      kind: MiniAppKind.port,
      port: 8899,
    );
    await ctrl.openApp(app, hostHttpBase: 'http://ca2.imcia.com:8763', hostToken: 'tok');
    final inst = ctrl.activeInstance!;
    final fake = inst.web as _FakeWebHandle;
    fake.events.onWebResourceError(
      const WebResourceError(
        errorCode: -1022,
        description: 'The resource could not be loaded because the App Transport Security policy requires the use of a secure connection.',
        isForMainFrame: true,
      ),
    );
    expect(inst.errorMessage, contains('iOS ATS'));
    expect(inst.errorMessage, contains('Native #13'));
  });

  testWidgets('showIosFileSourcePicker displays Photos image, media, and Files options',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => ElevatedButton(
              onPressed: () => showIosFileSourcePicker(ctx),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('vh_ios_pick_photos_image')), findsOneWidget);
    expect(find.byKey(const ValueKey('vh_ios_pick_photos_media')), findsOneWidget);
    expect(find.byKey(const ValueKey('vh_ios_pick_files')), findsOneWidget);
  });
}
