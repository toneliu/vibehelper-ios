import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vibehelper_client/core/theme.dart';
import 'package:vibehelper_client/features/terminal/remote_terminal_view.dart';
import 'package:vibehelper_client/features/terminal/terminal_helpers.dart';

void main() {
  group('quickKeySequence', () {
    test('control keys', () {
      expect(quickKeySequence(TerminalQuickKey.esc), '\x1b');
      expect(quickKeySequence(TerminalQuickKey.tab), '\t');
      expect(quickKeySequence(TerminalQuickKey.ctrlC), '\x03');
      expect(quickKeySequence(TerminalQuickKey.ctrlD), '\x04');
      expect(quickKeySequence(TerminalQuickKey.ctrlL), '\x0c');
      expect(quickKeySequence(TerminalQuickKey.ctrlZ), '\x1a');
      expect(quickKeySequence(TerminalQuickKey.pageUp), '\x1b[5~');
      expect(quickKeySequence(TerminalQuickKey.pageDown), '\x1b[6~');
      expect(quickKeySequence(TerminalQuickKey.pipe), '|');
      expect(quickKeySequence(TerminalQuickKey.tilde), '~');
      expect(quickKeySequence(TerminalQuickKey.slash), '/');
      expect(quickKeySequence(TerminalQuickKey.dash), '-');
    });

    test('cursor keys honor application cursor mode', () {
      expect(quickKeySequence(TerminalQuickKey.up), '\x1b[A');
      expect(quickKeySequence(TerminalQuickKey.down), '\x1b[B');
      expect(quickKeySequence(TerminalQuickKey.right), '\x1b[C');
      expect(quickKeySequence(TerminalQuickKey.left), '\x1b[D');
      expect(quickKeySequence(TerminalQuickKey.home), '\x1b[H');
      expect(quickKeySequence(TerminalQuickKey.end), '\x1b[F');
      expect(quickKeySequence(TerminalQuickKey.up, appCursorKeys: true), '\x1bOA');
      expect(quickKeySequence(TerminalQuickKey.left, appCursorKeys: true), '\x1bOD');
      expect(quickKeySequence(TerminalQuickKey.home, appCursorKeys: true), '\x1bOH');
      expect(quickKeySequence(TerminalQuickKey.end, appCursorKeys: true), '\x1bOF');
    });
  });

  test('applyStickyCtrl', () {
    expect(applyStickyCtrl('c'), '\x03');
    expect(applyStickyCtrl('C'), '\x03');
    expect(applyStickyCtrl('a'), '\x01');
    expect(applyStickyCtrl('z'), '\x1a');
    expect(applyStickyCtrl('['), '\x1b');
    expect(applyStickyCtrl(' '), '\x00');
    expect(applyStickyCtrl('1'), isNull);
    expect(applyStickyCtrl('ab'), isNull);
    expect(applyStickyCtrl(''), isNull);
  });

  group('buildCdCommand', () {
    test('posix single-quotes and escapes embedded quotes', () {
      expect(buildCdCommand('/tmp/a b', remoteOs: 'linux'), "cd '/tmp/a b'");
      expect(
        buildCdCommand("/home/u/it's", remoteOs: 'darwin'),
        r"cd '/home/u/it'\''s'",
      );
      expect(buildCdCommand(r'/x/$HOME;rm', remoteOs: 'linux'), r"cd '/x/$HOME;rm'");
    });

    test('windows powershell and cmd', () {
      expect(
        buildCdCommand(r"C:\Users\o'neil", remoteOs: 'windows', shell: 'powershell.exe'),
        r"Set-Location -LiteralPath 'C:\Users\o''neil'",
      );
      expect(
        buildCdCommand(r'C:\Program Files', remoteOs: 'windows', shell: 'cmd.exe'),
        r'cd /d "C:\Program Files"',
      );
    });

    test('submit terminator', () {
      expect(submitTerminator('linux'), '\r');
      expect(submitTerminator('windows'), '\r\n');
    });
  });

  test('normalizePipedNewlines', () {
    expect(normalizePipedNewlines('a\nb\r\nc'), 'a\r\nb\r\nc');
  });

  test('parseOsc7Cwd', () {
    expect(parseOsc7Cwd(['file://host/home/u/my%20dir']), '/home/u/my dir');
    expect(parseOsc7Cwd(['file:///C:/Users/x']), 'C:/Users/x');
    expect(parseOsc7Cwd(['file://h/a', 'b']), '/a;b');
    expect(parseOsc7Cwd(['http://x/y']), isNull);
    expect(parseOsc7Cwd(const []), isNull);
  });

  test('buildTerminalWsUri', () {
    final uri = buildTerminalWsUri(
      'ws://10.0.0.2:8765/ws',
      token: 'tok',
      cwd: '/tmp/a b',
      cols: 100,
      rows: 30,
    )!;
    expect(uri.scheme, 'ws');
    expect(uri.port, 8765);
    expect(uri.path, '/ws/terminal');
    expect(uri.queryParameters['token'], 'tok');
    expect(uri.queryParameters['cwd'], '/tmp/a b');
    expect(uri.queryParameters['cols'], '100');
    final secure = buildTerminalWsUri('wss://example.com', token: '')!;
    expect(secure.port, 443);
    expect(secure.queryParameters.containsKey('token'), isFalse);
    expect(buildTerminalWsUri('not a url', token: ''), isNull);
  });

  group('RemoteTerminalView widget', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    Widget wrap(Widget child) => MaterialApp(
          home: Scaffold(body: SizedBox(width: 420, height: 800, child: child)),
        );

    RemoteTerminalView view({ValueListenable<TerminalOpenRequest?>? req}) =>
        RemoteTerminalView(
          wsUrl: 'ws://127.0.0.1:1',
          token: 't',
          hostConnected: false,
          isActiveTab: true,
          hostOs: 'linux',
          palette: VibePalette.dark,
          openDirRequest: req,
        );

    testWidgets('tab labels are sequential and closing a left tab keeps active',
        (tester) async {
      await tester.pumpWidget(wrap(view()));
      expect(find.text('终端 1'), findsOneWidget);
      await tester.tap(find.text('新终端'));
      await tester.pump();
      await tester.tap(find.text('新终端'));
      await tester.pump();
      expect(find.text('终端 2'), findsOneWidget);
      expect(find.text('终端 3'), findsOneWidget);

      // Active tab is "终端 3" (rendered with white text). Close tab 1.
      Text label(String s) => tester.widget<Text>(find.text(s));
      expect(label('终端 3').style?.color, Colors.white);
      await tester.tap(find.byIcon(Icons.close_rounded).first);
      await tester.pump();
      expect(find.text('终端 1'), findsNothing);
      expect(label('终端 3').style?.color, Colors.white);
      expect(label('终端 2').style?.color, isNot(Colors.white));
    });

    testWidgets('open-dir requests open a new active tab with cwd', (tester) async {
      final req = ValueNotifier<TerminalOpenRequest?>(
        const TerminalOpenRequest(dir: '/srv/pending', seq: 1),
      );
      await tester.pumpWidget(wrap(view(req: req)));
      // A request pending at first build seeds the first tab.
      expect(find.text('/srv/pending'), findsOneWidget);
      expect(find.text('终端 2'), findsNothing);

      req.value = const TerminalOpenRequest(dir: '/srv/project', seq: 2);
      await tester.pump();
      expect(find.text('终端 2'), findsOneWidget);
      expect(find.text('/srv/project'), findsOneWidget);
      expect(tester.widget<Text>(find.text('终端 2')).style?.color, Colors.white);

      // Same seq is ignored.
      req.value = const TerminalOpenRequest(dir: '/srv/project', seq: 2);
      await tester.pump();
      expect(find.text('终端 3'), findsNothing);
      req.dispose();
    });
  });
}
