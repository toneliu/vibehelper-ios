import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vibehelper_client/core/app_settings.dart';
import 'package:vibehelper_client/core/theme.dart';
import 'package:vibehelper_client/core/vibe_socket_client.dart';
import 'package:vibehelper_client/features/connection/connection_controller.dart';
import 'package:vibehelper_client/features/mobile/dev_ports_sheet.dart';
import 'package:vibehelper_client/features/mobile/git_changes_sheet.dart';
import 'package:vibehelper_client/features/mobile/mobile_composer_widgets.dart';
import 'package:vibehelper_client/features/reader/native_chat_view.dart';
import 'package:vibehelper_client/features/reader/window_content_controller.dart';
import 'package:vibehelper_client/features/terminal/remote_terminal_view.dart';
import 'package:vibehelper_client/features/terminal/terminal_helpers.dart';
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

    test('decodes percent-encoded UTF-8 file:// URI and preserves literal %', () {
      final decoded = parseFileLinkTarget(
        'file:///home/zm002/%E6%96%87%E6%A1%A3/2026-12-07-X%E8%B5%9A%E9%92%B1.md#L5',
      );
      expect(decoded.path, '/home/zm002/文档/2026-12-07-X赚钱.md');
      expect(decoded.startLine, 5);
      expect(decoded.endLine, isNull);

      final withLiteralPct = parseFileLinkTarget('/tmp/50%_done.md');
      expect(withLiteralPct.path, '/tmp/50%_done.md');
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

  group('Image & binary preview helpers and sheets', () {
    test('extension classifiers categorize images, media, and binaries', () {
      expect(isImagePreviewExt('png'), isTrue);
      expect(isImagePreviewExt('.JPG'), isTrue);
      expect(isImagePreviewExt('dart'), isFalse);

      expect(isMediaPlayableExt('mp4'), isTrue);
      expect(isMediaPlayableExt('m4a'), isTrue);
      expect(isMediaPlayableExt('png'), isFalse);

      expect(isKnownBinaryExt('pdf'), isTrue);
      expect(isKnownBinaryExt('.ZIP'), isTrue);
      expect(isKnownBinaryExt('mp4'), isTrue);
      expect(isKnownBinaryExt('py'), isFalse);
    });

    testWidgets('openCodeFilePreviewSheet renders InteractiveViewer for PNG', (
      tester,
    ) async {
      final prevHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevHttpOverrides);

      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2ZkAAAAASUVORK5CYII=',
      );
      HttpServer? server;
      String? requestedPath;
      String? requestedApi;
      final served = Completer<void>();

      await tester.runAsync(() async {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server!.listen((req) async {
          requestedApi = req.uri.path;
          requestedPath = req.uri.queryParameters['path'];
          if (req.uri.path == '/api/media') {
            req.response.statusCode = 200;
            req.response.headers.contentType = ContentType('image', 'png');
            req.response.add(pngBytes);
          } else {
            req.response.statusCode = 404;
          }
          await req.response.close();
          if (!served.isCompleted) served.complete();
        });
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await server?.close(force: true);
        });
      });

      final hostBase = 'http://127.0.0.1:${server!.port}';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () {
                  unawaited(
                    openCodeFilePreviewSheet(
                      ctx,
                      hostHttpBase: hostBase,
                      hostToken: 'tok',
                      rawPath: '/tmp/17_ai_selector_v2.png',
                    ),
                  );
                },
                child: const Text('OpenPNG'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OpenPNG'));
      await tester.pump();
      for (int i = 0; i < 60 && !served.isCompleted; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }
      for (int i = 0; i < 20 && find.byType(InteractiveViewer).evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }
      await tester.pumpAndSettle();

      expect(requestedApi, '/api/media');
      expect(requestedPath, '/tmp/17_ai_selector_v2.png');
      expect(find.byType(InteractiveViewer), findsOneWidget);
      expect(find.byType(Image), findsOneWidget);
      expect(find.textContaining('二进制文件'), findsNothing);
      expect(find.text('重试'), findsNothing);
    });

    testWidgets(
      'openCodeFilePreviewSheet shows download card for PDF and binary fallback',
      (tester) async {
        final prevHttpOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevHttpOverrides);

        HttpServer? server;
        final previewHandled = Completer<void>();
        final pdfMediaHandled = Completer<void>();
        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          server!.listen((req) async {
            if (req.uri.path == '/api/media' &&
                req.uri.queryParameters['path'] == '/tmp/report.pdf') {
              req.response.statusCode = 200;
              req.response.headers.contentLength = 2048;
              await req.response.close();
              if (!pdfMediaHandled.isCompleted) pdfMediaHandled.complete();
              return;
            }
            if (req.uri.path == '/api/files/preview') {
              req.response.statusCode = 400;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'ok': false,
                  'message': '该文件为二进制文件，暂不支持文本预览，请直接下载或打开',
                }),
              );
              await req.response.close();
              if (!previewHandled.isCompleted) previewHandled.complete();
              return;
            }
            req.response.statusCode = 404;
            await req.response.close();
          });
        });
        addTearDown(() async {
          await tester.runAsync(() async {
            await server?.close(force: true);
          });
        });

        final hostBase = 'http://127.0.0.1:${server!.port}';
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  Builder(
                    builder: (ctx) => ElevatedButton(
                      onPressed: () {
                        unawaited(
                          openCodeFilePreviewSheet(
                            ctx,
                            hostHttpBase: hostBase,
                            hostToken: 'tok',
                            rawPath: '/tmp/report.pdf',
                          ),
                        );
                      },
                      child: const Text('OpenPDF'),
                    ),
                  ),
                  Builder(
                    builder: (ctx) => ElevatedButton(
                      onPressed: () {
                        unawaited(
                          openCodeFilePreviewSheet(
                            ctx,
                            hostHttpBase: hostBase,
                            hostToken: 'tok',
                            rawPath: '/tmp/model_weights.bin',
                          ),
                        );
                      },
                      child: const Text('OpenBIN'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

        await tester.tap(find.text('OpenPDF'));
        await tester.pump();
        for (int i = 0; i < 60 && !pdfMediaHandled.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        for (int i = 0; i < 20 && find.text('下载并打开').evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.pumpAndSettle();
        expect(find.text('2.0 KB'), findsOneWidget);
        expect(find.text('下载并打开'), findsOneWidget);
        expect(find.text('引用到对话'), findsOneWidget);
        expect(find.text('重试'), findsNothing);

        await tester.tap(find.byIcon(Icons.close_rounded));
        await tester.pumpAndSettle();

        await tester.tap(find.text('OpenBIN'));
        await tester.pump();
        for (int i = 0; i < 60 && !previewHandled.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        for (int i = 0; i < 20 && find.text('下载并打开').evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.pumpAndSettle();

        expect(find.text('下载并打开'), findsOneWidget);
        expect(find.text('引用到对话'), findsOneWidget);
        expect(find.text('重试'), findsNothing);
      },
    );

    testWidgets(
      'openCodeFilePreviewSheet reports 404 for missing audio and shows play card for existing wav + 405 fallback',
      (tester) async {
        final prevHttpOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevHttpOverrides);

        HttpServer? server;
        final methodsByPath = <String, List<String>>{};
        String? sawRangeHeader;
        Completer<void> reqDone = Completer<void>();

        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          server!.listen((req) async {
            final p = req.uri.queryParameters['path'] ?? '';
            methodsByPath.putIfAbsent(p, () => []).add(req.method);
            if (req.uri.path == '/api/media' && p == '/tmp/existing_voice.wav') {
              req.response.statusCode = 200;
              req.response.headers.contentLength = 4096;
              await req.response.close();
              if (!reqDone.isCompleted) reqDone.complete();
              return;
            }
            if (req.uri.path == '/api/media' && p == '/tmp/legacy_host.wav') {
              if (req.method == 'HEAD') {
                req.response.statusCode = 405;
                await req.response.close();
                return;
              }
              sawRangeHeader = req.headers.value(HttpHeaders.rangeHeader);
              req.response.statusCode = 206;
              req.response.headers.set('content-range', 'bytes 0-0/8192');
              req.response.headers.contentLength = 1;
              req.response.add([0]);
              await req.response.close();
              if (!reqDone.isCompleted) reqDone.complete();
              return;
            }
            req.response.statusCode = 404;
            await req.response.close();
            if (!reqDone.isCompleted) reqDone.complete();
          });
        });
        addTearDown(() async {
          await tester.runAsync(() async {
            await server?.close(force: true);
          });
        });

        final hostBase = 'http://127.0.0.1:${server!.port}';
        Future<void> pumpUntil(Finder finder) async {
          for (int i = 0; i < 60 && !reqDone.isCompleted; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump(const Duration(milliseconds: 25));
          }
          for (int i = 0; i < 30 && finder.evaluate().isEmpty; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump(const Duration(milliseconds: 25));
          }
          await tester.pumpAndSettle();
        }

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  Builder(
                    builder: (ctx) => ElevatedButton(
                      onPressed: () {
                        unawaited(
                          openCodeFilePreviewSheet(
                            ctx,
                            hostHttpBase: hostBase,
                            hostToken: 'tok',
                            rawPath: '/tmp/missing_voice.wav',
                          ),
                        );
                      },
                      child: const Text('MissingWav'),
                    ),
                  ),
                  Builder(
                    builder: (ctx) => ElevatedButton(
                      onPressed: () {
                        unawaited(
                          openCodeFilePreviewSheet(
                            ctx,
                            hostHttpBase: hostBase,
                            hostToken: 'tok',
                            rawPath: '/tmp/existing_voice.wav',
                          ),
                        );
                      },
                      child: const Text('ExistingWav'),
                    ),
                  ),
                  Builder(
                    builder: (ctx) => ElevatedButton(
                      onPressed: () {
                        unawaited(
                          openCodeFilePreviewSheet(
                            ctx,
                            hostHttpBase: hostBase,
                            hostToken: 'tok',
                            rawPath: '/tmp/legacy_host.wav',
                          ),
                        );
                      },
                      child: const Text('LegacyWav'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

        await tester.tap(find.text('MissingWav'));
        await tester.pump();
        await pumpUntil(find.text('重试'));
        expect(find.textContaining('文件不存在'), findsOneWidget);
        expect(find.text('重试'), findsOneWidget);
        expect(find.text('在线播放'), findsNothing);
        expect(find.text('下载并打开'), findsNothing);

        await tester.tap(find.byIcon(Icons.close_rounded));
        await tester.pumpAndSettle();

        reqDone = Completer<void>();
        await tester.tap(find.text('ExistingWav'));
        await tester.pump();
        await pumpUntil(find.text('下载并打开'));
        expect(methodsByPath['/tmp/existing_voice.wav'], ['HEAD']);
        expect(find.text('4.0 KB'), findsOneWidget);
        expect(find.text('下载并打开'), findsOneWidget);
        if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
          expect(find.text('在线播放'), findsOneWidget);
        }

        await tester.tap(find.byIcon(Icons.close_rounded));
        await tester.pumpAndSettle();

        reqDone = Completer<void>();
        await tester.tap(find.text('LegacyWav'));
        await tester.pump();
        await pumpUntil(find.text('下载并打开'));
        expect(methodsByPath['/tmp/legacy_host.wav'], ['HEAD', 'GET']);
        expect(sawRangeHeader, 'bytes=0-0');
        expect(find.text('8.0 KB'), findsOneWidget);
        expect(find.text('下载并打开'), findsOneWidget);
        if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
          expect(find.text('在线播放'), findsOneWidget);
        }
      },
    );

    testWidgets(
      'VibeMarkdownView fires onTapFileLink for inline png token and markdown image link',
      (tester) async {
        final tapped = <String>[];
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: VibeMarkdownView(
                data:
                    '截图 `17_ai_selector_v2.png` 和 ![](file:///tmp/17_ai_selector_v2.png)',
                onTapFileLink: tapped.add,
              ),
            ),
          ),
        );

        final richTexts = tester
            .widgetList<RichText>(find.byType(RichText))
            .toList();
        expect(richTexts, isNotEmpty);

        bool hitInline = false;
        bool hitMdImg = false;
        for (final rt in richTexts) {
          if (_tapTextSpan(rt.text, '17_ai_selector_v2.png')) {
            hitInline = true;
          }
          if (_tapTextSpan(rt.text, '🖼')) {
            hitMdImg = true;
          }
        }
        expect(hitInline, isTrue);
        expect(hitMdImg, isTrue);
        expect(tapped, contains('17_ai_selector_v2.png'));
        expect(tapped, contains('file:///tmp/17_ai_selector_v2.png'));
      },
    );
  });

  group('MobileComposerTextField speech auto-scroll', () {
    testWidgets(
      'unfocused multi-line voice updates scroll to bottom maxScrollExtent',
      (tester) async {
        final ctrl = TextEditingController();
        final focus = FocusNode();
        final scrollCtrl = ScrollController();
        addTearDown(() {
          ctrl.dispose();
          focus.dispose();
          scrollCtrl.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 200,
                child: MobileComposerTextField(
                  controller: ctrl,
                  focusNode: focus,
                  scrollController: scrollCtrl,
                  hintText: '问一问或按住说话',
                  style: const TextStyle(fontSize: 15),
                ),
              ),
            ),
          ),
        );

        expect(focus.hasFocus, isFalse);
        final lines = List.generate(12, (i) => '语音识别第 ${i + 1} 行测试内容').join('\n');
        ctrl.value = TextEditingValue(
          text: lines,
          selection: TextSelection.collapsed(offset: lines.length),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pumpAndSettle();

        expect(scrollCtrl.hasClients, isTrue);
        expect(scrollCtrl.position.maxScrollExtent, greaterThan(0));
        expect(
          (scrollCtrl.offset - scrollCtrl.position.maxScrollExtent).abs(),
          lessThan(1.0),
        );
      },
    );

    testWidgets(
      'focused IME composing with selection stuck at 0 still scrolls to bottom',
      (tester) async {
        final ctrl = TextEditingController();
        final focus = FocusNode();
        final scrollCtrl = ScrollController();
        addTearDown(() {
          ctrl.dispose();
          focus.dispose();
          scrollCtrl.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 200,
                child: MobileComposerTextField(
                  controller: ctrl,
                  focusNode: focus,
                  scrollController: scrollCtrl,
                  hintText: '问一问或按住说话',
                  style: const TextStyle(fontSize: 15),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.byType(TextField));
        await tester.pump();
        expect(focus.hasFocus, isTrue);

        final part1 = List.generate(6, (i) => '识别句子片段 ${i + 1}').join('\n');
        ctrl.value = TextEditingValue(
          text: part1,
          selection: const TextSelection.collapsed(offset: 0),
          composing: TextRange(start: 0, end: part1.length),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        final part2 = List.generate(12, (i) => '识别句子片段 ${i + 1}').join('\n');
        ctrl.value = TextEditingValue(
          text: part2,
          selection: const TextSelection.collapsed(offset: 0),
          composing: TextRange(start: 0, end: part2.length),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));
        await tester.pumpAndSettle();

        expect(scrollCtrl.position.maxScrollExtent, greaterThan(0));
        expect(
          (scrollCtrl.offset - scrollCtrl.position.maxScrollExtent).abs(),
          lessThan(1.0),
        );
      },
    );

    testWidgets(
      'manual mid-text edit when scrolled to top does not force-jump to bottom',
      (tester) async {
        final lines = List.generate(12, (i) => '第 ${i + 1} 行用于手工编辑测试').join('\n');
        final ctrl = TextEditingController(text: lines);
        final focus = FocusNode();
        final scrollCtrl = ScrollController();
        addTearDown(() {
          ctrl.dispose();
          focus.dispose();
          scrollCtrl.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 200,
                child: MobileComposerTextField(
                  controller: ctrl,
                  focusNode: focus,
                  scrollController: scrollCtrl,
                  forceFollowLatest: false,
                  hintText: '问一问或按住说话',
                  style: const TextStyle(fontSize: 15),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.byType(TextField));
        await tester.pumpAndSettle();
        scrollCtrl.jumpTo(0.0);
        await tester.pump();
        expect(scrollCtrl.position.maxScrollExtent, greaterThan(0));
        expect(scrollCtrl.offset, 0.0);

        final edited = '${lines.substring(0, 4)}X${lines.substring(4)}';
        ctrl.value = TextEditingValue(
          text: edited,
          selection: const TextSelection.collapsed(offset: 5),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 150));

        expect(scrollCtrl.offset, lessThan(scrollCtrl.position.maxScrollExtent));
      },
    );
  });

  group('Code block inject-to-terminal', () {
    test('normalizeTerminalInjectCommand trims blanks and strips uniform \$ prompts', () {
      expect(normalizeTerminalInjectCommand('\n\n  echo \$HOME  \n\n'), 'echo \$HOME');
      expect(
        normalizeTerminalInjectCommand('\n\$ cd colab\r\n\$ python3 run.py --fast\n\n'),
        'cd colab\npython3 run.py --fast',
      );
      expect(
        normalizeTerminalInjectCommand('  \$ echo only_first\necho second'),
        '  \$ echo only_first\necho second',
      );
    });

    testWidgets(
      'NativeChatView onRunCode invokes terminal runner instead of composer draft',
      (tester) async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        String? pulledDraft;
        String? injectedCode;
        String? injectedCwd;

        final contentState = WindowContentState(
          content: const WindowContentMessage(
            activeSessionId: 's1',
            sessions: [
              AgentSessionItem(
                id: 's1',
                title: 'Debug',
                projectPath: '/home/zm002/work',
              ),
            ],
            dialogBlocks: [
              DialogBlockItem(
                role: 'assistant',
                text: '运行下面命令验证：\n```bash\necho hi_remote\n```',
              ),
            ],
          ),
        );

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: withChatTerminalRunner(
                  NativeChatView(
                    contentState: contentState,
                    connected: true,
                    compactHeader: true,
                    onPullDraftToInput: (draft) => pulledDraft = draft,
                  ),
                  (code, cwd) {
                    injectedCode = code;
                    injectedCwd = cwd;
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final btn = find.text('注入远端');
        expect(btn, findsOneWidget);
        await tester.ensureVisible(btn);
        await tester.tap(btn);
        await tester.pump();

        expect(injectedCode, 'echo hi_remote');
        expect(injectedCwd, '/home/zm002/work');
        expect(pulledDraft, isNull);
      },
    );

    testWidgets(
      'RemoteTerminalView executes injected command on cold start and warm active tab',
      (tester) async {
        final prevHttpOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevHttpOverrides);
        SharedPreferences.setMockInitialValues(<String, Object>{});
        HttpServer? server;
        WebSocket? serverWs;
        final wsConnected = Completer<String?>();
        final firstInput = Completer<String>();
        final secondInput = Completer<String>();

        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          server!.listen((req) async {
            if (req.uri.path == '/ws/terminal') {
              final ws = await WebSocketTransformer.upgrade(req);
              serverWs = ws;
              ws.listen((raw) {
                if (raw is! String) return;
                final msg = jsonDecode(raw) as Map<String, dynamic>;
                if (msg['type'] == 'input') {
                  final data = (msg['data'] as String?) ?? '';
                  if (!firstInput.isCompleted) {
                    firstInput.complete(data);
                  } else if (!secondInput.isCompleted) {
                    secondInput.complete(data);
                  }
                }
              });
              if (!wsConnected.isCompleted) {
                wsConnected.complete(req.uri.queryParameters['cwd']);
              }
            } else {
              req.response.statusCode = 404;
              await req.response.close();
            }
          });
        });

        final openDirNotifier = ValueNotifier<TerminalOpenRequest?>(null);
        addTearDown(() async {
          openDirNotifier.dispose();
          await tester.runAsync(() async {
            await serverWs?.close();
            await server?.close(force: true);
          });
        });

        Widget buildTerminal({required bool active}) {
          return MaterialApp(
            home: Scaffold(
              body: RemoteTerminalView(
                wsUrl: 'ws://127.0.0.1:${server!.port}/ws',
                token: 'test-token',
                hostConnected: true,
                isActiveTab: active,
                hostOs: 'linux',
                palette: VibePalette.dark,
                openDirRequest: openDirNotifier,
              ),
            ),
          );
        }

        // Cold terminal tab before ever visiting Tab 2 (`终端`).
        await tester.pumpWidget(buildTerminal(active: false));
        await tester.pump();

        // Trigger `注入远端` and switch to Tab 2 simultaneously.
        openDirNotifier.value = createTerminalCommandRequest(
          command: '\$ python3 main.py --check\n',
          cwd: '/tmp/proj',
          seq: 1,
        );
        await tester.pumpWidget(buildTerminal(active: true));

        for (int i = 0; i < 80 && !wsConnected.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        expect(wsConnected.isCompleted, isTrue);
        final cwdParam = await wsConnected.future;
        expect(cwdParam, '/tmp/proj');

        await tester.runAsync(() async {
          serverWs!.add(jsonEncode(<String, dynamic>{
            'type': 'ready',
            'shell': 'bash',
            'os': 'linux',
            'cwd': '/tmp/proj',
          }));
        });
        for (int i = 0; i < 80 && !firstInput.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        expect(firstInput.isCompleted, isTrue);
        expect(await firstInput.future, 'python3 main.py --check\r');

        // While already connected & ready, inject a second command on the active tab.
        openDirNotifier.value = createTerminalCommandRequest(
          command: 'ls -la',
          cwd: '/tmp/proj',
          seq: 2,
        );
        for (int i = 0; i < 80 && !secondInput.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        expect(secondInput.isCompleted, isTrue);
        expect(await secondInput.future, 'ls -la\r');
        await tester.runAsync(() async {
          await serverWs?.close();
          await Future<void>.delayed(const Duration(milliseconds: 50));
        });
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      },
    );
  });

  group('Chat selection highlight visibility on pre-highlighted spans', () {
    void collectSpansWithBackground(
      InlineSpan root,
      List<TextSpan> out,
    ) {
      root.visitChildren((span) {
        if (span is TextSpan && span.style?.backgroundColor != null) {
          out.add(span);
        }
        return true;
      });
    }

    for (final brightness in [Brightness.light, Brightness.dark]) {
      testWidgets(
        'uses translucent highlight backgrounds and high-contrast selectionColor (${brightness.name})',
        (tester) async {
          final isDark = brightness == Brightness.dark;
          await tester.pumpWidget(
            MaterialApp(
              theme: isDark ? VibeTheme.dark() : VibeTheme.light(),
              home: const Scaffold(
                body: VibeMarkdownView(
                  data:
                      'Check `client-app/lib/main.dart` and targetToken:\n```bash\necho test\n```',
                  highlightQuery: 'targetToken',
                ),
              ),
            ),
          );
          await tester.pump();

          final richTexts = tester
              .widgetList<RichText>(find.byType(RichText))
              .toList();
          expect(richTexts, isNotEmpty);

          final bgSpans = <TextSpan>[];
          bool sawTextSelectionColor = false;
          bool sawCodeBlockDarkSelection = false;
          for (final rt in richTexts) {
            final root = rt.text;
            final isIconGlyph = root is TextSpan &&
                root.style?.fontFamily == 'MaterialIcons';
            if (!isIconGlyph) {
              final selColor = rt.selectionColor;
              if (selColor != null) {
                sawTextSelectionColor = true;
                expect(selColor.a, greaterThanOrEqualTo(0.35));
                if (selColor == const Color(0x7538BDF8)) {
                  sawCodeBlockDarkSelection = true;
                }
              }
            }
            collectSpansWithBackground(rt.text, bgSpans);
          }

          expect(sawTextSelectionColor, isTrue);
          expect(bgSpans, isNotEmpty);
          expect(sawCodeBlockDarkSelection, isTrue);
          for (final span in bgSpans) {
            final bg = span.style!.backgroundColor!;
            expect(
              bg.a,
              lessThan(0.50),
              reason:
                  'Opaque span background hides RenderParagraph selection: "${span.text}" ($bg)',
            );
          }
        },
      );
    }
  });

  group('Directory preview inside CodeFilePreviewSheet', () {
    testWidgets(
      'openCodeFilePreviewSheet browses directory, drills into subfolder, and previews child file',
      (tester) async {
        final prevHttpOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevHttpOverrides);

        final pngBytes = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2ZkAAAAASUVORK5CYII=',
        );
        HttpServer? server;
        final listedPaths = <String>[];

        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          server!.listen((req) async {
            final path = req.uri.path;
            final qPath = req.uri.queryParameters['path'] ?? '';
            if (path == '/api/files/preview' && qPath == '/tmp/pack') {
              req.response
                ..statusCode = 200
                ..headers.contentType = ContentType.json
                ..write(jsonEncode({
                  'ok': true,
                  'data': {
                    'is_dir': true,
                    'path': '/tmp/pack',
                    'name': 'pack',
                    'parent': '/tmp',
                    'entries': [
                      {
                        'name': 'sub',
                        'path': '/tmp/pack/sub',
                        'is_dir': true,
                        'kind': 'dir',
                        'size_bytes': 0,
                      },
                      {
                        'name': 'README.md',
                        'path': '/tmp/pack/README.md',
                        'is_dir': false,
                        'kind': 'file',
                        'size_bytes': 42,
                      },
                    ],
                    'truncated': false,
                  },
                }));
            } else if (path == '/api/files/list') {
              listedPaths.add(qPath);
              if (qPath == '/tmp/pack/sub') {
                req.response
                  ..statusCode = 200
                  ..headers.contentType = ContentType.json
                  ..write(jsonEncode({
                    'ok': true,
                    'data': {
                      'cwd': '/tmp/pack/sub',
                      'parent': '/tmp/pack',
                      'entries': [
                        {
                          'name': 'shot.png',
                          'path': '/tmp/pack/sub/shot.png',
                          'is_dir': false,
                          'kind': 'image',
                          'size_bytes': pngBytes.length,
                        },
                      ],
                      'truncated': false,
                    },
                  }));
              } else {
                req.response
                  ..statusCode = 200
                  ..headers.contentType = ContentType.json
                  ..write(jsonEncode({
                    'ok': true,
                    'data': {
                      'cwd': '/tmp/pack',
                      'parent': '/tmp',
                      'entries': [
                        {
                          'name': 'sub',
                          'path': '/tmp/pack/sub',
                          'is_dir': true,
                          'kind': 'dir',
                          'size_bytes': 0,
                        },
                        {
                          'name': 'README.md',
                          'path': '/tmp/pack/README.md',
                          'is_dir': false,
                          'kind': 'file',
                          'size_bytes': 42,
                        },
                      ],
                      'truncated': false,
                    },
                  }));
              }
            } else if (path == '/api/media' &&
                qPath == '/tmp/pack/sub/shot.png') {
              req.response.statusCode = 200;
              req.response.headers.contentType = ContentType('image', 'png');
              req.response.add(pngBytes);
            } else {
              req.response.statusCode = 404;
            }
            await req.response.close();
          });
        });
        addTearDown(() async {
          await tester.runAsync(() async {
            await server?.close(force: true);
          });
        });

        final hostBase = 'http://127.0.0.1:${server!.port}';
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () {
                    unawaited(
                      openCodeFilePreviewSheet(
                        ctx,
                        hostHttpBase: hostBase,
                        hostToken: 'tok',
                        rawPath: '/tmp/pack',
                      ),
                    );
                  },
                  child: const Text('OpenDir'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('OpenDir'));
        await tester.pump();
        for (int i = 0; i < 60 && find.text('README.md').evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.pumpAndSettle();

        expect(find.text('sub'), findsOneWidget);
        expect(find.text('README.md'), findsOneWidget);
        expect(find.textContaining('文件不存在'), findsNothing);

        // Tap subfolder `sub` -> loads `/tmp/pack/sub`
        await tester.tap(find.text('sub'));
        await tester.pump();
        for (int i = 0; i < 60 && find.text('shot.png').evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.pumpAndSettle();

        expect(listedPaths, contains('/tmp/pack/sub'));
        expect(find.text('shot.png'), findsOneWidget);
        expect(find.text('返回上一级'), findsOneWidget);

        // Tap image inside subfolder -> opens PNG preview InteractiveViewer
        await tester.tap(find.text('shot.png'));
        await tester.pump();
        for (int i = 0;
            i < 60 && find.byType(InteractiveViewer).evaluate().isEmpty;
            i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.pumpAndSettle();
        expect(find.byType(InteractiveViewer), findsOneWidget);

        // Close child preview sheet -> returns to subfolder
        await tester.tap(find.byIcon(Icons.close_rounded).last);
        await tester.pumpAndSettle();
        expect(find.text('shot.png'), findsOneWidget);

        // Tap `返回上一级` -> navigates back to `/tmp/pack`
        await tester.tap(find.text('返回上一级'));
        await tester.pump();
        for (int i = 0; i < 60 && find.text('README.md').evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.pumpAndSettle();
        expect(find.text('README.md'), findsOneWidget);
      },
    );
  });

  group('Chat folder favorites & search auto-collapse', () {
    testWidgets(
      'long-pressing path adds to favorites, opens from folder button below search, and deletes cleanly',
      (tester) async {
        final prevHttpOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevHttpOverrides);

        HttpServer? server;
        final listedPaths = <String>[];
        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          server!.listen((req) async {
            if (req.uri.path == '/api/files/favorites') {
              await req.drain<void>();
              req.response.statusCode = 404;
              await req.response.close();
              return;
            }
            if (req.uri.path == '/api/files/preview') {
              final reqPath = req.uri.queryParameters['path'] ?? '';
              listedPaths.add(reqPath);
              req.response.statusCode = 200;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'ok': true,
                  'data': {
                    'is_dir': true,
                    'path': '/tmp/fav_dir',
                    'name': 'fav_dir',
                    'parent': '/tmp',
                    'truncated': false,
                    'entries': [
                      {
                        'name': 'demo.txt',
                        'path': '/tmp/fav_dir/demo.txt',
                        'is_dir': false,
                        'kind': 'code',
                        'size_bytes': 42,
                      },
                    ],
                  },
                }),
              );
              await req.response.close();
              return;
            }
            req.response.statusCode = 404;
            await req.response.close();
          });
        });
        addTearDown(() async {
          await tester.runAsync(() async {
            await server?.close(force: true);
          });
        });

        SharedPreferences.setMockInitialValues(<String, Object>{
          'vh_ws_url': 'ws://127.0.0.1:${server!.port}/ws',
          'vh_token': 'tok',
        });
        setActiveChatFavoriteHost(hostHttpBase: '', hostToken: '');
        addTearDown(
          () => setActiveChatFavoriteHost(hostHttpBase: '', hostToken: ''),
        );
        await tester.runAsync(() => loadFavoritePaths(force: true));

        final contentState = WindowContentState(
          content: const WindowContentMessage(
            activeSessionId: 's1',
            sessions: [
              AgentSessionItem(
                id: 's1',
                title: 'FavTest',
                projectPath: '/tmp/workspace',
              ),
            ],
            dialogBlocks: [
              DialogBlockItem(
                role: 'assistant',
                text: '`/tmp/fav_dir`',
              ),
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
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final searchFab = find.byKey(const ValueKey('vh_chat_search_fab'));
        final favFab = find.byKey(const ValueKey('vh_chat_favorites_fab'));
        expect(searchFab, findsOneWidget);
        expect(favFab, findsOneWidget);
        expect(
          tester.getTopLeft(favFab).dy,
          greaterThan(tester.getTopLeft(searchFab).dy),
        );

        // Long-press inline path token in chat -> opens favorite action sheet
        final pathFinder =
            find.textContaining('/tmp/fav_dir', findRichText: true).first;
        final gesture = await tester.startGesture(tester.getCenter(pathFinder));
        await tester.pump(const Duration(milliseconds: 500));
        await gesture.up();
        await tester.pumpAndSettle();

        expect(find.text('添加到收藏'), findsOneWidget);
        await tester.tap(find.text('添加到收藏'));
        await tester.pumpAndSettle();

        expect(
          favoritePathsNotifier.value.map((e) => e['path']),
          contains('/tmp/fav_dir'),
        );

        // Open favorites sheet from floating button below search
        await tester.tap(favFab);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 60)),
        );
        await tester.pumpAndSettle();
        expect(find.text('收藏夹'), findsOneWidget);
        expect(find.text('fav_dir'), findsOneWidget);

        // Tap saved folder -> opens CodeFilePreviewSheet directory browser
        await tester.tap(find.text('fav_dir'));
        await tester.pump();
        for (int i = 0; i < 60 && find.text('demo.txt').evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.pumpAndSettle();
        expect(listedPaths, contains('/tmp/fav_dir'));
        expect(find.text('demo.txt'), findsOneWidget);

        // Close preview sheet -> re-open favorites and delete item
        await tester.tap(find.byIcon(Icons.close_rounded).last);
        await tester.pumpAndSettle();

        await tester.tap(favFab);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 60)),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('vh_fav_delete_/tmp/fav_dir')),
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 60)),
        );
        await tester.pumpAndSettle();
        // Flush any remaining 5s HttpClient connect timers cleanly.
        await tester.pump(const Duration(seconds: 6));

        expect(favoritePathsNotifier.value, isEmpty);
        expect(find.text('暂无收藏的路径'), findsOneWidget);
      },
    );

    testWidgets(
      'search bar auto-collapses back to search button on blank tap and session change',
      (tester) async {
        SharedPreferences.setMockInitialValues(<String, Object>{
          'vh_ws_url': '',
          'vh_token': '',
        });
        setActiveChatFavoriteHost(hostHttpBase: '', hostToken: '');
        addTearDown(
          () => setActiveChatFavoriteHost(hostHttpBase: '', hostToken: ''),
        );
        await tester.runAsync(() => loadFavoritePaths(force: true));

        WindowContentState makeState(String sid) => WindowContentState(
              content: WindowContentMessage(
                activeSessionId: sid,
                sessions: [
                  AgentSessionItem(id: sid, title: 'Session $sid'),
                ],
                dialogBlocks: const [
                  DialogBlockItem(
                    role: 'assistant',
                    text: 'First turn alpha',
                  ),
                  DialogBlockItem(
                    role: 'user',
                    text: 'Second turn beta',
                  ),
                ],
              ),
            );

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: NativeChatView(
                  contentState: makeState('s1'),
                  connected: true,
                  compactHeader: true,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final searchFab = find.byKey(const ValueKey('vh_chat_search_fab'));
        expect(searchFab, findsOneWidget);
        await tester.tap(searchFab);
        await tester.pumpAndSettle();

        expect(searchFab, findsNothing);
        expect(find.text('搜索当前会话内容...'), findsOneWidget);

        await tester.enterText(find.byType(TextField), 'alpha');
        await tester.pumpAndSettle();

        // Tap blank area inside chat stream -> search bar collapses back to FAB
        final listRect = tester.getRect(find.byType(ListView));
        await tester.tapAt(Offset(listRect.left + 20, listRect.bottom - 20));
        await tester.pumpAndSettle();

        expect(find.text('搜索当前会话内容...'), findsNothing);
        expect(searchFab, findsOneWidget);

        // Open search again and switch session -> search bar auto-collapses
        await tester.tap(searchFab);
        await tester.pumpAndSettle();
        expect(find.text('搜索当前会话内容...'), findsOneWidget);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: NativeChatView(
                  contentState: makeState('s2'),
                  connected: true,
                  compactHeader: true,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('搜索当前会话内容...'), findsNothing);
        expect(searchFab, findsOneWidget);
      },
    );

    test('loadFavoritePaths migrates percent-encoded paths and labels to Chinese',
        () async {
      setActiveChatFavoriteHost(hostHttpBase: '', hostToken: '');
      const legacyPath =
          '/home/zm002/%E6%96%87%E6%A1%A3/Obsidian/2026-12-07-X%E8%B5%9A%E9%92%B1.md';
      const legacyLabel = '2026-12-07-X%E8%B5%9A%E9%92%B1.md';
      SharedPreferences.setMockInitialValues(<String, Object>{
        'vh_favorite_paths_v1': jsonEncode([
          {
            'path': legacyPath,
            'label': legacyLabel,
            'base_dir': '',
            'added_at': 123,
          },
        ]),
      });

      final loaded = await loadFavoritePaths(force: true);
      expect(loaded, hasLength(1));
      expect(
        loaded.first['path'],
        '/home/zm002/文档/Obsidian/2026-12-07-X赚钱.md',
      );
      expect(loaded.first['label'], '2026-12-07-X赚钱.md');
      expect(
        favoritePathsNotifier.value.first['label'],
        '2026-12-07-X赚钱.md',
      );

      final prefs = await SharedPreferences.getInstance();
      final migrated = prefs.getString('vh_favorite_paths_v1') ?? '';
      expect(migrated, contains('2026-12-07-X赚钱.md'));
      expect(migrated, isNot(contains('%E8%B5%9A')));
    });

    test(
        'favorites sync across devices via host API, migrate legacy local items once, and propagate deletes',
        () async {
      final prevHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() {
        HttpOverrides.global = prevHttpOverrides;
        setActiveChatFavoriteHost(hostHttpBase: '', hostToken: '');
      });

      final serverItems = <Map<String, dynamic>>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        if (req.uri.path == '/api/files/favorites') {
          if (req.method == 'GET') {
            req.response.statusCode = 200;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'data': {'items': serverItems},
              }),
            );
            await req.response.close();
            return;
          }
          if (req.method == 'POST') {
            final bodyStr = await utf8.decoder.bind(req).join();
            final body = jsonDecode(bodyStr) as Map<String, dynamic>;
            final path = (body['path'] as String?) ?? '';
            final already = serverItems.any((e) => e['path'] == path);
            if (!already && path.isNotEmpty) {
              serverItems.insert(0, {
                'path': path,
                'label': (body['label'] as String?) ?? path.split('/').last,
                'base_dir': (body['base_dir'] as String?) ?? '',
                'added_at': body['added_at'] ?? 1,
              });
            }
            req.response.statusCode = 200;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'data': {'added': !already, 'items': serverItems},
              }),
            );
            await req.response.close();
            return;
          }
          if (req.method == 'DELETE') {
            final path = req.uri.queryParameters['path'] ?? '';
            final before = serverItems.length;
            serverItems.removeWhere((e) => e['path'] == path);
            req.response.statusCode = 200;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'ok': true,
                'data': {
                  'removed': serverItems.length != before,
                  'items': serverItems,
                },
              }),
            );
            await req.response.close();
            return;
          }
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final hostBase = 'http://127.0.0.1:${server.port}';

      // Device 1 starts with legacy local favorites before Host sync existed
      SharedPreferences.setMockInitialValues(<String, Object>{
        'vh_favorite_paths_v1': jsonEncode([
          {
            'path': '/tmp/legacy_doc.md',
            'label': 'legacy_doc.md',
            'base_dir': '',
            'added_at': 10,
          },
        ]),
      });
      setActiveChatFavoriteHost(hostHttpBase: hostBase, hostToken: 'tok');
      final syncedDev1 = await syncFavoritePathsFromHost(
        hostHttpBase: hostBase,
        hostToken: 'tok',
      );
      expect(syncedDev1.map((e) => e['path']), ['/tmp/legacy_doc.md']);
      expect(serverItems.map((e) => e['path']), ['/tmp/legacy_doc.md']);

      // Device 1 adds a new favorite -> pushed to Host
      expect(await addFavoritePath('/tmp/shared_dir'), isTrue);
      expect(
        serverItems.map((e) => e['path']),
        ['/tmp/shared_dir', '/tmp/legacy_doc.md'],
      );

      // Simulate Device 2 (fresh SharedPreferences) connecting to same Host
      SharedPreferences.setMockInitialValues(<String, Object>{});
      setActiveChatFavoriteHost(hostHttpBase: '', hostToken: '');
      setActiveChatFavoriteHost(hostHttpBase: hostBase, hostToken: 'tok');
      final syncedDev2 = await syncFavoritePathsFromHost(
        hostHttpBase: hostBase,
        hostToken: 'tok',
      );
      expect(
        syncedDev2.map((e) => e['path']),
        ['/tmp/shared_dir', '/tmp/legacy_doc.md'],
      );

      // Device 2 deletes `/tmp/shared_dir` -> propagated to Host
      await removeFavoritePath('/tmp/shared_dir');
      expect(serverItems.map((e) => e['path']), ['/tmp/legacy_doc.md']);

      // Device 1 syncs again -> sees deletion cleanly with no zombie resurrection
      final resyncedDev1 = await syncFavoritePathsFromHost(
        hostHttpBase: hostBase,
        hostToken: 'tok',
      );
      expect(resyncedDev1.map((e) => e['path']), ['/tmp/legacy_doc.md']);
    });

    testWidgets(
      'openCodeFilePreviewSheet defaults to rendered Markdown for .md and toggles to raw source',
      (tester) async {
        final prevHttpOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevHttpOverrides);

        HttpServer? server;
        final previewDone = Completer<void>();
        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          server!.listen((req) async {
            if (req.uri.path == '/api/files/preview') {
              req.response.statusCode = 200;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'ok': true,
                  'data': {
                    'path': '/tmp/notes.md',
                    'name': 'notes.md',
                    'text': '# 标题一\n\n这是 **加粗内容**',
                    'truncated': false,
                  },
                }),
              );
              await req.response.close();
              if (!previewDone.isCompleted) previewDone.complete();
              return;
            }
            req.response.statusCode = 404;
            await req.response.close();
          });
        });
        addTearDown(() async {
          await tester.runAsync(() async {
            await server?.close(force: true);
          });
        });

        final hostBase = 'http://127.0.0.1:${server!.port}';
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () {
                    unawaited(
                      openCodeFilePreviewSheet(
                        ctx,
                        hostHttpBase: hostBase,
                        hostToken: 'tok',
                        rawPath: '/tmp/notes.md',
                      ),
                    );
                  },
                  child: const Text('OpenMD'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('OpenMD'));
        await tester.pump();
        for (int i = 0; i < 60 && !previewDone.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        for (int i = 0;
            i < 30 && find.byType(VibeMarkdownView).evaluate().isEmpty;
            i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.pumpAndSettle();

        final toggleBtn = find.byKey(const ValueKey('vh_md_render_toggle'));
        expect(find.byType(VibeMarkdownView), findsOneWidget);
        expect(toggleBtn, findsOneWidget);
        expect(find.text('查看源码'), findsOneWidget);
        expect(find.text('标题一'), findsOneWidget);
        expect(find.text('# 标题一'), findsNothing);

        // Toggle to raw source view
        await tester.tap(toggleBtn);
        await tester.pumpAndSettle();

        expect(find.byType(VibeMarkdownView), findsNothing);
        expect(find.text('渲染预览'), findsOneWidget);
        expect(find.text('# 标题一'), findsOneWidget);

        // Toggle back to rendered Markdown view
        await tester.tap(toggleBtn);
        await tester.pumpAndSettle();

        expect(find.byType(VibeMarkdownView), findsOneWidget);
        expect(find.text('查看源码'), findsOneWidget);
      },
    );

    test('compareNaturalNames sorts numeric prefixes naturally', () {
      final items = ['107_a', '108_b', '10_c', '11_d', '131_e', '13_f', '2_z'];
      items.sort(compareNaturalNames);
      expect(items, [
        '2_z',
        '10_c',
        '11_d',
        '13_f',
        '107_a',
        '108_b',
        '131_e',
      ]);
    });

    testWidgets(
      'directory preview defaults to natural sort and switches sort modes via sort button',
      (tester) async {
        final prevHttpOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevHttpOverrides);

        SharedPreferences.setMockInitialValues(<String, Object>{});
        await setDirPreviewSortMode('name_asc');
        addTearDown(() async => setDirPreviewSortMode('name_asc'));

        HttpServer? server;
        final previewDone = Completer<void>();
        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          server!.listen((req) async {
            if (req.uri.path == '/api/files/preview') {
              req.response.statusCode = 200;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'ok': true,
                  'data': {
                    'is_dir': true,
                    'path': '/tmp/pack',
                    'name': 'pack',
                    'parent': '/tmp',
                    'truncated': false,
                    'entries': [
                      {
                        'name': '107_a',
                        'path': '/tmp/pack/107_a',
                        'is_dir': true,
                        'kind': 'dir',
                        'size_bytes': 0,
                        'mtime': 4000,
                      },
                      {
                        'name': '10_c',
                        'path': '/tmp/pack/10_c',
                        'is_dir': true,
                        'kind': 'dir',
                        'size_bytes': 0,
                        'mtime': 1000,
                      },
                      {
                        'name': '131_e',
                        'path': '/tmp/pack/131_e',
                        'is_dir': true,
                        'kind': 'dir',
                        'size_bytes': 0,
                        'mtime': 2000,
                      },
                      {
                        'name': '13_f',
                        'path': '/tmp/pack/13_f',
                        'is_dir': true,
                        'kind': 'dir',
                        'size_bytes': 0,
                        'mtime': 3000,
                      },
                      {
                        'name': 'small.txt',
                        'path': '/tmp/pack/small.txt',
                        'is_dir': false,
                        'kind': 'code',
                        'size_bytes': 100,
                        'mtime': 1500,
                      },
                      {
                        'name': 'big.txt',
                        'path': '/tmp/pack/big.txt',
                        'is_dir': false,
                        'kind': 'code',
                        'size_bytes': 5000,
                        'mtime': 1600,
                      },
                    ],
                  },
                }),
              );
              await req.response.close();
              if (!previewDone.isCompleted) previewDone.complete();
              return;
            }
            req.response.statusCode = 404;
            await req.response.close();
          });
        });
        addTearDown(() async {
          await tester.runAsync(() async {
            await server?.close(force: true);
          });
        });

        final hostBase = 'http://127.0.0.1:${server!.port}';
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () {
                    unawaited(
                      openCodeFilePreviewSheet(
                        ctx,
                        hostHttpBase: hostBase,
                        hostToken: 'tok',
                        rawPath: '/tmp/pack',
                      ),
                    );
                  },
                  child: const Text('OpenSortPack'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('OpenSortPack'));
        await tester.pump();
        for (int i = 0; i < 60 && !previewDone.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        for (int i = 0; i < 30 && find.text('10_c').evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        await tester.pumpAndSettle();

        double yOf(String label) => tester.getTopLeft(find.text(label)).dy;

        // Default: natural ascending 10_c < 13_f < 107_a < 131_e
        expect(yOf('10_c'), lessThan(yOf('13_f')));
        expect(yOf('13_f'), lessThan(yOf('107_a')));
        expect(yOf('107_a'), lessThan(yOf('131_e')));

        // Switch to natural descending
        final sortBtn = find.byKey(const ValueKey('vh_dir_sort_btn'));
        await tester.ensureVisible(sortBtn);
        await tester.tap(sortBtn);
        await tester.pumpAndSettle();
        await tester.tap(find.text('名称（自然降序 10→1）'));
        await tester.pumpAndSettle();

        expect(yOf('131_e'), lessThan(yOf('107_a')));
        expect(yOf('107_a'), lessThan(yOf('13_f')));
        expect(yOf('13_f'), lessThan(yOf('10_c')));

        // Switch to mtime descending -> 107_a (4000) is first among dirs
        await tester.tap(sortBtn);
        await tester.pumpAndSettle();
        await tester.tap(find.text('修改时间（最新优先）'));
        await tester.pumpAndSettle();

        expect(yOf('107_a'), lessThan(yOf('13_f')));
        expect(yOf('13_f'), lessThan(yOf('131_e')));
        expect(yOf('131_e'), lessThan(yOf('10_c')));

        // Switch to size descending -> dirs still stay above files, and big.txt > small.txt
        await tester.tap(sortBtn);
        await tester.pumpAndSettle();
        await tester.tap(find.text('文件大小（从大到小）'));
        await tester.pumpAndSettle();

        expect(yOf('10_c'), lessThan(yOf('big.txt')));
        expect(yOf('big.txt'), lessThan(yOf('small.txt')));
      },
    );
  });
}
