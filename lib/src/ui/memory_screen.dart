import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/models.dart';
import '../state/app_state.dart';
import '../services/memory_helper.dart';
import '../services/memory_review.dart';

part 'memory_editor.dart';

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

  Map<String, String> _cache = {};
  Set<String> _pending = {};
  final _selected = <String>{};
  final _query = TextEditingController();
  final _filter = <String>{};
  DateTimeRange? _range;
  bool _timeline = false;
  bool _search = false;
  bool _selecting = false;
  int _loadId = 0;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final id = ++_loadId;
    final state = context.read<AppState>();
    final items = await state.memoriesFor(widget.characterId);
    final cache = await state.reviewStamps(widget.characterId);
    if (!mounted || id != _loadId) return;
    final planner = MemoryPlanner(
      widget.characterId,
      _ai(state),
      ReviewMode.smart,
      null,
    );
    setState(() {
      _items = items;
      _cache = cache;
      _pending = {
        for (final m in items)
          if (planner.pending(m, cache)) m.id,
      };
      _selected.removeWhere((id) => !items.any((m) => m.id == id));
    });
  }

  String? _progress;
  bool _cancel = false;

  MemoryAI? _ai(AppState state) => state.memoryAI(
    widget.characterId,
    groupId: widget.historyGroupId,
    characterId: widget.perspectiveCharacterId,
  );

  void _notice(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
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

  Future<bool> _confirm(
    String title,
    String text,
    String action, {
    String dismiss = "取消",
  }) async =>
      await showDialog<bool>(
        context: context,
        builder: (d) => AlertDialog(
          title: Text(title),
          scrollable: true,
          content: Text(text),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: Text(dismiss),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: Text(action),
            ),
          ],
        ),
      ) ==
      true;

  Future<ReviewMode?> _mode(MemoryAI? ai, Set<String>? scope) async {
    var mode = ai == null ? ReviewMode.fast : ReviewMode.smart;
    final rows = _items
        .where((m) => scope == null || scope.contains(m.id))
        .toList();
    final saved = rows.where((m) => m.protected).length;
    final pending = rows.where((m) => _pending.contains(m.id)).length;
    final estimates = {
      for (final v in ReviewMode.values)
        v: MemoryPlanner(
          widget.characterId,
          ai,
          v,
          scope,
        ).estimate(rows, _cache),
    };
    return showDialog<ReviewMode>(
      context: context,
      builder: (d) => StatefulBuilder(
        builder: (d, refresh) => AlertDialog(
          title: Text(scope == null ? '一键记忆整理' : '整理选中记忆'),
          scrollable: true,
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '共 ${rows.length} 条 · 保护 $saved 条\n已整理 ${rows.length - saved - pending} 条 · 待整理 $pending 条',
              ),
              const SizedBox(height: 12),
              for (final v in ReviewMode.values)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  selected: mode == v,
                  enabled: v == ReviewMode.fast || ai != null,
                  leading: Icon(
                    mode == v
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked,
                  ),
                  title: Text(['极速整理', '智能整理 · 推荐', '深度整理'][v.index]),
                  subtitle: Text(
                    [
                      '本地去重，提示相似项，无需联网',
                      '检查新增、修改及相关记忆，按需改写',
                      '全量检查人称、重复和冲突',
                    ][v.index],
                  ),
                  onTap: () => refresh(() => mode = v),
                ),
              const Divider(),
              Text(
                mode == ReviewMode.fast
                    ? '本地处理 · 0 Token'
                    : '预计约 ${estimates[mode]} Token，实际用量以接口为准',
              ),
              if (ai == null) const Text('如需智能或深度整理，请配置模型。'),
              if (mode != ReviewMode.fast)
                Text('${ai!.lens.label} · 使用 ${ai.model}'),
              const SizedBox(height: 8),
              const Text('先在本机备份，确认后写回。置顶和锁定条目受保护，有冲突或时间差异的建议需手动核对。'),
              if (scope != null) const Text('仅比较所选条目，不更新全局整理状态。'),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(d),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: saved == rows.length
                  ? null
                  : () => Navigator.pop(d, mode),
              child: const Text('开始整理'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _organize() async {
    if (_busy) return;
    final state = context.read<AppState>();
    final ai = _ai(state);
    final scope = _selecting ? Set.of(_selected) : null;
    if (_items.isEmpty) return _notice('暂无记忆');
    final mode = await _mode(ai, scope);
    if (mode == null || !mounted) return;
    setState(() {
      _busy = true;
      _cancel = false;
      _progress = '正在备份并分析记忆…';
    });
    MemoryReview? review;
    bool cancel() => _cancel || !mounted;
    void progress(int done, int total) {
      if (!cancel()) setState(() => _progress = '正在整理 · $done / $total');
    }

    try {
      review = mode == ReviewMode.fast
          ? await state.localReview(widget.characterId, scope, cancel, progress)
          : await state.prepareMemoryReview(
              ai!,
              mode: mode,
              selected: scope,
              cancelled: cancel,
              onProgress: progress,
            );
      if (!mounted || _cancel) return;
      setState(() => _progress = null);
      if (review == null) return _notice('没有可整理的记忆');
      final stats = review.stats!;
      final skipped = review.changes.where((c) => c.skipped).length;
      final warning =
          '${skipped > 0 ? " · $skipped 条超长保留原文" : ""}${stats.failed > 0 ? " · ${stats.failed} 批未完成，请重试" : ""}';
      if (review.changes.every((c) => c.skipped)) {
        if (review.stamps.isNotEmpty &&
            !await state.applyMemoryReview(review)) {
          return _notice('记忆已发生变化，请重新整理');
        }
        if (!mounted) return;
        await _load();
        return _notice(
          '${stats.processed == 0 && skipped == 0 ? "没有新增或修改" : "没有需要写回的变更"}$warning\n${stats.label}',
        );
      }
      final chosen = await Navigator.push<List<MemoryItem>>(
        context,
        MaterialPageRoute(builder: (_) => _MemoryReviewPage(review: review!)),
      );
      if (chosen == null || !mounted) return;
      if (!await state.applyMemoryReview(review, selected: chosen)) {
        return _notice('记忆已发生变化，请重新整理');
      }
      if (!mounted) return;
      _finishSelection();
      await _load();
      if (!mounted) return;
      final applied = review.changes.where(
        (c) => !c.skipped && chosen.contains(c.result),
      );
      final conflicts = applied
          .where((c) => c.result.content.contains(conflictTag))
          .length;
      final merged = applied.where((c) => c.sources.length > 1).length;
      final undo = await _confirm(
        '整理完成',
        '${review.before.length} → ${chosen.length} 条 · 保护 ${chosen.where((m) => m.protected).length} 条\n合并 $merged 组 · 改写 ${applied.length - merged} 条 · 待核实 $conflicts 项$warning\n${stats.label}\n可从记忆菜单撤销本次整理。',
        '撤销本次整理',
        dismiss: '完成',
      );
      if (undo && mounted) {
        setState(() => _busy = false);
        await _rollback();
      }
    } on MemoryReviewCancelled {
      _notice('已取消，原记忆未改动');
    } catch (_) {
      _notice('整理未完成，请检查模型和本地存储后重试');
    } finally {
      try {
        if (review != null) await state.discardMemoryReview(review);
      } finally {
        if (mounted) {
          setState(() {
            _busy = false;
            _progress = null;
          });
        }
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
          !mounted) {
        return;
      }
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

  void _finishSelection() => setState(() {
    _selected.clear();
    _selecting = false;
  });
  void _toggle(String id) => setState(() {
    _selecting = true;
    if (!_selected.add(id)) _selected.remove(id);
  });

  Future<void> _commit(
    List<MemoryItem> before,
    List<MemoryItem> after,
    String action,
  ) async {
    if (_busy || !mounted) return;
    final state = context.read<AppState>();
    setState(() => _busy = true);
    try {
      final ok = await state.editMemories(before, after, action);
      if (!mounted) return;
      if (!ok) _notice('记忆已变化，请重新选择');
      _finishSelection();
      await _load();
    } catch (_) {
      _notice('保存失败，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _edit([MemoryItem? m, List<MemoryItem>? merge]) async {
    if (_busy) return;
    final state = context.read<AppState>();
    final versions = m == null || merge != null
        ? <MemoryVersion>[]
        : await state.memoryHistory(m.id);
    if (!mounted) return;
    final result = await Navigator.push<(MemoryItem, String)>(
      context,
      MaterialPageRoute(
        builder: (_) => _MemoryEditor(
          widget.characterId,
          m,
          versions,
          merge: merge != null,
        ),
      ),
    );
    if (!mounted || result == null) return;
    if (merge == null && m != null) return _commit([m], [result.$1], result.$2);
    setState(() => _busy = true);
    try {
      if (merge == null) {
        await state.addMemory(result.$1);
      } else if (!await state.mergeManually(
        widget.characterId,
        merge,
        result.$1,
      )) {
        _notice('原记忆已变化，未执行合并');
      } else {
        _notice('已合并，可从菜单撤销');
      }
      if (mounted) {
        _finishSelection();
        await _load();
      }
    } catch (_) {
      _notice('保存失败，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _action(String action, [MemoryItem? single]) async {
    final rows = single == null
        ? _items.where((m) => _selected.contains(m.id)).toList()
        : [single];
    if (rows.isEmpty || _busy) return;
    switch (action) {
      case '整理':
        return _organize();
      case '删除':
        final count = rows.where((m) => m.protected).length;
        if (await _confirm(
          '删除 ${rows.length} 条记忆？',
          '${count > 0 ? "包含 $count 条置顶或锁定记忆。" : ""}将一并清除这些条目的修改历史，删除后无法恢复。',
          '确认删除',
        )) {
          await _commit(rows, [], '删除');
        }
        return;
      case '合并':
        if (rows.length < 2) return _notice('请至少选择两条');
        if (rows.any((m) => m.protected)) return _notice('请先取消相关记忆的置顶或锁定');
        rows.sort((a, b) => a.time.compareTo(b.time));
        final joined = MemoryChange.rewrite(
          rows.toList(),
          rows.map((m) => '[${_when(m.time)}] ${m.content}').join('\n'),
        );
        return _edit(joined.result, rows);
      case '调整时间':
        final time = await _chooseDate(context, rows.first.time);
        if (time != null &&
            mounted &&
            await _confirm(
              '批量调整时间',
              '将 ${rows.length} 条剧情时间统一设为 ${_when(time)}。',
              '确认修改',
            )) {
          await _commit(
            rows,
            rows.map((m) => m.copyWith(eventAt: time)).toList(),
            action,
          );
        }
        return;
      default:
        await _commit(rows, [
          for (final m in rows)
            action.endsWith('置顶')
                ? m.copyWith(pinned: action == '置顶')
                : m.copyWith(locked: action == '锁定'),
        ], action);
    }
  }

  List<MemoryItem> get _visible {
    final q = _query.text.trim().toLowerCase();
    final range = _range;
    final rows = _items.where((m) {
      if (q.isNotEmpty && !m.content.toLowerCase().contains(q)) return false;
      if (range != null &&
          (m.time == 0 ||
              m.time < range.start.millisecondsSinceEpoch ||
              m.time >=
                  DateTime(
                    range.end.year,
                    range.end.month,
                    range.end.day + 1,
                  ).millisecondsSinceEpoch)) {
        return false;
      }
      if (_filter.contains('置顶') && !m.pinned ||
          _filter.contains('锁定') && !m.locked ||
          _filter.contains('待核实') && !m.content.contains(conflictTag) ||
          _filter.contains('未整理') && !_pending.contains(m.id)) {
        return false;
      }
      if ((_filter.contains('手动') || _filter.contains('AI 生成')) &&
          !_filter.contains(m.sourceName)) {
        return false;
      }
      return true;
    }).toList();
    rows.sort((a, b) {
      if (!_timeline && a.pinned != b.pinned) return a.pinned ? -1 : 1;
      final cmp = a.time.compareTo(b.time);
      return cmp == 0 ? a.id.compareTo(b.id) : cmp;
    });
    return rows;
  }

  Future<void> _filters() async {
    var range = _range;
    final chosen = Set.of(_filter);
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => StatefulBuilder(
        builder: (d, refresh) => AlertDialog(
          title: const Text('筛选记忆'),
          scrollable: true,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 8,
                children: [
                  for (final name in ['置顶', '锁定', '待核实', '未整理', '手动', 'AI 生成'])
                    FilterChip(
                      label: Text(name),
                      selected: chosen.contains(name),
                      onSelected: (v) => refresh(() {
                        if (v) {
                          chosen.add(name);
                        } else {
                          chosen.remove(name);
                        }
                      }),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                icon: const Icon(Icons.date_range),
                label: Text(
                  range == null
                      ? '选择日期范围'
                      : '${_when(range!.start.millisecondsSinceEpoch).split(" ").first} 至 ${_when(range!.end.millisecondsSinceEpoch).split(" ").first}',
                ),
                onPressed: () async {
                  final picked = await showDateRangePicker(
                    context: d,
                    firstDate: DateTime(1),
                    lastDate: DateTime(9999, 12, 31),
                    initialDateRange: range,
                    helpText: '筛选剧情日期',
                    cancelText: '取消',
                    saveText: '确定',
                  );
                  if (picked != null && d.mounted) {
                    refresh(() => range = picked);
                  }
                },
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => refresh(() {
                chosen.clear();
                range = null;
              }),
              child: const Text('重置'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(d),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: const Text('应用'),
            ),
          ],
        ),
      ),
    );
    if (ok == true && mounted) {
      setState(() {
        _range = range;
        _filter
          ..clear()
          ..addAll(chosen);
      });
    }
  }

  Widget _tile(MemoryItem m) {
    final selected = _selected.contains(m.id);
    final colors = Theme.of(context).colorScheme;
    final subtitle = [
      _when(m.time).replaceFirst(RegExp(r':\d\d$'), ''),
      m.sourceName,
      if (m.pinned) '置顶',
      if (m.locked) '锁定',
      if (m.content.contains(conflictTag)) '待核实',
      if (_pending.contains(m.id)) '未整理',
    ].join(' · ');
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      clipBehavior: Clip.antiAlias,
      color: selected
          ? colors.secondaryContainer
          : m.pinned
          ? colors.primaryContainer.withValues(alpha: .4)
          : null,
      child: ListTile(
        contentPadding: const EdgeInsets.only(left: 4, right: 4),
        leading: _selecting
            ? Checkbox(
                value: selected,
                onChanged: _busy ? null : (_) => _toggle(m.id),
              )
            : IconButton(
                tooltip: m.pinned ? '取消置顶' : '置顶',
                icon: Icon(m.pinned ? Icons.bookmark : Icons.bookmark_border),
                onPressed: _busy
                    ? null
                    : () => _action(m.pinned ? '取消置顶' : '置顶', m),
              ),
        title: Text(
          m.content,
          maxLines: _timeline ? null : 3,
          overflow: _timeline ? null : TextOverflow.ellipsis,
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(subtitle, style: Theme.of(context).textTheme.bodySmall),
        ),
        onTap: _busy ? null : () => _selecting ? _toggle(m.id) : _edit(m),
        onLongPress: _busy ? null : () => _toggle(m.id),
        trailing: _selecting
            ? null
            : PopupMenuButton<String>(
                tooltip: '条目操作',
                enabled: !_busy,
                onSelected: (s) => s == '多选' ? _toggle(m.id) : _action(s, m),
                itemBuilder: (_) => [
                  for (final s in [m.locked ? '取消锁定' : '锁定', '多选', '删除'])
                    PopupMenuItem(value: s, child: Text(s)),
                ],
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final rows = _visible;
    final filtered = _range != null || _filter.isNotEmpty;
    final all = rows.isNotEmpty && rows.every((m) => _selected.contains(m.id));
    String day(MemoryItem m) => _when(m.time).split(' ').first;
    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selecting) _finishSelection();
      },
      child: Scaffold(
        appBar: AppBar(
          leading: _selecting
              ? IconButton(
                  tooltip: '退出多选',
                  onPressed: _finishSelection,
                  icon: const Icon(Icons.close),
                )
              : null,
          title: Text(
            _selecting
                ? '已选 ${_selected.length}'
                : _timeline
                ? '剧情时间线'
                : '长期记忆',
          ),
          actions: _selecting
              ? [
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => setState(() {
                            if (all) {
                              _selected.clear();
                            } else {
                              _selected.addAll(rows.map((m) => m.id));
                            }
                          }),
                    child: Text(all ? '取消全选' : '全选'),
                  ),
                ]
              : [
                  IconButton(
                    tooltip: '搜索',
                    onPressed: () => setState(() {
                      _search = !_search;
                      if (!_search) _query.clear();
                    }),
                    icon: Icon(_search ? Icons.search_off : Icons.search),
                  ),
                  IconButton(
                    tooltip: '筛选',
                    onPressed: _filters,
                    icon: Badge(
                      isLabelVisible: filtered,
                      child: const Icon(Icons.tune),
                    ),
                  ),
                  PopupMenuButton<String>(
                    tooltip: '记忆操作',
                    enabled: !_busy,
                    onSelected: (s) {
                      switch (s) {
                        case '一键记忆整理':
                          _organize();
                        case '撤销上次整理':
                          _rollback();
                        case 'AI 生成记忆':
                          _aiGenerate();
                        case '多选':
                          setState(() => _selecting = true);
                        default:
                          setState(() => _timeline = !_timeline);
                      }
                    },
                    itemBuilder: (_) => [
                      for (final v in [
                        '一键记忆整理',
                        '撤销上次整理',
                        'AI 生成记忆',
                        _timeline ? '返回列表' : '剧情时间线',
                        '多选',
                      ])
                        PopupMenuItem(value: v, child: Text(v)),
                    ],
                  ),
                ],
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 800),
              child: Column(
                children: [
                  if (_search)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 4,
                      ),
                      child: TextField(
                        controller: _query,
                        autofocus: true,
                        onChanged: (_) => setState(() {}),
                        decoration: InputDecoration(
                          hintText: '搜索记忆内容',
                          prefixIcon: const Icon(Icons.search),
                          border: const OutlineInputBorder(),
                          suffixIcon: IconButton(
                            tooltip: '清空搜索',
                            icon: const Icon(Icons.clear),
                            onPressed: () => setState(_query.clear),
                          ),
                        ),
                      ),
                    ),
                  if (widget.memoryModeLabel != null)
                    Text(
                      widget.memoryModeLabel!,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  if (_busy) ...[
                    const LinearProgressIndicator(),
                    if (_progress != null)
                      ListTile(
                        title: Text(_progress!),
                        trailing: TextButton(
                          onPressed: _cancel
                              ? null
                              : () => setState(() {
                                  _cancel = true;
                                  _progress = '等待正在处理的批次结束…';
                                }),
                          child: const Text('取消整理'),
                        ),
                      ),
                  ] else if (!_selecting)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              filtered || _search
                                  ? '匹配 ${rows.length} / ${_items.length} 条'
                                  : '共 ${rows.length} 条 · 待整理 ${_pending.length} 条',
                            ),
                          ),
                          if (filtered)
                            TextButton(
                              onPressed: () => setState(() {
                                _filter.clear();
                                _range = null;
                              }),
                              child: const Text('清除筛选'),
                            )
                          else
                            TextButton.icon(
                              icon: const Icon(Icons.auto_awesome_outlined),
                              onPressed: _organize,
                              label: const Text('整理'),
                            ),
                        ],
                      ),
                    ),
                  Expanded(
                    child: rows.isEmpty
                        ? Center(
                            child: Text(
                              _items.isEmpty ? '暂无记忆，点击右下角添加' : '没有符合条件的记忆',
                            ),
                          )
                        : ListView.builder(
                            padding: const EdgeInsets.fromLTRB(12, 0, 12, 96),
                            itemCount: rows.length,
                            itemBuilder: (_, i) {
                              final m = rows[i];
                              if (!_timeline ||
                                  i > 0 && day(rows[i - 1]) == day(m)) {
                                return _tile(m);
                              }
                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      8,
                                      16,
                                      0,
                                      4,
                                    ),
                                    child: Text(
                                      day(m),
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleMedium,
                                    ),
                                  ),
                                  _tile(m),
                                ],
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
          ),
        ),
        bottomNavigationBar: !_selecting
            ? null
            : SafeArea(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 4,
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      for (final name in ['整理', '合并', '置顶'])
                        TextButton(
                          onPressed: _selected.isEmpty || _busy
                              ? null
                              : () => _action(name),
                          child: Text(name),
                        ),
                      PopupMenuButton<String>(
                        tooltip: '更多批量操作',
                        enabled: _selected.isNotEmpty && !_busy,
                        onSelected: _action,
                        itemBuilder: (_) => [
                          for (final v in ['取消置顶', '锁定', '取消锁定', '调整时间', '删除'])
                            PopupMenuItem(value: v, child: Text(v)),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
        floatingActionButton: _selecting || _busy
            ? null
            : FloatingActionButton(
                tooltip: '新增记忆',
                onPressed: () => _edit(),
                child: const Icon(Icons.add),
              ),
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
  late final Set<String> _excluded = {
    for (final c in widget.review.changes)
      if (c.caution && !c.skipped) c.result.id,
  };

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
    final count =
        widget.review.before.length -
        changes
            .where((c) => !_excluded.contains(c.result.id))
            .fold<int>(0, (sum, c) => sum + c.sources.length - 1);
    final selectable = changes.where((change) => !change.skipped).length;
    return Scaffold(
      appBar: AppBar(title: const Text('整理预览')),
      body: ListView.builder(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 20),
        itemCount: changes.length + 1,
        itemBuilder: (_, index) {
          if (index == 0) {
            final pinned = widget.review.before
                .where((m) => m.protected)
                .length;
            return Padding(
              padding: const EdgeInsets.all(8),
              child: Text(
                '原有 ${widget.review.before.length} 条 · 按当前选择 $count 条 · $pinned 条受保护。'
                '${widget.review.mergeFallback ? '合并步骤未成功，已保留未合并的条目。' : ''}'
                '\n${widget.review.stats?.label ?? ""}\n'
                '${(widget.review.stats?.failed ?? 0) > 0 ? "部分批次未完成，请稍后重试。" : ""}'
                '展开查看原文，需核实的建议默认不勾选。',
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
                '${change.caution ? "需核实 · " : ""}${change.sources.length > 1 ? "合并 ${change.sources.length} 条" : "改写"} · ${_when(change.result.time)}',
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
                    child: SelectableText('${_when(m.time)}\n${m.content}'),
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
