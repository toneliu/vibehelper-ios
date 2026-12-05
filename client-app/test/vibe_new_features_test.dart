import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vibehelper_client/core/app_settings.dart';
import 'package:vibehelper_client/core/vibe_socket_client.dart';
import 'package:vibehelper_client/features/connection/connection_controller.dart';
import 'package:vibehelper_client/features/mobile/dev_ports_sheet.dart';
import 'package:vibehelper_client/features/mobile/git_changes_sheet.dart';
import 'package:vibehelper_client/features/reader/code_file_preview_sheet.dart';
import 'package:vibehelper_client/features/reader/vibe_markdown_view.dart';
import 'package:vibehelper_client/features/reader/window_content_controller.dart';
import 'package:vibehelper_client/protocol/messages.dart';

bool _tapTextSpan(InlineSpan root, String needle) {
  var tapped = false;
  root.visitChildren((span) {
    if (span is TextSpan) {
      final text = span.text ?? '';
      if (text.contains(needle) && span.recognizer is TapGestureRecognizer) {
        (span.recognizer as TapGestureRecognizer).onTap?.call();
        tapped = true;
        return false;
      }
    }
    return true;
  });
  return tapped;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('parseFileLinkTarget', () {
    test('parses file:// URI with line range', () {
      final res = parseFileLinkTarget('file:///repo/app/main.py#L10-L24');
      expect(res.path, '/repo/app/main.py');
      expect(res.startLine, 10);
      expect(res.endLine, 24);
    });

    test('parses relative path with line and column', () {
      final res = parseFileLinkTarget('lib/foo.dart:42:5');
      expect(res.path, 'lib/foo.dart');
      expect(res.startLine, 42);
      expect(res.endLine, isNull);
    });

    test('preserves Windows drive colon when parsing line suffix', () {
      final res = parseFileLinkTarget(r'C:\dir\x.ts:15');
      expect(res.path, r'C:\dir\x.ts');
      expect(res.startLine, 15);
      expect(res.endLine, isNull);
    });

    test('handles empty target safely', () {
      final res = parseFileLinkTarget('   ');
      expect(res.path, '');
      expect(res.startLine, isNull);
      expect(res.endLine, isNull);
    });
  });

  group('Git & DevProxy models', () {
    test('GitChangedFile and GitRepoStatus parse JSON', () {
      final status = GitRepoStatus.fromJson({
        'repo_path': '/repo/vibehelper',
        'branch': 'main',
        'ahead': 2,
        'behind': 0,
        'stash_count': 1,
        'is_git_repo': true,
        'files': [
          {
            'path': 'server-host/app/git_ops.py',
            'status': 'M',
            'staged': true,
            'additions': 12,
            'deletions': 3,
          },
          {
            'path': 'README.md',
            'status': '??',
            'staged': false,
          },
        ],
      });
      expect(status.repoPath, '/repo/vibehelper');
      expect(status.branch, 'main');
      expect(status.ahead, 2);
      expect(status.stashCount, 1);
      expect(status.stagedCount, 1);
      expect(status.files.length, 2);
      expect(status.files.first.additions, 12);
      expect(status.files.first.deletions, 3);
      expect(status.files.last.status, 'U');
    });

    test('DevProxyCapturedError parses JSON fields and labels', () {
      final err = DevProxyCapturedError.fromJson({
        'id': 'err_1',
        'port': 5173,
        'kind': 'fetch',
        'status': 500,
        'message': 'Internal Server Error',
        'req_url': '/api/items',
        'stack': 'Error: boom\n  at app.js:12',
        'timestamp': '2026-12-05T10:00:00Z',
      });
      expect(err.id, 'err_1');
      expect(err.port, 5173);
      expect(err.kind, 'fetch');
      expect(err.status, 500);
      expect(err.kindStatusLabel, '[fetch/500]');
      expect(err.url, '/api/items');
      expect(err.message, 'Internal Server Error');
    });
  });

  group('VibeMarkdownView search highlight & file link tap', () {
    testWidgets('highlights search query and fires onTapFileLink', (
      tester,
    ) async {
      String? tappedTarget;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: VibeMarkdownView(
              data: 'Found targetToken inside `server-host/app/main.py:42`.',
              highlightQuery: 'targetToken',
              onTapFileLink: (target) => tappedTarget = target,
            ),
          ),
        ),
      );

      final richTexts = tester
          .widgetList<RichText>(find.byType(RichText))
          .toList();
      expect(richTexts, isNotEmpty);

      var foundTapped = false;
      for (final rt in richTexts) {
        if (_tapTextSpan(rt.text, 'server-host/app/main.py:42')) {
          foundTapped = true;
          break;
        }
      }
      expect(foundTapped, isTrue);
      expect(tappedTarget, 'server-host/app/main.py:42');
    });
  });

  group('WindowContent delta sync (sessionsHash + incremental fullText)', () {
    test('parses sessionsHash and preserves sessions + appends fullText', () async {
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

      final fullMsg = WindowContentMessage.fromJson({
        'type': 'window_content',
        'method_used': 'transcript',
        'agent_name': 'antigravity',
        'active_session_id': 's1',
        'agent_status': 'working',
        'sessions_hash': 'hash_abc123',
        'sessions': [
          {
            'id': 's1',
            'title': 'Session 1',
            'turn_count': 1,
            'active': true,
          },
        ],
        'available_models': ['gemini-pro'],
        'dialog_blocks': [
          {'role': 'user', 'text': 'first question'},
        ],
        'full_text': 'first question',
        'is_delta': false,
        'delta_from_index': 0,
        'total_block_count': 1,
      });

      ctrl.applyIncomingContentForTest(fullMsg);

      final deltaMsg = WindowContentMessage.fromJson({
        'type': 'window_content',
        'method_used': 'transcript',
        'agent_name': 'antigravity',
        'active_session_id': 's1',
        'agent_status': 'idle',
        'sessions_hash': 'hash_abc123',
        'sessions': const [],
        'available_models': const [],
        'dialog_blocks': [
          {'role': 'assistant', 'text': 'second answer'},
        ],
        'full_text': '',
        'is_delta': true,
        'delta_from_index': 1,
        'total_block_count': 2,
      });

      ctrl.applyIncomingContentForTest(deltaMsg);

      final resolved = container.read(windowContentProvider).content!;
      expect(resolved.sessionsHash, 'hash_abc123');
      expect(resolved.sessions.length, 1);
      expect(resolved.sessions.first.id, 's1');
      expect(resolved.availableModels, ['gemini-pro']);
      expect(resolved.dialogBlocks.length, 2);
      expect(resolved.fullText, contains('first question'));
      expect(resolved.fullText, contains('second answer'));
    });
  });
}
