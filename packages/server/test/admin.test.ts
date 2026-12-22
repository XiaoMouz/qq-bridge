// 管理：深度归档（从第一条补起、排在普通缺口之后）、存档完整性列表、NapCat WebUI 扫码登录中转。
import http from 'node:http';
import type { AddressInfo } from 'node:net';
import { createHash } from 'node:crypto';
import { sql } from 'drizzle-orm';
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest';
import { one } from '../src/db/client.ts';
import { NapcatWebUi } from '../src/admin/napcat-webui.ts';
import { AdminService } from '../src/admin/service.ts';
import { CallService } from '../src/calls/service.ts';
import { MediaService } from '../src/media/service.ts';
import { LocalFsBackend } from '../src/media/store.ts';
import { HoleFiller } from '../src/upstream/history.ts';
import { InboxProcessor } from '../src/upstream/inbox.ts';
import { startTestDb, type TestDb } from './helpers/db.ts';
import { FakeQq } from './helpers/fake-qq.ts';
import { createTestAccount, services, textMessage } from './helpers/fixtures.ts';

let t: TestDb;
beforeAll(async () => {
  t = await startTestDb();
});
afterAll(async () => {
  await t?.stop();
});

describe('deep archive and archive status', () => {
  it('reports QQ health and archive advice from QqHealth instead of the plugin connection alone', async () => {
    const { ingest } = services(t.db);
    const acc = await createTestAccount(t.db, ingest);
    let connected = true;
    let info: { state: 'online' | 'unconfirmed' | 'suspect' | 'offline'; reason: string; since: number } = { state: 'online', reason: '', since: 0 };
    let outage: { from: number; to: number } | null = null;
    let missing = 0;
    const hub = {
      async call<T>(): Promise<T> { return {} as T; },
      isConnected: () => connected,
      connections: () => connected ? [{ qqAccountId: acc.qqAccountId, uin: acc.uin, queueId: 'status-test', connectedAt: new Date() }] : [],
    };
    const history = {
      holes: async () => (missing ? [{ chatId: 1, lower: 10, upper: 10 + missing }] : []),
      schedule() {},
      isRunning: () => false,
      lastReport: () => null,
      recheck: vi.fn(async () => 3),
    };
    const reconciler = { schedule: vi.fn(), isRunning: () => false };
    const admin = new AdminService(t.db, {
      upstream: () => hub,
      history: () => history,
      health: () => ({ info: () => info, lastOutage: () => outage }),
      reconciler: () => reconciler,
      calls: () => new CallService(t.db, ingest, null, null, null),
      media: new MediaService(t.db, new LocalFsBackend('/tmp/qqbridge-admin-unused')),
    });
    const status = async () => admin.status(acc.accountId);

    expect((await status()).qq[0]).toMatchObject({ connected: true, health: 'online' });
    expect((await status()).archive).toMatchObject({ advice: 'none' });

    // 刚连上、还没探测确认：按疑似给客户端，存档建议等待。
    info = { state: 'unconfirmed', reason: '刚连上，正在确认 QQ 是否在线', since: Date.now() };
    expect((await status()).qq[0]).toMatchObject({ connected: true, health: 'unconfirmed' });
    expect((await status()).archive.advice).toBe('wait');

    // 疑似掉线：还算连着（不弹登录），但建议先重新登录。
    info = { state: 'suspect', reason: '已 25 分钟没收到消息', since: Date.now() };
    expect((await status()).qq[0]).toMatchObject({ connected: true, health: 'suspect', healthReason: '已 25 分钟没收到消息' });
    expect((await status()).archive.advice).toBe('relogin');

    // 插件连着、QQ 判为掉线：connected = false，客户端显示登录入口。
    info = { state: 'offline', reason: '连续 2 次连不上 QQ 服务器', since: Date.now() };
    expect((await status()).qq[0]).toMatchObject({ connected: false, health: 'offline' });

    // 恢复后有缺口：建议立即补齐。
    info = { state: 'online', reason: '', since: Date.now() };
    missing = 5;
    expect((await status()).archive).toMatchObject({ advice: 'fill_now', missingSeqs: 5 });

    // 补完了、刚掉过线：建议重新核对那段时间。
    missing = 0;
    outage = { from: Date.now() - 3600_000, to: Date.now() - 60_000 };
    const recheck = (await status()).archive;
    expect(recheck).toMatchObject({ advice: 'recheck' });
    expect(recheck.recheckSince?.getTime()).toBe(outage.from);
    expect(await admin.recheckArchive(acc.accountId, recheck.recheckSince)).toBe(3);
    expect(history.recheck).toHaveBeenCalledWith(acc.qqAccountId, recheck.recheckSince);
    expect(reconciler.schedule).toHaveBeenCalledWith(acc.qqAccountId, { delayMs: 0 });

    connected = false;
    expect((await status()).qq[0]).toMatchObject({ connected: false, health: 'disconnected' });
  });

  it('reports the newest receive time and actionable counts without mixing accounts or old ignored events', async () => {
    const { ingest } = services(t.db);
    const acc = await createTestAccount(t.db, ingest);
    const other = await createTestAccount(t.db, ingest);
    const empty = await createTestAccount(t.db, ingest);
    const latest = new Date(Date.now() - 60_000);
    const old = new Date(Date.now() - 3 * 24 * 3600_000);
    for (const a of [acc, other]) {
      await t.db.execute(sql`insert into upstream_queues (queue_id, qq_account_id) values (${`status-${a.qqAccountId}`}, ${a.qqAccountId})`);
    }
    const events = [
      ['pending', old],
      ['failed', old],
      ['ignored', latest],
      ['done', latest],
      ['ignored', old],
      ['done', old], // id 最大的事件并非接收时间最新的事件。
    ] as const;
    for (const [i, [state, at]] of events.entries()) {
      await t.db.execute(sql`insert into upstream_events (queue_id, cursor, qq_account_id, kind, payload, state, received_at)
        values (${`status-${acc.qqAccountId}`}, ${i + 1}, ${acc.qqAccountId}, 'test', '{}'::jsonb, ${state}, ${at})`);
    }
    await t.db.execute(sql`insert into upstream_events (queue_id, cursor, qq_account_id, kind, payload, state, received_at)
      values (${`status-${other.qqAccountId}`}, 1, ${other.qqAccountId}, 'test', '{}'::jsonb, 'pending', now())`);
    for (const a of [acc, other]) {
      const { chatId } = await ingest.ingestMessage(a.qqAccountId, textMessage('group', 970098, 1, 20002));
      for (const state of ['pending', 'failed', 'expired', 'stored', 'on_demand', 'fetching']) {
        await t.db.execute(sql`insert into media_refs (chat_id, ordinal, role, kind, fetch_state, time)
          values (${chatId}, 0, 'original', 'image', ${state}, now())`);
      }
    }
    const admin = new AdminService(t.db, {
      upstream: () => null,
      history: () => null,
      calls: () => new CallService(t.db, ingest, null, null, null),
      media: new MediaService(t.db, new LocalFsBackend('/tmp/qqbridge-admin-unused')),
    });
    const status = await admin.status(acc.accountId);
    expect(status.inbox).toEqual({ pending: 1, failed: 1, ignored24h: 1 });
    expect(status.media).toEqual({ pending: 1, failed: 1, expired: 1 });
    expect(status.qq).toHaveLength(1);
    expect(status.qq[0]!.lastEventAt).toEqual(latest);
    const noEvents = await admin.status(empty.accountId);
    expect(noEvents.inbox).toEqual({ pending: 0, failed: 0, ignored24h: 0 });
    expect(noEvents.media).toEqual({ pending: 0, failed: 0, expired: 0 });
    expect(noEvents.qq[0]!.lastEventAt).toBeNull();
  });

  it('shares overlapping status requests without blocking message writes and retries failed statistics', async () => {
    const { ingest } = services(t.db);
    const acc = await createTestAccount(t.db, ingest);
    let release!: () => void;
    const gate = new Promise<void>((resolve) => { release = resolve; });
    const holes = vi.fn(async () => { await gate; return []; });
    const admin = new AdminService(t.db, {
      upstream: () => null,
      history: () => ({ holes, schedule() {}, isRunning: () => false, lastReport: () => null, recheck: async () => 0 }),
      calls: () => new CallService(t.db, ingest, null, null, null),
      media: new MediaService(t.db, new LocalFsBackend('/tmp/qqbridge-admin-unused')),
    });
    const requests = Array.from({ length: 12 }, () => admin.status(acc.accountId));
    try {
      await vi.waitFor(() => expect(holes).toHaveBeenCalledTimes(1));
      await ingest.ingestMessage(acc.qqAccountId, textMessage('group', 970099, 1, 20002));
    } finally {
      release();
    }
    const statuses = await Promise.all(requests);
    expect(statuses).toHaveLength(12);
    expect(holes).toHaveBeenCalledTimes(1);
    holes.mockRejectedValueOnce(new Error('temporary statistics failure'));
    await expect(admin.status(acc.accountId)).rejects.toThrow('temporary statistics failure');
    await expect(admin.status(acc.accountId)).resolves.toMatchObject({ inbox: { pending: 0 } });
    expect(holes).toHaveBeenCalledTimes(3);
  });

  it('fills history from the very first message after ordinary holes, then reports it complete', async () => {
    const { ingest } = services(t.db);
    const acc = await createTestAccount(t.db, ingest);
    const qq = new FakeQq(acc.uin);
    qq.chat(2, '970001', 120, () => '20002');
    for (const seq of [80, 81, 100, 120]) await ingest.ingestMessage(acc.qqAccountId, textMessage('group', 970001, seq, 20002));
    const filler = new HoleFiller(t.db, qq, new InboxProcessor(t.db, ingest), null, { sleep: async () => {} });
    const hub = Object.assign(qq, { isConnected: () => true, connections: () => [] });
    const admin = new AdminService(t.db, {
      upstream: () => hub,
      history: () => filler,
      calls: () => new CallService(t.db, ingest, null, null, null),
      media: new MediaService(t.db, new LocalFsBackend('/tmp/qqbridge-admin-unused')),
    });
    const chatId = (await one<{ id: number }>(t.db, sql`select id from chats where qq_account_id = ${acc.qqAccountId} and peer_id = 970001`)).id;

    let status = (await admin.archiveStatus(acc.accountId, 10)).find((c) => c.chatId === chatId)!;
    expect(status).toMatchObject({ earliestSeq: 80, topSeq: 120, holes: 2, missingSeqs: 37, deepArchive: false, historyComplete: false });

    expect(await admin.setDeepArchive(acc.accountId, chatId, true)).toBe(true);
    const holes = await filler.holes(acc.qqAccountId, chatId);
    expect(holes.find((h) => h.deep)).toMatchObject({ lower: 1, upper: 80 });

    await filler.idle(); // setDeepArchive 已经安排了一轮
    await filler.fillHoles(acc.qqAccountId); // 再跑一轮：最早一条之前拿到空页，确认到头
    status = (await admin.archiveStatus(acc.accountId, 10)).find((c) => c.chatId === chatId)!;
    expect(status).toMatchObject({ earliestSeq: 1, holes: 0, missingSeqs: 0, deepArchive: true, historyComplete: true });

    const other = await createTestAccount(t.db, ingest);
    expect(await admin.setDeepArchive(other.accountId, chatId, true)).toBe(false); // 别人的会话
  });
});

describe('NapCat WebUI relay', () => {
  it('logs in with the token hash, reports the QR code and renews the credential when it expires', async () => {
    const token = 'webui-token-123';
    let issued = 0;
    let valid = '';
    let qrcode = 'https://txz.qq.com/p?k=old';
    const server = http.createServer((req, res) => {
      let body = '';
      req.on('data', (c) => (body += c));
      req.on('end', () => {
        const send = (data: unknown, code = 0, status = 200) => {
          res.writeHead(status, { 'content-type': 'application/json' });
          res.end(JSON.stringify({ code, message: code ? 'Unauthorized' : 'success', data }));
        };
        if (req.url === '/api/auth/login') {
          const ok = JSON.parse(body).hash === createHash('sha256').update(`${token}.napcat`).digest('hex');
          if (!ok) return send(null, -1);
          valid = `cred-${++issued}`;
          return send({ Credential: valid });
        }
        if (req.headers.authorization !== `Bearer ${valid}`) return send(null, -1, 401);
        if (req.url === '/api/QQLogin/CheckLoginStatus') return send({ isLogin: false, isOffline: false, loginPhase: 'qrcode', qrcodeurl: qrcode });
        if (req.url === '/api/QQLogin/RefreshQRcode') {
          qrcode = 'https://txz.qq.com/p?k=new';
          return send(null);
        }
        send(null, -1, 404);
      });
    });
    await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
    try {
      const webui = new NapcatWebUi(`http://127.0.0.1:${(server.address() as AddressInfo).port}`, token);
      expect(await webui.loginState()).toEqual({ loggedIn: false, offline: false, phase: 'qrcode', qrcodeUrl: 'https://txz.qq.com/p?k=old', error: '' });
      valid = 'rotated'; // 服务端那边凭据失效：自动重新登录一次
      expect(await webui.refreshQrcode()).toBe('https://txz.qq.com/p?k=new');
      expect(issued).toBe(2);
    } finally {
      server.close();
    }
  });
});
