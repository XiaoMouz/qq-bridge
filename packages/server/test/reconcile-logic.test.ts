// 对账里不碰数据库的部分（reconcile.ts）。
import type { SQL } from 'drizzle-orm';
import { PgDialect } from 'drizzle-orm/pg-core';
import { describe, expect, it, vi } from 'vitest';
import type { Db } from '../src/db/client.ts';
import { mergeRunOptions, Reconciler } from '../src/upstream/reconcile.ts';
import { el, raw } from './helpers/napcat.ts';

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

function fakeReconcile(opts: { canBackfill?: () => boolean; onFetch?: () => void } = {}) {
  const dialect = new PgDialect();
  const db = {
    async execute(query: SQL) {
      const text = dialect.sqlToQuery(query).sql;
      if (/select uin from qq_accounts/.test(text)) return { rows: [{ uin: 10001 }] };
      if (/select top_seq from chats/.test(text)) return { rows: [{ top_seq: 10 }] };
      if (/select id from chats/.test(text)) return { rows: [{ id: 5 }] };
      throw new Error(`unexpected query ${text}`);
    },
  } as unknown as Db;
  const state = { latestSeq: 30 };
  const calls: string[] = [];
  const hub = {
    async call<T>(_id: number, action: string): Promise<T> {
      calls.push(action);
      if (action !== 'x.recent_contacts') throw new Error(action);
      return [{ chatType: 2, peerUid: '900', peerUin: '900', latest: raw({ chatType: 2, peer: '900', seq: state.latestSeq, sender: '20002', elements: [el.text('x')] }) }] as T;
    },
  };
  const inbox = { applyAction: vi.fn(async () => ({ state: 'ignored' as const, reason: 'test' })) };
  const fetches: [number, number, number][] = [];
  const history = {
    chat: async (id: number) => ({ id, qqAccountId: 1, selfUin: 10001, scene: 'group' as const, peerId: 900 }),
    fetchOlder: async (_chat: unknown, from: number, stopAt: number, budget: number) => {
      fetches.push([from, stopAt, budget]);
      opts.onFetch?.();
      return { messages: 0, failed: 0, requests: 1, exhausted: false };
    },
  };
  const reconciler = new Reconciler(db, hub, inbox, history, {
    sleep: async () => {},
    ...(opts.canBackfill ? { canBackfill: opts.canBackfill } : {}),
  });
  return { reconciler, fetches, calls, state };
}

describe('Reconciler: QQ 最新一条没变就不重复拉同一段', () => {
  it('最新一条入库被忽略、top_seq 不推进时，下一轮不再 fetchOlder；最新一条变了或重连后照常', async () => {
    const { reconciler, fetches, state } = fakeReconcile();
    await reconciler.run(1);
    await reconciler.run(1);
    expect(fetches).toEqual([[29, 10, 19]]);
    state.latestSeq = 31;
    await reconciler.run(1);
    expect(fetches).toHaveLength(2);
    reconciler.forget(1);
    await reconciler.run(1);
    expect(fetches).toHaveLength(3);
  });

  it('QQ 不在线时整轮跳过，不问 QQ、不记已处理', async () => {
    let online = false;
    const { reconciler, fetches, calls } = fakeReconcile({ canBackfill: () => online });
    expect(await reconciler.run(1)).toEqual({ contacts: 0, warmedChats: 0, gapFilledChats: 0, messages: 0, errors: 0 });
    expect(calls).toEqual([]);
    online = true;
    await reconciler.run(1);
    expect(fetches).toHaveLength(1);
  });

  it('拉的过程中掉线：这次不记已处理，恢复后同一个最新一条照常再拉', async () => {
    let online = true;
    const { reconciler, fetches } = fakeReconcile({ canBackfill: () => online, onFetch: () => (online = false) });
    await reconciler.run(1);
    expect(fetches).toHaveLength(1);
    online = true;
    await reconciler.run(1);
    expect(fetches).toHaveLength(2);
  });
});
