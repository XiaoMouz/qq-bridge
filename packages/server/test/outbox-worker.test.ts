// 发件箱的调度规则（不连数据库：待发条目、状态更新都由测试给出）。
import { describe, expect, it, vi } from 'vitest';
import type { Db } from '../src/db/client.ts';
import { OutboxWorker, sendTimeoutMs, type OutboxWorkerOptions } from '../src/outbox/worker.ts';
import { UpstreamCallError, UpstreamTimeoutError } from '../src/upstream/hub.ts';

const MB = 1024 * 1024;
const QQ = 7;

interface Item {
  id: number;
  chat: number;
  bytes: number;
  state: string;
  attempts: number;
  error?: string | null;
}

function setup(items: [chat: number, bytes: number][], opts: Partial<OutboxWorkerOptions> = {}) {
  const outbox: Item[] = items.map(([chat, bytes], i) => ({ id: i + 1, chat, bytes, state: 'pending', attempts: 0 }));
  const published: unknown[] = [];
  const running = new Map<number, { resolve: () => void; reject: (e: Error) => void }>();
  const calls: { id: number; params: any; timeoutMs: number; progress: unknown }[] = [];
  const service = {
    async update(_account: number, id: number, patch: any, expect?: string) {
      const item = outbox.find((o) => o.id === id)!;
      if (expect && item.state !== expect) return null;
      Object.assign(item, patch);
      return item;
    },
    publishProgress: (account: number, p: unknown) => published.push({ account, p }),
  };
  const upstream = {
    isConnected: () => true,
    call: (_qq: number, _action: string, params: any, timeoutMs: number, progress: unknown) => {
      const id = Number(params.clientRandomId) - 1000;
      calls.push({ id, params, timeoutMs, progress });
      return new Promise<any>((resolve, reject) => running.set(id, { resolve: () => resolve({ msgSeq: String(id) }), reject }));
    },
  };
  const worker = new OutboxWorker(null as unknown as Db, service as never, upstream as never, null as never, {
    mediaBaseUrl: 'http://x',
    pollMs: 60_000,
    ...opts,
  });
  Object.assign(worker, {
    recoverInterrupted: async () => undefined,
    due: async () =>
      outbox
        .filter((o) => o.state === 'pending' && !outbox.some((e) => e.chat === o.chat && e.id < o.id && ['pending', 'sending'].includes(e.state)))
        .map((o) => ({
          id: o.id,
          chat_id: o.chat,
          account_id: 1,
          client_random_id: 1000 + o.id,
          content: { segments: [{ type: 'text', text: 'x' }] },
          attempts: o.attempts,
          scene: 'group',
          via_group_id: null,
          peer_id: o.chat,
          qq_account_id: QQ,
          media_bytes: o.bytes,
        })),
  });
  return { worker, outbox, published, running, calls, started: () => calls.map((c) => c.id) };
}

describe('OutboxWorker scheduling', () => {
  it('lets other chats go while a big video is uploading, but keeps each chat in order', async () => {
    const s = setup([[1, 900 * MB], [1, 0], [2, 0], [3, 0]]);
    s.worker.start();
    await vi.waitFor(() => expect(s.started()).toEqual([1, 3])); // 大视频 + 一条文字；另一条文字排队，不同时发
    s.running.get(3)!.resolve();
    await vi.waitFor(() => expect(s.started()).toEqual([1, 3, 4]));
    s.running.get(4)!.resolve();
    await vi.waitFor(() => expect(s.outbox[3]!.state).toBe('sent'));
    expect(s.outbox[1]!.state).toBe('pending'); // 同一会话：视频没发完，后面的文字等着
    s.running.get(1)!.resolve();
    await vi.waitFor(() => expect(s.started()).toEqual([1, 3, 4, 2]));
    s.running.get(2)!.resolve();
    await s.worker.stop();
  });

  it('caps big uploads at three and always leaves room for a text', async () => {
    const s = setup([[1, 9 * MB], [2, 9 * MB], [3, 9 * MB], [4, 9 * MB], [5, 0]], { stopWaitMs: 10 });
    s.worker.start();
    await vi.waitFor(() => expect(s.started()).toEqual([1, 2, 3, 5]));
    s.running.get(1)!.resolve();
    await vi.waitFor(() => expect(s.started()).toEqual([1, 2, 3, 5, 4]));
    await s.worker.stop(); // 还有没发完的也会按时返回
  });

  it('starts new entries on poke while another chat is still sending', async () => {
    const s = setup([[1, 50 * MB]], { stopWaitMs: 10 });
    s.worker.start();
    await vi.waitFor(() => expect(s.started()).toEqual([1]));
    s.outbox.push({ id: 2, chat: 2, bytes: 0, state: 'pending', attempts: 0 });
    s.worker.poke();
    await vi.waitFor(() => expect(s.started()).toEqual([1, 2]));
    await s.worker.stop();
    s.outbox.push({ id: 3, chat: 3, bytes: 0, state: 'pending', attempts: 0 });
    s.worker.poke();
    await new Promise((r) => setTimeout(r, 20));
    expect(s.started()).toEqual([1, 2]); // 停止后不再开始新的
  });

  it('does not let one stuck text block every other chat', async () => {
    const s = setup([[1, 0], [2, 0]], { slowAfterMs: 30, stopWaitMs: 10 });
    s.worker.start();
    await vi.waitFor(() => expect(s.started()).toEqual([1, 2]));
    await s.worker.stop();
  });

  it('runOnce sends one entry per chat and waits for all of them', async () => {
    const s = setup([[1, 9 * MB], [2, 0], [3, 0], [3, 0]]);
    const round = s.worker.runOnce();
    for (const id of [1, 2, 3]) {
      await vi.waitFor(() => expect(s.started()).toContain(id));
      s.running.get(id)!.resolve();
    }
    expect(await round).toBe(3);
    expect(s.outbox.map((o) => o.state)).toEqual(['sent', 'sent', 'sent', 'pending']);
  });

  it('sizes the timeout by content and passes what the plugin needs', async () => {
    expect(sendTimeoutMs(0, 180_000, 7_200_000)).toBe(180_000);
    expect(sendTimeoutMs(64 * MB, 180_000, 7_200_000)).toBe(180_000 + 1_024_000);
    expect(sendTimeoutMs(10_000 * MB, 180_000, 7_200_000)).toBe(7_200_000);
    const s = setup([[1, 64 * MB]]);
    const round = s.worker.runOnce();
    await vi.waitFor(() => expect(s.calls).toHaveLength(1));
    expect(s.calls[0]).toMatchObject({ params: { mediaBytes: 64 * MB }, timeoutMs: 1_204_000, progress: { id: '1001', idleMs: 180_000 } });
    s.running.get(1)!.resolve();
    await round;
  });

  it('retries timeouts before giving up, and says the message may have been sent', async () => {
    const s = setup([[1, 0]], { maxAttempts: 2 });
    for (const state of ['pending', 'failed']) {
      const round = s.worker.runOnce();
      await vi.waitFor(() => expect(s.running.size).toBe(1));
      s.running.get(1)!.reject(new UpstreamTimeoutError('timed out'));
      s.running.clear();
      await round;
      expect(s.outbox[0]!.state).toBe(state);
    }
    expect(s.outbox[0]!.error).toContain('没能确认是否已经发出');
  });

  it('fails right away when QQ refuses', async () => {
    const s = setup([[1, 0]]);
    const round = s.worker.runOnce();
    await vi.waitFor(() => expect(s.running.size).toBe(1));
    s.running.get(1)!.reject(new UpstreamCallError('不是好友'));
    await round;
    expect(s.outbox[0]).toMatchObject({ state: 'failed', error: '不是好友' });
  });

  it('publishes progress only for an entry this QQ account is sending right now', async () => {
    const s = setup([[1, 9 * MB]]);
    const round = s.worker.runOnce();
    await vi.waitFor(() => expect(s.calls).toHaveLength(1));
    s.worker.onProgress(QQ + 1, { id: '1001', sent: 1, total: 2 });
    s.worker.onProgress(QQ, { id: '9999', sent: 1, total: 2 });
    s.worker.onProgress(QQ, { id: '1001', sent: 1, total: 2 });
    s.running.get(1)!.resolve();
    await round;
    s.worker.onProgress(QQ, { id: '1001', sent: 2, total: 2 }); // 已经发完
    expect(s.published).toEqual([{ account: 1, p: { chatId: 1, clientRandomId: 1001, sent: 1, total: 2 } }]);
  });
});
