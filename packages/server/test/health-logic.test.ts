// QqHealth 的状态机（不连数据库：自己的 QQ 号和前 7 天的事件数由测试给出）。
import { describe, expect, it, vi } from 'vitest';
import type { Db } from '../src/db/client.ts';
import { QqHealth, SILENCE_SUSPECT_REASON, UNCONFIRMED_REASON, type QqHealthInfo, type QqHealthOptions } from '../src/upstream/health.ts';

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
    lastReceivedAt: async () => null,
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
  it('掉线满 60 分钟、且连续 2 次探测成功才降回疑似，原因保持中性；这段静默里不再升级；有新事件才在线', async () => {
    const s = setup();
    await s.health.onConnected(QQ);
    s.state.now += 25 * MIN;
    await s.health.tick(QQ);
    expect(s.health.info(QQ).state).toBe('suspect');
    s.state.now += 40 * MIN;
    await s.health.tick(QQ);
    expect(s.health.info(QQ).state).toBe('offline'); // 静默 65 分钟
    const offlineAt = s.state.now;
    // 不在线时每分钟探测、一直成功：59 分钟里都还是掉线（2026-11-22 那次探测就是一直成功的）。
    for (let i = 1; i < 60; i++) {
      s.state.now += MIN;
      await s.health.tick(QQ);
      expect(s.health.info(QQ).state).toBe('offline');
    }
    s.state.now = offlineAt + 60 * MIN;
    await s.health.tick(QQ);
    expect(s.health.info(QQ)).toMatchObject({ state: 'suspect', reason: `已 125 分钟没收到消息，${SILENCE_SUSPECT_REASON}` });
    expect(s.health.info(QQ).reason).not.toContain('没人说话');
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

  it('掉线满 60 分钟时最近一次探测失败过：要重新数够 2 次成功', async () => {
    let fail = false;
    const s = setup({ probe: () => { if (fail) throw new Error('timeout'); return { status: 10 }; } });
    await s.health.onConnected(QQ);
    s.state.now += 65 * MIN;
    await s.health.tick(QQ);
    expect(s.health.info(QQ).state).toBe('offline');
    s.state.now += 59 * MIN;
    fail = true;
    await s.health.tick(QQ); // 失败 1 次：计数清零（2 次才算探测掉线，原因仍是静默）
    fail = false;
    s.state.now += MIN;
    await s.health.tick(QQ); // 成功 1 次
    expect(s.health.info(QQ).state).toBe('offline');
    s.state.now += MIN;
    await s.health.tick(QQ); // 成功 2 次
    expect(s.health.info(QQ).state).toBe('suspect');
  });

  it('降回疑似后有新事件、再静默：新一段静默照常判掉线', async () => {
    const s = setup();
    await s.health.onConnected(QQ);
    s.state.now += 65 * MIN;
    await s.health.tick(QQ);
    s.state.now += 60 * MIN;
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

describe('QqHealth: onChange 带原因类别', () => {
  it('进入掉线时给出 cause，previous 带上一状态的 cause', async () => {
    const seen: [string, unknown, unknown][] = [];
    const s = setup({ onChange: (_id, info, previous) => seen.push([info.state, info.cause, previous.cause]) });
    await s.health.onConnected(QQ);
    s.health.onEvent(QQ, { post_type: 'notice', notice_type: 'bot_offline' });
    expect(seen).toEqual([
      ['online', null, 'connect'], // 新账号本来就是未确认，不另通知
      ['offline', 'kicked', null],
    ]);
  });
});

describe('QqHealth: 重连时旧连接上的探测', () => {
  function deferredHub() {
    const pending: { resolve: (v: unknown) => void; reject: (e: Error) => void }[] = [];
    const hub = {
      isConnected: () => true,
      call<T>(): Promise<T> {
        return new Promise<T>((resolve, reject) => pending.push({ resolve: resolve as (v: unknown) => void, reject }));
      },
    };
    return { hub, pending };
  }
  const flush = () => new Promise((r) => setTimeout(r, 0));

  function make(hub: ReturnType<typeof deferredHub>['hub']) {
    const state = { now: Date.UTC(2026, 11, 22, 10) };
    const health = new QqHealth(null as unknown as Db, hub, {
      now: () => state.now,
      selfUin: async () => 10001,
      lastReceivedAt: async () => null,
      recentCounts: async () => [0, 0, 0, 0, 0, 0, 0],
      probeFailuresForOffline: 1, // 一次失败就判掉线：旧连接的失败要是算进来，马上就能看出来
    });
    return { health, state };
  }

  it('旧连接上的探测失败不算进新连接；新连接自己探测确认', async () => {
    const { hub, pending } = deferredHub();
    const { health } = make(hub);
    const first = health.onConnected(QQ);
    await flush();
    pending[0]!.resolve({ status: 10 });
    await first;
    expect(health.info(QQ).state).toBe('online');

    health.onSendError(QQ, 'result 1006514'); // 旧连接上开始探测（还没返回）
    await flush();
    expect(pending).toHaveLength(2);
    const second = health.onConnected(QQ); // 插件重连：新连接马上自己探测，不等旧的
    await flush();
    expect(pending).toHaveLength(3);
    pending[1]!.reject(new Error('upstream connection replaced'));
    await flush();
    expect(health.info(QQ).state).toBe('unconfirmed');
    pending[2]!.resolve({ status: 10 });
    await second;
    expect(health.info(QQ).state).toBe('online');
  });

  it('旧连接上的探测成功不把还没确认的新连接标成在线', async () => {
    const { hub, pending } = deferredHub();
    const { health } = make(hub);
    const first = health.onConnected(QQ);
    await flush();
    const second = health.onConnected(QQ);
    await flush();
    expect(pending).toHaveLength(2);
    pending[0]!.resolve({ status: 10 });
    await first;
    expect(health.info(QQ).state).toBe('unconfirmed');
    pending[1]!.reject(new Error('timeout'));
    await second;
    expect(health.info(QQ).state).toBe('offline'); // 新连接自己的失败照常算
  });
});

describe('QqHealth: 掉线起点', () => {
  it('服务端重启后，掉线起点取库里最后一次收到事件的时间；静默仍从连上算起', async () => {
    const lastAt = Date.UTC(2026, 11, 22, 3, 2);
    const s = setup({ lastReceivedAt: async () => lastAt, probe: () => { throw new Error('timeout'); } });
    await s.health.onConnected(QQ); // 10:00 连上，探测失败 1 次
    expect(s.health.info(QQ).state).toBe('unconfirmed'); // 7 小时没事件也不立刻判静默掉线
    s.state.now += MIN;
    await s.health.tick(QQ);
    expect(s.health.info(QQ).state).toBe('offline');
    s.setProbe(() => ({ status: 10 }));
    s.state.now += MIN;
    await s.health.tick(QQ);
    expect(s.health.info(QQ).state).toBe('online');
    expect(s.health.lastOutage(QQ)).toEqual({ from: lastAt, to: s.state.now });
  });

  it('连上之后收到过事件：起点按新事件算', async () => {
    const s = setup({ lastReceivedAt: async () => Date.UTC(2026, 11, 22, 3, 2) });
    await s.health.onConnected(QQ);
    s.state.now += 5 * MIN;
    s.health.onEvent(QQ, { post_type: 'message' });
    const eventAt = s.state.now;
    s.setProbe(() => { throw new Error('timeout'); });
    for (let i = 0; i < 2; i++) {
      s.state.now += 5 * MIN;
      await s.health.tick(QQ);
    }
    expect(s.health.info(QQ).state).toBe('offline');
    s.setProbe(() => ({ status: 10 }));
    s.state.now += MIN;
    await s.health.tick(QQ);
    expect(s.health.lastOutage(QQ)?.from).toBe(eventAt);
  });

  it('读最后事件时间出错：只记日志，下次 tick 再读', async () => {
    let fail = true;
    const s = setup({
      lastReceivedAt: async () => {
        if (fail) throw new Error('pool exhausted');
        return null;
      },
    });
    await s.health.onConnected(QQ);
    expect(s.warn).toHaveBeenCalledTimes(1);
    expect(s.health.info(QQ).state).toBe('unconfirmed');
    fail = false;
    await s.health.tick(QQ);
    expect(s.health.info(QQ).state).toBe('online');
  });
});
