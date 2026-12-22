// 组装上游相关的部件：接入点（hub）→ 收件箱（inbox）→ 入库；连上后对账预热（reconciler），之后补缺口（history）；媒体换链接（mediaSource）。
import { sql } from 'drizzle-orm';
import type { Logger } from 'pino';
import { maybeOne, rows, type Db } from '../db/client.ts';
import type { IngestService } from '../ingest/service.ts';
import { UpstreamHub } from './hub.ts';
import { InboxProcessor, type InboxOptions } from './inbox.ts';
import { NapcatMediaSource } from './napcat/media-source.ts';
import { Reconciler } from './reconcile.ts';
import { HoleFiller } from './history.ts';
import { QqHealth, type QqHealthInfo } from './health.ts';
import type { ActiveChats } from '../sync/active-chats.ts';

export interface UpstreamConfig {
  token: string;
  account?: string | undefined;
  warmMessages: number;
  backfillIntervalMs: number;
  inboxRetentionDays: number;
}

const RECONCILE_SECOND_PASS_MS = 60_000;
const RECONCILE_INTERVAL_MS = 10 * 60_000;
const RECONCILE_SKIP_RECENT_MS = 2 * 60_000;

export function createUpstream(
  db: Db,
  ingest: IngestService,
  logger: Logger,
  config: UpstreamConfig,
  hooks: {
    onMediaQueued?: () => void;
    activeChats?: Pick<ActiveChats, 'chatIds'>;
    onCall?: InboxOptions['onCall'];
    onMemberChanged?: InboxOptions['onMemberChanged'];
    ensurePeople?: InboxOptions['ensurePeople'];
    /** QQ 在线状态变了（推送掉线通知等）。 */
    onHealthChange?: (qqAccountId: number, info: QqHealthInfo, previous: QqHealthInfo) => void;
  } = {},
) {
  const log = logger.child({ component: 'upstream' });
  const hub = new UpstreamHub(db, ingest, { token: config.token, resolveAccount: () => resolveAccount(db, config.account), logger: log });
  // reconciler 在下面建；恢复在线（含刚连上后第一次探测成功）时对账补上掉线期间的消息。
  let onRecovered: (qqAccountId: number) => void = () => undefined;
  const health = new QqHealth(db, hub, {
    logger: log,
    onChange: (qqAccountId, info, previous) => {
      if (info.state === 'online' && previous.state !== 'online') onRecovered(qqAccountId);
      hooks.onHealthChange?.(qqAccountId, info, previous);
    },
  });
  const inbox = new InboxProcessor(db, ingest, {
    logger: log,
    onEvent: (qqAccountId, payload) => health.onEvent(qqAccountId, payload),
    ...(hooks.onMediaQueued ? { onMediaQueued: hooks.onMediaQueued } : {}),
    ...(hooks.onCall ? { onCall: hooks.onCall } : {}),
    ...(hooks.onMemberChanged ? { onMemberChanged: hooks.onMemberChanged } : {}),
    ...(hooks.ensurePeople ? { ensurePeople: hooks.ensurePeople } : {}),
  });
  const history = new HoleFiller(db, hub, inbox, hooks.activeChats ?? null, {
    requestIntervalMs: config.backfillIntervalMs,
    canVerify: (qqAccountId) => health.canBackfill(qqAccountId),
    logger: log,
  });
  const reconciler = new Reconciler(db, hub, inbox, history, {
    warmMessages: config.warmMessages,
    logger: log,
    canBackfill: (qqAccountId) => health.canBackfill(qqAccountId),
    onFinished: (qqAccountId) => history.schedule(qqAccountId),
  });
  const mediaSource = new NapcatMediaSource(db, hub);
  hub.onEvents = (qqAccountId) => inbox.poke(qqAccountId);
  const timers: NodeJS.Timeout[] = [];
  const secondPass = new Map<number, NodeJS.Timeout>();
  /** 连上之后还没确认在线过的：确认后按「刚连上」对账（等积压事件入库、过一会儿再对一次）。 */
  const justConnected = new Set<number>();
  onRecovered = (qqAccountId) => {
    if (!hub.isConnected(qqAccountId)) return;
    if (!justConnected.delete(qqAccountId)) {
      reconciler.schedule(qqAccountId, { delayMs: 0 });
      return;
    }
    // 等 3 秒（startDelayMs），先让积压的实时事件入库。
    reconciler.schedule(qqAccountId);
    // 刚登录时内核的最近会话快照可能还是旧的（见 reconcile.ts 开头），过一会儿再对一次。
    clearTimeout(secondPass.get(qqAccountId));
    const t = setTimeout(() => {
      secondPass.delete(qqAccountId);
      if (hub.isConnected(qqAccountId) && health.canBackfill(qqAccountId)) reconciler.schedule(qqAccountId, { delayMs: 0 });
    }, RECONCILE_SECOND_PASS_MS);
    t.unref();
    secondPass.set(qqAccountId, t);
  };
  hub.onConnected = (info) => {
    // 连上不等于 QQ 在线（服务端重启、插件重连时 QQ 可能早已静默失效）：先记为未确认并马上探测，
    // 探测成功 → 在线 → onChange → onRecovered 才对账。探测失败就一直不对账，直到恢复。
    justConnected.add(info.qqAccountId);
    reconciler.forget(info.qqAccountId);
    void health.onConnected(info.qqAccountId);
  };
  let lastLogged = 0;
  return {
    hub,
    inbox,
    reconciler,
    history,
    health,
    mediaSource,
    async start() {
      // 上次退出时没处理完的事件。
      const pending = await rows<{ qq_account_id: number }>(
        db,
        sql`select distinct qq_account_id from upstream_events where state = 'pending'`,
      );
      for (const p of pending) inbox.poke(p.qq_account_id);
      timers.push(
        setInterval(() => {
          if (inbox.latency.recorded === lastLogged) return;
          lastLogged = inbox.latency.recorded;
          log.info({ latency: inbox.latency.summary() }, 'upstream realtime latency (ms)');
        }, 60_000),
        setInterval(
          () => void inbox.prune(config.inboxRetentionDays).catch((error: unknown) => log.warn({ err: error }, 'inbox prune failed')),
          24 * 3600_000,
        ),
      );
      // 定时：先对账（补会话末尾的缺口），对完接着补缺口（onFinished → history.schedule）。
      timers.push(
        setInterval(() => {
          void rows<{ id: number }>(db, sql`select id from qq_accounts`)
            .then((list) => {
              for (const { id } of list) {
                if (hub.isConnected(id) && health.canBackfill(id)) reconciler.schedule(id, { delayMs: 0, skipRecentMs: RECONCILE_SKIP_RECENT_MS });
              }
            })
            .catch((error: unknown) => log.warn({ err: error }, 'scheduled reconcile failed'));
        }, RECONCILE_INTERVAL_MS),
      );
      for (const t of timers) t.unref();
      health.start(async () => (await rows<{ id: number }>(db, sql`select id from qq_accounts`)).map((r) => Number(r.id)));
    },
    async stop() {
      for (const t of timers) clearInterval(t);
      for (const t of secondPass.values()) clearTimeout(t);
      health.stop();
      hub.close();
      await inbox.idle();
    },
  };
}

export type Upstream = ReturnType<typeof createUpstream>;

/** QQ 号归属的服务端账号：配置了用户名就用它；否则要求恰好只有一个账号（个人自用）。 */
async function resolveAccount(db: Db, username: string | undefined): Promise<number> {
  if (username) {
    const row = await maybeOne<{ id: number }>(db, sql`select id from accounts where username = ${username}`);
    if (!row) throw new Error(`UPSTREAM_ACCOUNT ${username} does not exist`);
    return row.id;
  }
  const list = await rows<{ id: number }>(db, sql`select id from accounts order by id limit 2`);
  if (list.length !== 1) throw new Error('set UPSTREAM_ACCOUNT: the QQ account owner is ambiguous (need exactly one account)');
  return list[0]!.id;
}
