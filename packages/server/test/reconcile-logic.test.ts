// 对账里不碰数据库的部分（reconcile.ts）。
import { describe, expect, it } from 'vitest';
import { mergeRunOptions } from '../src/upstream/reconcile.ts';

describe('mergeRunOptions', () => {
  it('任何一次是完整对账就不跳过最近的会话', () => {
    expect(mergeRunOptions({}, { delayMs: 0, skipRecentMs: 120_000 })).toEqual({});
    expect(mergeRunOptions({ skipRecentMs: 120_000 }, { delayMs: 0 })).toEqual({});
  });

  it('都跳过时取更小的 skipRecentMs', () => {
    expect(mergeRunOptions({ skipRecentMs: 120_000 }, { skipRecentMs: 60_000 })).toEqual({ skipRecentMs: 60_000 });
    expect(mergeRunOptions({ skipRecentMs: 60_000 }, { skipRecentMs: 120_000 })).toEqual({ skipRecentMs: 60_000 });
  });
});
