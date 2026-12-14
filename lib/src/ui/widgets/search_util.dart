import 'package:flutter/material.dart';
import '../../utils/action_text.dart';

/// 查找聊天记录的通用工具：关键词高亮 + 命中词省略。
class SearchUtil {
  /// 构建高亮 [InlineSpan]：命中词显示为主题色，其余正常；用于结果行。
  static List<InlineSpan> highlight(String content, String query, Color hitColor, double scale,
      {Color? normalColor}) {
    final segments = parseActionText(content, isUser: false);
    final words = query.toLowerCase().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
    final result = <InlineSpan>[];
    for (final seg in segments) {
      final base = TextStyle(fontSize: 14 * scale, color: normalColor);
      if (seg.isAction) {
        result.add(TextSpan(
          text: seg.text,
          style: base.copyWith(fontStyle: FontStyle.italic, color: hitColor.withValues(alpha: 0.7)),
        ));
        continue;
      }
      result.addAll(_colorWords(seg.text, words, hitColor, base));
    }
    return result;
  }

  /// 结果行的完整渲染：先按词高亮，再围绕**所有**命中词省略（尽量覆盖全部命中词）。
  ///
  /// 与旧的"先 ellipsizeAround 截字符串、再 highlight"不同，这里：
  /// 1. 在原始内容上定位出**每一个**命中词的起止区间；
  /// 2. 取"最早命中"到"最晚命中"作为必须保留的区间，尽量整体放进窗口；
  ///    跨度超过窗口时，以第一个命中词为锚、省略中间；
  /// 3. 让命中词尽量贴近窗口开头（前导只保留少量上文），确保落在前两行可见区。
  ///
  /// 渲染走 [_colorWords] 纯文本高亮，**不经过 parseActionText**：结果卡片是纯文本预览，
  /// 不需要把 `(动作)` 渲染成斜体，走动作解析反而会把括号剥掉、导致括号后内容被吞。
  static List<InlineSpan> resultLine(String content, String query, Color hitColor, double scale,
      {Color? normalColor, int maxLen = 60, int leadKeep = 12}) {
    final words = query
        .trim()
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .toList();
    final base = TextStyle(fontSize: 14 * scale, color: normalColor);
    if (words.isEmpty) {
      // 无关键词：退回从开头截断，正常渲染
      return _colorWords(_truncate(content, maxLen), words, hitColor, base);
    }

    final lower = content.toLowerCase();
    // 收集所有命中区间（可能同一个词出现多次，都算）
    final hits = <int>[];
    for (final w in words) {
      int from = 0;
      while (true) {
        final i = lower.indexOf(w, from);
        if (i < 0) break;
        hits.add(i);
        from = i + w.length;
      }
    }
    if (hits.isEmpty) {
      return _colorWords(_truncate(content, maxLen), words, hitColor, base);
    }
    hits.sort();
    final first = hits.first;

    // 以第一个命中词为锚，前导只留少量上文，让命中词尽量靠前、落在前两行可见区。
    // 窗口长度 maxLen；若命中词跨度超过窗口，则省略后面的词（策略 b：装不下以第一个词为锚）。
    int start = first - leadKeep;
    if (start < 0) start = 0;
    int end = start + maxLen;
    if (end > content.length) end = content.length;

    final window = content.substring(start, end);
    final head = start > 0 ? '…' : '';
    final tail = end < content.length ? '…' : '';
    return _colorWords('$head$window$tail', words, hitColor, base);
  }

  /// 从开头截断并补省略号（无命中词时的兜底）。
  static String _truncate(String content, int maxLen) {
    if (content.length <= maxLen) return content;
    return '${content.substring(0, maxLen)}…';
  }

  static List<TextSpan> _colorWords(String text, List<String> words, Color hit, TextStyle base) {
    final lower = text.toLowerCase();
    final spans = <TextSpan>[];
    int pos = 0;
    while (pos < text.length) {
      int bestIdx = -1;
      int bestLen = 0;
      for (final w in words) {
        final idx = lower.indexOf(w, pos);
        if (idx >= 0 && (bestIdx == -1 || idx < bestIdx)) {
          bestIdx = idx;
          bestLen = w.length;
        }
      }
      if (bestIdx == -1) {
        spans.add(TextSpan(text: text.substring(pos), style: base));
        break;
      }
      if (bestIdx > pos) {
        spans.add(TextSpan(text: text.substring(pos, bestIdx), style: base));
      }
      spans.add(TextSpan(
        text: text.substring(bestIdx, bestIdx + bestLen),
        style: base.copyWith(color: hit, fontWeight: FontWeight.w600),
      ));
      pos = bestIdx + bestLen;
    }
    return spans;
  }
}
