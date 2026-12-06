import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vibehelper_client/core/app_settings.dart';
import 'package:vibehelper_client/core/vibe_socket_client.dart';
import 'package:vibehelper_client/features/connection/connection_controller.dart';
import 'package:vibehelper_client/features/reader/window_content_controller.dart';
import 'package:vibehelper_client/features/stream/webrtc_stream_controller.dart';
import 'package:vibehelper_client/features/update/update_controller.dart';
import 'package:vibehelper_client/protocol/messages.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  WindowContentMessage makeContent({
    required String activeId,
    required List<AgentSessionItem> sessions,
  }) {
    return WindowContentMessage(
      methodUsed: 'transcript',
      agentName: 'antigravity',
      activeSessionId: activeId,
      agentStatus: 'idle',
      sessions: sessions,
      dialogBlocks: const [
        DialogBlockItem(role: 'assistant', text: 'hello'),
      ],
      fullText: 'hello',
    );
  }

  test('WindowContentController tracks unread conversations cleanly', () async {
    SharedPreferences.setMockInitialValues({
      'vh_active_host_id': 'linux',
      'vh_host_profiles_v1': jsonEncode([
        {
          'id': 'linux',
          'name': 'Linux',
          'ws_url': 'ws://127.0.0.1:8765/ws',
          'token': '',
        },
      ]),
    });

    final client = VibeSocketClient();
    addTearDown(client.dispose);
    final container = ProviderContainer(
      overrides: [socketClientProvider.overrideWithValue(client)],
    );
    addTearDown(container.dispose);

    await container.read(settingsProvider.notifier).ready;
    final ctrl = container.read(windowContentProvider.notifier);
    // Allow initial async cache/watermark load to settle
    await Future<void>.delayed(const Duration(milliseconds: 30));

    // 1. First sync sets baseline -> 0 unread sessions
    ctrl.applyIncomingContentForTest(
      makeContent(
        activeId: 's1',
        sessions: const [
          AgentSessionItem(
            id: 's1',
            title: 'Active One',
            turnCount: 4,
            updatedAt: '09:00',
          ),
          AgentSessionItem(
            id: 's2',
            title: 'Background Two',
            turnCount: 6,
            updatedAt: '09:01',
          ),
        ],
      ),
    );
    expect(container.read(windowContentProvider).totalUnreadSessions, 0);

    // 2. Non-active session advances turnCount & brand new session s3 arrives;
    //    active session s1 advances too (must stay unread = 0).
    ctrl.applyIncomingContentForTest(
      makeContent(
        activeId: 's1',
        sessions: const [
          AgentSessionItem(
            id: 's1',
            title: 'Active One',
            turnCount: 7,
            updatedAt: '09:05',
          ),
          AgentSessionItem(
            id: 's2',
            title: 'Background Two',
            turnCount: 9,
            updatedAt: '09:06',
          ),
          AgentSessionItem(
            id: 's3',
            title: 'Brand New Three',
            turnCount: 2,
            updatedAt: '09:07',
          ),
        ],
      ),
    );
    var st = container.read(windowContentProvider);
    expect(st.totalUnreadSessions, 2);
    expect(st.unreadFor('s1'), 0);
    expect(st.unreadFor('s2'), 3);
    expect(st.unreadFor('s3'), 2);

    // 3. Timestamp-only bump without turnCount delta still marks unread >= 1
    ctrl.applyIncomingContentForTest(
      makeContent(
        activeId: 's1',
        sessions: const [
          AgentSessionItem(
            id: 's1',
            title: 'Active One',
            turnCount: 7,
            updatedAt: '09:05',
          ),
          AgentSessionItem(
            id: 's2',
            title: 'Background Two',
            turnCount: 9,
            updatedAt: '09:06',
          ),
          AgentSessionItem(
            id: 's3',
            title: 'Brand New Three',
            turnCount: 2,
            updatedAt: '09:07',
          ),
        ],
      ),
    );
    expect(container.read(windowContentProvider).unreadFor('s2'), 3);

    // 4. Selecting s2 clears its unread badge immediately while keeping s3
    ctrl.selectSession('s2', title: 'Background Two');
    st = container.read(windowContentProvider);
    expect(st.unreadFor('s2'), 0);
    expect(st.unreadFor('s3'), 2);
    expect(st.totalUnreadSessions, 1);

    // 5. Deleting s3 removes its unread badge & removes it from session list
    ctrl.removeDeletedSession('s3');
    st = container.read(windowContentProvider);
    expect(st.totalUnreadSessions, 0);
    expect(st.content?.sessions.any((s) => s.id == 's3'), isFalse);

    // 5b. Stale in-flight push still mentioning deleted s3 cannot resurrect it
    ctrl.applyIncomingContentForTest(
      makeContent(
        activeId: 's3',
        sessions: const [
          AgentSessionItem(
            id: 's2',
            title: 'Background Two',
            turnCount: 9,
            updatedAt: '09:06',
          ),
          AgentSessionItem(
            id: 's3',
            title: 'Ghost Deleted',
            turnCount: 2,
            updatedAt: '09:07',
          ),
        ],
      ),
    );
    st = container.read(windowContentProvider);
    expect(st.content?.sessions.any((s) => s.id == 's3'), isFalse);
    expect(st.content?.activeSessionId, isNull);

    // 6. Verify markAllSessionsRead clears multiple unread badges
    ctrl.applyIncomingContentForTest(
      makeContent(
        activeId: 's2',
        sessions: const [
          AgentSessionItem(
            id: 's1',
            title: 'Active One',
            turnCount: 10,
            updatedAt: '09:10',
          ),
          AgentSessionItem(
            id: 's2',
            title: 'Background Two',
            turnCount: 9,
            updatedAt: '09:06',
          ),
          AgentSessionItem(
            id: 's4',
            title: 'Timestamp Bump',
            turnCount: 1,
            updatedAt: '09:11',
          ),
        ],
      ),
    );
    expect(container.read(windowContentProvider).totalUnreadSessions, 2);
    ctrl.markAllSessionsRead();
    expect(container.read(windowContentProvider).totalUnreadSessions, 0);
  });

  test('AppUpdateState exposes shorebirdUnreachable getter cleanly', () {
    const okState = AppUpdateState(shorebirdPatchStatus: 'upToDate');
    const netErrState = AppUpdateState(shorebirdPatchStatus: 'unreachable');
    expect(okState.shorebirdUnreachable, isFalse);
    expect(netErrState.shorebirdUnreachable, isTrue);
  });

  test('ShorebirdHostRelayBridge dynamically tracks active host & auth token',
      () async {
    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prevOverrides);

    final seenAuths = <String>[];
    final seenRelayHeaders = <String>[];

    Future<HttpServer> startMockHost(String expectedToken) async {
      final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      unawaited(
        srv.forEach((req) async {
          final auth = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
          seenAuths.add('${srv.port}:$auth');
          seenRelayHeaders
              .add(req.headers.value('x-shorebird-relay-base') ?? '');
          if (auth != 'Bearer $expectedToken') {
            req.response.statusCode = HttpStatus.unauthorized;
            await req.response.close();
            return;
          }
          if (req.uri.path == '/api/updates/shorebird/patches/check') {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'patch_available': true,
                'patch': {'number': 2},
              }),
            );
          } else if (req.uri.path.startsWith('/api/updates/shorebird/cdn/')) {
            req.response.statusCode = HttpStatus.ok;
            req.response.add(<int>[1, 2, 3, 4]);
          } else {
            req.response.statusCode = HttpStatus.notFound;
          }
          await req.response.close();
        }),
      );
      return srv;
    }

    final hostA = await startMockHost('token-A');
    final hostB = await startMockHost('token-B');
    addTearDown(() async {
      await hostA.close(force: true);
      await hostB.close(force: true);
    });

    ShorebirdHostTarget active = (
      baseUrl: 'http://127.0.0.1:${hostA.port}',
      token: 'token-A',
      pinnedCertSha256: '',
    );

    final bridge = ShorebirdHostRelayBridge(() => active);
    addTearDown(() => bridge.close());
    final bridgePort = await bridge.ensureStarted(port: 0);
    expect(bridgePort, isNotNull);

    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    // Request 1 hits hostA with token-A
    final req1 = await client.postUrl(
      Uri.parse('http://127.0.0.1:$bridgePort/api/v1/patches/check'),
    );
    req1.headers.contentType = ContentType.json;
    req1.write(jsonEncode({'app_id': 'app1'}));
    final resp1 = await req1.close();
    final body1 = await utf8.decoder.bind(resp1).join();
    expect(resp1.statusCode, 200);
    expect(jsonDecode(body1)['patch']['number'], 2);

    // Switch active host config dynamically -> Request 2 hits hostB with token-B
    active = (
      baseUrl: 'http://127.0.0.1:${hostB.port}',
      token: 'token-B',
      pinnedCertSha256: '',
    );
    final req2 = await client.getUrl(
      Uri.parse(
        'http://127.0.0.1:$bridgePort/cdn/cdn.shorebird.cloud/api/v1/patches/x',
      ),
    );
    final resp2 = await req2.close();
    final bytes2 = await resp2.fold<List<int>>(<int>[], (b, c) => b..addAll(c));
    expect(resp2.statusCode, 200);
    expect(bytes2, [1, 2, 3, 4]);

    expect(seenAuths, [
      '${hostA.port}:Bearer token-A',
      '${hostB.port}:Bearer token-B',
    ]);
    expect(seenRelayHeaders, [
      'http://127.0.0.1:$bridgePort',
      'http://127.0.0.1:$bridgePort',
    ]);
  });

  test('RemoteStreamState defaults to HD quality preset (高清)', () {
    const state = RemoteStreamState();
    expect(state.qualityPreset, 'hd');
    expect(state.qualityPresetLabel, '高清');
    expect(state.fps, 15);
  });

  test(
      'startNewSession ignores all pre-existing sessions and only exits on a fresh session id',
      () async {
    SharedPreferences.setMockInitialValues({
      'vh_active_host_id': 'linux',
      'vh_host_profiles_v1': jsonEncode([
        {
          'id': 'linux',
          'name': 'Linux',
          'ws_url': 'ws://127.0.0.1:8765/ws',
          'token': '',
        },
      ]),
    });

    final client = VibeSocketClient();
    addTearDown(client.dispose);
    final container = ProviderContainer(
      overrides: [socketClientProvider.overrideWithValue(client)],
    );
    addTearDown(container.dispose);

    await container.read(settingsProvider.notifier).ready;
    final ctrl = container.read(windowContentProvider.notifier);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    final initialSessions = const [
      AgentSessionItem(id: 's1', title: 'Session 1', turnCount: 4, updatedAt: '10:00'),
      AgentSessionItem(id: 's2', title: 'Session 2', turnCount: 3, updatedAt: '10:01'),
      AgentSessionItem(id: 's3', title: 'Session 3', turnCount: 2, updatedAt: '10:02'),
    ];
    ctrl.applyIncomingContentForTest(
      makeContent(activeId: 's1', sessions: initialSessions),
    );
    expect(container.read(windowContentProvider).content?.activeSessionId, 's1');

    // User taps 新建会话 -> must ignore updates for ANY pre-existing session (s1, s2, s3)
    ctrl.startNewSession();
    expect(container.read(windowContentProvider).awaitingNewSession, isTrue);
    expect(container.read(windowContentProvider).content?.activeSessionId, isNull);

    // Background activity causes Host to return s2 (a different pre-existing session than s1!)
    ctrl.applyIncomingContentForTest(
      makeContent(
        activeId: 's2',
        sessions: const [
          AgentSessionItem(id: 's1', title: 'Session 1', turnCount: 4, updatedAt: '10:00'),
          AgentSessionItem(id: 's2', title: 'Session 2', turnCount: 4, updatedAt: '10:03'),
          AgentSessionItem(id: 's3', title: 'Session 3', turnCount: 2, updatedAt: '10:02'),
        ],
      ),
    );
    var st = container.read(windowContentProvider);
    expect(st.awaitingNewSession, isTrue);
    expect(st.content?.activeSessionId, isNull);
    expect(st.content?.dialogBlocks, isEmpty);

    // Another pre-existing session s3 arrives -> still stays on blank new session
    ctrl.applyIncomingContentForTest(
      makeContent(activeId: 's3', sessions: initialSessions),
    );
    st = container.read(windowContentProvider);
    expect(st.awaitingNewSession, isTrue);
    expect(st.content?.activeSessionId, isNull);

    // Only a genuinely fresh session ID (s_fresh) exits awaitingNewSession
    ctrl.applyIncomingContentForTest(
      makeContent(
        activeId: 's_fresh',
        sessions: [
          ...initialSessions,
          const AgentSessionItem(
            id: 's_fresh',
            title: 'Fresh Chat',
            turnCount: 1,
            updatedAt: '10:04',
          ),
        ],
      ),
    );
    st = container.read(windowContentProvider);
    expect(st.awaitingNewSession, isFalse);
    expect(st.content?.activeSessionId, 's_fresh');
    expect(st.selectedSessionId, 's_fresh');
    expect(st.content?.dialogBlocks, isNotEmpty);
  });
}
