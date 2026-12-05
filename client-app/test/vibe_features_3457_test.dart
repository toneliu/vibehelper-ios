import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vibehelper_client/core/theme.dart';
import 'package:vibehelper_client/features/mobile/dev_ports_sheet.dart';
import 'package:vibehelper_client/features/mobile/mobile_session_drawer.dart';
import 'package:vibehelper_client/features/mobile/offline_outbox.dart';
import 'package:vibehelper_client/features/mobile/prompt_templates.dart';
import 'package:vibehelper_client/features/mobile/queue_reconciler.dart';
import 'package:vibehelper_client/features/mobile/screen_annotate_page.dart';
import 'package:vibehelper_client/features/reader/native_chat_view.dart';
import 'package:vibehelper_client/features/reader/window_content_controller.dart';
import 'package:vibehelper_client/features/terminal/remote_terminal_view.dart';
import 'package:vibehelper_client/features/terminal/terminal_helpers.dart';
import 'package:vibehelper_client/features/windows/window_controller.dart';
import 'package:vibehelper_client/protocol/messages.dart';
import 'package:xterm/xterm.dart';

Future<Uint8List> _makeTinyPng(int width, int height) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(
    recorder,
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
  );
  canvas.drawRect(
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..color = const Color(0xFF1E293B),
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  final bd = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();
  return bd!.buffer.asUint8List();
}

void main() {
  group('OfflineOutboxNotifier', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('enqueue, persist, reload, markError, remove, and cap at 30',
        () async {
      final notifier = OfflineOutboxNotifier();
      await notifier.ensureLoaded();
      expect(notifier.state, isEmpty);

      final first = await notifier.enqueue(
        text: 'hello offline',
        targetWindowId: 'win-1',
        targetWindowTitle: 'Cursor',
        sessionId: 'sess-1',
        sessionTitle: 'Main',
      );
      expect(notifier.state.length, 1);
      expect(notifier.state.first.id, first.id);

      await notifier.markError(first.id, 'timeout');
      expect(notifier.state.first.lastError, 'timeout');

      // Reload from SharedPreferences via a fresh notifier instance.
      final reloaded = OfflineOutboxNotifier();
      await reloaded.ensureLoaded();
      expect(reloaded.state.length, 1);
      expect(reloaded.state.first.text, 'hello offline');
      expect(reloaded.state.first.lastError, 'timeout');
      expect(reloaded.state.first.targetWindowId, 'win-1');

      await reloaded.remove(first.id);
      expect(reloaded.state, isEmpty);

      // Enqueue 35 items -> capped at 30 keeping the newest items.
      for (var i = 1; i <= 35; i++) {
        await reloaded.enqueue(text: 'msg-$i');
      }
      expect(reloaded.state.length, 30);
      expect(reloaded.state.first.text, 'msg-6');
      expect(reloaded.state.last.text, 'msg-35');

      await reloaded.clearAll();
      expect(reloaded.state, isEmpty);
    });
  });

  group('PromptTemplatesNotifier', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('default 5 seeds, add, update, reorder, remove, and resetDefaults',
        () async {
      final notifier = PromptTemplatesNotifier();
      await notifier.ensureLoaded();

      expect(notifier.state.length, 5);
      expect(
        notifier.state.map((t) => t.title).toList(),
        ['跑测试修全绿', '只分析别改', '自查Bug与安全', '精简回复', '提交并推送'],
      );
      expect(notifier.state.every((t) => !t.autoSend), isTrue);

      final added = await notifier.addTemplate(
        title: '自定义审查',
        content: '检查性能瓶颈',
        autoSend: true,
      );
      expect(notifier.state.length, 6);
      expect(notifier.state.last.title, '自定义审查');
      expect(notifier.state.last.autoSend, isTrue);

      await notifier.updateTemplate(
        added.copyWith(title: '自定义审查2', autoSend: false),
      );
      expect(notifier.state.last.title, '自定义审查2');
      expect(notifier.state.last.autoSend, isFalse);

      // Reorder last item to index 0.
      await notifier.move(5, 0);
      expect(notifier.state.first.id, added.id);

      // Verify persistence across a new notifier instance.
      final reloaded = PromptTemplatesNotifier();
      await reloaded.ensureLoaded();
      expect(reloaded.state.length, 6);
      expect(reloaded.state.first.title, '自定义审查2');

      await reloaded.removeTemplate(added.id);
      expect(reloaded.state.length, 5);

      await reloaded.resetDefaults();
      expect(reloaded.state.length, 5);
      expect(reloaded.state.first.title, '跑测试修全绿');
    });
  });

  group('buildDevProxyPreviewUri', () {
    test('formats proxy path, normalizes subpath, and injects vh_token', () {
      final root = buildDevProxyPreviewUri(
        hostHttpBase: 'https://10.0.0.5:8765',
        hostToken: 'sec-tok',
        port: 5173,
      )!;
      expect(root.scheme, 'https');
      expect(root.host, '10.0.0.5');
      expect(root.port, 8765);
      expect(root.path, '/api/dev-proxy/5173/');
      expect(root.queryParameters['vh_token'], 'sec-tok');

      final sub = buildDevProxyPreviewUri(
        hostHttpBase: 'http://127.0.0.1:8765/',
        hostToken: 'tok',
        port: 3000,
        subpath: '/docs/index.html?tab=1',
      )!;
      expect(sub.path, '/api/dev-proxy/3000/docs/index.html');
      expect(sub.queryParameters['tab'], '1');
      expect(sub.queryParameters['vh_token'], 'tok');

      final noTok = buildDevProxyPreviewUri(
        hostHttpBase: 'http://127.0.0.1:8765',
        hostToken: '   ',
        port: 8080,
        subpath: 'health',
      )!;
      expect(noTok.path, '/api/dev-proxy/8080/health');
      expect(noTok.queryParameters.containsKey('vh_token'), isFalse);

      final prePrefixed = buildDevProxyPreviewUri(
        hostHttpBase: 'https://10.0.0.5:8765',
        hostToken: 'tok',
        port: 5173,
        subpath: '/api/dev-proxy/5173/',
      )!;
      expect(prePrefixed.path, '/api/dev-proxy/5173/');
      expect(prePrefixed.queryParameters['vh_token'], 'tok');

      expect(
        buildDevProxyPreviewUri(
          hostHttpBase: null,
          hostToken: 't',
          port: 3000,
        ),
        isNull,
      );
      expect(
        buildDevProxyPreviewUri(
          hostHttpBase: 'https://host:8765',
          hostToken: 't',
          port: 0,
        ),
        isNull,
      );
    });
  });

  group('extractTerminalTailForAi', () {
    test('returns empty string for blank terminal', () {
      final term = Terminal(maxLines: 200);
      expect(extractTerminalTailForAi(term), isEmpty);
    });

    test('trims blank lines, respects maxLines, and includes # cwd: header',
        () {
      final term = Terminal(maxLines: 500);
      term.write('\r\n');
      for (var i = 1; i <= 10; i++) {
        term.write('line-$i\r\n');
      }
      term.write('\r\n\r\n');

      final snippet = extractTerminalTailForAi(
        term,
        maxLines: 4,
        cwd: '/workspace/app',
      );
      expect(snippet, startsWith('```text\n'));
      expect(snippet, endsWith('\n```'));
      expect(snippet, contains('# cwd: /workspace/app\n'));
      expect(snippet, contains('line-7\nline-8\nline-9\nline-10'));
      expect(snippet, isNot(contains('line-6')));

      final withShell = extractTerminalTailForAi(
        term,
        maxLines: 2,
        cwd: '/workspace/app',
        shell: 'zsh',
      );
      expect(withShell, contains('# terminal (zsh) cwd: /workspace/app\n'));
      expect(withShell, contains('line-9\nline-10'));
    });
  });

  group('renderAnnotatedPng', () {
    test('draws strokes onto 8x8 PNG and returns valid PNG bytes', () async {
      final source = await _makeTinyPng(8, 8);
      final out = await renderAnnotatedPng(
        source,
        const [
          AnnotationStroke(
            tool: AnnotateTool.pen,
            color: Color(0xFFFF3B30),
            strokeWidthNorm: 0.1,
            points: [Offset(0.1, 0.1), Offset(0.5, 0.5), Offset(0.8, 0.2)],
          ),
          AnnotationStroke(
            tool: AnnotateTool.rect,
            color: Color(0xFF34C759),
            strokeWidthNorm: 0.1,
            points: [Offset(0.2, 0.2), Offset(0.8, 0.8)],
          ),
          AnnotationStroke(
            tool: AnnotateTool.oval,
            color: Color(0xFF32ADE6),
            strokeWidthNorm: 0.1,
            points: [Offset(0.1, 0.1), Offset(0.9, 0.9)],
          ),
          AnnotationStroke(
            tool: AnnotateTool.arrow,
            color: Color(0xFFFF9F0A),
            strokeWidthNorm: 0.1,
            points: [Offset(0.1, 0.8), Offset(0.8, 0.1)],
          ),
        ],
      );

      expect(out.length, greaterThan(8));
      expect(out.sublist(0, 4), [0x89, 0x50, 0x4E, 0x47]);

      final codec = await ui.instantiateImageCodec(out);
      final frame = await codec.getNextFrame();
      expect(frame.image.width, 8);
      expect(frame.image.height, 8);
      frame.image.dispose();
      codec.dispose();
    });
  });

  group('Widget smoke tests', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    testWidgets('OfflineOutboxBanner renders count, actions, and flush button',
        (tester) async {
      String? recalledId;
      String? removedId;
      var flushed = false;
      const items = [
        OfflineOutboxItem(
          id: 'o1',
          text: '请检查刚才的报错',
          targetWindowTitle: 'VSCode',
          createdAtMs: 1000,
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: OfflineOutboxBanner(
              items: items,
              connected: true,
              palette: VibePalette.dark,
              onRecall: (it) => recalledId = it.id,
              onRemove: (id) => removedId = id,
              onFlushNow: () => flushed = true,
            ),
          ),
        ),
      );

      expect(find.text('离线待发 · 1 条，重连后自动发出'), findsOneWidget);
      expect(find.text('请检查刚才的报错'), findsOneWidget);
      expect(find.text('立即全部发送'), findsOneWidget);

      await tester.tap(find.text('撤回'));
      await tester.tap(find.text('删除'));
      await tester.tap(find.text('立即全部发送'));
      expect(recalledId, 'o1');
      expect(removedId, 'o1');
      expect(flushed, isTrue);
    });

    testWidgets('ScreenAnnotatePage submits note and PNG result',
        (tester) async {
      final png = (await tester.runAsync(() => _makeTinyPng(16, 12)))!;
      ScreenAnnotateResult? result;

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () async {
                    result =
                        await Navigator.of(context).push<ScreenAnnotateResult>(
                      MaterialPageRoute(
                        builder: (_) => ScreenAnnotatePage(
                          imageBytes: png,
                          palette: VibePalette.dark,
                        ),
                      ),
                    );
                  },
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();

      expect(find.text('截图标注'), findsOneWidget);
      expect(find.text('画笔'), findsOneWidget);
      expect(find.text('框选'), findsOneWidget);
      expect(find.text('圈选'), findsOneWidget);
      expect(find.text('箭头'), findsOneWidget);

      await tester.enterText(
        find.byType(TextField),
        '把红框处字体调大',
      );
      await tester.tap(find.text('发给 AI'));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();

      expect(result, isNotNull);
      expect(result!.promptNote, '把红框处字体调大');
      expect(result!.pngBytes.sublist(0, 4), [0x89, 0x50, 0x4E, 0x47]);
    });

    testWidgets('RemoteTerminalView shows 发给AI chip only when callback set',
        (tester) async {
      String? sent;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 420,
              height: 800,
              child: RemoteTerminalView(
                wsUrl: 'ws://127.0.0.1:1',
                token: 't',
                hostConnected: false,
                isActiveTab: true,
                hostOs: 'linux',
                palette: VibePalette.dark,
                onSendToAi: (s) => sent = s,
              ),
            ),
          ),
        ),
      );

      expect(find.text('发给AI'), findsOneWidget);
      await tester.tap(find.text('发给AI'));
      await tester.pump();
      // Empty terminal shows toast instead of calling onSendToAi.
      expect(sent, isNull);
      expect(find.text('终端暂无内容可发送'), findsOneWidget);
    });

    testWidgets(
        'MobileSessionDrawer navigates back to Chat tab on session tap or 新建会话',
        (tester) async {
      int navCalls = 0;
      int newSessionCalls = 0;
      const contentState = WindowContentState(
        content: WindowContentMessage(
          activeSessionId: 'antigravity:s1',
          sessions: [
            AgentSessionItem(
              id: 'antigravity:s1',
              title: '当前会话',
              turnCount: 3,
            ),
            AgentSessionItem(
              id: 'antigravity:s2',
              title: '目标会话二',
              turnCount: 5,
            ),
          ],
        ),
      );

      final scaffoldKey = GlobalKey<ScaffoldState>();
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              key: scaffoldKey,
              drawer: MobileSessionDrawer(
                palette: VibePalette.dark,
                contentState: contentState,
                connected: true,
                winState: const WindowListState(),
                projects: const [],
                defaultProjectRoot: '',
                selectedProjectFilterId: null,
                onSelectProjectFilter: (_) {},
                onReloadProjects: () async {},
                onStartNewSession: () => newSessionCalls++,
                onOpenProjectIde: (_) async {},
                onConfirmDeleteProject: (_) async {},
                onNavigateToChat: () => navCalls++,
              ),
              body: const SizedBox.shrink(),
            ),
          ),
        ),
      );

      scaffoldKey.currentState!.openDrawer();
      await tester.pumpAndSettle();

      await tester.tap(find.text('目标会话二'));
      await tester.pumpAndSettle();
      expect(navCalls, 1);

      scaffoldKey.currentState!.openDrawer();
      await tester.pumpAndSettle();
      await tester.tap(find.text('新建会话'));
      await tester.pumpAndSettle();
      expect(newSessionCalls, 1);
      expect(navCalls, 2);
    });
  });

  group('Queue reconciler prevents duplicate queue flash', () {
    test('deduplicates multiline/truncated/grown host queue items', () {
      final t0 = DateTime(2026, 12, 4, 17, 30, 0);

      // 1. Multiline local prompt vs whitespace-collapsed server item -> 1 item
      final q1 = buildEffectiveQueue(
        serverQueue: ['请修复   登录接口   报错'],
        localItems: [
          OptimisticQueuedItem(
            text: '请修复\n登录接口  报错',
            addedAt: t0,
            baseServerQueueLen: 0,
          ),
        ],
        agentStatus: 'working',
        now: t0.add(const Duration(milliseconds: 500)),
      );
      expect(q1, ['请修复   登录接口   报错']);

      // 2. Long local prompt vs truncated IDE aria-label ending with ... -> 1 item
      final q2 = buildEffectiveQueue(
        serverQueue: ['请帮我重构整个认证模块并且补充完...'],
        localItems: [
          OptimisticQueuedItem(
            text: '请帮我重构整个认证模块并且补充完整的单元测试和文档说明',
            addedAt: t0,
            baseServerQueueLen: 0,
          ),
        ],
        agentStatus: 'working',
        now: t0.add(const Duration(milliseconds: 400)),
      );
      expect(q2.length, 1);

      // 3. Host queue count already grew beyond baseServerQueueLen after 250ms -> 1 item
      final q3 = buildEffectiveQueue(
        serverQueue: ['完全不同摘要标签'],
        localItems: [
          OptimisticQueuedItem(
            text: '发送的原始较长消息内容',
            addedAt: t0,
            baseServerQueueLen: 0,
          ),
        ],
        agentStatus: 'working',
        now: t0.add(const Duration(milliseconds: 450)),
      );
      expect(q3, ['完全不同摘要标签']);

      // 4. Before server catches up (<250ms and queue len unchanged) -> shows optimistic item
      final q4 = buildEffectiveQueue(
        serverQueue: const [],
        localItems: [
          OptimisticQueuedItem(
            text: '刚发送的排队任务',
            addedAt: t0,
            baseServerQueueLen: 0,
          ),
        ],
        agentStatus: 'working',
        now: t0.add(const Duration(milliseconds: 100)),
      );
      expect(q4, ['刚发送的排队任务']);

      // 5. Agent finished working -> optimistic queue suppressed cleanly
      final q5 = buildEffectiveQueue(
        serverQueue: const [],
        localItems: [
          OptimisticQueuedItem(
            text: '刚发送的排队任务',
            addedAt: t0,
            baseServerQueueLen: 0,
          ),
        ],
        agentStatus: 'idle',
        now: t0.add(const Duration(milliseconds: 100)),
      );
      expect(q5, isEmpty);
    });
  });

  group('NativeChatView jump to latest pill', () {
    testWidgets(
        'shows pill when scrolled up, counts new turns, and jumps to bottom on tap',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(430, 840);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      List<DialogBlockItem> makeBlocks(int count) => List<DialogBlockItem>.generate(
            count,
            (i) => DialogBlockItem(
              role: i.isEven ? 'user' : 'assistant',
              text: 'Turn $i message body line 1\nTurn $i message body line 2',
            ),
          );

      WindowContentState makeState(List<DialogBlockItem> blocks) =>
          WindowContentState(
            content: WindowContentMessage(
              activeSessionId: 'antigravity:s1',
              dialogBlocks: blocks,
              totalBlockCount: blocks.length,
            ),
          );

      final initialBlocks = makeBlocks(30);
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: SizedBox.expand(
                child: NativeChatView(
                  contentState: makeState(initialBlocks),
                  connected: true,
                  compactHeader: true,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('Turn 29'), findsOneWidget);
      expect(
        tester
            .widget<IgnorePointer>(
              find.byKey(const ValueKey('vh_jump_latest_ignore')),
            )
            .ignoring,
        isTrue,
      );

      // Drag downward in reverse:true ListView to scroll up into older messages.
      await tester.drag(find.byType(ListView), const Offset(0, 700));
      await tester.pumpAndSettle();

      expect(
        tester
            .widget<IgnorePointer>(
              find.byKey(const ValueKey('vh_jump_latest_ignore')),
            )
            .ignoring,
        isFalse,
      );
      expect(find.text('最新消息'), findsOneWidget);

      // Receive a new message while scrolled up -> pill shows unread turn count.
      final updatedBlocks = makeBlocks(31);
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: SizedBox.expand(
                child: NativeChatView(
                  contentState: makeState(updatedBlocks),
                  connected: true,
                  compactHeader: true,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('1 条新消息'), findsOneWidget);

      // Tap the floating pill -> returns to bottom and hides the pill.
      await tester.tap(find.byKey(const ValueKey('vh_jump_latest_btn')));
      await tester.pumpAndSettle();

      expect(find.textContaining('Turn 30'), findsOneWidget);
      expect(
        tester
            .widget<IgnorePointer>(
              find.byKey(const ValueKey('vh_jump_latest_ignore')),
            )
            .ignoring,
        isTrue,
      );
    });
  });
}
