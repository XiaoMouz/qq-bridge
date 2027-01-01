// 进度帧：真实的插件客户端 ⇄ 服务端接入点（不连数据库，握手要的两次查询由测试给出）。
import fs from 'node:fs';
import type { AddressInfo } from 'node:net';
import os from 'node:os';
import path from 'node:path';
import Fastify, { type FastifyInstance } from 'fastify';
import pino from 'pino';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { UpstreamLink } from '../../napcat-plugin-qqbridge/src/upstream/link.ts';
import { UpstreamQueue } from '../../napcat-plugin-qqbridge/src/upstream/queue.ts';
import { UPSTREAM_PATH, UpstreamHub, UpstreamTimeoutError, type UpstreamProgress } from '../src/upstream/hub.ts';

const TOKEN = 't'.repeat(40);
const QQ = 7;
let dir: string;
let app: FastifyInstance;
let hub: UpstreamHub;
let link: UpstreamLink;
let queue: UpstreamQueue;
let got: { qq: number; p: UpstreamProgress }[];
let finish: () => void;

beforeEach(async () => {
  dir = fs.mkdtempSync(path.join(os.tmpdir(), 'qqbridge-progress-'));
  got = [];
  const db = { execute: async () => ({ rows: [{ last_cursor: 0, qq_account_id: QQ }] }) };
  const ingest = { registerQqAccount: async () => QQ };
  hub = new UpstreamHub(db as never, ingest as never, { token: TOKEN, resolveAccount: async () => 1, logger: pino({ level: 'silent' }) });
  hub.onProgress = (qq, p) => got.push({ qq, p });
  app = Fastify();
  await hub.register(app);
  await app.listen({ host: '127.0.0.1', port: 0 });
  queue = UpstreamQueue.open(dir);
  const logger = { log: vi.fn(), info: vi.fn(), warn: vi.fn(), error: vi.fn() };
  link = new UpstreamLink({
    url: `ws://127.0.0.1:${(app.server.address() as AddressInfo).port}${UPSTREAM_PATH}`,
    token: TOKEN,
    queue,
    hello: async () => ({ self: { uin: '10001', uid: 'u' }, impl: { plugin: 'test' } }),
    handlers: { 'x.send': () => new Promise((resolve) => (finish = () => resolve({ msgSeq: '5' }))) },
    logger,
  });
  link.start();
  await vi.waitFor(() => expect(link.state.welcomed).toBe(true));
});

afterEach(async () => {
  await link.stop();
  await app.close();
  queue.close();
  fs.rmSync(dir, { recursive: true, force: true });
});

describe('progress frames', () => {
  it('reports valid progress with the account of this connection, and drops nonsense without disconnecting', async () => {
    link.progress('42', 10, 5); // 超过总数
    link.progress('42', -1, 5);
    link.progress('42', Number.NaN, 5);
    link.progress('', 1, 5);
    link.progress('42', 3, 5);
    link.progress('42', 4, 0); // 总数不知道
    await vi.waitFor(() => expect(got).toHaveLength(2));
    expect(got).toEqual([
      { qq: QQ, p: { id: '42', sent: 3, total: 5 } },
      { qq: QQ, p: { id: '42', sent: 4, total: 0 } },
    ]);
    expect(link.state.welcomed).toBe(true);
  });

  it('keeps a call alive while its progress keeps coming, then times out when it stalls', async () => {
    const call = hub.call(QQ, 'x.send', {}, 200, { id: '42', idleMs: 200 });
    const outcome = call.catch((e: unknown) => e);
    const startedAt = Date.now();
    for (let i = 1; i <= 5; i++) {
      await new Promise((r) => setTimeout(r, 100));
      link.progress('42', i, 10);
    }
    expect(await outcome).toBeInstanceOf(UpstreamTimeoutError);
    expect(Date.now() - startedAt).toBeGreaterThan(600);
  });

  it('is not extended by progress of another message, and still returns the result', async () => {
    const other = hub.call(QQ, 'x.send', {}, 150, { id: '43', idleMs: 5000 }).catch((e: unknown) => e);
    link.progress('42', 1, 10);
    expect(await other).toBeInstanceOf(UpstreamTimeoutError);
    const ok = hub.call(QQ, 'x.send', {}, 2000, { id: '44', idleMs: 100 });
    await vi.waitFor(() => expect(finish).toBeTypeOf('function'));
    await new Promise((r) => setTimeout(r, 50));
    finish();
    expect(await ok).toEqual({ msgSeq: '5' });
  });
});
