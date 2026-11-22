// QQ 是否真的在线。插件的 WebSocket 连着不代表 QQ 在线：
// 2026-11-22 实测，03:02 NapCat 报了一次 unhandledRejection（contentHead）之后再没收到消息，14:12 发消息返回 1006514「网络连接异常」，
// 16:01 快速登录提示「用户身份已失效」；期间没有 KickedOffLine，selfInfo.online 由 onSelfStatusChanged 维护（status 20 才算离线，
// 其他值又改回在线），get_status 大部分时间回答在线。插件连接一直活着，服务端 13 小时没察觉。
//
// 所以这里综合几个信号：
// - 静默：超过 silenceMs 没收到任何实时事件，而前 7 天同一时段（中位数）这么长时间里至少有 minExpected 条 → 疑似掉线；
//   静默超过 offlineSilenceMs → 掉线。凌晨本来没消息时不会误报。
// - 探测：每 probeEveryMs 用 nc_get_user_status 查自己（NapCat 走 PacketApi 发一个 OIDB 包到 QQ 服务器，失败即抛错；
//   2026-11-22 正常时约 160ms，返回 status 10）。连续 probeFailuresForOffline 次失败 → 掉线。掉线时它的表现还没实测，失败原文写进日志。
// - bot_offline 事件（NapCat 的 onKickedOffLine）→ 直接掉线。
// - 发消息返回 1006514 / 网络连接异常 → 疑似掉线，马上探测。
// 不在线时暂停对账和补缺口：那时 QQ 返回的只是本地缓存，照常补会把空白区间记成「已核对」。恢复后马上对账。
import { sql } from 'drizzle-orm';
import type { Logger } from 'pino';
import { maybeOne, rows, type Db } from '../db/client.ts';
import type { UpstreamHub } from './hub.ts';

export type QqHealthState = 'online' | 'suspect' | 'offline';

export interface QqHealthInfo {
  state: QqHealthState;
  /** 给人看的原因（中文）；在线时为空。 */
  reason: string;
  /** 进入当前状态的时间（ms）。 */
  since: number;
}

export interface QqHealthOptions {
  logger?: Logger;
  now?: () => number;
  tickMs?: number;
  probeEveryMs?: number;
  silenceMs?: number;
  offlineSilenceMs?: number;
  minExpected?: number;
  probeFailuresForOffline?: number;
  probeTimeoutMs?: number;
  /** 状态变了（提交在内存里之后调用）。 */
  onChange?: (qqAccountId: number, info: QqHealthInfo, previous: QqHealthInfo) => void;
}

interface AccountHealth extends QqHealthInfo {
  lastEventAt: number;
  lastProbeAt: number;
  probeFailures: number;
  /** 疑似 / 掉线是因为什么：恢复条件不同。 */
  cause: 'silence' | 'probe' | 'kicked' | 'send' | null;
  /** 这次不在线从什么时候算起（最后一次正常收到事件）。 */
  outageFrom: number | null;
  lastOutage: { from: number; to: number } | null;
}

const SEND_NETWORK_ERROR = /1006514|网络连接异常/;

export class QqHealth {
  private readonly accounts = new Map<number, AccountHealth>();
  private readonly expectedCache = new Map<number, { at: number; value: number }>();
  private readonly ticking = new Set<number>();
  private timer: NodeJS.Timeout | null = null;
  private readonly o: Required<Omit<QqHealthOptions, 'logger' | 'onChange'>> & Pick<QqHealthOptions, 'logger' | 'onChange'>;

  constructor(
    private readonly db: Db,
    private readonly hub: Pick<UpstreamHub, 'call' | 'isConnected'>,
    opts: QqHealthOptions = {},
  ) {
    this.o = {
      now: () => Date.now(),
      tickMs: 60_000,
      probeEveryMs: 5 * 60_000,
      silenceMs: 20 * 60_000,
      offlineSilenceMs: 60 * 60_000,
      minExpected: 10,
      probeFailuresForOffline: 2,
      probeTimeoutMs: 10_000,
      ...opts,
    };
  }

  start(accounts: () => Promise<number[]>): void {
    this.timer = setInterval(() => {
      void accounts()
        .then((ids) => Promise.all(ids.map((id) => this.tick(id))))
        .catch((error: unknown) => this.o.logger?.warn({ err: error }, 'qq health tick failed'));
    }, this.o.tickMs);
    this.timer.unref();
  }

  stop(): void {
    if (this.timer) clearInterval(this.timer);
  }

  info(qqAccountId: number): QqHealthInfo {
    const a = this.accounts.get(qqAccountId);
    return a ? { state: a.state, reason: a.reason, since: a.since } : { state: 'online', reason: '', since: 0 };
  }

  /** 最近一次不在线的时段（ms），从最后一次正常收到事件算起；状态页据此建议重新核对。 */
  lastOutage(qqAccountId: number): { from: number; to: number } | null {
    return this.accounts.get(qqAccountId)?.lastOutage ?? null;
  }

  /** 可以向 QQ 拉历史、记已核对区间。 */
  canBackfill(qqAccountId: number): boolean {
    return this.info(qqAccountId).state === 'online';
  }

  /** 插件（重新）连上：通常是 NapCat 重启、重新登录过，从在线算起。 */
  onConnected(qqAccountId: number): void {
    const a = this.account(qqAccountId);
    a.lastEventAt = this.o.now();
    a.lastProbeAt = 0;
    a.probeFailures = 0;
    this.set(qqAccountId, 'online', '', null);
  }

  /** 收件箱处理到一个实时事件。 */
  onEvent(qqAccountId: number, payload: { post_type?: unknown; notice_type?: unknown; tag?: unknown; message?: unknown }): void {
    const a = this.account(qqAccountId);
    if (payload.post_type === 'notice' && payload.notice_type === 'bot_offline') {
      const detail = [payload.tag, payload.message].filter((s) => typeof s === 'string' && s && s !== 'BotOfflineEvent').join('：');
      this.set(qqAccountId, 'offline', `QQ 被下线${detail ? `（${detail}）` : ''}，需要重新登录`, 'kicked');
      return;
    }
    a.lastEventAt = this.o.now();
    // 消息又在流动：静默、发送失败引起的怀疑解除；探测失败的等下次探测成功（事件可能是积压的）。被踢的只认重新连上。
    if (a.state !== 'online' && (a.cause === 'silence' || a.cause === 'send')) this.set(qqAccountId, 'online', '', null);
  }

  /** 发件箱发送失败。 */
  onSendError(qqAccountId: number, error: string): void {
    if (!SEND_NETWORK_ERROR.test(error)) return;
    const a = this.account(qqAccountId);
    if (a.state === 'online') this.set(qqAccountId, 'suspect', 'QQ 发消息失败（网络连接异常），可能已掉线', 'send');
    a.lastProbeAt = 0;
    void this.tick(qqAccountId);
  }

  async tick(qqAccountId: number): Promise<void> {
    if (!this.hub.isConnected(qqAccountId) || this.ticking.has(qqAccountId)) return;
    this.ticking.add(qqAccountId);
    try {
      await this.checkSilence(qqAccountId);
      const a = this.account(qqAccountId);
      const due = a.state !== 'online' ? this.o.tickMs : this.o.probeEveryMs;
      if (this.o.now() - a.lastProbeAt >= due) await this.probe(qqAccountId);
    } finally {
      this.ticking.delete(qqAccountId);
    }
  }

  private async checkSilence(qqAccountId: number): Promise<void> {
    const a = this.account(qqAccountId);
    if (a.cause === 'kicked') return;
    const silence = this.o.now() - a.lastEventAt;
    if (silence < this.o.silenceMs) return;
    const expected = await this.expected(qqAccountId);
    if (expected < this.o.minExpected) return;
    const minutes = Math.round(silence / 60_000);
    const reason = `已 ${minutes} 分钟没收到消息（平时这段时间约 ${expected} 条），QQ 可能已掉线`;
    if (silence >= this.o.offlineSilenceMs) {
      if (a.state !== 'offline' || a.cause === 'silence') this.set(qqAccountId, 'offline', reason, 'silence');
    } else if (a.state === 'online') {
      this.set(qqAccountId, 'suspect', reason, 'silence');
    }
  }

  private async probe(qqAccountId: number): Promise<void> {
    const a = this.account(qqAccountId);
    a.lastProbeAt = this.o.now();
    const self = await maybeOne<{ uin: number }>(this.db, sql`select uin from qq_accounts where id = ${qqAccountId}`);
    if (!self) return;
    let error: string | null = null;
    try {
      const res = await this.hub.call<{ status?: number }>(
        qqAccountId,
        'ob11',
        { name: 'nc_get_user_status', params: { user_id: Number(self.uin) } },
        this.o.probeTimeoutMs,
      );
      if (typeof res?.status !== 'number') error = `unexpected result ${JSON.stringify(res)}`;
    } catch (e) {
      error = e instanceof Error ? e.message : String(e);
    }
    if (error === null) {
      a.probeFailures = 0;
      if (a.state !== 'online' && a.cause === 'probe') this.set(qqAccountId, 'online', '', null);
      return;
    }
    a.probeFailures += 1;
    // 掉线时探测会怎样失败还没实测过：原文记下来，下次出事对照（L2）。
    this.o.logger?.warn({ qqAccountId, failures: a.probeFailures, error }, 'qq health probe failed');
    if (a.probeFailures >= this.o.probeFailuresForOffline && a.cause !== 'kicked') {
      this.set(qqAccountId, 'offline', `连续 ${a.probeFailures} 次连不上 QQ 服务器，QQ 可能已掉线`, 'probe');
    }
  }

  /** 前 7 天同一时段、silenceMs 这么长的时间里收到的事件数（中位数）；缓存 10 分钟。 */
  private async expected(qqAccountId: number): Promise<number> {
    const now = this.o.now();
    const cached = this.expectedCache.get(qqAccountId);
    if (cached && now - cached.at < 10 * 60_000) return cached.value;
    const windows = Array.from({ length: 7 }, (_, i) => i + 1);
    const counts = await rows<{ n: number }>(
      this.db,
      sql`select (select count(*)::int from upstream_events
                   where qq_account_id = ${qqAccountId}
                     and received_at >  to_timestamp(${now / 1000}) - make_interval(days => d) - make_interval(secs => ${this.o.silenceMs / 1000})
                     and received_at <= to_timestamp(${now / 1000}) - make_interval(days => d)) as n
            from unnest(${sql.raw(`array[${windows.join(',')}]`)}::int[]) as d`,
    );
    const sorted = counts.map((r) => Number(r.n)).sort((x, y) => x - y);
    const value = sorted[Math.floor(sorted.length / 2)] ?? 0;
    this.expectedCache.set(qqAccountId, { at: now, value });
    return value;
  }

  private account(qqAccountId: number): AccountHealth {
    let a = this.accounts.get(qqAccountId);
    if (!a) {
      const now = this.o.now();
      a = { state: 'online', reason: '', since: now, lastEventAt: now, lastProbeAt: 0, probeFailures: 0, cause: null, outageFrom: null, lastOutage: null };
      this.accounts.set(qqAccountId, a);
    }
    return a;
  }

  private set(qqAccountId: number, state: QqHealthState, reason: string, cause: AccountHealth['cause']): void {
    const a = this.account(qqAccountId);
    const previous = { state: a.state, reason: a.reason, since: a.since };
    a.cause = cause;
    if (a.state === state && a.reason === reason) return;
    a.reason = reason;
    if (a.state !== state) {
      if (a.state === 'online') a.outageFrom = Math.min(a.lastEventAt, this.o.now());
      if (state === 'online' && a.outageFrom !== null) {
        a.lastOutage = { from: a.outageFrom, to: this.o.now() };
        a.outageFrom = null;
      }
      a.state = state;
      a.since = this.o.now();
      this.o.logger?.info({ qqAccountId, state, reason, from: previous.state }, 'qq health changed');
    }
    this.o.onChange?.(qqAccountId, { state: a.state, reason: a.reason, since: a.since }, previous);
  }
}
