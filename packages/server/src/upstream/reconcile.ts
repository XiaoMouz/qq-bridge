// 重连对账与主动预热（docs/design.md 4.5 第 3 条）：上游连上后，拿 QQ 的最近会话列表与服务端比较——
// - 服务端没见过的会话：预热最新约 warmMessages 条，用户点开之前服务端就已经有记录；
// - 服务端落后的会话：补齐断线期间漏掉的消息（每个会话最多 maxGapFill 条，更早的交给深度归档 / 懒回填）。
// 请求按 UPSTREAM_BACKFILL_INTERVAL_MS（加随机抖动）限速，防风控；每条消息单独入库，实时消息可以随时插队。
// 拉取与"已核对区间"的记录由 HoleFiller.fetchOlder 负责（见 history.ts）。
// 2026-11-22 实测：QQ 会话 03:02 静默失效、16:08 重新登录，连上 3 秒后的对账只看到 3 个会话落后——刚登录时内核的最近会话快照还是旧的；
// 之后才有新消息的会话由 HoleFiller 补上，再没人说话的 17 个群末尾约 560 条一直缺着（缺口只认首尾之间）。
// 所以连上后 60 秒再对一次，之后每 10 分钟定时对一次（见 index.ts）。
import { sql } from 'drizzle-orm';
import type { Logger } from 'pino';
import { maybeOne, one, type Db } from '../db/client.ts';
import type { UpstreamHub } from './hub.ts';
import type { HoleFiller } from './history.ts';
import type { InboxProcessor } from './inbox.ts';
import { int, mapRawMessage } from './napcat/map.ts';
import { NtChatType, type NtRawMessage } from './napcat/types.ts';

export interface ReconcileOptions {
  recentCount?: number;
  warmMessages?: number;
  maxGapFill?: number;
  /** 连上后等一会儿再开始，先让插件积压的实时事件处理完。 */
  startDelayMs?: number;
  /** 一轮对账结束（成功或失败）后调用：接着补缺口。 */
  onFinished?: (qqAccountId: number) => void;
  /**
   * QQ 是否真的在线（QqHealth.canBackfill）。不在线时整轮跳过（恢复在线时会再安排）：那时 QQ 给的只是本地缓存，
   * 「立即补齐」或恢复后 3 秒内又掉线时安排的对账，不能把这时看到的最新一条记成「已处理」。
   */
  canBackfill?: (qqAccountId: number) => boolean;
  logger?: Logger;
  sleep?: (ms: number) => Promise<void>;
  now?: () => number;
}

export interface ReconcileRunOptions {
  /** 连上后先等多久（默认 startDelayMs）。 */
  delayMs?: number;
  /**
   * 跳过最新一条在这段时间内的会话：定时对账用。它们还在收实时消息，落后的部分会在中间形成缺口，交给 HoleFiller；
   * 只看「之后再没人说话」的会话末尾。避免和正在入库的实时消息抢。
   */
  skipRecentMs?: number;
}

/**
 * 正在跑时又被安排了几次：合并成一次，按范围大的来。skipRecentMs 取更小的，任何一次没设（完整对账）就不跳过；
 * 原来后来的直接覆盖，排着的完整对账（连上后第二轮、恢复在线那轮）会被定时对账的 skipRecentMs 盖掉。
 * delayMs 不用合并：排着的那次在当前这轮结束后立即开始。
 */
export function mergeRunOptions(a: ReconcileRunOptions, b: ReconcileRunOptions): ReconcileRunOptions {
  if (a.skipRecentMs === undefined || b.skipRecentMs === undefined) return {};
  return { skipRecentMs: Math.min(a.skipRecentMs, b.skipRecentMs) };
}

export interface ReconcileReport {
  contacts: number;
  warmedChats: number;
  gapFilledChats: number;
  messages: number;
  errors: number;
}

interface RecentContact {
  chatType: number;
  peerUid: string;
  peerUin: string;
  latest: NtRawMessage | null;
}

export class Reconciler {
  private readonly running = new Map<number, Promise<ReconcileReport>>();
  private readonly o: Required<Omit<ReconcileOptions, 'logger' | 'onFinished' | 'canBackfill'>> &
    Pick<ReconcileOptions, 'logger' | 'onFinished' | 'canBackfill'>;
  /** 正在跑时又被安排的：跑完再来一次（连上后的第二轮不能因为第一轮还没完就丢了）。 */
  private readonly again = new Map<number, ReconcileRunOptions>();
  /**
   * 每个会话上次补到的 QQ 最新 seq（键：QQ 号:场景:对方）。最新一条入库结果是 ignored、或 top_seq 因别的原因没推进时，
   * 下一轮 known < latestSeq 仍成立，会每 10 分钟把同一段再拉一遍（约 20 次请求，风控）。QQ 最新一条没变就不再拉。
   * 按现在的 mapRawMessage，能走到这里的最新一条不会被 ignore（缺场景 / seq / 对方的已在前面过滤），这里是兜底。
   * 只在内存里；插件重连（forget）后重新来。
   */
  private readonly handledLatest = new Map<string, number>();

  constructor(
    private readonly db: Db,
    private readonly hub: Pick<UpstreamHub, 'call'>,
    private readonly inbox: Pick<InboxProcessor, 'applyAction'>,
    private readonly history: Pick<HoleFiller, 'chat' | 'fetchOlder'>,
    opts: ReconcileOptions = {},
  ) {
    this.o = {
      recentCount: 100,
      warmMessages: 200,
      maxGapFill: 1000,
      startDelayMs: 3000,
      sleep: (ms) => new Promise((resolve) => setTimeout(resolve, ms)),
      now: () => Date.now(),
      ...opts,
    };
  }

  /** 安排一次对账（同一个 QQ 号同时只跑一个；正在跑时记下，跑完再来一次）。 */
  schedule(qqAccountId: number, opts: ReconcileRunOptions = {}): void {
    if (this.running.has(qqAccountId)) {
      const queued = this.again.get(qqAccountId);
      this.again.set(qqAccountId, queued ? mergeRunOptions(queued, opts) : opts);
      return;
    }
    const run = (async () => {
      await this.o.sleep(opts.delayMs ?? this.o.startDelayMs);
      return this.run(qqAccountId, opts);
    })()
      .then((report) => {
        this.o.logger?.info({ qqAccountId, ...report }, 'upstream reconcile finished');
        return report;
      })
      .catch((error: unknown) => {
        this.o.logger?.warn({ err: error, qqAccountId }, 'upstream reconcile failed');
        return { contacts: 0, warmedChats: 0, gapFilledChats: 0, messages: 0, errors: 1 };
      })
      .finally(() => {
        this.running.delete(qqAccountId);
        const next = this.again.get(qqAccountId);
        if (next) {
          this.again.delete(qqAccountId);
          this.schedule(qqAccountId, { ...next, delayMs: 0 });
          return;
        }
        this.o.onFinished?.(qqAccountId);
      });
    this.running.set(qqAccountId, run);
  }

  /** 插件重新连上：忘掉上次补到哪（重新登录后 QQ 能给的可能不一样了）。 */
  forget(qqAccountId: number): void {
    for (const key of this.handledLatest.keys()) if (key.startsWith(`${qqAccountId}:`)) this.handledLatest.delete(key);
  }

  private online(qqAccountId: number): boolean {
    return this.o.canBackfill ? this.o.canBackfill(qqAccountId) : true;
  }

  isRunning(qqAccountId: number): boolean {
    return this.running.has(qqAccountId);
  }

  async idle(): Promise<void> {
    while (this.running.size) await Promise.all([...this.running.values()]);
  }

  async run(qqAccountId: number, opts: Pick<ReconcileRunOptions, 'skipRecentMs'> = {}): Promise<ReconcileReport> {
    if (!this.online(qqAccountId)) {
      this.o.logger?.info({ qqAccountId }, 'upstream reconcile skipped: QQ is not confirmed online');
      return { contacts: 0, warmedChats: 0, gapFilledChats: 0, messages: 0, errors: 0 };
    }
    const { uin: selfUin } = await one<{ uin: number }>(this.db, sql`select uin from qq_accounts where id = ${qqAccountId}`);
    const contacts = await this.hub.call<RecentContact[]>(qqAccountId, 'x.recent_contacts', { count: this.o.recentCount });
    const report: ReconcileReport = { contacts: contacts.length, warmedChats: 0, gapFilledChats: 0, messages: 0, errors: 0 };
    const recentAfter = opts.skipRecentMs ? this.o.now() - opts.skipRecentMs : null;
    for (const contact of contacts) {
      if (recentAfter !== null && int(contact.latest?.msgTime) * 1000 > recentAfter) continue;
      try {
        const result = await this.reconcileChat(qqAccountId, selfUin, contact);
        if (!result) continue;
        report.messages += result.messages;
        if (result.kind === 'warmed') report.warmedChats += 1;
        else report.gapFilledChats += 1;
      } catch (error) {
        report.errors += 1;
        this.o.logger?.warn({ err: error, peer: contact.peerUin }, 'reconcile chat failed');
      }
    }
    return report;
  }

  private async reconcileChat(
    qqAccountId: number,
    selfUin: number,
    contact: RecentContact,
  ): Promise<{ kind: 'warmed' | 'filled'; messages: number } | null> {
    const scene = contact.chatType === NtChatType.group ? 'group' : contact.chatType === NtChatType.friend ? 'friend' : null;
    const peerId = int(contact.peerUin);
    const latestSeq = int(contact.latest?.msgSeq);
    if (!scene || !peerId || !latestSeq || !contact.latest) return null;

    const chat = await maybeOne<{ top_seq: number | null }>(
      this.db,
      sql`select top_seq from chats where qq_account_id = ${qqAccountId} and scene = ${scene} and peer_id = ${peerId}`,
    );
    const known = chat?.top_seq ?? null;
    if (known !== null && known >= latestSeq) return null;
    const memoKey = `${qqAccountId}:${scene}:${peerId}`;
    if (known !== null && this.handledLatest.get(memoKey) === latestSeq) return null;
    const kind = known === null ? 'warmed' : 'filled';
    const stopAt = known ?? 0;
    const budget = known === null ? this.o.warmMessages : Math.min(latestSeq - known, this.o.maxGapFill);

    // 最新一条在会话快照里已经有了，先入库（新会话以它为已读位置，旧消息不算未读）。
    await this.ingest(qqAccountId, selfUin, contact.latest);
    const stored = await maybeOne<{ id: number }>(
      this.db,
      sql`select id from chats where qq_account_id = ${qqAccountId} and scene = ${scene} and peer_id = ${peerId}`,
    );
    const target = stored ? await this.history.chat(stored.id) : null;
    if (!target) return { kind, messages: 1 };
    // 超出 maxGapFill 的部分会留下缺口，由缺口补齐（HoleFiller）接着补。
    const result = await this.history.fetchOlder(target, latestSeq - 1, stopAt, budget - 1);
    // 拉的过程中掉线了：这次看到的可能只是本地缓存，不记，下一轮再来。
    if (this.online(qqAccountId)) this.handledLatest.set(memoKey, latestSeq);
    const fetched = 1 + result.messages;
    return { kind, messages: fetched };
  }

  private async ingest(qqAccountId: number, selfUin: number, raw: NtRawMessage): Promise<void> {
    // 最新一条入库失败时整个会话这次就不补了（会话可能都还没建起来），下次对账再试。
    const action = mapRawMessage(raw, { selfUin, source: 'backfill' });
    const outcome = await this.inbox.applyAction(qqAccountId, action);
    if (outcome.state === 'failed') throw new Error(outcome.error);
  }
}
