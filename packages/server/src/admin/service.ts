// 管理（AdminService）：系统状态汇总、存档完整性与深度归档。QQ 扫码登录中转见 napcat-webui.ts。
import type { Scene } from '@qqbridge/domain';
import { sql } from 'drizzle-orm';
import { maybeOne, one, rows, type Db } from '../db/client.ts';
import type { CallRecord, CallService } from '../calls/service.ts';
import type { MediaService } from '../media/service.ts';
import type { HoleFiller } from '../upstream/history.ts';
import type { QqHealth, QqHealthState } from '../upstream/health.ts';
import type { UpstreamHub } from '../upstream/hub.ts';
import type { Reconciler } from '../upstream/reconcile.ts';

export type ArchiveAdvice = 'none' | 'relogin' | 'fill_now' | 'wait' | 'recheck';

export interface SystemStatus {
  qq: {
    qqAccountId: number;
    uin: number;
    nickname: string;
    connected: boolean;
    connectedAt: Date | null;
    pluginVersion: string;
    lastEventAt: Date | null;
    /** disconnected = 插件没连着。 */
    health: QqHealthState | 'disconnected';
    healthReason: string;
    healthSince: Date | null;
  }[];
  inbox: { pending: number; failed: number; ignored24h: number };
  archive: {
    chatsWithHoles: number;
    missingSeqs: number;
    deepArchiveChats: number;
    advice: ArchiveAdvice;
    adviceText: string;
    filling: boolean;
    /** advice = recheck 时建议从哪里开始；null = 最近 24 小时。 */
    recheckSince: Date | null;
  };
  media: { pending: number; failed: number; expired: number };
  outbox: { pending: number; failed: number };
  calls: {
    configured: boolean;
    bridgeEnabled: boolean;
    engineLoggedIn: boolean;
    pausedReason: string;
    lastError: string;
    gatewayReachable: boolean;
    gatewayRoom: string;
    activeCall: CallRecord | null;
  };
  storage: { hotBytes: number; coldBytes: number; coldTierEnabled: boolean };
  serverStartedAt: Date;
}

export interface ChatArchive {
  chatId: number;
  scene: Scene;
  peerId: number;
  name: string;
  earliestSeq: number;
  topSeq: number;
  holes: number;
  missingSeqs: number;
  deepArchive: boolean;
  historyComplete: boolean;
}

const startedAt = new Date();

export class AdminService {
  private readonly statusQueries = new Map<number, Promise<SystemStatus>>();
  /** 通话桥（问插件）、网关的状态、存储总量：变化慢，先给旧值、超过 30 秒在后台刷新。 */
  private readonly callStates = new Map<string, { at: number; value: Promise<unknown>; refreshing?: boolean }>();
  constructor(
    private readonly db: Db,
    private readonly deps: {
      upstream: () => Pick<UpstreamHub, 'call' | 'isConnected' | 'connections'> | null;
      history: () => Pick<HoleFiller, 'holes' | 'schedule' | 'isRunning' | 'lastReport' | 'recheck'> | null;
      health?: () => Pick<QqHealth, 'info' | 'lastOutage'> | null;
      reconciler?: () => Pick<Reconciler, 'schedule' | 'isRunning'> | null;
      calls: () => Pick<CallService, 'configured' | 'gatewayStatus' | 'active'>;
      media: Pick<MediaService, 'storageOverview' | 'hasColdTier'>;
    },
  ) {}

  async status(accountId: number): Promise<SystemStatus> {
    // 客户端重试尚未返回的状态请求时，共享本轮统计，避免挤占消息入库连接。
    let pending = this.statusQueries.get(accountId);
    if (!pending) {
      pending = this.queryStatus(accountId).finally(() => this.statusQueries.delete(accountId));
      this.statusQueries.set(accountId, pending);
    }
    return pending;
  }

  private async queryStatus(accountId: number): Promise<SystemStatus> {
    const accounts = await rows<{ id: number; uin: number; nickname: string | null }>(
      this.db,
      sql`select id, uin, nickname from qq_accounts where account_id = ${accountId} order by id`,
    );
    const ids = accounts.map((a) => Number(a.id));
    const idList = ids.length ? sql.join(ids.map((i) => sql`${i}`), sql`, `) : sql`null`;
    const hub = this.deps.upstream();
    const conns = new Map((hub?.connections() ?? []).map((c) => [c.qqAccountId, c]));
    // 2026-11-22 实测：QQ 身份失效后插件 WebSocket 仍存活、get_status 也大多回答在线，在线与否以 QqHealth 的判断为准
    // （静默、探测、下线事件，见 upstream/health.ts）。
    const health = this.deps.health?.() ?? null;
    const healthOf = (id: number) => {
      if (!hub?.isConnected(id)) return { state: 'disconnected' as const, reason: 'QQ 插件没连上服务器', since: 0 };
      return health?.info(id) ?? { state: 'online' as const, reason: '', since: 0 };
    };
    // 问插件（通话桥）、问网关、存储总量和下面的数据库统计互不依赖：先一起发出去。
    // 2026-10-24 实测：原来逐个等，状态页每次 0.5–2.4 秒。
    const calls = this.deps.calls();
    const first = ids.find((id) => hub?.isConnected(id));
    const bridgeQuery: Promise<Record<string, unknown>> =
      hub && first !== undefined
        ? this.recent(`bridge:${first}`, () => hub.call<Record<string, unknown>>(first, 'x.call.status', {}, 5000).catch(() => ({})))
        : Promise.resolve({});
    const gatewayQuery = this.recent('gateway', () => calls.gatewayStatus());
    const activeCallQuery = calls.active(accountId);
    const storageQuery = this.storage(accountId);
    // 下面的统计先失败时这两个还没人等：先挂上处理，免得成了未处理的拒绝让进程退出（结果仍在 Promise.all 里取）。
    activeCallQuery.catch(() => undefined);
    storageQuery.catch(() => undefined);
    const lastEvents = new Map(
      (
        await rows<{ qq_account_id: number; at: Date | string }>(
          this.db,
          // 按账号从时间索引取一条，避免状态页每次刷新都扫描全部历史事件。
          sql`select q.id as qq_account_id, e.received_at as at
                from qq_accounts q cross join lateral (
                  select received_at from upstream_events where qq_account_id = q.id
                   order by received_at desc limit 1
                ) e
               where q.account_id = ${accountId}`,
        )
      ).map((r) => [Number(r.qq_account_id), new Date(r.at)]),
    );
    const inbox = await one<{ pending: number; failed: number; ignored: number }>(
      this.db,
      sql`select count(*) filter (where state = 'pending')::int as pending, count(*) filter (where state = 'failed')::int as failed,
                 count(*) filter (where state = 'ignored' and received_at > now() - interval '24 hours')::int as ignored
            from upstream_events where qq_account_id in (${idList})
             and state in ('pending', 'failed', 'ignored')
             and (state <> 'ignored' or received_at > now() - interval '24 hours')`,
    );
    const media = await one<{ pending: number; failed: number; expired: number }>(
      this.db,
      sql`select count(*) filter (where r.fetch_state = 'pending')::int as pending, count(*) filter (where r.fetch_state = 'failed')::int as failed,
                 count(*) filter (where r.fetch_state = 'expired')::int as expired
            from media_refs r join chats c on c.id = r.chat_id where c.qq_account_id in (${idList})
             and r.fetch_state in ('pending', 'failed', 'expired')`,
    );
    const outbox = await one<{ pending: number; failed: number }>(
      this.db,
      sql`select count(*) filter (where state in ('pending', 'sending'))::int as pending, count(*) filter (where state = 'failed')::int as failed
            from outbox where account_id = ${accountId}`,
    );
    let chatsWithHoles = 0;
    let missingSeqs = 0;
    const history = this.deps.history();
    for (const id of ids) {
      const holes = (await history?.holes(id, undefined, { maxStaleMs: 60_000 })) ?? [];
      chatsWithHoles += new Set(holes.filter((h) => !h.deep).map((h) => h.chatId)).size;
      missingSeqs += holes.filter((h) => !h.deep).reduce((n, h) => n + (h.upper - h.lower), 0);
    }
    const deep = await one<{ n: number }>(this.db, sql`select count(*)::int as n from chats where qq_account_id in (${idList}) and deep_archive_at is not null`);

    // 通话桥：插件里的状态要问插件（QQ 离线时拿不到）。
    const [bridge, gateway, activeCall, overview] = await Promise.all([bridgeQuery, gatewayQuery, activeCallQuery, storageQuery]);
    const advice = this.advice(ids, healthOf, chatsWithHoles, missingSeqs);
    const stats = (bridge.stats ?? {}) as { lastError?: string | null };

    return {
      qq: accounts.map((a) => {
        const conn = conns.get(Number(a.id));
        const h = healthOf(Number(a.id));
        return {
          qqAccountId: Number(a.id),
          uin: Number(a.uin),
          nickname: a.nickname ?? '',
          connected: Boolean(conn) && h.state !== 'disconnected' && h.state !== 'offline',
          connectedAt: conn?.connectedAt ?? null,
          pluginVersion: conn?.pluginVersion ?? '',
          lastEventAt: lastEvents.get(Number(a.id)) ?? null,
          health: h.state,
          healthReason: h.reason,
          healthSince: h.since ? new Date(h.since) : null,
        };
      }),
      inbox: { pending: inbox.pending, failed: inbox.failed, ignored24h: inbox.ignored },
      archive: { chatsWithHoles, missingSeqs, deepArchiveChats: deep.n, ...advice },
      media,
      outbox,
      calls: {
        configured: calls.configured,
        bridgeEnabled: bridge.enabled === true,
        engineLoggedIn: bridge.loginPosted === true,
        pausedReason: typeof bridge.reloginPaused === 'string' ? bridge.reloginPaused : '',
        lastError: typeof stats.lastError === 'string' ? stats.lastError : '',
        gatewayReachable: gateway.reachable,
        gatewayRoom: gateway.room ?? '',
        activeCall,
      },
      storage: { hotBytes: overview.hotBytes, coldBytes: overview.coldBytes, coldTierEnabled: this.deps.media.hasColdTier },
      serverStartedAt: startedAt,
    };
  }

  /**
   * 存档的建议操作：QQ 不在线 → 先重新登录；正在补 → 等；有缺口 → 立即补齐；
   * 最近 24 小时掉过线、或上一轮有拉取失败 → 建议重新核对（掉线期间的区间可能没核对到）。
   */
  private advice(
    ids: number[],
    healthOf: (id: number) => { state: QqHealthState | 'disconnected'; reason: string; since: number },
    chatsWithHoles: number,
    missingSeqs: number,
  ): Pick<SystemStatus['archive'], 'advice' | 'adviceText' | 'filling' | 'recheckSince'> {
    const history = this.deps.history();
    const reconciler = this.deps.reconciler?.() ?? null;
    const filling = ids.some((id) => history?.isRunning(id) || reconciler?.isRunning(id));
    const states = ids.map(healthOf);
    const down = states.find((h) => h.state !== 'online' && h.state !== 'unconfirmed');
    if (down) {
      const since = down.since ? `${clock(new Date(down.since))} 起` : '';
      return {
        advice: 'relogin',
        adviceText: `${down.reason}。${since}收不到新消息，缺口也补不了；重新登录 QQ 后会自动补齐。`,
        filling,
        recheckSince: null,
      };
    }
    if (states.some((h) => h.state === 'unconfirmed')) {
      return { advice: 'wait', adviceText: '刚连上，正在确认 QQ 是否在线；确认后自动对账、补缺口。', filling, recheckSince: null };
    }
    const holesText = missingSeqs > 0 ? `${chatsWithHoles} 个会话缺 ${missingSeqs} 条` : '';
    if (filling) return { advice: 'wait', adviceText: holesText ? `正在补齐（${holesText}）。` : '正在对账。', filling, recheckSince: null };
    if (missingSeqs > 0) {
      return { advice: 'fill_now', adviceText: `${holesText}，一般会在 10 分钟内自动补上；也可以立即补齐。`, filling, recheckSince: null };
    }
    const now = Date.now();
    const outage = ids
      .map((id) => this.deps.health?.()?.lastOutage(id) ?? null)
      .filter((o): o is { from: number; to: number } => o !== null && now - o.to < 24 * 3600_000)
      .sort((a, b) => a.from - b.from)[0];
    if (outage) {
      return {
        advice: 'recheck',
        adviceText: `QQ 在 ${clock(new Date(outage.from))}–${clock(new Date(outage.to))} 掉过线，已自动补齐。如果还发现缺消息，可以重新核对这段时间。`,
        filling,
        recheckSince: new Date(outage.from),
      };
    }
    const failed = ids.map((id) => history?.lastReport(id)).find((r) => r && (r.failed > 0 || r.chatErrors > 0));
    if (failed) {
      return {
        advice: 'recheck',
        adviceText: `上一轮补缺口有 ${failed.failed + failed.chatErrors} 处没拉成功，可以重新核对最近 24 小时。`,
        filling,
        recheckSince: null,
      };
    }
    return { advice: 'none', adviceText: '', filling, recheckSince: null };
  }

  /** 有值就先给，超过 30 秒的在后台刷新（客户端每 20 秒拉一次，不该让其中一次去等插件和网关的往返）。 */
  private recent<T>(key: string, load: () => Promise<T>): Promise<T> {
    const cached = this.callStates.get(key);
    if (cached) {
      if (Date.now() - cached.at >= 30_000 && !cached.refreshing) {
        cached.refreshing = true;
        load()
          .then((value) => this.callStates.set(key, { at: Date.now(), value: Promise.resolve(value) }))
          .catch(() => (cached.refreshing = false));
      }
      return cached.value as Promise<T>;
    }
    const value = load();
    this.callStates.set(key, { at: Date.now(), value });
    value.catch(() => this.callStates.delete(key));
    return value;
  }

  /** 冷热存储总量（统计一次约 170 毫秒）：同样先给旧值、后台刷新。 */
  private storage(accountId: number): Promise<{ hotBytes: number; coldBytes: number }> {
    return this.recent(`storage:${accountId}`, () =>
      this.deps.media.storageOverview(accountId, 0).then((o) => ({ hotBytes: o.hotBytes, coldBytes: o.coldBytes })),
    );
  }

  /** 各会话的存档完整性，缺口多的在前。 */
  async archiveStatus(accountId: number, limit: number): Promise<ChatArchive[]> {
    const chats = await rows<{
      id: number;
      qq_account_id: number;
      scene: Scene;
      peer_id: number;
      name: string | null;
      lo: number | null;
      hi: number | null;
      deep: boolean;
      complete: boolean;
    }>(
      this.db,
      sql`select c.id, c.qq_account_id, c.scene, c.peer_id, coalesce(nullif(p.remark, ''), p.name) as name,
                 (select min(seq) from messages m where m.chat_id = c.id) as lo, c.top_seq as hi,
                 c.deep_archive_at is not null as deep,
                 c.verified_ranges @> int8range(1, greatest(2, (select min(seq) from messages m where m.chat_id = c.id))) as complete
            from chats c join qq_accounts q on q.id = c.qq_account_id
            left join peers p on p.qq_account_id = c.qq_account_id and p.peer_id = c.peer_id
                             and p.kind = case c.scene when 'group' then 'group' else 'user' end
           where q.account_id = ${accountId} and c.scene in ('friend', 'group')`,
    );
    const holesByChat = new Map<number, { holes: number; missing: number }>();
    const history = this.deps.history();
    for (const qq of new Set(chats.map((c) => Number(c.qq_account_id)))) {
      for (const h of (await history?.holes(qq)) ?? []) {
        if (h.deep) continue;
        const e = holesByChat.get(h.chatId) ?? { holes: 0, missing: 0 };
        e.holes += 1;
        e.missing += h.upper - h.lower;
        holesByChat.set(h.chatId, e);
      }
    }
    return chats
      .map((c) => {
        const h = holesByChat.get(Number(c.id)) ?? { holes: 0, missing: 0 };
        return {
          chatId: Number(c.id),
          scene: c.scene,
          peerId: Number(c.peer_id),
          name: c.name ?? '',
          earliestSeq: Number(c.lo ?? 0),
          topSeq: Number(c.hi ?? 0),
          holes: h.holes,
          missingSeqs: h.missing,
          deepArchive: c.deep,
          historyComplete: Boolean(c.complete),
        };
      })
      .sort((a, b) => b.missingSeqs - a.missingSeqs || Number(b.deepArchive) - Number(a.deepArchive) || b.topSeq - a.topSeq)
      .slice(0, limit);
  }

  async setDeepArchive(accountId: number, chatId: number, enabled: boolean): Promise<boolean> {
    const row = await maybeOne<{ qq_account_id: number }>(
      this.db,
      sql`update chats c set deep_archive_at = ${enabled ? sql`coalesce(c.deep_archive_at, now())` : sql`null`}
            from qq_accounts q
           where q.id = c.qq_account_id and c.id = ${chatId} and q.account_id = ${accountId}
          returning c.qq_account_id`,
    );
    if (!row) return false;
    if (enabled) this.deps.history()?.schedule(Number(row.qq_account_id));
    return true;
  }

  /** 立即对账并补缺口（对账完会接着补缺口）。 */
  async fillHolesNow(accountId: number): Promise<void> {
    const ids = await rows<{ id: number }>(this.db, sql`select id from qq_accounts where account_id = ${accountId}`);
    const reconciler = this.deps.reconciler?.() ?? null;
    for (const { id } of ids) {
      if (reconciler) reconciler.schedule(Number(id), { delayMs: 0 });
      else this.deps.history()?.schedule(Number(id));
    }
  }

  /**
   * 重新核对 since 之后（默认最近 24 小时），然后对账、补缺口。返回清掉已核对区间的会话数。
   * since 最早到 30 天前（recheckFrom）：传得太早会清掉深度归档和「QQ 上本来没有」的全部记录，之后每轮都要重拉。
   */
  async recheckArchive(accountId: number, since: Date | null): Promise<number> {
    const from = recheckFrom(since, Date.now());
    const ids = await rows<{ id: number }>(this.db, sql`select id from qq_accounts where account_id = ${accountId}`);
    let chats = 0;
    for (const { id } of ids) chats += (await this.deps.history()?.recheck(Number(id), from)) ?? 0;
    await this.fillHolesNow(accountId);
    return chats;
  }
}

export const RECHECK_MAX_AGE_MS = 30 * 24 * 3600_000;

/** RecheckArchive 实际的起点：没给就是最近 24 小时，最早不超过 30 天前。 */
export function recheckFrom(since: Date | null, now: number): Date {
  if (!since) return new Date(now - 24 * 3600_000);
  return new Date(Math.max(since.getTime(), now - RECHECK_MAX_AGE_MS));
}

/** 北京时间的「月-日 时:分」（服务端和用户都在 UTC+8）。 */
function clock(d: Date): string {
  return new Intl.DateTimeFormat('zh-CN', { timeZone: 'Asia/Shanghai', month: 'numeric', day: 'numeric', hour: '2-digit', minute: '2-digit', hour12: false }).format(d);
}
