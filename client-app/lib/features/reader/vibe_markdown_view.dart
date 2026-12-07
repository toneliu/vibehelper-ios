import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/theme.dart';
import 'code_file_preview_sheet.dart';

final Expando<Map<String, dynamic>> _mdPathLongPressExpando =
    Expando<Map<String, dynamic>>('md_path_long_press');

void _cancelMdPathLongPress(_VibeMarkdownViewState state) {
  final st = _mdPathLongPressExpando[state];
  if (st == null) return;
  final timer = st['timer'];
  if (timer is Timer) {
    timer.cancel();
  }
  st['timer'] = null;
  st['downPos'] = null;
}

TapGestureRecognizer _newFileLinkRecognizer(
  _VibeMarkdownViewState state,
  String rawTarget,
  VoidCallback onTap,
) {
  var st = _mdPathLongPressExpando[state];
  if (st == null) {
    st = <String, dynamic>{};
    _mdPathLongPressExpando[state] = st;
  }
  final rec = state._newTapRecognizer(() {});
  rec.onTap = () {
    final cur = _mdPathLongPressExpando[state];
    if (cur?['handled'] == true) {
      cur!['handled'] = false;
      return;
    }
    _cancelMdPathLongPress(state);
    onTap();
  };
  rec.onTapDown = (TapDownDetails d) {
    _cancelMdPathLongPress(state);
    final cur = _mdPathLongPressExpando[state]!;
    cur['handled'] = false;
    cur['downPos'] = d.globalPosition;
    // TapGestureRecognizer triggers onTapDown after kPressTimeout (~100ms),
    // so a 320ms timer completes at ~420ms (before SelectionArea's 500ms).
    cur['timer'] = Timer(const Duration(milliseconds: 320), () {
      if (!state.mounted) return;
      cur['handled'] = true;
      cur['timer'] = null;
      HapticFeedback.mediumImpact();
      FocusManager.instance.primaryFocus?.unfocus();
      unawaited(
        showChatPathLongPressSheet(
          state.context,
          rawTarget: rawTarget,
          onOpen: onTap,
        ),
      );
    });
  };
  rec.onTapUp = (_) => _cancelMdPathLongPress(state);
  rec.onTapCancel = () => _cancelMdPathLongPress(state);
  rec.onSecondaryTap = () {
    if (!state.mounted) return;
    unawaited(
      showChatPathLongPressSheet(
        state.context,
        rawTarget: rawTarget,
        onOpen: onTap,
      ),
    );
  };
  return rec;
}

/// Zero-dependency rich Markdown renderer supporting Light & Dark themes:
/// - Headings (`#`..`######`)
/// - Fenced code blocks (` ```lang `) with copy button and run-in-remote button
/// - Tables (`| a | b |`)
/// - Blockquotes & GitHub alerts (`> [!NOTE]`, `> [!TIP]`, `> [!WARNING]`, etc.)
/// - Task checkboxes (`- [x]`, `- [ ]`), bullet lists, numbered lists
/// - Inline code (`` `code` ``), bold (`**...**`), italic (`*...*`), strikethrough (`~~...~~`), links (`[label](url)`)
/// - Optional in-chat search highlighting (`highlightQuery`) & tappable file links (`onTapFileLink`)
class VibeMarkdownView extends StatefulWidget {
  const VibeMarkdownView({
    super.key,
    required this.data,
    this.baseFontSize = 14.0,
    this.baseColor,
    this.onRunCode,
    this.highlightQuery = '',
    this.onTapFileLink,
  });

  final String data;
  final double baseFontSize;
  final Color? baseColor;
  final ValueChanged<String>? onRunCode;
  final String highlightQuery;
  final void Function(String rawTarget)? onTapFileLink;

  @override
  State<VibeMarkdownView> createState() => _VibeMarkdownViewState();
}

class _VibeMarkdownViewState extends State<VibeMarkdownView> {
  static final RegExp _headerRe = RegExp(r'^(#{1,6})\s+(.*)$');
  static final RegExp _hrRe = RegExp(r'^(?:-{3,}|\*{3,}|_{3,})\s*$');
  static final RegExp _taskRe = RegExp(r'^(\s*)[-*+]\s+\[([ xX])\]\s+(.*)$');
  static final RegExp _ulRe = RegExp(r'^(\s*)(?:[-*+•])\s+(.*)$');
  static final RegExp _olRe = RegExp(r'^(\s*)(\d+)[.)、]\s+(.*)$');
  static final RegExp _alertTagRe = RegExp(
      r'^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*(.*)$',
      caseSensitive: false);
  static final RegExp _inlineRe = RegExp(
    r'(`[^`\n]+`)|(\*\*[^*\n]+\*\*|__[^_\n]+__)|(~~[^~\n]+~~)|(!?\[[^\]\n]*\]\([^)\n]+\))|(\*[^*\n]+\*)',
  );
  static final RegExp _lineSuffixRe =
      RegExp(r'(?:#[Ll]\d+(?:-[Ll]?\d+)?|:\d+(?:-\d+|:\d+)?)$');
  static const List<String> _codeFileExts = [
    '.dart',
    '.py',
    '.ts',
    '.tsx',
    '.js',
    '.jsx',
    '.json',
    '.yaml',
    '.yml',
    '.md',
    '.sh',
    '.html',
    '.css',
    '.kt',
    '.swift',
    '.rs',
    '.go',
    '.sql',
    '.toml',
    '.png',
    '.jpg',
    '.jpeg',
    '.webp',
    '.gif',
    '.bmp',
    '.heic',
    '.svg',
    '.pdf',
    '.mp4',
    '.mov',
    '.mp3',
    '.wav',
    '.m4a',
    '.zip',
    '.txt',
    '.log',
    '.csv',
    '.xml',
  ];

  final List<TapGestureRecognizer> _recognizers = [];

  void _disposeRecognizers() {
    _cancelMdPathLongPress(this);
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  TapGestureRecognizer _newTapRecognizer(VoidCallback onTap) {
    final rec = TapGestureRecognizer()..onTap = onTap;
    _recognizers.add(rec);
    return rec;
  }

  @override
  void dispose() {
    _disposeRecognizers();
    super.dispose();
  }

  static bool _isExternalUrl(String url) {
    final lower = url.toLowerCase();
    return lower.startsWith('http://') ||
        lower.startsWith('https://') ||
        lower.startsWith('mailto:') ||
        lower.startsWith('tel:');
  }

  static bool _hasKnownFileExtension(String path) {
    final lower = path.toLowerCase();
    for (final ext in _codeFileExts) {
      if (lower.endsWith(ext) && lower.length > ext.length) {
        return true;
      }
    }
    return false;
  }

  static bool _isTappableFileToken(String raw) {
    final s = raw.trim();
    if (s.isEmpty || RegExp(r'\s').hasMatch(s)) return false;
    if (_isExternalUrl(s)) return false;
    if (s.startsWith('#') || s.startsWith('-')) return false;
    if (s.toLowerCase().startsWith('file://')) return true;

    final body = s.replaceFirst(_lineSuffixRe, '');
    if (body.isEmpty) return false;
    if (body.startsWith('//') ||
        body.contains('(') ||
        body.contains(')') ||
        body.contains('=') ||
        body.contains(';')) {
      return false;
    }
    if (body.contains('/') && body.length >= 3) return true;
    if (body.contains('\\') && body.length >= 3) return true;
    return _hasKnownFileExtension(body);
  }

  static bool _isFileLinkUrl(String url) {
    final s = url.trim();
    if (s.isEmpty) return false;
    if (s.toLowerCase().startsWith('file://')) return true;
    if (_isExternalUrl(s) || s.startsWith('#')) return false;
    return s.contains('/') || s.contains('\\') || _hasKnownFileExtension(s);
  }

  @override
  Widget build(BuildContext context) {
    _disposeRecognizers();
    final p = VibeTheme.paletteOf(context);
    final resolvedBase = widget.baseColor ?? p.text;
    final text = widget.data.replaceAll('\r\n', '\n').trim();
    if (text.isEmpty) {
      return const SizedBox.shrink();
    }

    final lines = text.split('\n');
    final widgets = <Widget>[];
    int i = 0;

    while (i < lines.length) {
      final line = lines[i];
      final trimmed = line.trim();

      if (trimmed.isEmpty) {
        i++;
        continue;
      }

      // 1. Fenced Code Block (``` or ````)
      if (trimmed.startsWith('```')) {
        final fence = trimmed.startsWith('````') ? '````' : '```';
        final lang = trimmed.substring(fence.length).trim();
        final codeLines = <String>[];
        i++;
        while (i < lines.length && !lines[i].trim().startsWith(fence)) {
          codeLines.add(lines[i]);
          i++;
        }
        if (i < lines.length) i++;
        widgets.add(_buildCodeBlock(context, p, lang, codeLines.join('\n')));
        continue;
      }

      // 2. Horizontal Rule
      if (_hrRe.hasMatch(trimmed)) {
        widgets.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Divider(color: p.border, height: 1),
          ),
        );
        i++;
        continue;
      }

      // 3. Heading (# .. ######)
      final hMatch = _headerRe.firstMatch(trimmed);
      if (hMatch != null) {
        final level = hMatch.group(1)!.length;
        final hText = hMatch.group(2)!.trim();
        widgets.add(_buildHeading(p, level, hText, resolvedBase));
        i++;
        continue;
      }

      // 4. Blockquote / GitHub Alert (> ...)
      if (trimmed.startsWith('>')) {
        final quoteLines = <String>[];
        while (i < lines.length && lines[i].trim().startsWith('>')) {
          final q = lines[i].trim().substring(1).trimLeft();
          quoteLines.add(q);
          i++;
        }
        widgets.add(_buildBlockquote(p, quoteLines, resolvedBase));
        continue;
      }

      // 5. Markdown Table (| col1 | col2 |)
      if (trimmed.startsWith('|') &&
          trimmed.endsWith('|') &&
          i + 1 < lines.length &&
          lines[i + 1].trim().startsWith('|') &&
          lines[i + 1].contains('---')) {
        final tableLines = <String>[];
        while (i < lines.length && lines[i].trim().startsWith('|')) {
          tableLines.add(lines[i].trim());
          i++;
        }
        widgets.add(_buildTable(p, tableLines, resolvedBase));
        continue;
      }

      // 6. Task list / Bullet list / Ordered list
      final taskMatch = _taskRe.firstMatch(line);
      if (taskMatch != null) {
        final indent = (taskMatch.group(1)!.length ~/ 2).clamp(0, 4);
        final checked = taskMatch.group(2)!.toLowerCase() == 'x';
        final itemText = taskMatch.group(3)!;
        widgets.add(_buildTaskItem(p, indent, checked, itemText, resolvedBase));
        i++;
        continue;
      }

      final ulMatch = _ulRe.firstMatch(line);
      if (ulMatch != null) {
        final indent = (ulMatch.group(1)!.length ~/ 2).clamp(0, 4);
        final itemText = ulMatch.group(2)!;
        widgets.add(_buildListItem(p, indent, '•', itemText, resolvedBase));
        i++;
        continue;
      }

      final olMatch = _olRe.firstMatch(line);
      if (olMatch != null) {
        final indent = (olMatch.group(1)!.length ~/ 2).clamp(0, 4);
        final numLabel = '${olMatch.group(2)}.';
        final itemText = olMatch.group(3)!;
        widgets
            .add(_buildListItem(p, indent, numLabel, itemText, resolvedBase));
        i++;
        continue;
      }

      // 7. Normal paragraph (merge consecutive plain lines)
      final paraLines = <String>[line];
      i++;
      while (i < lines.length) {
        final next = lines[i];
        final nextTrim = next.trim();
        if (nextTrim.isEmpty ||
            nextTrim.startsWith('```') ||
            nextTrim.startsWith('>') ||
            (nextTrim.startsWith('|') && nextTrim.endsWith('|')) ||
            _hrRe.hasMatch(nextTrim) ||
            _headerRe.hasMatch(nextTrim) ||
            _taskRe.hasMatch(next) ||
            _ulRe.hasMatch(next) ||
            _olRe.hasMatch(next)) {
          break;
        }
        paraLines.add(next);
        i++;
      }
      widgets.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: _buildRichParagraph(p, paraLines.join('\n'),
              color: resolvedBase),
        ),
      );
    }

    return DefaultSelectionStyle.merge(
      selectionColor:
          p.isDark ? const Color(0x7538BDF8) : const Color(0x612563EB),
      cursorColor: p.accent,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerMove: (e) {
          final pos = _mdPathLongPressExpando[this]?['downPos'] as Offset?;
          if (pos != null && (e.position - pos).distance > 14.0) {
            _cancelMdPathLongPress(this);
          }
        },
        onPointerUp: (_) => _cancelMdPathLongPress(this),
        onPointerCancel: (_) => _cancelMdPathLongPress(this),
        child: SelectionArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: widgets,
          ),
        ),
      ),
    );
  }

  Widget _buildHeading(
      VibePalette p, int level, String text, Color resolvedBase) {
    final size = switch (level) {
      1 => widget.baseFontSize + 4.5,
      2 => widget.baseFontSize + 3.0,
      3 => widget.baseFontSize + 1.6,
      4 => widget.baseFontSize + 0.8,
      _ => widget.baseFontSize,
    };
    final style = TextStyle(
      fontSize: size,
      fontWeight: FontWeight.w700,
      height: 1.4,
      color: p.text,
    );

    return Padding(
      padding: EdgeInsets.only(top: level <= 2 ? 8 : 5, bottom: 5),
      child: Container(
        padding: level <= 2
            ? const EdgeInsets.only(left: 8, bottom: 2)
            : EdgeInsets.zero,
        decoration: level <= 2
            ? BoxDecoration(
                border: Border(
                  left: BorderSide(color: p.accent, width: 3),
                ),
              )
            : null,
        child: Text.rich(
          TextSpan(children: _parseInlineSpans(p, text, style)),
        ),
      ),
    );
  }

  Widget _buildCodeBlock(
      BuildContext context, VibePalette p, String lang, String code) {
    final label = lang.isEmpty ? 'code' : lang;
    final codeStyle = TextStyle(
      fontSize: widget.baseFontSize - 1.2,
      height: 1.48,
      color: p.codeText,
      fontFamily: 'monospace',
    );
    return RepaintBoundary(
      child: Container(
        width: double.infinity,
        margin: const EdgeInsets.symmetric(vertical: 6),
        decoration: BoxDecoration(
          color: p.codeBg,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: p.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: p.codeHeaderBg,
                borderRadius:
                    const BorderRadius.vertical(top: Radius.circular(9)),
                border: Border(bottom: BorderSide(color: p.border)),
              ),
              child: Row(
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: p.isDark ? p.accent : const Color(0xFF93C5FD),
                      fontFamily: 'monospace',
                    ),
                  ),
                  const Spacer(),
                  if (widget.onRunCode != null) ...[
                    InkWell(
                      borderRadius: BorderRadius.circular(5),
                      onTap: () => widget.onRunCode!(code),
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.terminal_rounded,
                                size: 12, color: Color(0xFF4ADE80)),
                            SizedBox(width: 3),
                            Text(
                              '注入远端',
                              style: TextStyle(
                                fontSize: 10.5,
                                color: Color(0xFF4ADE80),
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  InkWell(
                    borderRadius: BorderRadius.circular(5),
                    onTap: () {
                      Clipboard.setData(ClipboardData(text: code));
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text('已复制 $label 代码块'),
                          duration: const Duration(milliseconds: 900),
                        ),
                      );
                    },
                    child: const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.copy_rounded,
                              size: 12, color: Color(0xFF94A3B8)),
                          SizedBox(width: 3),
                          Text(
                            '复制代码',
                            style: TextStyle(
                                fontSize: 10.5, color: Color(0xFF94A3B8)),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.all(10),
              child: DefaultSelectionStyle.merge(
                selectionColor: const Color(0x7538BDF8),
                cursorColor: const Color(0xFF38BDF8),
                child: widget.highlightQuery.trim().isEmpty
                    ? Text(code, style: codeStyle)
                    : Text.rich(
                        TextSpan(
                          style: codeStyle,
                          children: _highlightText(code, codeStyle, p),
                        ),
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBlockquote(
      VibePalette p, List<String> quoteLines, Color resolvedBase) {
    Color borderColor = p.accent;
    String? badge;
    final bodyLines = List<String>.from(quoteLines);

    if (bodyLines.isNotEmpty) {
      final m = _alertTagRe.firstMatch(bodyLines.first);
      if (m != null) {
        final kind = m.group(1)!.toUpperCase();
        final rest = (m.group(2) ?? '').trim();
        badge = kind;
        borderColor = switch (kind) {
          'TIP' => p.success,
          'WARNING' => p.warning,
          'CAUTION' => p.danger,
          'IMPORTANT' => const Color(0xFFA855F7),
          _ => p.accent,
        };
        if (rest.isNotEmpty) {
          bodyLines[0] = rest;
        } else {
          bodyLines.removeAt(0);
        }
      }
    }

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.symmetric(vertical: 5),
      padding: const EdgeInsets.fromLTRB(10, 7, 10, 8),
      decoration: BoxDecoration(
        color: borderColor.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border(
          left: BorderSide(color: borderColor, width: 3),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (badge != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 3),
              child: Text(
                badge,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  color: borderColor,
                ),
              ),
            ),
          if (bodyLines.isNotEmpty)
            _buildRichParagraph(
              p,
              bodyLines.join('\n'),
              color: resolvedBase.withValues(alpha: 0.92),
            ),
        ],
      ),
    );
  }

  Widget _buildTaskItem(
    VibePalette p,
    int indent,
    bool checked,
    String text,
    Color resolvedBase,
  ) {
    return Padding(
      padding: EdgeInsets.only(left: indent * 14.0, bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 3, right: 6),
            child: Icon(
              checked
                  ? Icons.check_box_rounded
                  : Icons.check_box_outline_blank_rounded,
              size: 15,
              color: checked ? p.success : p.muted,
            ),
          ),
          Expanded(child: _buildRichParagraph(p, text, color: resolvedBase)),
        ],
      ),
    );
  }

  Widget _buildListItem(
    VibePalette p,
    int indent,
    String marker,
    String text,
    Color resolvedBase,
  ) {
    return Padding(
      padding: EdgeInsets.only(left: indent * 14.0, bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: marker.length > 1 ? 22 : 14,
            child: Text(
              marker,
              style: TextStyle(
                fontSize: widget.baseFontSize,
                height: 1.55,
                fontWeight: FontWeight.w700,
                color: p.accent,
              ),
            ),
          ),
          Expanded(child: _buildRichParagraph(p, text, color: resolvedBase)),
        ],
      ),
    );
  }

  Widget _buildTable(
      VibePalette p, List<String> tableLines, Color resolvedBase) {
    List<String> parseRow(String row) {
      var s = row.trim();
      if (s.startsWith('|')) s = s.substring(1);
      if (s.endsWith('|')) s = s.substring(0, s.length - 1);
      return s.split('|').map((c) => c.trim()).toList();
    }

    final rows = <List<String>>[];
    for (int idx = 0; idx < tableLines.length; idx++) {
      if (idx == 1 && tableLines[idx].contains('---')) continue;
      rows.add(parseRow(tableLines[idx]));
    }
    if (rows.isEmpty) return const SizedBox.shrink();

    final colCount =
        rows.fold<int>(1, (maxC, r) => r.length > maxC ? r.length : maxC);

    return RepaintBoundary(
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 6),
        decoration: BoxDecoration(
          color: p.panel,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: p.border),
        ),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Table(
            defaultColumnWidth: const IntrinsicColumnWidth(),
            border: TableBorder(
              horizontalInside: BorderSide(color: p.border, width: 0.8),
              verticalInside: BorderSide(color: p.border, width: 0.8),
            ),
            children: List.generate(rows.length, (rIdx) {
              final row = rows[rIdx];
              final isHeader = rIdx == 0;
              return TableRow(
                decoration: isHeader ? BoxDecoration(color: p.panelAlt) : null,
                children: List.generate(colCount, (cIdx) {
                  final cell = cIdx < row.length ? row[cIdx] : '';
                  return Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    child: _buildRichParagraph(
                      p,
                      cell,
                      fontSize: widget.baseFontSize - 1.2,
                      color: resolvedBase,
                      fontWeight: isHeader ? FontWeight.w700 : FontWeight.w400,
                    ),
                  );
                }),
              );
            }),
          ),
        ),
      ),
    );
  }

  Widget _buildRichParagraph(
    VibePalette p,
    String text, {
    double? fontSize,
    Color? color,
    FontWeight? fontWeight,
  }) {
    final baseStyle = TextStyle(
      fontSize: fontSize ?? widget.baseFontSize,
      height: 1.56,
      color: color ?? widget.baseColor ?? p.text,
      fontWeight: fontWeight ?? FontWeight.w400,
    );
    return Text.rich(
      TextSpan(
        style: baseStyle,
        children: _parseInlineSpans(p, text, baseStyle),
      ),
    );
  }

  List<InlineSpan> _highlightText(
    String text,
    TextStyle? style,
    VibePalette p, {
    GestureRecognizer? recognizer,
  }) {
    final q = widget.highlightQuery.trim();
    if (q.isEmpty || text.isEmpty) {
      return [TextSpan(text: text, style: style, recognizer: recognizer)];
    }

    final qLower = q.toLowerCase();
    final lower = text.toLowerCase();
    final spans = <InlineSpan>[];
    final highlightBg =
        p.isDark ? const Color(0x61EAB308) : const Color(0x52FACC15);
    final highlightFg = p.isDark ? Colors.white : const Color(0xFF18181B);
    final matchStyle = (style ?? const TextStyle()).copyWith(
      backgroundColor: highlightBg,
      color: highlightFg,
      fontWeight: FontWeight.w700,
    );

    int pos = 0;
    while (pos < text.length) {
      final hit = lower.indexOf(qLower, pos);
      if (hit < 0) {
        spans.add(
          TextSpan(
            text: text.substring(pos),
            style: style,
            recognizer: recognizer,
          ),
        );
        break;
      }
      if (hit > pos) {
        spans.add(
          TextSpan(
            text: text.substring(pos, hit),
            style: style,
            recognizer: recognizer,
          ),
        );
      }
      spans.add(
        TextSpan(
          text: text.substring(hit, hit + q.length),
          style: matchStyle,
          recognizer: recognizer,
        ),
      );
      pos = hit + q.length;
    }
    return spans;
  }

  List<InlineSpan> _parseInlineSpans(
      VibePalette p, String input, TextStyle baseStyle) {
    final spans = <InlineSpan>[];
    int lastEnd = 0;

    for (final match in _inlineRe.allMatches(input)) {
      if (match.start > lastEnd) {
        spans.addAll(
          _highlightText(input.substring(lastEnd, match.start), baseStyle, p),
        );
      }
      final token = match.group(0)!;

      if (token.startsWith('`') && token.endsWith('`') && token.length >= 2) {
        final code = token.substring(1, token.length - 1);
        final isFile = widget.onTapFileLink != null && _isTappableFileToken(code);
        final inlineBg = p.inlineCodeBg.a >= 0.99
            ? (p.isDark ? const Color(0x2938BDF8) : const Color(0x1F4338CA))
            : p.inlineCodeBg;
        final codeStyle = baseStyle.copyWith(
          fontFamily: 'monospace',
          fontSize: (baseStyle.fontSize ?? 14) - 1.0,
          color: isFile ? p.accent : p.inlineCodeText,
          backgroundColor: inlineBg,
          decoration: isFile ? TextDecoration.underline : null,
          decorationColor: isFile ? p.accent.withValues(alpha: 0.7) : null,
        );
        final rec = isFile
            ? _newFileLinkRecognizer(this, code, () => widget.onTapFileLink!(code))
            : null;
        spans.addAll(_highlightText(' $code ', codeStyle, p, recognizer: rec));
      } else if ((token.startsWith('**') && token.endsWith('**')) ||
          (token.startsWith('__') && token.endsWith('__'))) {
        final inner = token.substring(2, token.length - 2);
        final boldStyle = baseStyle.copyWith(
          fontWeight: FontWeight.w700,
          color: widget.baseColor == null ? p.text : baseStyle.color,
        );
        spans.add(
          TextSpan(
            style: boldStyle,
            children: _parseInlineSpans(p, inner, boldStyle),
          ),
        );
      } else if (token.startsWith('~~') && token.endsWith('~~')) {
        final inner = token.substring(2, token.length - 2);
        final strikeStyle = baseStyle.copyWith(
          decoration: TextDecoration.lineThrough,
          color: p.muted,
        );
        spans.addAll(_highlightText(inner, strikeStyle, p));
      } else if ((token.startsWith('![') || token.startsWith('[')) &&
          token.contains('](')) {
        final isImage = token.startsWith('![');
        final closeBracket = token.indexOf('](');
        final rawLabel = token.substring(isImage ? 2 : 1, closeBracket).trim();
        final url = token.substring(closeBracket + 2, token.length - 1).trim();
        final isFileUrl = _isFileLinkUrl(url);
        final segSource = isFileUrl ? parseFileLinkTarget(url).path : url;
        final segs = segSource
            .split('#')
            .first
            .split(RegExp(r'[\\/]'))
            .where((e) => e.isNotEmpty)
            .toList();
        final fallbackLabel =
            segs.isNotEmpty ? segs.last : (isImage ? '查看图片' : url);
        final labelText = rawLabel.isNotEmpty ? rawLabel : fallbackLabel;
        final displayLabel = isImage ? '🖼 $labelText' : labelText;
        TapGestureRecognizer? rec;
        if (isFileUrl) {
          if (widget.onTapFileLink != null) {
            rec = _newFileLinkRecognizer(
                this, url, () => widget.onTapFileLink!(url));
          }
        } else if (_isExternalUrl(url)) {
          rec = _newTapRecognizer(() {
            final uri = Uri.tryParse(url);
            if (uri != null) {
              unawaited(launchUrl(uri, mode: LaunchMode.externalApplication));
            }
          });
        }
        final linkStyle = baseStyle.copyWith(
          color: p.accent,
          decoration: TextDecoration.underline,
          fontWeight: FontWeight.w600,
        );
        spans.addAll(_highlightText(displayLabel, linkStyle, p, recognizer: rec));
      } else if (token.startsWith('*') &&
          token.endsWith('*') &&
          token.length >= 2) {
        final inner = token.substring(1, token.length - 1);
        final italicStyle = baseStyle.copyWith(fontStyle: FontStyle.italic);
        spans.addAll(_highlightText(inner, italicStyle, p));
      } else {
        spans.addAll(_highlightText(token, baseStyle, p));
      }

      lastEnd = match.end;
    }

    if (lastEnd < input.length) {
      spans.addAll(_highlightText(input.substring(lastEnd), baseStyle, p));
    }

    return spans;
  }
}
