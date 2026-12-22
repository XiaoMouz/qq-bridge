// QQ 是否真的在线（upstream/health.ts）：插件连着、get_status 说在线，但事件停了——2026-11-22 静默掉线 13 小时的情形。
import { sql } from 'drizzle-orm';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { one, rows } from '../src/db/client.ts';
import { QqHealth, type QqHealthInfo } from '../src/upstream/health.ts';
import { HoleFiller } from '../src/upstream/history.ts';
import { InboxProcessor } from '../src/upstream/inbox.ts';
import { startTestDb, type TestDb } from './helpers/db.ts';
import { FakeQq } from './helpers/fake-qq.ts';
import { createTestAccount, services, textMessage, type TestAccount } from './helpers/fixtures.ts';

let t: TestDb;
beforeAll(async () => {
  t = await startTestDb();
});
afterAll(async () => {
  await t?.stop();
});

const MIN = 60_000;

/** 前 7 天每天 now 之前 spanMs 里均匀地各有 perDay 条事件。 */
async function seedHistory(acc: TestAccount, now: number, perDay: number, spanMs = 20 * MIN) {
  const queue = `health-${acc.qqAccountId}`;
  await t.db.execute(sql`insert into upstream_queues (queue_id, qq_account_id) values (${queue}, ${acc.qqAccountId}) on conflict do nothing`);
  let cursor = 0;
  for (let d = 1; d <= 7; d++) {
    for (let i = 0; i < perDay; i++) {
      const at = new Date(now - d * 24 * 3600_000 - Math.floor(((i + 0.5) * spanMs) / perDay));
      await t.db.execute(sql`insert into upstream_events (queue_id, cursor, qq_account_id, kind, payload, state, received_at)
        values (${queue}, ${++cursor}, ${acc.qqAccountId}, 'message', '{}'::jsonb, 'done', ${at})`);
    }
  }
}

function fakeHub(probe: () => unknown) {
  const calls: { action: string; params: any }[] = [];
  return {
    calls,
    connected: true,
    isConnected() {
      return this.connected;
    },
    async call<T>(_id: number, action: string, params: any): Promise<T> {
      calls.push({ action, params });
      return probe() as T;
    },
  };
}

describe('QqHealth', () => {
  it('flags a silent QQ as suspect, then offline, while the plugin stays connected; recovers when messages flow again', async () => {
    const { ingest } = services(t.db);
    const acc = await createTestAccount(t.db, ingest);
    let now = Date.UTC(2026, 10, 22, 3, 2);
    await seedHistory(acc, now + 70 * MIN, 140, 70 * MIN); // 平时每 20 分钟约 40 条
    const hub = fakeHub(() => ({ status: 10 })); // 探测照常成功：只靠静默判断
    const changes: QqHealthInfo[] = [];
    const health = new QqHealth(t.db, hub, { now: () => now, onChange: (_id, info) => changes.push(info) });
    await health.onConnected(acc.qqAccountId); // 先未确认，马上探测一次，成功才在线

    now += 10 * MIN;
    await health.tick(acc.qqAccountId);
    expect(health.info(acc.qqAccountId).state).toBe('online');
    expect(hub.calls.map((c) => c.params)).toEqual(Array(2).fill({ name: 'nc_get_user_status', params: { user_id: acc.uin } }));

    now += 15 * MIN;
    await health.tick(acc.qqAccountId);
    expect(health.info(acc.qqAccountId)).toMatchObject({ state: 'suspect' });
    expect(health.info(acc.qqAccountId).reason).toContain('25 分钟没收到消息');
    expect(health.canBackfill(acc.qqAccountId)).toBe(false);

    now += 40 * MIN;
    await health.tick(acc.qqAccountId);
    expect(health.info(acc.qqAccountId).state).toBe('offline');

    health.onEvent(acc.qqAccountId, { post_type: 'message' });
    expect(health.info(acc.qqAccountId).state).toBe('online');
    // 起点是库里最后一次收到事件（这里是种下的历史，约一天前），不是连上的 03:02（服务端重启后从库里读）。
    const newest = await one<{ at: Date }>(t.db, sql`select max(received_at) as at from upstream_events where qq_account_id = ${acc.qqAccountId}`);
    expect(health.lastOutage(acc.qqAccountId)).toEqual({ from: new Date(newest.at).getTime(), to: now });
    expect(changes.map((c) => c.state)).toEqual(['online', 'suspect', 'offline', 'online']);
  });

  it('stays quiet at night when there is normally nothing to receive', async () => {
    const { ingest } = services(t.db);
    const acc = await createTestAccount(t.db, ingest);
    let now = Date.UTC(2026, 10, 21, 20, 0);
    await seedHistory(acc, now + 90 * MIN, 4, 90 * MIN);
    const health = new QqHealth(t.db, fakeHub(() => ({ status: 10 })), { now: () => now });
    await health.onConnected(acc.qqAccountId);
    now += 90 * MIN;
    await health.tick(acc.qqAccountId);
    expect(health.info(acc.qqAccountId).state).toBe('online');
  });

  it('goes offline after repeated probe failures and on bot_offline; only a reconnect clears a kick', async () => {
    const { ingest } = services(t.db);
    const acc = await createTestAccount(t.db, ingest);
    let now = Date.now();
    let fail = true;
    const hub = fakeHub(() => {
      if (fail) throw new Error('无法获取用户状态');
      return { status: 10 };
    });
    const health = new QqHealth(t.db, hub, { now: () => now });
    await health.onConnected(acc.qqAccountId);
    expect(health.info(acc.qqAccountId).state).toBe('unconfirmed'); // 连上时的探测失败：一次不算掉线，但也不算在线
    now += 5 * MIN;
    health.onEvent(acc.qqAccountId, { post_type: 'message' });
    await health.tick(acc.qqAccountId);
    expect(health.info(acc.qqAccountId)).toMatchObject({ state: 'offline' });
    health.onEvent(acc.qqAccountId, { post_type: 'message' }); // 积压的事件不能证明在线
    expect(health.info(acc.qqAccountId).state).toBe('offline');
    fail = false;
    now += MIN;
    await health.tick(acc.qqAccountId);
    expect(health.info(acc.qqAccountId).state).toBe('online');

    health.onEvent(acc.qqAccountId, { post_type: 'notice', notice_type: 'bot_offline', tag: '下线通知', message: '你的帐号在另一台设备登录' });
    expect(health.info(acc.qqAccountId)).toMatchObject({ state: 'offline' });
    expect(health.info(acc.qqAccountId).reason).toContain('你的帐号在另一台设备登录');
    health.onEvent(acc.qqAccountId, { post_type: 'message' });
    now += MIN;
    await health.tick(acc.qqAccountId);
    expect(health.info(acc.qqAccountId).state).toBe('offline');
    await health.onConnected(acc.qqAccountId);
    expect(health.info(acc.qqAccountId).state).toBe('online');
  });

  it('suspects a send failure with 1006514 and probes right away', async () => {
    const { ingest } = services(t.db);
    const acc = await createTestAccount(t.db, ingest);
    let fail = false;
    const hub = fakeHub(() => {
      if (fail) throw new Error('timeout');
      return { status: 10 };
    });
    const health = new QqHealth(t.db, hub);
    await health.onConnected(acc.qqAccountId);
    fail = true;
    hub.calls.length = 0;
    health.onSendError(acc.qqAccountId, 'x.send failed: 发生错误 result 1006514 网络连接异常!');
    expect(health.info(acc.qqAccountId).state).toBe('suspect');
    await expect.poll(() => hub.calls.length).toBe(1);
    health.onSendError(acc.qqAccountId, 'peer not found');
    health.onEvent(acc.qqAccountId, { post_type: 'message' });
    expect(health.info(acc.qqAccountId).state).toBe('online');
  });
});

describe('QqHealth after a server restart', () => {
  it('starts the outage from the newest upstream event in the database, not from the reconnect', async () => {
    const { ingest } = services(t.db);
    const acc = await createTestAccount(t.db, ingest);
    const lastAt = Date.UTC(2026, 10, 22, 3, 2, 30);
    const queue = `restart-${acc.qqAccountId}`;
    await t.db.execute(sql`insert into upstream_queues (queue_id, qq_account_id) values (${queue}, ${acc.qqAccountId})`);
    for (const [cursor, at] of [[1, lastAt - 3600_000], [2, lastAt]] as const) {
      await t.db.execute(sql`insert into upstream_events (queue_id, cursor, qq_account_id, kind, payload, state, received_at)
        values (${queue}, ${cursor}, ${acc.qqAccountId}, 'message', '{}'::jsonb, 'done', ${new Date(at)})`);
    }
    let now = Date.UTC(2026, 10, 22, 16, 0);
    let fail = true;
    const health = new QqHealth(t.db, fakeHub(() => {
      if (fail) throw new Error('timeout');
      return { status: 10 };
    }), { now: () => now });
    await health.onConnected(acc.qqAccountId);
    now += MIN;
    await health.tick(acc.qqAccountId);
    expect(health.info(acc.qqAccountId).state).toBe('offline');
    fail = false;
    now += MIN;
    await health.tick(acc.qqAccountId);
    expect(health.lastOutage(acc.qqAccountId)).toEqual({ from: lastAt, to: now });
  });
});

describe('HoleFiller while QQ is not online', () => {
  it('ingests what it gets but does not mark ranges verified, and recheck clears verified ranges after a time', async () => {
    const { ingest } = services(t.db);
    const acc = await createTestAccount(t.db, ingest);
    const qq = new FakeQq(acc.uin);
    // QQ 只给得出 1..10 和 30（掉线时本地缓存里没有 11..29）。
    qq.chat(2, '980001', 30, () => '20002', (seq) => seq > 10 && seq < 30);
    for (const seq of [1, 30]) await ingest.ingestMessage(acc.qqAccountId, textMessage('group', 980001, seq, 20002));
    let online = false;
    const filler = new HoleFiller(t.db, qq, new InboxProcessor(t.db, ingest), null, { sleep: async () => {}, canVerify: () => online });
    const chat = await one<{ id: number }>(t.db, sql`select id from chats where qq_account_id = ${acc.qqAccountId} and peer_id = 980001`);
    const verified = async () =>
      (await one<{ v: string }>(t.db, sql`select verified_ranges::text as v from chats where id = ${chat.id}`)).v;

    expect(await filler.fillHoles(acc.qqAccountId)).toMatchObject({ holes: 0 }); // 不在线：不补
    const target = (await filler.chat(chat.id))!;
    await filler.fetchOlder(target, 29, 1, 28);
    expect(await verified()).toBe('{}');
    expect((await rows(t.db, sql`select seq from messages where chat_id = ${chat.id}`)).length).toBe(11);

    online = true;
    await filler.fetchOlder(target, 29, 1, 28);
    expect(await verified()).not.toBe('{}');
    expect(await filler.holes(acc.qqAccountId, chat.id)).toEqual([]);

    // 重新核对：时间在 seq 10 之后的部分清掉已核对标记，11..29 重新成为缺口。
    const tenth = await one<{ time: Date }>(t.db, sql`select time from messages where chat_id = ${chat.id} and seq = 30`);
    expect(await filler.recheck(acc.qqAccountId, new Date(tenth.time))).toBe(1);
    expect(await filler.holes(acc.qqAccountId, chat.id)).toEqual([{ chatId: chat.id, lower: 11, upper: 30 }]);
  });
});

describe('HoleFiller.recheck', () => {
  it('每个会话从 since 之前最后一条之后清掉已核对标记；since 之后没消息的会话不动', async () => {
    const { ingest } = services(t.db);
    const acc = await createTestAccount(t.db, ingest);
    // 会话 A：seq 1..20，时间 1_800_000_000 + seq；会话 B：只有很早的消息。
    for (let seq = 1; seq <= 20; seq++) await ingest.ingestMessage(acc.qqAccountId, textMessage('group', 980101, seq, 20002));
    for (let seq = 1; seq <= 3; seq++) await ingest.ingestMessage(acc.qqAccountId, textMessage('group', 980102, seq, 20002, { time: 1_700_000_000 + seq }));
    await t.db.execute(sql`update chats set verified_ranges = '{[1,100)}' where qq_account_id = ${acc.qqAccountId}`);
    const filler = new HoleFiller(t.db, new FakeQq(acc.uin), new InboxProcessor(t.db, ingest), null, { sleep: async () => {} });

    expect(await filler.recheck(acc.qqAccountId, new Date((1_800_000_000 + 10.5) * 1000))).toBe(1);
    const ranges = await rows<{ peer_id: number; v: string }>(
      t.db,
      sql`select peer_id, verified_ranges::text as v from chats where qq_account_id = ${acc.qqAccountId} order by peer_id`,
    );
    expect(ranges).toEqual([
      { peer_id: 980101, v: '{[1,11)}' },
      { peer_id: 980102, v: '{[1,100)}' },
    ]);
    // 再来一次：已经清过，没有会话再变。
    expect(await filler.recheck(acc.qqAccountId, new Date((1_800_000_000 + 10.5) * 1000))).toBe(0);

    // since 之前没有消息：从 since 之后 seq 最小的清起，时间和 seq 乱序也一样（seq 5 的时间比 seq 7 晚）。
    for (const [seq, time] of [[5, 1_900_000_050], [7, 1_900_000_010], [9, 1_900_000_090]] as const) {
      await ingest.ingestMessage(acc.qqAccountId, textMessage('group', 980103, seq, 20002, { time }));
    }
    await t.db.execute(sql`update chats set verified_ranges = '{[1,100)}' where qq_account_id = ${acc.qqAccountId} and peer_id = 980103`);
    expect(await filler.recheck(acc.qqAccountId, new Date(1_899_000_000 * 1000))).toBe(1);
    expect(
      (await one<{ v: string }>(t.db, sql`select verified_ranges::text as v from chats where qq_account_id = ${acc.qqAccountId} and peer_id = 980103`)).v,
    ).toBe('{[1,5)}'); // 按时间取最早一条会是 seq 7，留下 5、6 不重新核对
  });
});
