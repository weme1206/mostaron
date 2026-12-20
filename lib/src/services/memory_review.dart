import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../models/models.dart';
import 'memory_helper.dart';

part 'memory_planner.dart';

const List<String> _labels = ['用户', '玩家'];

class _Entry {
  final MemoryItem source;
  String text;
  final bool skipRewrite;
  _Entry(this.source, this.text, this.skipRewrite);
}

class _Proposal {
  final List<MemoryItem> sources;
  final String text;
  final MemoryChange? prior;
  final Set<String> rowIds;
  const _Proposal(this.sources, this.text, this.prior, this.rowIds);
}

/// Each proposal accounts for every source. Only a confirmed plan can remove a row.
class MemoryReview {
  final String owner;
  final String token;
  final List<MemoryItem> before;
  final List<MemoryItem> after;
  final List<MemoryChange> changes;

  /// True when the merge step failed and only the per-entry rewrites were kept.
  final bool mergeFallback;
  ReviewStats? stats;
  Map<String, String> stamps = {};
  String action = 'AI 整理';

  MemoryReview(
    this.owner,
    this.token,
    this.before,
    this.after,
    this.changes, {
    this.mergeFallback = false,
  });

  static Future<MemoryReview> prepare(
    MemoryLens lens,
    String token,
    List<MemoryItem> before,
    MemoryCall call, {
    required bool Function() cancelled,
    required void Function(int done, int total) onProgress,
  }) async {
    final protected = before.where((m) => m.protected).toList();
    final editable = before.where((m) => !m.protected).toList();
    final drafts = <MemoryChange>[];
    final exact = <String, MemoryChange>{};
    final batch = <MemoryItem>[];
    var processed = 0;
    var size = 0;
    var mergeFallback = false;

    Future<void> process() async {
      if (batch.isEmpty) return;
      if (cancelled()) throw const MemoryReviewCancelled();
      final rows = <String, _Entry>{};
      for (var i = 0; i < batch.length; i++) {
        final m = batch[i];
        rows['n${i + 1}'] = _Entry(
          m,
          m.content,
          _alreadyVoiced(m.content, lens.whole),
        );
      }
      final perspective = lens.whole ? '中立第三人称' : '角色第一人称“我”';

      // Step 1: rewrite only entries that are not in the target voice yet.
      // Memories already written in the target voice are never sent for rewriting.
      final pending = <String, _Entry>{
        for (final e in rows.entries)
          if (!e.value.skipRewrite) e.key: e.value,
      };
      if (pending.isNotEmpty) {
        final messages = lens.request(
          '逐条改写下面的旧记忆，只做两件事：'
          '1. 改写成$perspective和自然口吻，用关系称呼或名字代替“用户”“玩家”“对方”等标签；'
          '2. 保留全部事实、细节、时间与语气，不要删减，不要扩写虚构。'
          '每条单独输出，不要合并不同条目，不要改变原有条数。'
          '只输出 JSON 数组，每项形如 {"id":"n1","text":"改写后的这一条记忆"}。'
          '每个 id 必须且只能出现一次，不要输出未列出的 id。',
          {
            '待改写': [
              for (final e in pending.entries)
                {
                  'id': e.key,
                  if (e.value.source.eventAt == null)
                    '记录时间': memoryTime(e.value.source.createdAt)
                  else
                    '剧情时间': memoryTime(e.value.source.time),
                  '原文': e.value.source.content,
                },
            ],
            '只读置顶': memoryContext(protected.where((m) => m.pinned).toList()),
          },
        );
        final texts = await _rewrite(
          messages,
          pending.keys.toSet(),
          call,
          cancelled,
        );
        for (final e in pending.entries) {
          e.value.text = texts[e.key]!;
        }
      }

      // Step 2: merge duplicates/similar entries and mark conflicts only.
      // Rows left out of the answer stay as they are.
      final words = _terms(rows.values.map((e) => e.text).join(' '));
      final ranked = drafts.reversed
          .where((d) => !d.skipped && d.result.content.length <= 1600)
          .map((d) => (d, _terms(d.result.content).intersection(words).length))
          .where((pair) => pair.$2 > 0)
          .toList();
      ranked.sort((a, b) => b.$2.compareTo(a.$2));
      final candidates = <String, MemoryChange>{};
      for (final d in {
        ...ranked.take(8).map((p) => p.$1),
        ...drafts.reversed
            .where((d) => !d.skipped && d.result.content.length <= 1600)
            .take(4),
      }) {
        candidates['r${candidates.length + 1}'] = d;
      }
      final mergeMessages = lens.request(
        '下面是已经改好$perspective的记忆。只做去重合并、冲突标记和顺序整理，不要改写没有重复或冲突的条目，也不改变视角。'
        '默认每条保持独立；只合并确实重复或描述同一事件、同一事实的相似记忆，不要把不同事件、不同时间或不同主题合并成一条摘要。'
        '只输出需要合并或需要标记冲突的条目，每项形如 {"ids":["n1"],"text":"合并或标记后的这一条记忆","ref":null,"conflict":false}；未列出的 id 视为保持原样。'
        'ids 中每个 id 最多出现一次；ref 只能为候选编号或 null，每个候选最多引用一次。'
        '合并时保留全部细节与时间；有冲突时 conflict 为 true，text 保留双方说法。没有可合并或需要标记的，返回 []。',
        {
          '本批': [
            for (final e in rows.entries)
              {
                'id': e.key,
                if (e.value.source.eventAt == null)
                  '记录时间': memoryTime(e.value.source.createdAt)
                else
                  '剧情时间': memoryTime(e.value.source.time),
                '内容': e.value.text,
              },
          ],
          '可合并候选': [
            for (final e in candidates.entries)
              {
                'id': e.key,
                if (e.value.result.eventAt == null)
                  '记录时间': memoryTime(e.value.result.createdAt)
                else
                  '剧情时间': memoryTime(e.value.result.time),
                '内容': e.value.result.content,
              },
          ],
          '只读置顶': memoryContext(protected.where((m) => m.pinned).toList()),
        },
      );
      List<_Proposal>? merged;
      try {
        merged = await _merge(mergeMessages, rows, candidates, call, cancelled);
      } on MemoryReviewCancelled {
        rethrow;
      } catch (_) {
        if (cancelled()) throw const MemoryReviewCancelled();
        merged = null;
      }
      if (cancelled()) throw const MemoryReviewCancelled();

      if (merged == null) {
        // Merge step failed: keep every rewritten entry separately instead of
        // discarding the first-person results or touching stored memories.
        mergeFallback = true;
        for (final e in rows.values) {
          _addDraft(drafts, exact, [e.source], e.text);
        }
      } else {
        for (final p in merged) {
          final prior = p.prior;
          if (prior == null) continue;
          exact.remove(_exactKey(prior.result, prior.result.content));
          drafts.remove(prior);
        }
        final covered = <String>{};
        for (final p in merged) {
          covered.addAll(p.rowIds);
          _addDraft(drafts, exact, p.sources, p.text);
        }
        for (final e in rows.entries) {
          if (covered.contains(e.key)) continue;
          _addDraft(drafts, exact, [e.value.source], e.value.text);
        }
      }
      processed += batch.length;
      onProgress(processed, editable.length);
      batch.clear();
      size = 0;
    }

    for (final m in editable) {
      if (cancelled()) throw const MemoryReviewCancelled();
      if (batch.length >= 8 || size + m.content.length > 7200) await process();
      if (m.content.length > 7200) {
        drafts.add(MemoryChange([m], m, skipped: true));
        onProgress(++processed, editable.length);
        continue;
      }
      batch.add(m);
      size += m.content.length;
    }
    await process();
    drafts.sort((a, b) => _byTime(a.result, b.result));
    final after = [...protected, ...drafts.map((d) => d.result)]..sort(_byTime);
    final changes = drafts
        .where(
          (d) =>
              d.skipped ||
              d.sources.length > 1 ||
              d.result.content != d.sources.single.content,
        )
        .toList();
    return MemoryReview(
      lens.owner,
      token,
      before,
      after,
      changes,
      mergeFallback: mergeFallback,
    );
  }
}

bool _alreadyVoiced(String content, bool whole) {
  // Group-whole memory is always neutral third person: never process its voice.
  if (whole) return true;
  final hasLabel = _labels.any(content.contains);
  return content.contains('我') && !hasLabel;
}

Future<Map<String, String>> _rewrite(
  List<Map<String, dynamic>> messages,
  Set<String> ids,
  MemoryCall call,
  bool Function() cancelled,
) async {
  String? error;
  for (var attempt = 0; attempt < 2; attempt++) {
    final raw = await call(
      attempt == 0
          ? messages
          : [
              ...messages,
              {
                'role': 'user',
                'content': jsonEncode({
                  '上次输出不合格': error,
                  '请重新输出': '覆盖全部待改写 id 的完整 JSON 数组，每项 {"id":"n1","text":"..."}，每个 id 恰好一次，不要合并。',
                }),
              },
            ],
    );
    if (cancelled()) throw const MemoryReviewCancelled();
    try {
      final values = decodeMemoryArray(raw);
      final out = <String, String>{};
      for (final v in values) {
        if (v is! Map || v['id'] is! String || v['text'] is! String) {
          throw const FormatException('改写结果缺少必要字段');
        }
        final id = v['id'] as String;
        final text = (v['text'] as String).trim();
        if (!ids.contains(id)) throw const FormatException('改写结果编号无效');
        if (out.containsKey(id)) throw const FormatException('改写结果编号重复');
        if (!validMemory(text) || text.length > 16000) {
          throw const FormatException('改写结果为空或过长');
        }
        out[id] = text;
      }
      if (out.length != ids.length) throw const FormatException('改写结果遗漏了记忆');
      return out;
    } on FormatException catch (e) {
      error = e.message;
      if (attempt == 1) rethrow;
    }
  }
  throw const FormatException('改写失败');
}

Future<List<_Proposal>> _merge(
  List<Map<String, dynamic>> messages,
  Map<String, _Entry> rows,
  Map<String, MemoryChange> candidates,
  MemoryCall call,
  bool Function() cancelled,
) async {
  String? error;
  for (var attempt = 0; attempt < 2; attempt++) {
    final raw = await call(
      attempt == 0
          ? messages
          : [
              ...messages,
              {
                'role': 'user',
                'content': jsonEncode({
                  '上次输出不合格': error,
                  '请重新输出': '只输出需要合并或标记冲突的条目；未列出的 id 保持原样；没有则返回 []。',
                }),
              },
            ],
    );
    if (cancelled()) throw const MemoryReviewCancelled();
    try {
      return _parseMerge(decodeMemoryArray(raw), rows, candidates);
    } on FormatException catch (e) {
      error = e.message;
      if (attempt == 1) rethrow;
    }
  }
  throw const FormatException('合并失败');
}

List<_Proposal> _parseMerge(
  List<dynamic> values,
  Map<String, _Entry> rows,
  Map<String, MemoryChange> candidates,
) {
  final used = <String>{};
  final refs = <String>{};
  final out = <_Proposal>[];
  for (final v in values) {
    if (v is! Map ||
        v['ids'] is! List ||
        v['text'] is! String ||
        v['conflict'] is! bool) {
      throw const FormatException('整理结果缺少必要字段');
    }
    final ids = v['ids'] as List;
    final text = (v['text'] as String).trim();
    if (ids.isEmpty || !validMemory(text) || text.length > 16000) {
      throw const FormatException('整理结果为空或过长');
    }
    final listed = <_Entry>[];
    final sources = <MemoryItem>[];
    final rowIds = <String>{};
    for (final id in ids) {
      if (id is! String || !rows.containsKey(id) || !used.add(id)) {
        throw const FormatException('记忆编号重复或无效');
      }
      final entry = rows[id]!;
      listed.add(entry);
      sources.add(entry.source);
      rowIds.add(id);
    }
    final ref = v['ref'];
    if (ref != null &&
        (ref is! String || !candidates.containsKey(ref) || !refs.add(ref))) {
      throw const FormatException('候选编号重复或无效');
    }
    final other = candidates[ref];
    if (other != null) sources.addAll(other.sources);
    if (sources.map((m) => m.eventAt).toSet().length > 1) continue;
    final conflict =
        v['conflict'] == true ||
        sources.any((m) => m.content.contains(conflictTag)) ||
        other?.result.content.contains(conflictTag) == true;
    // Preserve both statements even if a model drops a side of the conflict.
    final originals = sources
        .map((m) => m.content.replaceFirst(conflictTag, ''))
        .toSet();
    final finalText = conflict
        ? (originals.every(text.contains)
              ? (text.contains(conflictTag) ? text : '$conflictTag$text')
              : '$conflictTag${originals.join("\n")}')
        : text;
    // Already-voiced entries must stay unchanged unless a conflict is marked.
    if (listed.length == 1 &&
        other == null &&
        listed.single.skipRewrite &&
        !conflict &&
        !finalText.contains(conflictTag)) {
      continue;
    }
    out.add(_Proposal(sources, finalText, other, rowIds));
  }
  return out;
}

void _addDraft(
  List<MemoryChange> drafts,
  Map<String, MemoryChange> exact,
  List<MemoryItem> sources,
  String text,
) {
  final key = _exactKey(sources.first, text);
  final duplicate = exact[key];
  final all = [...sources];
  if (duplicate != null) {
    drafts.remove(duplicate);
    all.addAll(duplicate.sources);
  }
  final change = MemoryChange.rewrite(all, text);
  drafts.add(change);
  exact[key] = change;
}

int _byTime(MemoryItem a, MemoryItem b) {
  final cmp = a.createdAt.compareTo(b.createdAt);
  return cmp != 0 ? cmp : a.id.compareTo(b.id);
}

Set<String> _terms(String source) {
  final terms = <String>{};
  for (final match in RegExp(
    r'[a-z0-9]{2,}|[\u3400-\u9fff]+',
    caseSensitive: false,
  ).allMatches(source.toLowerCase())) {
    final word = match.group(0)!;
    if (word.codeUnitAt(0) < 128) {
      terms.add(word);
    } else {
      for (var i = 0; i + 1 < word.length; i++) {
        terms.add(word.substring(i, i + 2));
      }
    }
  }
  return terms;
}

class MemoryChange {
  final List<MemoryItem> sources;
  final MemoryItem result;
  final bool skipped;
  final bool caution;
  MemoryChange(
    this.sources,
    this.result, {
    this.skipped = false,
    this.caution = false,
  });

  factory MemoryChange.rewrite(List<MemoryItem> sources, String text) {
    sources.sort(_byTime);
    final first = sources.first;
    return MemoryChange(
      sources,
      sources.length == 1
          ? first.copyWith(content: text)
          : MemoryItem(
              id: first.id,
              characterId: first.characterId,
              content: text,
              // Keep the latest source timestamp so deleting a later chat segment cannot leave its facts behind.
              createdAt: sources.last.createdAt,
              eventAt: first.eventAt,
              originalEventAt: first.originalEventAt,
              origin: 'merged',
              summaryOf: {
                for (final m in sources) ...[m.id, ...m.summaryOf],
              }.where((id) => id != first.id).toList(),
            ),
    );
  }
}

class MemoryReviewCancelled implements Exception {
  const MemoryReviewCancelled();
}
