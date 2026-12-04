import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../core/theme.dart';

/// User-customizable quick prompt template for the AI composer.
class PromptTemplate {
  const PromptTemplate({
    required this.id,
    required this.title,
    required this.content,
    this.autoSend = false,
  });

  final String id;
  final String title;
  final String content;
  final bool autoSend;

  PromptTemplate copyWith({
    String? id,
    String? title,
    String? content,
    bool? autoSend,
  }) {
    return PromptTemplate(
      id: id ?? this.id,
      title: title ?? this.title,
      content: content ?? this.content,
      autoSend: autoSend ?? this.autoSend,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'content': content,
        'autoSend': autoSend,
      };

  factory PromptTemplate.fromJson(Map<String, dynamic> json) {
    return PromptTemplate(
      id: (json['id'] as String?) ?? '',
      title: (json['title'] as String?) ?? '',
      content: (json['content'] as String?) ?? '',
      autoSend: (json['autoSend'] as bool?) ??
          (json['auto_send'] as bool?) ??
          false,
    );
  }
}

/// Persisted list of quick prompt templates backed by [SharedPreferences].
class PromptTemplatesNotifier extends StateNotifier<List<PromptTemplate>> {
  PromptTemplatesNotifier() : super(defaultTemplates()) {
    _loadFuture = _load();
  }

  static const String prefsKey = 'vh_prompt_templates_v1';
  static const Uuid _uuid = Uuid();

  late final Future<void> _loadFuture;
  bool _loaded = false;

  static List<PromptTemplate> defaultTemplates() => const [
        PromptTemplate(
          id: 'tpl_test_green',
          title: '跑测试修全绿',
          content: '请运行相关测试并修复所有失败和报错，直到全部通过。',
          autoSend: false,
        ),
        PromptTemplate(
          id: 'tpl_analyze_only',
          title: '只分析别改',
          content: '先只分析原因和可行方案，不要修改任何代码文件，等我确认。',
          autoSend: false,
        ),
        PromptTemplate(
          id: 'tpl_audit_bug_sec',
          title: '自查Bug与安全',
          content: '检查刚才的改动是否有遗漏的边界情况、并发问题或安全隐患，并给出总结。',
          autoSend: false,
        ),
        PromptTemplate(
          id: 'tpl_concise_reply',
          title: '精简回复',
          content: '请用简短清晰的中文直接给结论，不要长篇大论。',
          autoSend: false,
        ),
        PromptTemplate(
          id: 'tpl_commit_push',
          title: '提交并推送',
          content: '确认所有测试通过后，帮我 git commit 并推送到远程仓库。',
          autoSend: false,
        ),
      ];

  Future<void> ensureLoaded() => _loadFuture;

  Future<void> _load() async {
    if (_loaded) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(prefsKey);
      if (raw != null && raw.trim().isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          final parsed = decoded
              .whereType<Map>()
              .map((m) => PromptTemplate.fromJson(Map<String, dynamic>.from(m)))
              .where((t) => t.id.isNotEmpty && t.title.trim().isNotEmpty)
              .toList();
          state = parsed;
        }
      }
    } catch (_) {
      // Keep default templates if storage is unreadable or corrupted.
    } finally {
      _loaded = true;
    }
  }

  Future<void> _persist(List<PromptTemplate> list) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final encoded = jsonEncode(list.map((e) => e.toJson()).toList());
      await prefs.setString(prefsKey, encoded);
    } catch (_) {}
  }

  Future<PromptTemplate> addTemplate({
    required String title,
    required String content,
    bool autoSend = false,
  }) async {
    await ensureLoaded();
    final created = PromptTemplate(
      id: _uuid.v4(),
      title: title.trim(),
      content: content.trim(),
      autoSend: autoSend,
    );
    final next = [...state, created];
    state = next;
    await _persist(next);
    return created;
  }

  Future<void> updateTemplate(PromptTemplate updated) async {
    await ensureLoaded();
    final next = [
      for (final item in state)
        if (item.id == updated.id) updated else item,
    ];
    state = next;
    await _persist(next);
  }

  Future<void> removeTemplate(String id) async {
    await ensureLoaded();
    final next = state.where((t) => t.id != id).toList();
    state = next;
    await _persist(next);
  }

  Future<void> move(int oldIndex, int newIndex) async {
    await ensureLoaded();
    if (oldIndex < 0 || oldIndex >= state.length) return;
    final clampedNew = newIndex.clamp(0, state.length - 1);
    if (oldIndex == clampedNew) return;
    final next = List<PromptTemplate>.of(state);
    final item = next.removeAt(oldIndex);
    next.insert(clampedNew, item);
    state = next;
    await _persist(next);
  }

  Future<void> resetDefaults() async {
    await ensureLoaded();
    final defaults = defaultTemplates();
    state = defaults;
    await _persist(defaults);
  }
}

final promptTemplatesProvider =
    StateNotifierProvider<PromptTemplatesNotifier, List<PromptTemplate>>(
  (ref) => PromptTemplatesNotifier(),
);

/// Opens a bottom sheet to trigger, create, edit, reorder, or reset prompt templates.
Future<void> showPromptTemplatesSheet(
  BuildContext context,
  WidgetRef ref, {
  required VibePalette palette,
  required void Function(PromptTemplate tpl) onTrigger,
}) {
  unawaited(ref.read(promptTemplatesProvider.notifier).ensureLoaded());
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: palette.panel,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (sheetCtx) => _PromptTemplatesSheet(
      palette: palette,
      onTrigger: (tpl) {
        Navigator.of(sheetCtx).pop();
        onTrigger(tpl);
      },
    ),
  );
}

class _PromptTemplatesSheet extends ConsumerWidget {
  const _PromptTemplatesSheet({
    required this.palette,
    required this.onTrigger,
  });

  final VibePalette palette;
  final void Function(PromptTemplate tpl) onTrigger;

  Future<void> _openEditor(
    BuildContext context,
    PromptTemplatesNotifier notifier, {
    PromptTemplate? existing,
  }) async {
    final titleCtrl = TextEditingController(text: existing?.title ?? '');
    final contentCtrl = TextEditingController(text: existing?.content ?? '');
    var autoSend = existing?.autoSend ?? false;
    final p = palette;

    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          backgroundColor: p.panel,
          title: Text(
            existing == null ? '新建指令模板' : '编辑指令模板',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: p.text,
            ),
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: titleCtrl,
                  style: TextStyle(fontSize: 13.5, color: p.text),
                  decoration: InputDecoration(
                    labelText: '标题',
                    hintText: '例如：跑测试修全绿',
                    labelStyle: TextStyle(color: p.muted),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: contentCtrl,
                  maxLines: 4,
                  minLines: 2,
                  style: TextStyle(fontSize: 13.5, color: p.text),
                  decoration: InputDecoration(
                    labelText: '指令内容',
                    hintText: '输入要插入或发送的提示词',
                    labelStyle: TextStyle(color: p.muted),
                  ),
                ),
                const SizedBox(height: 6),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: autoSend,
                  title: Text(
                    '点击后直接发送',
                    style: TextStyle(fontSize: 13, color: p.text),
                  ),
                  subtitle: Text(
                    '关闭时仅填入输入框，方便补充内容',
                    style: TextStyle(fontSize: 11.5, color: p.muted),
                  ),
                  onChanged: (v) => setDialogState(() => autoSend = v),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(false),
              child: Text('取消', style: TextStyle(color: p.muted)),
            ),
            FilledButton(
              onPressed: () {
                if (titleCtrl.text.trim().isEmpty ||
                    contentCtrl.text.trim().isEmpty) {
                  return;
                }
                Navigator.of(dialogCtx).pop(true);
              },
              style: FilledButton.styleFrom(backgroundColor: p.accent),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );

    if (saved == true) {
      final title = titleCtrl.text.trim();
      final content = contentCtrl.text.trim();
      if (title.isNotEmpty && content.isNotEmpty) {
        if (existing == null) {
          await notifier.addTemplate(
            title: title,
            content: content,
            autoSend: autoSend,
          );
        } else {
          await notifier.updateTemplate(
            existing.copyWith(
              title: title,
              content: content,
              autoSend: autoSend,
            ),
          );
        }
      }
    }
    titleCtrl.dispose();
    contentCtrl.dispose();
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = palette;
    final templates = ref.watch(promptTemplatesProvider);
    final notifier = ref.read(promptTemplatesProvider.notifier);

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.78,
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.bolt_rounded, size: 19, color: p.accent),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '快捷指令模板',
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w700,
                        color: p.text,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: () => unawaited(notifier.resetDefaults()),
                    child: Text(
                      '恢复默认',
                      style: TextStyle(fontSize: 12.5, color: p.muted),
                    ),
                  ),
                  const SizedBox(width: 4),
                  FilledButton.tonalIcon(
                    onPressed: () => unawaited(_openEditor(context, notifier)),
                    icon: const Icon(Icons.add_rounded, size: 16),
                    label: const Text('+ 新建', style: TextStyle(fontSize: 12.5)),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (templates.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 28),
                  child: Center(
                    child: Text(
                      '暂无模板，点击右上角「+ 新建」或「恢复默认」',
                      style: TextStyle(fontSize: 13, color: p.muted),
                    ),
                  ),
                )
              else
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: templates.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (ctx, i) {
                      final tpl = templates[i];
                      return InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: () => onTrigger(tpl),
                        child: Container(
                          padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
                          decoration: BoxDecoration(
                            color: p.panelAlt,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: p.border),
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Flexible(
                                          child: Text(
                                            tpl.title,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 13.5,
                                              fontWeight: FontWeight.w700,
                                              color: p.text,
                                            ),
                                          ),
                                        ),
                                        if (tpl.autoSend) ...[
                                          const SizedBox(width: 6),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 1.5,
                                            ),
                                            decoration: BoxDecoration(
                                              color: p.accent
                                                  .withValues(alpha: 0.16),
                                              borderRadius:
                                                  BorderRadius.circular(999),
                                            ),
                                            child: Text(
                                              '直发',
                                              style: TextStyle(
                                                fontSize: 10,
                                                fontWeight: FontWeight.w600,
                                                color: p.accent,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      tpl.content,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12,
                                        height: 1.3,
                                        color: p.muted,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              IconButton(
                                tooltip: '上移',
                                visualDensity: VisualDensity.compact,
                                iconSize: 18,
                                onPressed: i > 0
                                    ? () => unawaited(notifier.move(i, i - 1))
                                    : null,
                                icon: Icon(
                                  Icons.arrow_upward_rounded,
                                  color: i > 0 ? p.muted : p.border,
                                ),
                              ),
                              IconButton(
                                tooltip: '下移',
                                visualDensity: VisualDensity.compact,
                                iconSize: 18,
                                onPressed: i < templates.length - 1
                                    ? () => unawaited(notifier.move(i, i + 1))
                                    : null,
                                icon: Icon(
                                  Icons.arrow_downward_rounded,
                                  color: i < templates.length - 1
                                      ? p.muted
                                      : p.border,
                                ),
                              ),
                              IconButton(
                                tooltip: '编辑',
                                visualDensity: VisualDensity.compact,
                                iconSize: 18,
                                onPressed: () => unawaited(
                                  _openEditor(
                                    context,
                                    notifier,
                                    existing: tpl,
                                  ),
                                ),
                                icon: Icon(Icons.edit_outlined, color: p.muted),
                              ),
                              IconButton(
                                tooltip: '删除',
                                visualDensity: VisualDensity.compact,
                                iconSize: 18,
                                onPressed: () =>
                                    unawaited(notifier.removeTemplate(tpl.id)),
                                icon: Icon(
                                  Icons.delete_outline_rounded,
                                  color: p.danger,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
