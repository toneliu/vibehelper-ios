import 'package:flutter/painting.dart';
import 'package:xterm/xterm.dart';

import '../../core/theme.dart';

/// Keys offered by the mobile quick-key row of the remote terminal.
enum TerminalQuickKey {
  esc('Esc'),
  tab('Tab'),
  ctrlC('^C'),
  ctrlD('^D'),
  ctrlL('^L'),
  ctrlZ('^Z'),
  up('↑'),
  down('↓'),
  left('←'),
  right('→'),
  home('Home'),
  end('End'),
  pageUp('PgUp'),
  pageDown('PgDn'),
  pipe('|'),
  tilde('~'),
  slash('/'),
  dash('-');

  const TerminalQuickKey(this.label);

  final String label;
}

/// Returns the byte sequence a VT/xterm terminal sends for [key].
///
/// [appCursorKeys] mirrors DECCKM (application cursor mode, enabled by vim/less/htop),
/// in which arrows and Home/End use the SS3 (`ESC O x`) form.
String quickKeySequence(TerminalQuickKey key, {bool appCursorKeys = false}) {
  final cursorPrefix = appCursorKeys ? '\x1bO' : '\x1b[';
  switch (key) {
    case TerminalQuickKey.esc:
      return '\x1b';
    case TerminalQuickKey.tab:
      return '\t';
    case TerminalQuickKey.ctrlC:
      return '\x03';
    case TerminalQuickKey.ctrlD:
      return '\x04';
    case TerminalQuickKey.ctrlL:
      return '\x0c';
    case TerminalQuickKey.ctrlZ:
      return '\x1a';
    case TerminalQuickKey.up:
      return '${cursorPrefix}A';
    case TerminalQuickKey.down:
      return '${cursorPrefix}B';
    case TerminalQuickKey.right:
      return '${cursorPrefix}C';
    case TerminalQuickKey.left:
      return '${cursorPrefix}D';
    case TerminalQuickKey.home:
      return '${cursorPrefix}H';
    case TerminalQuickKey.end:
      return '${cursorPrefix}F';
    case TerminalQuickKey.pageUp:
      return '\x1b[5~';
    case TerminalQuickKey.pageDown:
      return '\x1b[6~';
    case TerminalQuickKey.pipe:
      return '|';
    case TerminalQuickKey.tilde:
      return '~';
    case TerminalQuickKey.slash:
      return '/';
    case TerminalQuickKey.dash:
      return '-';
  }
}

/// Converts a single typed character into its control-character form (sticky Ctrl).
///
/// Returns `null` when [data] is not a single character with a control mapping.
String? applyStickyCtrl(String data) {
  if (data.length != 1) return null;
  final c = data.codeUnitAt(0);
  if (c >= 0x61 && c <= 0x7a) return String.fromCharCode(c - 0x60); // a-z
  if (c >= 0x40 && c <= 0x5f) return String.fromCharCode(c - 0x40); // @ A-Z [ \ ] ^ _
  if (c == 0x20) return '\x00'; // Ctrl+Space
  if (c == 0x3f) return '\x7f'; // Ctrl+?
  return null;
}

bool isWindowsOs(String os) => os.toLowerCase().startsWith('win');

/// Builds a shell command (without trailing newline) that changes directory to [dir].
///
/// POSIX shells get single-quoted paths (`'` -> `'\''`); Windows PowerShell gets
/// `Set-Location -LiteralPath '...'` (`'` -> `''`); cmd.exe gets `cd /d "..."`.
String buildCdCommand(String dir, {required String remoteOs, String shell = ''}) {
  if (isWindowsOs(remoteOs)) {
    final shellLower = shell.toLowerCase();
    if (shellLower.startsWith('cmd')) {
      return 'cd /d "${dir.replaceAll('"', '')}"';
    }
    return "Set-Location -LiteralPath '${dir.replaceAll("'", "''")}'";
  }
  return "cd '${dir.replaceAll("'", r"'\''")}'";
}

/// Line terminator to submit a command to the remote shell.
///
/// Linux/macOS run a real PTY (Enter = `\r`); Windows uses a piped shell that reads lines.
String submitTerminator(String remoteOs) => isWindowsOs(remoteOs) ? '\r\n' : '\r';

/// Piped Windows shells emit bare `\n`; convert to CRLF so xterm returns to column 0.
String normalizePipedNewlines(String data) {
  return data.replaceAll(RegExp(r'(?<!\r)\n'), '\r\n');
}

/// Normalizes a fenced code block payload before injecting it as a shell command:
/// - converts CRLF -> LF, drops leading blank lines and trailing whitespace/newlines;
/// - if every non-empty line starts with a copied shell prompt (`$ `), strips `$ `.
String normalizeTerminalInjectCommand(String rawCode) {
  final normalized = rawCode.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final rawLines = normalized.split('\n');
  var start = 0;
  while (start < rawLines.length && rawLines[start].trim().isEmpty) {
    start++;
  }
  var end = rawLines.length;
  while (end > start && rawLines[end - 1].trim().isEmpty) {
    end--;
  }
  if (start >= end) return '';
  var slice = rawLines.sublist(start, end);
  int? minIndent;
  for (final line in slice) {
    if (line.trim().isEmpty) continue;
    var count = 0;
    while (count < line.length && line.codeUnitAt(count) == 0x20) {
      count++;
    }
    if (minIndent == null || count < minIndent) {
      minIndent = count;
    }
  }
  if (minIndent != null && minIndent > 0) {
    slice = slice
        .map((line) => line.length >= minIndent! ? line.substring(minIndent) : '')
        .toList();
  }
  final promptRe = RegExp(r'^\$\s+');
  final nonEmpty = slice.where((l) => l.trim().isNotEmpty).toList();
  final stripDollarPrompt =
      nonEmpty.isNotEmpty && nonEmpty.every((l) => promptRe.hasMatch(l.trimLeft()));
  final cleaned = slice.map((line) {
    if (!stripDollarPrompt) return line;
    final trimmedLeft = line.trimLeft();
    return promptRe.hasMatch(trimmedLeft)
        ? trimmedLeft.replaceFirst(promptRe, '')
        : line;
  }).join('\n');
  return cleaned.trimRight();
}

/// Parses the payload of an OSC 7 sequence (`file://host/path`) into a local path.
///
/// [args] is the list of `;`-separated OSC arguments after the `7` code.
String? parseOsc7Cwd(List<String> args) {
  if (args.isEmpty) return null;
  final raw = args.join(';').trim();
  if (raw.isEmpty) return null;
  final uri = Uri.tryParse(raw);
  if (uri == null || uri.scheme != 'file') return null;
  var path = uri.path;
  try {
    path = Uri.decodeComponent(path);
  } catch (_) {}
  if (path.isEmpty) return null;
  // Windows drive paths arrive as `/C:/Users/...`.
  if (RegExp(r'^/[A-Za-z]:').hasMatch(path)) {
    path = path.substring(1);
  }
  return path;
}

/// Builds the `/ws/terminal` URI from the configured host WebSocket URL.
Uri? buildTerminalWsUri(
  String wsUrl, {
  required String token,
  String cwd = '',
  int? cols,
  int? rows,
}) {
  final base = Uri.tryParse(wsUrl.trim());
  if (base == null || base.host.isEmpty) return null;
  final query = <String, String>{};
  final tok = token.trim();
  if (tok.isNotEmpty) query['token'] = tok;
  if (cwd.trim().isNotEmpty) query['cwd'] = cwd.trim();
  if (cols != null && cols > 0) query['cols'] = '$cols';
  if (rows != null && rows > 0) query['rows'] = '$rows';
  final secure = base.scheme == 'wss' || base.scheme == 'https';
  return Uri(
    scheme: secure ? 'wss' : 'ws',
    host: base.host,
    port: base.hasPort ? base.port : (secure ? 443 : 8765),
    path: '/ws/terminal',
    queryParameters: query.isEmpty ? null : query,
  );
}

/// Extracts up to the last [maxLines] non-blank lines from [terminal.buffer]
/// wrapped in a fenced `text` markdown block for sending to AI.
///
/// Returns `''` when the terminal buffer contains no non-whitespace text.
String extractTerminalTailForAi(
  Terminal terminal, {
  int maxLines = 60,
  String cwd = '',
  String shell = '',
}) {
  if (maxLines <= 0) return '';
  final lines = terminal.buffer.lines;
  if (lines.length == 0) return '';

  var lastNonEmpty = -1;
  for (var i = lines.length - 1; i >= 0; i--) {
    if (lines[i].getText().trim().isNotEmpty) {
      lastNonEmpty = i;
      break;
    }
  }
  if (lastNonEmpty < 0) return '';

  final start = (lastNonEmpty - maxLines + 1).clamp(0, lastNonEmpty);
  final selected = <String>[
    for (var i = start; i <= lastNonEmpty; i++) lines[i].getText().trimRight(),
  ];

  while (selected.isNotEmpty && selected.first.trim().isEmpty) {
    selected.removeAt(0);
  }
  while (selected.isNotEmpty && selected.last.trim().isEmpty) {
    selected.removeLast();
  }
  if (selected.isEmpty) return '';

  final cleanShell = shell.trim();
  final cleanCwd = cwd.trim();
  final meta = <String>[
    if (cleanShell.isNotEmpty) 'terminal ($cleanShell)',
    if (cleanCwd.isNotEmpty) 'cwd: $cleanCwd',
  ];

  final body = selected.join('\n');
  final fence = body.contains('```') ? '````' : '```';
  final buf = StringBuffer()..writeln('${fence}text');
  if (meta.isNotEmpty) {
    buf.writeln('# ${meta.join(' ')}');
  }
  buf.writeln(body);
  buf.write(fence);
  return buf.toString();
}

/// Maps the app palette to an xterm theme with legible ANSI-16 colors.
TerminalTheme terminalThemeFor(VibePalette p) {
  if (p.isDark) {
    return TerminalTheme(
      cursor: p.accent,
      selection: p.accent.withValues(alpha: 0.35),
      foreground: const Color(0xFFE6EDF3),
      background: const Color(0xFF0D1117),
      black: const Color(0xFF484F58),
      red: const Color(0xFFFF7B72),
      green: const Color(0xFF3FB950),
      yellow: const Color(0xFFD29922),
      blue: const Color(0xFF58A6FF),
      magenta: const Color(0xFFBC8CFF),
      cyan: const Color(0xFF39C5CF),
      white: const Color(0xFFB1BAC4),
      brightBlack: const Color(0xFF6E7681),
      brightRed: const Color(0xFFFFA198),
      brightGreen: const Color(0xFF56D364),
      brightYellow: const Color(0xFFE3B341),
      brightBlue: const Color(0xFF79C0FF),
      brightMagenta: const Color(0xFFD2A8FF),
      brightCyan: const Color(0xFF56D4DD),
      brightWhite: const Color(0xFFFFFFFF),
      searchHitBackground: const Color(0xFFFFDF5D),
      searchHitBackgroundCurrent: const Color(0xFF3FB950),
      searchHitForeground: const Color(0xFF000000),
    );
  }
  return TerminalTheme(
    cursor: p.accent,
    selection: p.accent.withValues(alpha: 0.25),
    foreground: const Color(0xFF1F2328),
    background: const Color(0xFFFFFFFF),
    black: const Color(0xFF24292F),
    red: const Color(0xFFCF222E),
    green: const Color(0xFF116329),
    yellow: const Color(0xFF8A6100),
    blue: const Color(0xFF0969DA),
    magenta: const Color(0xFF8250DF),
    cyan: const Color(0xFF1B7C83),
    white: const Color(0xFF6E7781),
    brightBlack: const Color(0xFF57606A),
    brightRed: const Color(0xFFA40E26),
    brightGreen: const Color(0xFF1A7F37),
    brightYellow: const Color(0xFF633C01),
    brightBlue: const Color(0xFF218BFF),
    brightMagenta: const Color(0xFFA475F9),
    brightCyan: const Color(0xFF3192AA),
    brightWhite: const Color(0xFF8C959F),
    searchHitBackground: const Color(0xFFFFDF5D),
    searchHitBackgroundCurrent: const Color(0xFF2DA44E),
    searchHitForeground: const Color(0xFF000000),
  );
}
