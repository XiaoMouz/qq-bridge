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
// - 服务端启动、插件（重新）连上：先是「未确认」（unconfirmed），马上探测一次，成功才算在线（再由 onChange 安排对账）。
//   状态只在内存里：原来连上就直接算在线，QQ 静默失效期间重启服务端或插件重连，对账会把本地缓存记成「已核对」（2026-12-22 评审）。
// - 静默判出的掉线：掉线满 offlineSilenceMs、且连续 silenceRecoveryProbes 次探测成功，降回疑似（不再要求重新登录、也不再推送），
//   这段静默里不再升级成掉线，直到收到新事件。假期群都安静时不会一直挂着「已掉线」；疑似时照样不补缺口，存档不受影响。
//   要等够时间：2026-11-22 那次探测一直成功，只按次数（不在线时每分钟探测）一分钟就会降级，误导成「没事」。
// 不在线时暂停对账和补缺口：那时 QQ 返回的只是本地缓存，照常补会把空白区间记成「已核对」。恢复后马上对账。
import { sql } from 'drizzle-orm';
import type { Logger } from 'pino';
import { maybeOne, rows, type Db } from '../db/client.ts';
import type { UpstreamHub } from './hub.ts';

/** unconfirmed：刚连上（或服务端刚启动），还没探测成功过。不补缺口、不对账。 */
export type QqHealthState = 'online' | 'unconfirmed' | 'suspect' | 'offline';

/** 刚连上、还没探测成功时给人看的原因。 */
export const UNCONFIRMED_REASON = '刚连上，正在确认 QQ 是否在线';

/** 疑似 / 掉线 / 未确认是因为什么：恢复条件不同。connect = 刚连上，等第一次探测成功。 */
export type QqHealthCause = 'silence' | 'probe' | 'kicked' | 'send' | 'connect';

export interface QqHealthInfo {
  state: QqHealthState;
  /** 给人看的原因（中文）；在线时为空。 */
  reason: string;
  /** 进入当前状态的时间（ms）。 */
  since: number;
  /** 原因的类别（onChange 里给推送限频用）；在线时为空。 */
  cause?: QqHealthCause | null;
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
  /** 静默判出的掉线，掉线满 offlineSilenceMs 后、连续多少次探测成功降回疑似。 */
  silenceRecoveryProbes?: number;
  /** 查自己的 QQ 号（默认查 qq_accounts；测试可替换）。 */
  selfUin?: (qqAccountId: number) => Promise<number | null>;
  /** 这个 QQ 号最后一次收到事件的时间（ms，默认查 upstream_events；测试可替换）。服务端启动后第一次 tick 时查一次。 */
  lastReceivedAt?: (qqAccountId: number) => Promise<number | null>;
  /** 前 7 天同一时段、windowMs 这么长的时间里各收到多少事件（默认查 upstream_events；测试可替换）。 */
  recentCounts?: (qqAccountId: number, now: number, windowMs: number) => Promise<number[]>;
  /** 状态变了（提交在内存里之后调用）。 */
  onChange?: (qqAccountId: number, info: QqHealthInfo, previous: QqHealthInfo) => void;
}

interface AccountHealth extends QqHealthInfo {
  lastEventAt: number;
  lastProbeAt: number;
  probeFailures: number;
  /**
   * 第几次连上（onConnected 加一）。被替换的旧连接异步关闭，它上面没结束的探测、静默检查在新连接之后才返回：
   * 代数对不上就丢掉结果，否则旧连接的失败会算进新连接的失败次数，旧连接的成功会把还没探测过的新连接直接标成在线。
   */
  generation: number;
  /** 连续探测成功的次数（探测失败时清零）。 */
  probeSuccesses: number;
  cause: QqHealthCause | null;
  /** 探测正常、已经从静默掉线降回疑似的那段静默（记下当时的 lastEventAt）：收到新事件之前不再升级成掉线。 */
  silenceCleared: number | null;
  /**
   * 连上（或服务端启动）之前最后一次收到事件的时间：只用来算掉线起点。
   * lastEventAt 在连上时重置为现在（静默从连上算起，免得 Mac 关机几小时后一开机就判静默掉线、推送），
   * 但 QQ 静默失效期间重启服务端时，真正的起点在这之前；收到新事件后清空。
   */
  eventBefore: number | null;
  /** 服务端启动后是否已从 upstream_events 读过 eventBefore。 */
  seeded: boolean;
  /** 这次不在线从什么时候算起（最后一次正常收到事件）。 */
  outageFrom: number | null;
  lastOutage: { from: number; to: number } | null;
}

const SEND_NETWORK_ERROR = /1006514|网络连接异常/;

/** 静默掉线降回疑似后的原因（接在「已 N 分钟没收到消息，」后面）。 */
export const SILENCE_SUSPECT_REASON = 'QQ 可能已掉线（探测正常，等新消息确认）';

export class QqHealth {
  private readonly accounts = new Map<number, AccountHealth>();
  private readonly expectedCache = new Map<number, { at: number; value: number }>();
  /** 正在 tick 的账号 → 那次 tick 的连接代数。 */
  private readonly ticking = new Map<number, number>();
  private timer: NodeJS.Timeout | null = null;
  private readonly o: Required<Omit<QqHealthOptions, 'logger' | 'onChange' | 'selfUin' | 'recentCounts' | 'lastReceivedAt'>> &
    Pick<QqHealthOptions, 'logger' | 'onChange'> &
    Required<Pick<QqHealthOptions, 'selfUin' | 'recentCounts' | 'lastReceivedAt'>>;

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
      silenceRecoveryProbes: 2,
      selfUin: async (qqAccountId) => {
        const self = await maybeOne<{ uin: number }>(this.db, sql`select uin from qq_accounts where id = ${qqAccountId}`);
        return self ? Number(self.uin) : null;
      },
      recentCounts: (qqAccountId, now, windowMs) => recentCounts(this.db, qqAccountId, now, windowMs),
      lastReceivedAt: async (qqAccountId) => {
        // 走 upstream_events_account_received_idx (qq_account_id, received_at desc)。
        const row = await maybeOne<{ at: number | null }>(
          this.db,
          sql`select (extract(epoch from max(received_at)) * 1000)::float8 as at from upstream_events where qq_account_id = ${qqAccountId}`,
        );
        return row?.at === null || row?.at === undefined ? null : Number(row.at);
      },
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
    // 还没见过的账号（服务端刚启动、插件还没连上）同样算未确认。
    return a ? { state: a.state, reason: a.reason, since: a.since } : { state: 'unconfirmed', reason: UNCONFIRMED_REASON, since: 0 };
  }

  /** 最近一次不在线的时段（ms），从最后一次正常收到事件算起；状态页据此建议重新核对。 */
  lastOutage(qqAccountId: number): { from: number; to: number } | null {
    return this.accounts.get(qqAccountId)?.lastOutage ?? null;
  }

  /** 可以向 QQ 拉历史、记已核对区间。 */
  canBackfill(qqAccountId: number): boolean {
    return this.info(qqAccountId).state === 'online';
  }

  /**
   * 插件（重新）连上：通常是 NapCat 重启、重新登录过，但也可能 QQ 早已静默失效（只是服务端重启了）。
   * 先记为未确认、马上探测一次；探测成功才算在线，失败走平常的探测失败路径。返回这次探测（不会抛错）。
   */
  onConnected(qqAccountId: number): Promise<void> {
    const a = this.account(qqAccountId);
    a.generation += 1;
    a.eventBefore = Math.min(a.eventBefore ?? Infinity, a.lastEventAt);
    a.lastEventAt = this.o.now();
    a.lastProbeAt = 0;
    a.probeFailures = 0;
    a.probeSuccesses = 0;
    a.silenceCleared = null;
    this.set(qqAccountId, 'unconfirmed', UNCONFIRMED_REASON, 'connect');
    return this.tickSafely(qqAccountId);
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
    a.eventBefore = null;
    a.silenceCleared = null;
    // 消息又在流动：静默、发送失败引起的怀疑解除；探测失败的等下次探测成功（事件可能是积压的）。被踢的只认重新连上。
    if (a.state !== 'online' && (a.cause === 'silence' || a.cause === 'send')) this.set(qqAccountId, 'online', '', null);
  }

  /** 发件箱发送失败。 */
  onSendError(qqAccountId: number, error: string): void {
    if (!SEND_NETWORK_ERROR.test(error)) return;
    const a = this.account(qqAccountId);
    if (a.state === 'online') this.set(qqAccountId, 'suspect', 'QQ 发消息失败（网络连接异常），可能已掉线', 'send');
    a.lastProbeAt = 0;
    void this.tickSafely(qqAccountId);
  }

  /** tick，出错只记日志：发送失败、连上时都在 QQ 出问题的当口调用，数据库正好抖一下也不能成了未处理的拒绝让进程退出。 */
  private tickSafely(qqAccountId: number): Promise<void> {
    return this.tick(qqAccountId).catch((error: unknown) => this.o.logger?.warn({ err: error, qqAccountId }, 'qq health tick failed'));
  }

  async tick(qqAccountId: number): Promise<void> {
    if (!this.hub.isConnected(qqAccountId)) return;
    const a = this.account(qqAccountId);
    const gen = a.generation;
    // 同一个连接同时只跑一个 tick；重连后的不等旧连接上那个（它的结果会被丢掉）。
    if (this.ticking.get(qqAccountId) === gen) return;
    this.ticking.set(qqAccountId, gen);
    try {
      await this.seed(qqAccountId);
      await this.checkSilence(qqAccountId, gen);
      if (a.generation !== gen) return;
      const due = a.state !== 'online' ? this.o.tickMs : this.o.probeEveryMs;
      if (this.o.now() - a.lastProbeAt >= due) await this.probe(qqAccountId, gen);
    } finally {
      if (this.ticking.get(qqAccountId) === gen) this.ticking.delete(qqAccountId);
    }
  }

  /** 服务端启动后第一次：从 upstream_events 读最后一次收到事件的时间（查询出错时抛给 tick 的调用方记日志，下次再读）。 */
  private async seed(qqAccountId: number): Promise<void> {
    const a = this.account(qqAccountId);
    if (a.seeded) return;
    const at = await this.o.lastReceivedAt(qqAccountId);
    if (a.seeded) return;
    a.seeded = true;
    if (at !== null) a.eventBefore = Math.min(a.eventBefore ?? Infinity, at);
  }

  private async checkSilence(qqAccountId: number, gen: number): Promise<void> {
    const a = this.account(qqAccountId);
    if (a.cause === 'kicked') return;
    if (this.o.now() - a.lastEventAt < this.o.silenceMs) return;
    const expected = await this.expected(qqAccountId);
    // 等查询时重连了、或被踢了（await 之后重新读，TS 的收窄不知道它会变）。
    if (a.generation !== gen || (a.cause as AccountHealth['cause']) === 'kicked') return;
    const silence = this.o.now() - a.lastEventAt;
    if (silence < this.o.silenceMs || expected < this.o.minExpected) return;
    const minutes = Math.round(silence / 60_000);
    const reason = `已 ${minutes} 分钟没收到消息（平时这段时间约 ${expected} 条），QQ 可能已掉线`;
    if (silence >= this.o.offlineSilenceMs && a.silenceCleared !== a.lastEventAt) {
      if (a.state !== 'offline') a.probeSuccesses = 0; // 从判为掉线起数连续探测成功
      if (a.state !== 'offline' || a.cause === 'silence') this.set(qqAccountId, 'offline', reason, 'silence');
    } else if (a.state === 'online') {
      this.set(qqAccountId, 'suspect', reason, 'silence');
    }
  }

  private async probe(qqAccountId: number, gen: number): Promise<void> {
    const a = this.account(qqAccountId);
    a.lastProbeAt = this.o.now();
    const uin = await this.o.selfUin(qqAccountId);
    if (uin === null || a.generation !== gen) return;
    let error: string | null = null;
    try {
      const res = await this.hub.call<{ status?: number }>(
        qqAccountId,
        'ob11',
        { name: 'nc_get_user_status', params: { user_id: uin } },
        this.o.probeTimeoutMs,
      );
      if (typeof res?.status !== 'number') error = `unexpected result ${JSON.stringify(res)}`;
    } catch (e) {
      error = e instanceof Error ? e.message : String(e);
    }
    if (a.generation !== gen) {
      this.o.logger?.info({ qqAccountId, error }, 'qq health probe from a replaced connection ignored');
      return;
    }
    if (error === null) {
      a.probeFailures = 0;
      a.probeSuccesses += 1;
      if (a.state !== 'online' && (a.cause === 'probe' || a.cause === 'connect')) this.set(qqAccountId, 'online', '', null);
      else if (
        a.state === 'offline' &&
        a.cause === 'silence' &&
        a.probeSuccesses >= this.o.silenceRecoveryProbes &&
        this.o.now() - a.since >= this.o.offlineSilenceMs
      ) {
        // 静默判出的掉线已经挂了 offlineSilenceMs，探测一直正常：降回疑似（不补缺口），这段静默里不再升级。
        // 措辞保持中性：探测正常不能证明 QQ 在线（2026-11-22 失效期间探测照样成功）。
        a.silenceCleared = a.lastEventAt;
        const minutes = Math.round((this.o.now() - a.lastEventAt) / 60_000);
        this.set(qqAccountId, 'suspect', `已 ${minutes} 分钟没收到消息，${SILENCE_SUSPECT_REASON}`, 'silence');
      }
      return;
    }
    a.probeSuccesses = 0;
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
    const counts = await this.o.recentCounts(qqAccountId, now, this.o.silenceMs);
    const sorted = [...counts].sort((x, y) => x - y);
    const value = sorted[Math.floor(sorted.length / 2)] ?? 0;
    this.expectedCache.set(qqAccountId, { at: now, value });
    return value;
  }

  private account(qqAccountId: number): AccountHealth {
    let a = this.accounts.get(qqAccountId);
    if (!a) {
      const now = this.o.now();
      // 服务端启动后第一次见到：探测成功之前都算未确认。
      a = {
        state: 'unconfirmed',
        reason: UNCONFIRMED_REASON,
        since: now,
        lastEventAt: now,
        lastProbeAt: 0,
        generation: 0,
        probeFailures: 0,
        probeSuccesses: 0,
        cause: 'connect',
        silenceCleared: null,
        eventBefore: null,
        seeded: false,
        outageFrom: null,
        lastOutage: null,
      };
      this.accounts.set(qqAccountId, a);
    }
    return a;
  }

  private set(qqAccountId: number, state: QqHealthState, reason: string, cause: AccountHealth['cause']): void {
    const a = this.account(qqAccountId);
    const previous = { state: a.state, reason: a.reason, since: a.since, cause: a.cause };
    a.cause = cause;
    if (a.state === state && a.reason === reason) return;
    a.reason = reason;
    if (a.state !== state) {
      // 不在线从离开在线（或未确认）进入疑似 / 掉线时算起；未确认 → 在线不算掉过线。
      if (state !== 'online' && state !== 'unconfirmed' && a.outageFrom === null) {
        a.outageFrom = Math.min(a.lastEventAt, a.eventBefore ?? Infinity, this.o.now());
      }
      if (state === 'online' && a.outageFrom !== null) {
        a.lastOutage = { from: a.outageFrom, to: this.o.now() };
        a.outageFrom = null;
      }
      a.state = state;
      a.since = this.o.now();
      this.o.logger?.info({ qqAccountId, state, reason, from: previous.state }, 'qq health changed');
    }
    this.o.onChange?.(qqAccountId, { state: a.state, reason: a.reason, since: a.since, cause: a.cause }, previous);
  }
}

/** 前 7 天每天同一时刻之前 windowMs 里收到的事件数。 */
async function recentCounts(db: Db, qqAccountId: number, now: number, windowMs: number): Promise<number[]> {
  const windows = Array.from({ length: 7 }, (_, i) => i + 1);
  const counts = await rows<{ n: number }>(
    db,
    sql`select (select count(*)::int from upstream_events
                 where qq_account_id = ${qqAccountId}
                   and received_at >  to_timestamp(${now / 1000}) - make_interval(days => d) - make_interval(secs => ${windowMs / 1000})
                   and received_at <= to_timestamp(${now / 1000}) - make_interval(days => d)) as n
          from unnest(${sql.raw(`array[${windows.join(',')}]`)}::int[]) as d`,
  );
  return counts.map((r) => Number(r.n));
}
