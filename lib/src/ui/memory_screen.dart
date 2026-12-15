import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/models.dart';
import '../state/app_state.dart';
import '../services/memory_helper.dart';
import '../services/memory_review.dart';

class MemoryScreen extends StatefulWidget {
  final String characterId; // 记忆归属键（角色 id / group_x / group_x_char_y）
  final String? memoryModeLabel; // 群聊记忆模式小字提示
  /// 从哪个群的聊天记录生成记忆（角色在群里的独立记忆用）
  final String? historyGroupId;
  final String? perspectiveCharacterId;
  const MemoryScreen({
    super.key,
    required this.characterId,
    this.memoryModeLabel,
    this.historyGroupId,
    this.perspectiveCharacterId,
  });

  @override
  State<MemoryScreen> createState() => _MemoryScreenState();
}

class _MemoryScreenState extends State<MemoryScreen> {
  List<MemoryItem> _items = [];
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final e = await context.read<AppState>().memoriesFor(widget.characterId);
    // 置顶的记忆排在最上方（其余按时间）
    final sorted = List<MemoryItem>.of(e);
    sorted.sort((a, b) {
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      return a.createdAt.compareTo(b.createdAt);
    });
    if (mounted) setState(() => _items = sorted);
  }

  String? _progress;
  bool _cancel = false;

  MemoryAI? _ai(AppState state) => state.memoryAI(
    widget.characterId,
    groupId: widget.historyGroupId,
    characterId: widget.perspectiveCharacterId,
  );

  void _notice(String message) {
    if (mounted)
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _aiGenerate() async {
    if (_busy) return;
    final state = context.read<AppState>();
    final ai = _ai(state);
    if (ai == null) return _notice('请检查此会话的接口和模型配置');
    setState(() => _busy = true);
    try {
      final group = widget.historyGroupId;
      final history = group != null
          ? await state.groupMessages(group, limit: 120)
          : await state.messagesFor(
              (await state.getOrCreateSession(widget.characterId)).id,
              limit: 120,
            );
      if (!mounted) return;
      if (ai.lens.transcript(history).isEmpty) return _notice('还没有对话可生成记忆');
      if (await state.extractMemory(ai, history, pinned: true)) {
        if (mounted) await _load();
      } else {
        _notice('没有可保存的新记忆，或此记忆正在处理');
      }
    } catch (_) {
      _notice('生成失败，请检查接口或模型后重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirm(String title, String text, String action) async =>
      await showDialog<bool>(
        context: context,
        builder: (d) => AlertDialog(
          title: Text(title),
          content: Text(text),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: Text(action),
            ),
          ],
        ),
      ) ==
      true;

  Future<void> _organize() async {
    if (_busy) return;
    final state = context.read<AppState>();
    final ai = _ai(state);
    if (ai == null) return _notice('请检查此会话的接口和模型配置');
    setState(() => _busy = true);
    _cancel = false;
    MemoryReview? review;
    try {
      if (!await _confirm(
            '一键记忆整理',
            '${ai.lens.label}\n\n先在本机备份，再分批交给已配置的模型：'
                '${ai.lens.whole ? '群整体记忆保持中立第三人称，不改人称，只合并相似重复、标记冲突。' : '先把还不是第一人称的旧记忆逐条改写（已经是第一人称的保持原样），再合并相似重复、标记冲突。'}'
                '不改写事实；${ai.lens.whole ? '合并步骤未成功时保持原样。' : '合并不合格时保留逐条改写结果，不会退回旧原文。'}置顶条目保留原样。确认后才写回。',
            '开始整理',
          ) ||
          !mounted)
        return;
      setState(() => _progress = '正在创建本地备份…');
      review = await state.prepareMemoryReview(
        ai,
        cancelled: () => _cancel || !mounted,
        onProgress: (done, total) {
          if (mounted && !_cancel)
            setState(() => _progress = '已处理 $done / $total 条');
        },
      );
      if (!mounted || _cancel) return;
      setState(() => _progress = null);
      if (review == null) return _notice('没有可整理的普通记忆');
      if (review.changes.every((c) => c.skipped)) {
        return _notice(
          review.changes.isEmpty
              ? (review.mergeFallback
                    ? '整理完成：没有需要改写的记忆，合并步骤未成功，已保留原样'
                    : '整理完成，未发现需要修改的记忆')
              : '超长条目已保留原样，未发现其他改动',
        );
      }
      final chosen = await Navigator.of(context).push<List<MemoryItem>>(
        MaterialPageRoute(builder: (_) => _MemoryReviewPage(review: review!)),
      );
      if (chosen == null || !mounted) return;
      if (await state.applyMemoryReview(review, selected: chosen)) {
        if (mounted) await _load();
        _notice('已写回，可在长期记忆菜单撤销本次整理');
      } else {
        _notice('记忆已发生变化，请重新整理后再写回');
      }
    } on MemoryReviewCancelled {
      _notice('已取消，原记忆未改动');
    } catch (_) {
      _notice('整理失败，原记忆未改动。请检查接口或模型后重试');
    } finally {
      try {
        if (review != null) await state.discardMemoryReview(review);
      } catch (_) {
        // A stale preview backup is overwritten by the next run.
      } finally {
        if (mounted)
          setState(() {
            _progress = null;
            _busy = false;
          });
      }
    }
  }

  Future<void> _rollback() async {
    if (_busy) return;
    final state = context.read<AppState>();
    setState(() => _busy = true);
    try {
      final time = await state.memoryRollbackTime(widget.characterId);
      if (!mounted) return;
      if (time == null) return _notice('暂无可撤销的整理');
      if (!await _confirm(
            '撤销上次整理',
            '恢复 ${memoryTime(time)} 整理前的条目。之后新建的记忆会保留；整理过的条目若已被再次修改，撤销会停止。',
            '恢复原文',
          ) ||
          !mounted)
        return;
      if (await state.rollbackMemoryReview(widget.characterId)) {
        if (mounted) await _load();
        _notice('已恢复整理前的记忆');
      } else {
        _notice('相关记忆已变化，未执行撤销');
      }
    } catch (_) {
      _notice('撤销失败，记忆未改动');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _add() async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('新增记忆'),
        content: TextField(
          controller: ctrl,
          maxLines: 3,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: '记忆内容（关键规则会被写入 AGENTS.md）',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(d, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () {
              if (ctrl.text.trim().isEmpty) return;
              Navigator.pop(d, true);
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) {
      await context.read<AppState>().addMemory(
        MemoryItem(
          id: DateTime.now().microsecondsSinceEpoch.toString(),
          characterId: widget.characterId,
          content: ctrl.text.trim(),
          pinned: false,
        ),
      );
      await _load();
    }
  }

  Future<void> _edit(MemoryItem m) async {
    final ctrl = TextEditingController(text: m.content);
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('编辑记忆'),
        content: TextField(
          controller: ctrl,
          maxLines: 3,
          decoration: const InputDecoration(labelText: '内容'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(d, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () {
              if (ctrl.text.trim().isEmpty) return;
              Navigator.pop(d, true);
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) {
      await context.read<AppState>().updateMemory(
        m.copyWith(content: ctrl.text.trim()),
      );
      await _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('长期记忆'),
        actions: [
          IconButton(
            icon: _busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.auto_awesome),
            tooltip: 'AI 生成记忆',
            onPressed: _busy ? null : _aiGenerate,
          ),
          PopupMenuButton<String>(
            enabled: !_busy,
            tooltip: '记忆操作',
            onSelected: (action) =>
                action == 'organize' ? _organize() : _rollback(),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'organize', child: Text('一键记忆整理')),
              PopupMenuItem(value: 'rollback', child: Text('撤销上次整理')),
            ],
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: _busy ? null : _add,
        child: const Icon(Icons.add),
      ),
      body: Column(
        children: [
          const Padding(
            padding: EdgeInsets.all(12),
            child: Text(
              '置顶的记忆会写入 AGENTS.md，进入系统提示词并长期生效。',
              style: TextStyle(fontSize: 12),
            ),
          ),
          if (_progress case final progress?)
            ListTile(
              title: Text(progress),
              subtitle: const LinearProgressIndicator(),
              trailing: TextButton(
                onPressed: _cancel
                    ? null
                    : () => setState(() {
                        _cancel = true;
                        _progress = '正在取消，等待本批结束…';
                      }),
                child: const Text('取消整理'),
              ),
            ),
          if (widget.memoryModeLabel != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  widget.memoryModeLabel!,
                  style: const TextStyle(fontSize: 11, color: Colors.blueGrey),
                ),
              ),
            ),
          Expanded(
            child: _items.isEmpty
                ? const Center(child: Text('暂无记忆，点击右下角添加'))
                : ListView.separated(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    itemCount: _items.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (context, i) {
                      final m = _items[i];
                      return Card(
                        child: ListTile(
                          tileColor: m.pinned
                              ? Theme.of(context).colorScheme.primaryContainer
                                    .withValues(alpha: 0.3)
                              : null,
                          leading: IconButton(
                            icon: Icon(
                              m.pinned ? Icons.bookmark : Icons.bookmark_border,
                              color: m.pinned
                                  ? Theme.of(context).colorScheme.primary
                                  : null,
                            ),
                            onPressed: _busy
                                ? null
                                : () async {
                                    await context
                                        .read<AppState>()
                                        .togglePinMemory(
                                          m.id,
                                          widget.characterId,
                                        );
                                    await _load();
                                  },
                          ),
                          title: Text(
                            m.content,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: m.pinned
                              ? const Text('已写入 AGENTS.md')
                              : m.content.contains(conflictTag)
                              ? const Text('有冲突待核实')
                              : null,
                          onTap: _busy ? null : () => _edit(m),
                          trailing: IconButton(
                            icon: const Icon(Icons.delete_outline),
                            onPressed: _busy
                                ? null
                                : () async {
                                    await context.read<AppState>().deleteMemory(
                                      m.id,
                                    );
                                    await _load();
                                  },
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _MemoryReviewPage extends StatefulWidget {
  final MemoryReview review;
  const _MemoryReviewPage({required this.review});

  @override
  State<_MemoryReviewPage> createState() => _MemoryReviewPageState();
}

class _MemoryReviewPageState extends State<_MemoryReviewPage> {
  final Set<String> _excluded = {};

  void _apply() {
    final result = {for (final m in widget.review.after) m.id: m};
    for (final change in widget.review.changes) {
      if (_excluded.contains(change.result.id)) {
        result.remove(change.result.id);
        for (final m in change.sources) {
          result[m.id] = m;
        }
      }
    }
    Navigator.pop(context, result.values.toList());
  }

  @override
  Widget build(BuildContext context) {
    final changes = widget.review.changes;
    final selectable = changes.where((change) => !change.skipped).length;
    return Scaffold(
      appBar: AppBar(title: const Text('整理预览')),
      body: ListView.builder(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 20),
        itemCount: changes.length + 1,
        itemBuilder: (_, index) {
          if (index == 0) {
            final pinned = widget.review.before.where((m) => m.pinned).length;
            return Padding(
              padding: const EdgeInsets.all(8),
              child: Text(
                '原有 ${widget.review.before.length} 条 · 整理后 ${widget.review.after.length} 条 · $pinned 条置顶保留。'
                '${widget.review.mergeFallback ? '合并步骤未成功，已保留未合并的条目。' : ''}'
                '展开查看原文，可取消勾选不接受的改动。',
              ),
            );
          }
          final change = changes[index - 1];
          if (change.skipped) return const ListTile(title: Text('超长记忆已保留原文'));
          final checked = !_excluded.contains(change.result.id);
          return Card(
            child: ExpansionTile(
              leading: Checkbox(
                value: checked,
                onChanged: (selected) => setState(() {
                  if (selected == true) {
                    _excluded.remove(change.result.id);
                  } else {
                    _excluded.add(change.result.id);
                  }
                }),
              ),
              title: Text(
                change.result.content,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                '${change.sources.length > 1 ? "合并 ${change.sources.length} 条" : "改写"} · ${memoryTime(change.result.createdAt)}',
              ),
              childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              expandedCrossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '整理建议',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                SelectableText(change.result.content),
                const Divider(),
                const Text('原文', style: TextStyle(fontWeight: FontWeight.bold)),
                for (final m in change.sources)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: SelectableText(
                      '${memoryTime(m.createdAt)}\n${m.content}',
                    ),
                  ),
              ],
            ),
          );
        },
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: selectable > _excluded.length ? _apply : null,
                child: Text('写回 ${selectable - _excluded.length} 项'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
