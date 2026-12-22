// 「QQ 已掉线」推送限频（push/notifier.ts）。
import { describe, expect, it } from 'vitest';
import { OfflineNoticeLimiter } from '../src/push/notifier.ts';

describe('OfflineNoticeLimiter', () => {
  it('同一个 QQ 号一小时最多一次，各号分开算', () => {
    const limiter = new OfflineNoticeLimiter();
    const t0 = Date.UTC(2026, 11, 22, 10);
    expect(limiter.take(1, t0)).toBe(true);
    expect(limiter.take(1, t0 + 5 * 60_000)).toBe(false); // 几分钟后又翻成掉线
    expect(limiter.take(2, t0 + 5 * 60_000)).toBe(true);
    expect(limiter.take(1, t0 + 59 * 60_000)).toBe(false);
    expect(limiter.take(1, t0 + 60 * 60_000)).toBe(true);
    expect(limiter.take(1, t0 + 61 * 60_000)).toBe(false);
  });
});
