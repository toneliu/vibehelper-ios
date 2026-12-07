import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme.dart';
import '../../protocol/messages.dart';
import '../connection/connection_controller.dart';
import 'code_file_preview_sheet.dart';
import 'media_attachments.dart';
import 'vibe_markdown_view.dart';

class PendingQuestionsCard extends ConsumerStatefulWidget {
  const PendingQuestionsCard({
    super.key,
    required this.questions,
    required this.targetWindowId,
    required this.onSubmitted,
    this.onDismiss,
  });

  final List<PendingQuestionItem> questions;
  final String? targetWindowId;
  final VoidCallback onSubmitted;
  final VoidCallback? onDismiss;

  @override
  ConsumerState<PendingQuestionsCard> createState() =>
      _PendingQuestionsCardState();
}

class _PendingQuestionsCardState extends ConsumerState<PendingQuestionsCard> {
  final Map<int, Set<int>> _selected = {};
  final TextEditingController _noteCtrl = TextEditingController();
  bool _submitting = false;
  Timer? _submitResetTimer;

  @override
  void didUpdateWidget(covariant PendingQuestionsCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.questions != widget.questions) {
      _submitResetTimer?.cancel();
      _submitting = false;
    }
  }

  @override
  void dispose() {
    _submitResetTimer?.cancel();
    _noteCtrl.dispose();
    super.dispose();
  }

  void _toggleOption(int qIdx, int optIdx, bool isMulti) {
    HapticFeedback.selectionClick();
    setState(() {
      final current = Set<int>.from(_selected[qIdx] ?? const <int>{});
      if (isMulti) {
        if (!current.add(optIdx)) {
          current.remove(optIdx);
        }
      } else {
        current
          ..clear()
          ..add(optIdx);
      }
      _selected[qIdx] = current;
    });
  }

  bool get _hasAnyInput {
    if (_noteCtrl.text.trim().isNotEmpty) return true;
    return _selected.values.any((s) => s.isNotEmpty);
  }

  void _submit() {
    if (!_hasAnyInput || _submitting) return;
    setState(() => _submitting = true);
    _submitResetTimer?.cancel();
    _submitResetTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _submitting) {
        setState(() => _submitting = false);
      }
    });
    HapticFeedback.mediumImpact();

    final pickedOptions = <String>[];
    final formattedLines = <String>[];
    final answers = <Map<String, dynamic>>[];
    for (int i = 0; i < widget.questions.length; i++) {
      final q = widget.questions[i];
      final indices = (_selected[i] ?? const <int>{}).toList()..sort();
      final picks = indices
          .where((idx) => idx >= 0 && idx < q.options.length)
          .map((idx) => q.options[idx])
          .toList();
      if (picks.isNotEmpty) {
        pickedOptions.addAll(picks);
        formattedLines.add('${i + 1}. ${q.question}: ${picks.join("、")}');
        answers.add({
          'question': q.question,
          'options': picks,
          'option_indices': indices,
          'is_multi': q.isMultiSelect,
        });
      }
    }

    final customNote = _noteCtrl.text.trim();
    if (customNote.isNotEmpty) {
      formattedLines.add(pickedOptions.isEmpty ? customNote : '补充说明: $customNote');
    }

    final payload = {
      'picked_options': pickedOptions,
      'answers': answers,
      'has_custom_only': pickedOptions.isEmpty && customNote.isNotEmpty,
      'formatted_text': formattedLines.join('\n'),
    };

    ref.read(hostActionProvider).sendControlKey(
          key: 'vh:answer_questions:${jsonEncode(payload)}',
          targetWindowId: widget.targetWindowId,
        );

    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('已提交回答到远程 Agent'),
        duration: Duration(milliseconds: 1200),
      ),
    );
    widget.onSubmitted();
  }

  @override
  Widget build(BuildContext context) {
    final p = VibeTheme.paletteOf(context);
    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: p.panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: p.accent.withValues(alpha: 0.45)),
        boxShadow: p.isDark
            ? null
            : [
                BoxShadow(
                  color: p.accent.withValues(alpha: 0.08),
                  blurRadius: 12,
                  offset: const Offset(0, 3),
                ),
              ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.quiz_rounded, size: 16, color: p.accent),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Agent 向你提问 (${widget.questions.length})',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: p.accent,
                  ),
                ),
              ),
              Text(
                '选择后一键发送',
                style: TextStyle(fontSize: 11, color: p.muted),
              ),
              if (widget.onDismiss != null) ...[
                const SizedBox(width: 4),
                InkWell(
                  onTap: widget.onDismiss,
                  borderRadius: BorderRadius.circular(10),
                  child: Padding(
                    padding: const EdgeInsets.all(2),
                    child: Icon(Icons.close_rounded, size: 16, color: p.muted),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 210),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (int qIdx = 0; qIdx < widget.questions.length; qIdx++) ...[
                    if (qIdx > 0) const SizedBox(height: 8),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Text(
                            '${qIdx + 1}. ${widget.questions[qIdx].question}',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: p.text,
                              height: 1.35,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 1.5),
                          decoration: BoxDecoration(
                            color: p.panelAlt,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            widget.questions[qIdx].isMultiSelect ? '多选' : '单选',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: p.muted,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (widget.questions[qIdx].options.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (int optIdx = 0;
                              optIdx < widget.questions[qIdx].options.length;
                              optIdx++)
                            Builder(
                              builder: (_) {
                                final q = widget.questions[qIdx];
                                final opt = q.options[optIdx];
                                final picked =
                                    (_selected[qIdx] ?? const <int>{})
                                        .contains(optIdx);
                                return InkWell(
                                  borderRadius: BorderRadius.circular(9),
                                  onTap: () => _toggleOption(
                                      qIdx, optIdx, q.isMultiSelect),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 9, vertical: 5),
                                    decoration: BoxDecoration(
                                      color: picked
                                          ? p.accent.withValues(alpha: 0.14)
                                          : p.panelAlt,
                                      borderRadius: BorderRadius.circular(9),
                                      border: Border.all(
                                        color: picked ? p.accent : p.border,
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          q.isMultiSelect
                                              ? (picked
                                                  ? Icons.check_box_rounded
                                                  : Icons
                                                      .check_box_outline_blank_rounded)
                                              : (picked
                                                  ? Icons
                                                      .radio_button_checked_rounded
                                                  : Icons
                                                      .radio_button_off_rounded),
                                          size: 14,
                                          color: picked ? p.accent : p.muted,
                                        ),
                                        const SizedBox(width: 5),
                                        Flexible(
                                          child: Text(
                                            opt,
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: picked
                                                  ? FontWeight.w600
                                                  : FontWeight.w400,
                                              color: picked ? p.accent : p.text,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                        ],
                      ),
                    ],
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _noteCtrl,
                  onChanged: (_) => setState(() {}),
                  style: TextStyle(fontSize: 12.5, color: p.text),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: '补充说明或自由回答（可选）',
                    hintStyle: TextStyle(fontSize: 12, color: p.muted),
                    filled: true,
                    fillColor: p.panelAlt,
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 8),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide(color: p.border),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide(color: p.border),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _hasAnyInput && !_submitting ? _submit : null,
                icon: _submitting
                    ? const SizedBox(
                        width: 13,
                        height: 13,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.send_rounded, size: 15),
                label: const Text('提交', style: TextStyle(fontSize: 12.5)),
                style: FilledButton.styleFrom(
                  backgroundColor: p.accent,
                  foregroundColor: Colors.white,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class ChatTurnCard extends StatefulWidget {
  const ChatTurnCard({
    super.key,
    required this.block,
    this.onRunCode,
    this.hostHttpBase = '',
    this.hostToken = '',
    this.highlightQuery = '',
    this.isActiveSearchMatch = false,
    this.onTapFileLink,
  });

  final DialogBlockItem block;
  final ValueChanged<String>? onRunCode;
  final String hostHttpBase;
  final String hostToken;
  final String highlightQuery;
  final bool isActiveSearchMatch;
  final void Function(String rawTarget)? onTapFileLink;

  @override
  State<ChatTurnCard> createState() => _ChatTurnCardState();
}

class _ChatTurnCardState extends State<ChatTurnCard> {
  bool _showThinking = false;
  bool _showTools = false;
  bool _showDiffs = false;

  @override
  void didUpdateWidget(covariant ChatTurnCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final q = widget.highlightQuery.trim().toLowerCase();
    if (widget.isActiveSearchMatch &&
        q.isNotEmpty &&
        !_showThinking &&
        !widget.block.text.toLowerCase().contains(q) &&
        widget.block.thinking.toLowerCase().contains(q)) {
      _showThinking = true;
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = VibeTheme.paletteOf(context);
    final b = widget.block;
    final isUser = b.role == 'user';
    final isAssistant = b.role == 'assistant';

    if (isUser) {
      return RepaintBoundary(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 10, left: 28),
          child: Align(
            alignment: Alignment.centerRight,
            child: Container(
              padding: const EdgeInsets.fromLTRB(13, 9, 13, 10),
              decoration: BoxDecoration(
                color: p.userBubbleBg,
                borderRadius: const BorderRadius.only(
                  topLeft: Radius.circular(16),
                  topRight: Radius.circular(16),
                  bottomLeft: Radius.circular(16),
                  bottomRight: Radius.circular(4),
                ),
                border: Border.all(
                  color: widget.isActiveSearchMatch
                      ? p.warning
                      : p.accent.withValues(alpha: p.isDark ? 0.45 : 0.28),
                  width: widget.isActiveSearchMatch ? 1.8 : 1.0,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.person_rounded, size: 13, color: p.accent),
                      const SizedBox(width: 4),
                      Text(
                        '我',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: p.accent,
                        ),
                      ),
                      if (b.timestamp.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        Text(
                          b.timestamp,
                          style: TextStyle(fontSize: 10.5, color: p.muted),
                        ),
                      ],
                      const SizedBox(width: 8),
                      InkWell(
                        onTap: () {
                          Clipboard.setData(ClipboardData(text: b.text));
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('已复制提问内容'),
                              duration: Duration(milliseconds: 900),
                            ),
                          );
                        },
                        child: Icon(Icons.copy_rounded, size: 13, color: p.muted),
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  if (b.images.isNotEmpty)
                    _buildImageGallery(context, p, b.images),
                  if (b.attachments.isNotEmpty)
                    _buildAttachments(context, b),
                  if (b.text.isNotEmpty)
                    VibeMarkdownView(
                      data: b.text,
                      baseColor: p.text,
                      highlightQuery: widget.highlightQuery,
                      onTapFileLink: widget.onTapFileLink,
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return RepaintBoundary(
      child: Padding(
        padding: EdgeInsets.only(bottom: 10, right: isAssistant ? 8 : 0),
        child: Container(
          padding: const EdgeInsets.fromLTRB(13, 11, 13, 12),
          decoration: BoxDecoration(
            color: p.aiCardBg,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: widget.isActiveSearchMatch ? p.warning : p.border,
              width: widget.isActiveSearchMatch ? 1.8 : 1.0,
            ),
            boxShadow: p.isDark
                ? null
                : [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.035),
                      blurRadius: 10,
                      offset: const Offset(0, 2),
                    ),
                  ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Header row
              Row(
                children: [
                  Icon(
                    isAssistant
                        ? Icons.smart_toy_outlined
                        : Icons.terminal_rounded,
                    size: 14,
                    color: p.success,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    isAssistant ? 'AI 回复' : '窗口内容',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: p.success,
                    ),
                  ),
                  if (b.model.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 1.5),
                      decoration: BoxDecoration(
                        color: p.accent.withValues(alpha: 0.13),
                        borderRadius: BorderRadius.circular(5),
                        border:
                            Border.all(color: p.accent.withValues(alpha: 0.35)),
                      ),
                      child: Text(
                        b.model,
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: p.accent,
                        ),
                      ),
                    ),
                  ],
                  if (b.timestamp.isNotEmpty) ...[
                    const SizedBox(width: 7),
                    Text(
                      b.timestamp,
                      style: TextStyle(fontSize: 10.5, color: p.muted),
                    ),
                  ],
                  const Spacer(),
                  InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: () {
                      Clipboard.setData(ClipboardData(text: b.text));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('已复制该条回复 (Markdown)'),
                          duration: Duration(milliseconds: 900),
                        ),
                      );
                    },
                    child: Padding(
                      padding:
                          const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.copy_rounded, size: 12.5, color: p.muted),
                          const SizedBox(width: 3),
                          Text('复制',
                              style: TextStyle(fontSize: 10.5, color: p.muted)),
                        ],
                      ),
                    ),
                  ),
                ],
              ),

              // Expandable Thinking Process pill & box
              if (b.thinking.trim().isNotEmpty) ...[
                const SizedBox(height: 7),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => setState(() => _showThinking = !_showThinking),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                    decoration: BoxDecoration(
                      color: p.panelAlt,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: p.border),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.psychology_outlined,
                            size: 14, color: p.warning),
                        const SizedBox(width: 5),
                        Text(
                          _showThinking
                              ? '收起思考过程 (${b.thinking.length} 字)'
                              : '展开思考过程 (${b.thinking.length} 字)',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: p.warning,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 3),
                        Icon(
                          _showThinking
                              ? Icons.expand_less_rounded
                              : Icons.expand_more_rounded,
                          size: 15,
                          color: p.warning,
                        ),
                      ],
                    ),
                  ),
                ),
                if (_showThinking)
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(top: 6),
                    padding: const EdgeInsets.all(9),
                    decoration: BoxDecoration(
                      color: p.panelAlt.withValues(alpha: 0.72),
                      borderRadius: BorderRadius.circular(8),
                      border: Border(
                        left: BorderSide(color: p.warning, width: 2.5),
                      ),
                    ),
                    child: VibeMarkdownView(
                      data: b.thinking,
                      baseFontSize: 12.5,
                      baseColor: p.muted,
                      highlightQuery: widget.highlightQuery,
                      onTapFileLink: widget.onTapFileLink,
                    ),
                  ),
              ],

              // Expandable Tool Calls pill & list
              if (b.toolCalls.isNotEmpty) ...[
                const SizedBox(height: 6),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => setState(() => _showTools = !_showTools),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
                    decoration: BoxDecoration(
                      color: p.panelAlt,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: p.border),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.build_circle_outlined,
                            size: 13.5, color: p.accent),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            _showTools
                                ? '收起工具调用 (${b.toolCalls.length} 项)'
                                : '工具调用 ${b.toolCalls.length} 项: ${b.toolCalls.take(2).join(' · ')}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: p.accent,
                            ),
                          ),
                        ),
                        const SizedBox(width: 3),
                        Icon(
                          _showTools
                              ? Icons.expand_less_rounded
                              : Icons.expand_more_rounded,
                          size: 14,
                          color: p.accent,
                        ),
                      ],
                    ),
                  ),
                ),
                if (_showTools)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Wrap(
                      spacing: 5,
                      runSpacing: 5,
                      children: b.toolCalls
                          .map(
                            (tc) => Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 7, vertical: 3),
                              decoration: BoxDecoration(
                                color: p.panelAlt,
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(color: p.border),
                              ),
                              child: Text(
                                tc,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: p.muted,
                                  fontFamily: 'monospace',
                                ),
                              ),
                            ),
                          )
                          .toList(),
                    ),
                  ),
              ],

              // Expandable File Diff & Shell Command Cards
              if (b.diffItems.isNotEmpty) ...[
                const SizedBox(height: 6),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => setState(() => _showDiffs = !_showDiffs),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
                    decoration: BoxDecoration(
                      color: p.panelAlt,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: p.success.withValues(alpha: 0.45),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.difference_outlined,
                            size: 13.5, color: p.success),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            _showDiffs
                                ? '收起代码变更与命令 (${b.diffItems.length} 项)'
                                : '代码 Diff 与命令 (${b.diffItems.length} 项): ${b.diffItems.take(2).map((d) => '${d.filePath} ${d.summary}').join(' · ')}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: p.success,
                            ),
                          ),
                        ),
                        const SizedBox(width: 3),
                        Icon(
                          _showDiffs
                              ? Icons.expand_less_rounded
                              : Icons.expand_more_rounded,
                          size: 14,
                          color: p.success,
                        ),
                      ],
                    ),
                  ),
                ),
                if (_showDiffs)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children:
                          b.diffItems.map((d) => _buildDiffCard(p, d)).toList(),
                    ),
                  ),
              ],

              if (b.images.isNotEmpty) ...[
                const SizedBox(height: 8),
                _buildImageGallery(context, p, b.images),
              ],
              if (b.attachments.isNotEmpty) ...[
                const SizedBox(height: 8),
                _buildAttachments(context, b),
              ],
              if (b.text.isNotEmpty) ...[
                const SizedBox(height: 8),
                VibeMarkdownView(
                  data: b.text,
                  baseColor: p.text,
                  onRunCode: widget.onRunCode,
                  highlightQuery: widget.highlightQuery,
                  onTapFileLink: widget.onTapFileLink,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAttachments(BuildContext context, DialogBlockItem b) {
    return MediaAttachmentList(
      attachments: b.attachments,
      hostHttpBase: widget.hostHttpBase,
      hostToken: widget.hostToken,
      knownImageUrls: b.images,
      onOpenImage: (url) => _showFullImageDialog(context, url),
    );
  }

  String _resolveImageUrl(String raw) => resolveHostMediaUrl(
        raw,
        hostHttpBase: widget.hostHttpBase,
        hostToken: widget.hostToken,
      );

  void _showFullImageDialog(BuildContext context, String url) {
    showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.88),
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(12),
        child: Stack(
          children: [
            Positioned.fill(
              child: InteractiveViewer(
                minScale: 0.6,
                maxScale: 4.0,
                child: Center(
                  child: Image.network(
                    url,
                    fit: BoxFit.contain,
                  ),
                ),
              ),
            ),
            Positioned(
              top: 8,
              right: 8,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Material(
                    color: Colors.black.withValues(alpha: 0.6),
                    shape: const CircleBorder(),
                    child: IconButton(
                      tooltip: '下载图片',
                      onPressed: () =>
                          downloadAndSaveMediaUrl(ctx, url, openAfter: true),
                      icon: const Icon(Icons.download_rounded,
                          color: Colors.white),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Material(
                    color: Colors.black.withValues(alpha: 0.6),
                    shape: const CircleBorder(),
                    child: IconButton(
                      tooltip: '关闭',
                      onPressed: () => Navigator.of(ctx).pop(),
                      icon: const Icon(Icons.close_rounded, color: Colors.white),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildImageGallery(
    BuildContext context,
    VibePalette p,
    List<String> images,
  ) {
    final urls =
        images.map(_resolveImageUrl).where((u) => u.isNotEmpty).toList();
    if (urls.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: urls.map((url) {
          return GestureDetector(
            onTap: () => _showFullImageDialog(context, url),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Container(
                width: 148,
                height: 110,
                decoration: BoxDecoration(
                  color: p.panelAlt,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: p.border),
                ),
                child: Image.network(
                  url,
                  width: 148,
                  height: 110,
                  fit: BoxFit.cover,
                  loadingBuilder: (ctx, child, progress) {
                    if (progress == null) return child;
                    return Center(
                      child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: p.accent,
                        ),
                      ),
                    );
                  },
                  errorBuilder: (_, __, ___) => Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.broken_image_outlined,
                            size: 22, color: p.muted),
                        const SizedBox(height: 3),
                        Text(
                          '图片加载失败',
                          style: TextStyle(fontSize: 10, color: p.muted),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
        }).toList(),
      ),
    );
  }

  Widget _buildDiffCard(VibePalette p, DiffChangeItem item) {
    final isCmd = item.kind == 'command';
    final badgeColor =
        isCmd ? p.accent : (item.kind == 'write' ? p.success : p.warning);
    final kindLabel = switch (item.kind) {
      'command' => '终端命令',
      'write' => '写入文件',
      _ => '修改文件',
    };
    final lines = item.diffPreview.split('\n');

    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      decoration: BoxDecoration(
        color: p.codeBg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: p.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              color: p.codeHeaderBg,
              borderRadius:
                  const BorderRadius.vertical(top: Radius.circular(7)),
              border: Border(bottom: BorderSide(color: p.border)),
            ),
            child: Row(
              children: [
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                  decoration: BoxDecoration(
                    color: badgeColor.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    kindLabel,
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: badgeColor,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: (!isCmd &&
                          widget.onTapFileLink != null &&
                          item.filePath.trim().isNotEmpty)
                      ? InkWell(
                          onTap: () =>
                              widget.onTapFileLink!(item.filePath.trim()),
                          onLongPress: () {
                            HapticFeedback.mediumImpact();
                            unawaited(
                              showChatPathLongPressSheet(
                                context,
                                rawTarget: item.filePath.trim(),
                                onOpen: () =>
                                    widget.onTapFileLink!(item.filePath.trim()),
                              ),
                            );
                          },
                          child: Text(
                            item.filePath,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: Color(0xFF93C5FD),
                              fontFamily: 'monospace',
                              decoration: TextDecoration.underline,
                              decorationColor: Color(0xFF93C5FD),
                            ),
                          ),
                        )
                      : Text(
                          item.filePath,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: p.codeText,
                            fontFamily: 'monospace',
                          ),
                        ),
                ),
                if (item.summary.isNotEmpty)
                  Text(
                    item.summary,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: badgeColor,
                      fontFamily: 'monospace',
                    ),
                  ),
              ],
            ),
          ),
          if (item.diffPreview.isNotEmpty)
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.all(8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: lines.map((line) {
                  Color? bg;
                  Color fg = const Color(0xFFCBD5E1);
                  if (line.startsWith('+') && !line.startsWith('+++')) {
                    bg = const Color(0xFF102A1E);
                    fg = const Color(0xFF86EFAC);
                  } else if (line.startsWith('-') && !line.startsWith('---')) {
                    bg = const Color(0xFF2D1219);
                    fg = const Color(0xFFFCA5A5);
                  } else if (line.startsWith('@@') || line.startsWith(r'$ ')) {
                    fg = const Color(0xFF7DD3FC);
                  }
                  return Container(
                    color: bg,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 4, vertical: 0.5),
                    child: Text(
                      line,
                      style: TextStyle(
                        fontSize: 11.5,
                        height: 1.4,
                        color: fg,
                        fontFamily: 'monospace',
                      ),
                    ),
                  );
                }).toList(),
              ),
            ),
        ],
      ),
    );
  }
}
