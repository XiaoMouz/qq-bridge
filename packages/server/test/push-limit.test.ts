// 「QQ 已掉线」推送限频（push/notifier.ts）。
import { describe, expect, it } from 'vitest';
import { OfflineNoticeLimiter } from '../src/push/notifier.ts';

const MIN = 60_000;
const t0 = Date.UTC(2026, 11, 22, 10);

describe('OfflineNoticeLimiter', () => {
  it('同一个 QQ 号、同一类原因一小时最多一次，各号分开算', () => {
    const limiter = new OfflineNoticeLimiter();
    expect(limiter.take(1, 'probe', t0)).toBe(true);
    limiter.online(1, t0 + 3 * MIN); // 探测成功一次又回在线
    expect(limiter.take(1, 'probe', t0 + 5 * MIN)).toBe(false); // 几分钟后又翻成掉线
    expect(limiter.take(2, 'probe', t0 + 5 * MIN)).toBe(true);
    expect(limiter.take(1, 'probe', t0 + 59 * MIN)).toBe(false);
    expect(limiter.take(1, 'probe', t0 + 60 * MIN)).toBe(true);
    expect(limiter.take(1, 'probe', t0 + 61 * MIN)).toBe(false);
  });

  it('真被踢不受限：静默误报推过之后半小时被踢，照推', () => {
    const limiter = new OfflineNoticeLimiter();
    expect(limiter.take(1, 'silence', t0)).toBe(true);
    expect(limiter.take(1, 'kicked', t0 + 30 * MIN)).toBe(true);
    expect(limiter.take(1, 'kicked', t0 + 35 * MIN)).toBe(true); // 被踢每次都推（重连后才可能再被踢）
  });

  it('原因和上次推的不同时照推', () => {
    const limiter = new OfflineNoticeLimiter();
    expect(limiter.take(1, 'probe', t0)).toBe(true);
    expect(limiter.take(1, 'silence', t0 + 10 * MIN)).toBe(true);
    expect(limiter.take(1, 'silence', t0 + 20 * MIN)).toBe(false);
  });

  it('推过之后稳定在线了 10 分钟，再掉线算新的一次', () => {
    const limiter = new OfflineNoticeLimiter();
    expect(limiter.take(1, 'probe', t0)).toBe(true);
    limiter.online(1, t0 + 5 * MIN);
    expect(limiter.take(1, 'probe', t0 + 14 * MIN)).toBe(false); // 只在线了 9 分钟：还是来回翻
    limiter.online(1, t0 + 20 * MIN);
    expect(limiter.take(1, 'probe', t0 + 30 * MIN)).toBe(true);
  });
});
