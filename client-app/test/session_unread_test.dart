import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vibehelper_client/core/app_settings.dart';
import 'package:vibehelper_client/core/vibe_socket_client.dart';
import 'package:vibehelper_client/features/connection/connection_controller.dart';
import 'package:vibehelper_client/features/reader/window_content_controller.dart';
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
}
