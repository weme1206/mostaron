part of 'memory_screen.dart';

String _when(int ms) => memoryTime(ms);

Future<int?> _chooseDate(
  BuildContext context,
  int initial, {
  bool withTime = true,
}) async {
  final start = initial == 0 || initial.abs() > 8640000000000000
      ? DateTime.now()
      : DateTime.fromMillisecondsSinceEpoch(initial);
  final date = await showDatePicker(
    context: context,
    initialDate: start.year < 1 || start.year > 9999 ? DateTime.now() : start,
    firstDate: DateTime(1),
    lastDate: DateTime(9999, 12, 31),
    helpText: '选择剧情日期',
    cancelText: '取消',
    confirmText: '确定',
  );
  if (date == null || !context.mounted) return null;
  if (!withTime) {
    return DateTime(
      date.year,
      date.month,
      date.day,
      start.hour,
      start.minute,
    ).millisecondsSinceEpoch;
  }
  return _chooseTime(
    context,
    DateTime(date.year, date.month, date.day, start.hour, start.minute),
  );
}

Future<int?> _chooseTime(BuildContext context, DateTime date) async {
  final time = await showTimePicker(
    context: context,
    initialTime: TimeOfDay.fromDateTime(date),
    helpText: '选择剧情时间',
    cancelText: '取消',
    confirmText: '确定',
    builder: (c, child) => MediaQuery(
      data: MediaQuery.of(c).copyWith(alwaysUse24HourFormat: true),
      child: child!,
    ),
  );
  if (time == null) return null;
  return DateTime(
    date.year,
    date.month,
    date.day,
    time.hour,
    time.minute,
  ).millisecondsSinceEpoch;
}

class _MemoryEditor extends StatefulWidget {
  final MemoryItem? item;
  final String owner;
  final List<MemoryVersion> history;
  final bool merge;
  const _MemoryEditor(
    this.owner,
    this.item,
    this.history, {
    this.merge = false,
  });
  @override
  State<_MemoryEditor> createState() => _MemoryEditorState();
}

class _MemoryEditorState extends State<_MemoryEditor> {
  late final _text = TextEditingController(text: widget.item?.content);
  late bool pinned = widget.item?.pinned ?? false,
      locked = widget.item?.locked ?? false;
  late int? event = widget.item?.eventAt;
  late final int opened = DateTime.now().millisecondsSinceEpoch;
  int get shown => event ?? widget.item?.createdAt ?? opened;
  String action = '手动修改';
  bool empty = false;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _save() {
    final text = _text.text.trim();
    if (text.isEmpty) {
      setState(() => empty = true);
      return;
    }
    final old = widget.item;
    final now = DateTime.now();
    final item = old == null
        ? MemoryItem(
            id: now.microsecondsSinceEpoch.toString(),
            characterId: widget.owner,
            content: text,
            pinned: pinned,
            locked: locked,
            eventAt: event,
            originalEventAt: event,
            origin: 'manual',
            createdAt: now.millisecondsSinceEpoch,
          )
        : old.copyWith(
            content: text,
            pinned: pinned,
            locked: locked,
            eventAt: event,
            resetEvent: event == null,
          );
    Navigator.pop(context, (item, action));
  }

  Future<void> _history() async {
    final version = await Navigator.push<MemoryVersion>(
      context,
      MaterialPageRoute(
        builder: (context) => Scaffold(
          appBar: AppBar(title: const Text('修改历史')),
          body: ListView.builder(
            padding: const EdgeInsets.all(12),
            itemCount: widget.history.length,
            itemBuilder: (context, i) {
              final v = widget.history[i];
              final m = v.item;
              final diff = [
                if (m.content != _text.text) '内容',
                if (event != m.eventAt) '时间',
                if (pinned != m.pinned) '收藏',
                if (locked != m.locked) '锁定',
              ];
              return Card(
                child: ExpansionTile(
                  title: Text('${v.action}前 · ${_when(v.savedAt)}'),
                  subtitle: Text(
                    diff.isEmpty ? '与当前一致' : '差异 · ${diff.join("、")}',
                  ),
                  childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  expandedCrossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '当前 · ${_when(shown)}${pinned ? " · 收藏" : ""}${locked ? " · 锁定" : ""}',
                    ),
                    SelectableText(_text.text),
                    const Divider(),
                    Text(
                      '历史 · ${_when(m.time)}${m.pinned ? " · 收藏" : ""}${m.locked ? " · 锁定" : ""}',
                    ),
                    SelectableText(m.content),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        icon: const Icon(Icons.restore),
                        label: const Text('恢复此版本'),
                        onPressed: diff.isEmpty
                            ? null
                            : () => Navigator.pop(context, v),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
    if (!mounted || version == null) return;
    setState(() {
      _text.text = version.item.content;
      event = version.item.eventAt;
      pinned = version.item.pinned;
      locked = version.item.locked;
      action = '恢复历史版本';
    });
  }

  @override
  Widget build(BuildContext context) {
    final old = widget.item;
    final dt = shown == 0 || shown.abs() > 8640000000000000
        ? DateTime.now()
        : DateTime.fromMillisecondsSinceEpoch(shown);
    final parts = _when(shown).split(' ');
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.merge
              ? '合并记忆'
              : old == null
              ? '新增记忆'
              : '编辑记忆',
        ),
        actions: [TextButton(onPressed: _save, child: const Text('保存'))],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (widget.merge)
                  const Text('保存后将替换选中的原条目，请核对时间和内容。可从记忆菜单撤销本次合并。'),
                if (action == '恢复历史版本') const Text('已载入历史版本，保存后生效。'),
                TextField(
                  controller: _text,
                  minLines: 4,
                  maxLines: 12,
                  autofocus: old == null,
                  decoration: InputDecoration(
                    labelText: '记忆内容',
                    alignLabelWithHint: true,
                    border: const OutlineInputBorder(),
                    errorText: empty ? '请填写内容' : null,
                  ),
                ),
                const SizedBox(height: 16),
                Text('剧情时间', style: Theme.of(context).textTheme.titleMedium),
                Wrap(
                  spacing: 10,
                  children: [
                    OutlinedButton.icon(
                      icon: const Icon(Icons.calendar_today_outlined),
                      label: Text(parts.first),
                      onPressed: () async {
                        final t = await _chooseDate(
                          context,
                          shown,
                          withTime: false,
                        );
                        if (t != null && mounted) setState(() => event = t);
                      },
                    ),
                    OutlinedButton.icon(
                      icon: const Icon(Icons.schedule),
                      label: Text(
                        parts.length > 1 ? parts.last.substring(0, 5) : '选择时间',
                      ),
                      onPressed: () async {
                        final t = await _chooseTime(context, dt);
                        if (t != null && mounted) setState(() => event = t);
                      },
                    ),
                  ],
                ),
                Wrap(
                  children: [
                    TextButton(
                      onPressed: () => setState(
                        () => event = DateTime.now().millisecondsSinceEpoch,
                      ),
                      child: const Text('当前时间'),
                    ),
                    TextButton(
                      onPressed: () =>
                          setState(() => event = old?.originalEventAt),
                      child: const Text('恢复原始时间'),
                    ),
                    if (event != null)
                      TextButton(
                        onPressed: () => setState(() => event = null),
                        child: const Text('跟随创建时间'),
                      ),
                  ],
                ),
                const Divider(),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('收藏'),
                  subtitle: const Text('写入 AGENTS.md，长期加入对话提示'),
                  value: pinned,
                  onChanged: (v) => setState(() => pinned = v),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('锁定'),
                  subtitle: const Text('保护原文，跳过整理和自动压缩'),
                  value: locked,
                  onChanged: (v) => setState(() => locked = v),
                ),
                if (old != null && !widget.merge) ...[
                  const Divider(),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.history),
                    title: Text('修改历史（${widget.history.length}）'),
                    subtitle: const Text('仅本机保存最近 20 个版本'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: widget.history.isEmpty ? null : _history,
                  ),
                  Text('${old.sourceName} · 创建于 ${_when(old.createdAt)}'),
                  if (old.updatedAt != null)
                    Text('最后修改于 ${_when(old.updatedAt!)}'),
                ],
                const SizedBox(height: 20),
                FilledButton(
                  onPressed: _save,
                  child: Text(widget.merge ? '确认合并' : '保存记忆'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
