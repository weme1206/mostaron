import 'package:flutter_test/flutter_test.dart';
import 'package:mostaron/src/utils/real_time.dart';

void main() {
  test('本地现实时间精确到分钟，只有事实', () {
    expect(buildRealTimePrompt(now: DateTime(2026, 12, 14, 0, 41)),
        '### 现实世界时间\n现在是 2026年12月14日 星期一 00:41（凌晨）。');
  });

  test('午夜跨日、星期和小时补零', () {
    final midnight = DateTime(2026, 12, 13, 23, 59).add(const Duration(minutes: 1));
    expect(dateTimeCn(midnight), '2026年12月14日 星期一 00:00');
    expect(previewCn(midnight), '2026-12-14 00:00 · 星期一 · 凌晨');
  });

  test('同一时刻传 UTC 与本地，注入结果相同', () {
    final local = DateTime(2026, 12, 14, 21, 5);
    expect(buildRealTimePrompt(now: local.toUtc()), buildRealTimePrompt(now: local));
  });

  test('时段边界', () {
    expect(dayPeriodCn(DateTime(2026, 12, 14, 4, 59)), '凌晨');
    expect(dayPeriodCn(DateTime(2026, 12, 14, 5)), '清晨');
    expect(dayPeriodCn(DateTime(2026, 12, 14, 10, 59)), '上午');
    expect(dayPeriodCn(DateTime(2026, 12, 14, 11)), '中午');
    expect(dayPeriodCn(DateTime(2026, 12, 14, 23)), '深夜');
  });
}
