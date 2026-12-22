// upstream/index.ts 的装配：连上之后要等 QqHealth 探测确认在线才对账（不连数据库：假的 db 只回答要用到的几条查询）。
import { PgDialect } from 'drizzle-orm/pg-core';
import type { SQL } from 'drizzle-orm';
import pino from 'pino';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { Db } from '../src/db/client.ts';
import type { IngestService } from '../src/ingest/service.ts';
import { createUpstream } from '../src/upstream/index.ts';

const QQ = 7;
const dialect = new PgDialect();

function fakeDb(): Db {
  return {
    async execute(query: SQL) {
      const text = dialect.sqlToQuery(query).sql;
      if (/select uin from qq_accounts/.test(text)) return { rows: [{ uin: 10001 }] };
      return { rows: [] };
    },
  } as unknown as Db;
}

function setup(probeOk: () => boolean) {
  const up = createUpstream(fakeDb(), {} as IngestService, pino({ level: 'silent' }), {
    token: 't'.repeat(40),
    warmMessages: 0,
    backfillIntervalMs: 200,
    inboxRetentionDays: 30,
  });
  const actions: string[] = [];
  up.hub.isConnected = () => true;
  up.hub.call = (async (_id: number, action: string, params: { name?: string }) => {
    actions.push(action === 'ob11' ? String(params.name) : action);
    if (action === 'ob11') {
      if (!probeOk()) throw new Error('timeout');
      return { status: 10 };
    }
    if (action === 'x.recent_contacts') return [];
    throw new Error(`unexpected ${action}`);
  }) as typeof up.hub.call;
  const connect = () => up.hub.onConnected!({ qqAccountId: QQ, uin: 10001, queueId: 'q', connectedAt: new Date() });
  return { up, actions, connect };
}

afterEach(() => {
  vi.useRealTimers();
});

describe('upstream wiring: 连上后先确认再对账', () => {
  it('探测成功后才对账（等 3 秒），60 秒后再对一次', async () => {
    vi.useFakeTimers();
    const { up, actions, connect } = setup(() => true);
    connect();
    expect(up.health.canBackfill(QQ)).toBe(false);
    await vi.advanceTimersByTimeAsync(0);
    expect(up.health.info(QQ).state).toBe('online');
    expect(actions).toEqual(['nc_get_user_status']);
    await vi.advanceTimersByTimeAsync(3000);
    expect(actions).toEqual(['nc_get_user_status', 'x.recent_contacts']);
    await vi.advanceTimersByTimeAsync(60_000);
    expect(actions.filter((a) => a === 'x.recent_contacts')).toHaveLength(2);
    await up.stop();
  });

  it('探测失败时不对账；之后探测成功（tick）才对账', async () => {
    vi.useFakeTimers();
    let ok = false;
    const { up, actions, connect } = setup(() => ok);
    connect();
    await vi.advanceTimersByTimeAsync(70_000);
    expect(up.health.info(QQ).state).toBe('unconfirmed');
    expect(actions).toEqual(['nc_get_user_status']);
    ok = true;
    await up.health.tick(QQ);
    expect(up.health.info(QQ).state).toBe('online');
    await vi.advanceTimersByTimeAsync(3000);
    expect(actions).toContain('x.recent_contacts');
    await up.stop();
  });
});
