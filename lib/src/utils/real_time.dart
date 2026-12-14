/// 现实时间感知：把真实世界的时钟翻译成角色「能感觉到」的自然语言。
///
/// 纯函数、不依赖 Flutter，方便单测。
/// 开关位置：「设置 → 对话与记忆 → 角色感知现实时间」，
/// 单个角色可在「角色编辑 → 独立设置」里覆盖。
library;

const List<String> _weekdayNames = ['一', '二', '三', '四', '五', '六', '日'];

String _p2(int v) => v.toString().padLeft(2, '0');

/// 星期几：星期一 … 星期日
String weekdayCn(DateTime t) => '星期${_weekdayNames[t.weekday - 1]}';

/// 一天中的时段。用日常说法，模型据此判断「该不该提醒对方睡觉」。
String dayPeriodCn(DateTime t) {
  final h = t.hour;
  if (h < 5) return '凌晨';
  if (h < 7) return '清晨';
  if (h < 9) return '早上';
  if (h < 11) return '上午';
  if (h < 13) return '中午';
  if (h < 17) return '下午';
  if (h < 19) return '傍晚';
  if (h < 23) return '晚上';
  return '深夜';
}

/// 2026年12月14日 星期一 00:41
String dateTimeCn(DateTime t) =>
    '${t.year}年${t.month}月${t.day}日 ${weekdayCn(t)} ${_p2(t.hour)}:${_p2(t.minute)}';

/// 2026-12-14 00:41（紧凑写法，设置页预览用）
String clockCn(DateTime t) =>
    '${t.year}-${_p2(t.month)}-${_p2(t.day)} ${_p2(t.hour)}:${_p2(t.minute)}';

/// 只注入设备本地的现实年月日和时分，不从会话历史推断时间间隔。
String buildRealTimePrompt({DateTime? now}) {
  final t = (now ?? DateTime.now()).toLocal();
  return '### 现实世界时间\n现在是 ${dateTimeCn(t)}（${dayPeriodCn(t)}）。';
}

/// 设置页里的实时预览文案：2026-12-14 00:41 · 星期一 · 凌晨
String previewCn(DateTime t) => '${clockCn(t)} · ${weekdayCn(t)} · ${dayPeriodCn(t)}';
