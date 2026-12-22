// QqHealth 的状态机（不连数据库：自己的 QQ 号和前 7 天的事件数由测试给出）。
import { describe, expect, it, vi } from 'vitest';
import type { Db } from '../src/db/client.ts';
import { QqHealth, UNCONFIRMED_REASON, type QqHealthInfo, type QqHealthOptions } from '../src/upstream/health.ts';

const MIN = 60_000;
const QQ = 1;

function setup(opts: { probe?: () => unknown; counts?: () => Promise<number[]> } & QqHealthOptions = {}) {
  const calls: unknown[] = [];
  let probe = opts.probe ?? (() => ({ status: 10 }));
  const hub = {
    connected: true,
    isConnected() {
      return this.connected;
    },
    async call<T>(_id: number, _action: string, params: unknown): Promise<T> {
      calls.push(params);
      return probe() as T;
    },
  };
  const state = { now: Date.UTC(2026, 11, 22, 10, 0) };
  const changes: QqHealthInfo[] = [];
  const warn = vi.fn();
  const health = new QqHealth(null as unknown as Db, hub, {
    now: () => state.now,
    selfUin: async () => 10001,
    recentCounts: opts.counts ?? (async () => [40, 40, 40, 40, 40, 40, 40]),
    onChange: (_id, info) => changes.push(info),
    logger: { warn, info: () => undefined } as never,
    ...opts,
  });
  return {
    health,
    hub,
    calls,
    changes,
    warn,
    state,
    setProbe(p: () => unknown) {
      probe = p;
    },
  };
}

describe('QqHealth: 刚连上先未确认', () => {
  it('服务端刚启动、还没连上的账号算未确认，不能补缺口', () => {
    const { health } = setup();
    expect(health.info(QQ)).toMatchObject({ state: 'unconfirmed', reason: UNCONFIRMED_REASON });
    expect(health.canBackfill(QQ)).toBe(false);
  });

  it('连上后马上探测，成功才算在线（onChange 触发对账）', async () => {
    const { health, calls, changes } = setup();
    const probing = health.onConnected(QQ);
    expect(health.info(QQ).state).toBe('unconfirmed');
    expect(health.canBackfill(QQ)).toBe(false);
    await probing;
    expect(calls).toEqual([{ name: 'nc_get_user_status', params: { user_id: 10001 } }]);
    expect(health.info(QQ).state).toBe('online');
    expect(health.canBackfill(QQ)).toBe(true);
    expect(changes.map((c) => c.state)).toEqual(['online']);
    expect(health.lastOutage(QQ)).toBeNull(); // 未确认 → 在线不算掉过线
  });

  it('连上后探测失败：不对账，未确认时每分钟再探，连续失败走平常的掉线路径', async () => {
    let fail = true;
    const s = setup({ probe: () => { if (fail) throw new Error('timeout'); return { status: 10 }; } });
    await s.health.onConnected(QQ);
    expect(s.health.info(QQ).state).toBe('unconfirmed'); // 一次失败：仍未确认
    s.state.now += MIN;
    await s.health.tick(QQ);
    expect(s.health.info(QQ)).toMatchObject({ state: 'offline' }); // 连续 2 次失败
    fail = false;
    s.state.now += MIN;
    await s.health.tick(QQ);
    expect(s.health.info(QQ).state).toBe('online');
    expect(s.changes.map((c) => c.state)).toEqual(['offline', 'online']);
  });

  it('在线时重连也先回到未确认', async () => {
    const s = setup();
    await s.health.onConnected(QQ);
    expect(s.health.info(QQ).state).toBe('online');
    const probing = s.health.onConnected(QQ);
    expect(s.health.canBackfill(QQ)).toBe(false);
    await probing;
    expect(s.changes.map((c) => c.state)).toEqual(['online', 'unconfirmed', 'online']);
  });

  it('重连清掉被踢，但仍要探测确认', async () => {
    const { health } = setup();
    await health.onConnected(QQ);
    health.onEvent(QQ, { post_type: 'notice', notice_type: 'bot_offline', message: '你的帐号在另一台设备登录' });
    expect(health.info(QQ).state).toBe('offline');
    const probing = health.onConnected(QQ);
    expect(health.info(QQ).state).toBe('unconfirmed');
    await probing;
    expect(health.info(QQ).state).toBe('online');
  });

  it('积压的事件不能把未确认变成在线', async () => {
    const s = setup({ probe: () => { throw new Error('timeout'); } });
    await s.health.onConnected(QQ);
    s.health.onEvent(QQ, { post_type: 'message' });
    expect(s.health.info(QQ).state).toBe('unconfirmed');
  });
});

describe('QqHealth: tick 出错不外抛', () => {
  it('发送报 1006514 时马上探测；查库出错只记日志，不留下未处理的拒绝', async () => {
    const s = setup({ selfUin: async () => { throw new Error('pool exhausted'); } });
    await s.health.onConnected(QQ); // 连上时的探测出错：也接住了
    expect(s.warn).toHaveBeenCalledTimes(1);
    const rejections: unknown[] = [];
    const onRejection = (e: unknown) => rejections.push(e);
    process.on('unhandledRejection', onRejection);
    try {
      s.health.onSendError(QQ, 'x.send failed: result 1006514 网络连接异常!');
      expect(s.health.info(QQ).state).toBe('unconfirmed'); // 未确认时不改成疑似（只在在线时）
      await vi.waitFor(() => expect(s.warn).toHaveBeenCalledTimes(2));
      await new Promise((r) => setTimeout(r, 10));
      expect(rejections).toEqual([]);
      expect(s.warn.mock.calls[1]![1]).toBe('qq health tick failed');
    } finally {
      process.off('unhandledRejection', onRejection);
    }
  });
});

describe('QqHealth: 静默判出的掉线', () => {
  it('探测连续 2 次成功后降回疑似，这段静默里不再升级；有新事件才在线', async () => {
    const s = setup();
    await s.health.onConnected(QQ);
    s.state.now += 25 * MIN;
    await s.health.tick(QQ);
    expect(s.health.info(QQ).state).toBe('suspect');
    s.state.now += 40 * MIN;
    await s.health.tick(QQ);
    expect(s.health.info(QQ).state).toBe('offline'); // 静默 65 分钟；同一轮紧接着的探测成功算第 1 次
    s.state.now += MIN;
    await s.health.tick(QQ);
    expect(s.health.info(QQ)).toMatchObject({ state: 'suspect' }); // 2 次
    expect(s.health.info(QQ).reason).toContain('探测正常');
    expect(s.health.canBackfill(QQ)).toBe(false); // 疑似仍不补缺口
    for (let i = 0; i < 5; i++) {
      s.state.now += MIN;
      await s.health.tick(QQ);
      expect(s.health.info(QQ).state).toBe('suspect');
    }
    s.health.onEvent(QQ, { post_type: 'message' });
    expect(s.health.info(QQ).state).toBe('online');
    // 掉线期间原因里的分钟数会更新（同一状态再通知一次），这里只看状态的变化。
    const states = s.changes.map((c) => c.state).filter((st, i, all) => i === 0 || all[i - 1] !== st);
    expect(states).toEqual(['online', 'suspect', 'offline', 'suspect', 'online']);
  });

  it('降回疑似后又有一次探测失败、再静默：新一段静默照常判掉线', async () => {
    const s = setup();
    await s.health.onConnected(QQ);
    s.state.now += 65 * MIN;
    await s.health.tick(QQ);
    s.state.now += MIN;
    await s.health.tick(QQ);
    expect(s.health.info(QQ).state).toBe('suspect');
    s.health.onEvent(QQ, { post_type: 'message' });
    expect(s.health.info(QQ).state).toBe('online');
    s.state.now += 65 * MIN;
    await s.health.tick(QQ);
    expect(s.health.info(QQ).state).toBe('offline');
  });

  it('探测失败引起的掉线不受影响', async () => {
    let fail = false;
    const s = setup({ probe: () => { if (fail) throw new Error('x'); return { status: 10 }; } });
    await s.health.onConnected(QQ);
    fail = true;
    for (let i = 0; i < 2; i++) {
      s.state.now += 5 * MIN;
      s.health.onEvent(QQ, { post_type: 'message' });
      await s.health.tick(QQ);
    }
    expect(s.health.info(QQ)).toMatchObject({ state: 'offline' });
    expect(s.health.info(QQ).reason).toContain('连续 2 次');
  });
});
