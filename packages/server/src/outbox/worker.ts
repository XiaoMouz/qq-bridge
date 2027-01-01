// 发送任务：把发件箱里的条目经上游（NapCat 插件 x.send）发往 QQ。
// - 同一会话严格按顺序：前一条还没发完（含退避等待中），后面的就等着；
// - 不同会话：大媒体（≥ 5 MB）要传很久，最多 3 个同时传，不挡别的会话；其余（文字、图片、小文件）仍然一条接一条发，
//   不会因为并行变成几个会话同一瞬间一起发出去（风控）。一条小的超过 10 秒还没发完就按慢的算，让后面的先走；
// - QQ（插件）不在线：条目保持 pending，不消耗重试次数，插件连上后立即开始；
// - 超时：按内容大小算，收到上传进度就往后延。到点了也不等于失败：重试，插件按 client_random_id 接着等同一次发送，
//   不会发出两条；插件明确返回失败：直接判失败，用户可以手动重试。
import { outgoingMedia, type OutgoingMessage } from '@qqbridge/domain';
import { sql } from 'drizzle-orm';
import type { Logger } from 'pino';
import type { MediaUrlSigner } from '../api/media-urls.ts';
import { rows, type Db } from '../db/client.ts';
import { sqlList } from '../sync/rows.ts';
import { UpstreamCallError, UpstreamOfflineError, UpstreamTimeoutError, type UpstreamHub, type UpstreamProgress } from '../upstream/hub.ts';
import { toOb11 } from './ob11.ts';
import type { OutboxService } from './service.ts';

export interface OutboxWorkerOptions {
  /** 插件访问服务端媒体的地址前缀（QQ 容器视角），例如 http://host.internal:8080。 */
  mediaBaseUrl: string;
  /** 没有媒体时的超时；带媒体的在此之上按 64 KB/s 加，最多 maxSendTimeoutMs。 */
  sendTimeoutMs?: number;
  maxSendTimeoutMs?: number;
  /** 收到一次上传进度后，至少再等这么久。 */
  progressIdleMs?: number;
  /** 同时进行的发送总数，其中大媒体最多几个。 */
  concurrency?: number;
  heavyConcurrency?: number;
  /** 媒体总字节数到这个数就算大媒体。 */
  heavyBytes?: number;
  /** 小的发了这么久还没完，就不再让后面的小的等它。 */
  slowAfterMs?: number;
  /** 停止时最多等进行中的发送这么久（没等到的，下次启动收回重发，插件去重）。 */
  stopWaitMs?: number;
  maxAttempts?: number;
  retryDelaysMs?: number[];
  pollMs?: number;
  /** 发送失败（QqHealth.onSendError：1006514「网络连接异常」说明 QQ 可能已掉线）。 */
  onSendError?: (qqAccountId: number, error: string) => void;
  logger?: Logger;
}

interface Claimed {
  id: number;
  chat_id: number;
  account_id: number;
  client_random_id: number;
  content: OutgoingMessage;
  attempts: number;
  scene: string;
  via_group_id: number | null;
  peer_id: number;
  qq_account_id: number;
  media_bytes: number;
}

interface Active {
  entry: Claimed;
  heavy: boolean;
  /** 小的超过 slowAfterMs 之后为 true。 */
  slow: boolean;
  done: Promise<void>;
}

export interface SendResult {
  messageId?: number;
  msgSeq?: string;
  msgId?: string;
}

/** 一次发送等多久：插件那边 NapCat 按 128 KB/s 估、超时后还会接着确认，这里要比它宽。 */
export function sendTimeoutMs(mediaBytes: number, baseMs: number, maxMs: number): number {
  return Math.min(baseMs + Math.ceil((mediaBytes / (64 * 1024)) * 1000), Math.max(baseMs, maxMs));
}

export class OutboxWorker {
  private running = false;
  private recovered = false;
  private loop: Promise<void> | null = null;
  private wake: (() => void) | null = null;
  private poked = false;
  private slotChanged: (() => void) | null = null;
  /** 会话 → 正在发的那一条。 */
  private readonly active = new Map<number, Active>();
  private readonly o: Required<Omit<OutboxWorkerOptions, 'logger' | 'onSendError'>> & Pick<OutboxWorkerOptions, 'logger' | 'onSendError'>;

  constructor(
    private readonly db: Db,
    private readonly outbox: OutboxService,
    private readonly upstream: Pick<UpstreamHub, 'call' | 'isConnected'>,
    private readonly signer: MediaUrlSigner,
    opts: OutboxWorkerOptions,
  ) {
    this.o = {
      sendTimeoutMs: 180_000,
      maxSendTimeoutMs: 2 * 3600_000,
      progressIdleMs: 180_000,
      concurrency: 4,
      heavyConcurrency: 3,
      heavyBytes: 5 * 1024 * 1024,
      slowAfterMs: 10_000,
      stopWaitMs: 5_000,
      maxAttempts: 3,
      retryDelaysMs: [5_000, 30_000, 120_000],
      pollMs: 5_000,
      ...opts,
    };
  }

  start(): void {
    if (this.running) return;
    this.running = true;
    this.recovered = false;
    this.loop = (async () => {
      while (this.running) {
        this.poked = false;
        try {
          if (!this.recovered) await this.recoverInterrupted();
          this.startEligible(await this.due());
        } catch (error) {
          this.o.logger?.error({ err: error }, 'outbox round failed');
        }
        // 发完一条、入队、插件连上都会 poke；查询期间来的 poke 也不能丢。
        if (this.running && !this.poked) await this.sleep(this.o.pollMs);
      }
    })();
  }

  poke(): void {
    this.poked = true;
    this.wake?.();
  }

  async stop(): Promise<void> {
    this.running = false;
    this.poke();
    await this.loop;
    if (this.active.size === 0) return;
    let timer: NodeJS.Timeout | undefined;
    await Promise.race([
      Promise.all([...this.active.values()].map((a) => a.done)),
      new Promise<void>((resolve) => (timer = setTimeout(resolve, this.o.stopWaitMs))),
    ]);
    clearTimeout(timer);
  }

  /** 插件报来的上传进度：只认这个 QQ 号此刻正在发的条目。 */
  onProgress(qqAccountId: number, progress: UpstreamProgress): void {
    for (const { entry } of this.active.values()) {
      if (entry.qq_account_id !== qqAccountId || String(entry.client_random_id) !== progress.id) continue;
      this.outbox.publishProgress(entry.account_id, {
        chatId: entry.chat_id,
        clientRandomId: entry.client_random_id,
        sent: progress.sent,
        total: progress.total,
      });
      return;
    }
  }

  /** 处理一轮：每个会话取最早的一条待发送条目，全部发完才返回；返回处理了多少条。 */
  async runOnce(): Promise<number> {
    if (!this.recovered) await this.recoverInterrupted();
    let waiting = await this.due();
    let processed = 0;
    for (;;) {
      const started = this.startEligible(waiting);
      processed += started.length;
      waiting = waiting.filter((e) => !started.includes(e) && this.upstream.isConnected(e.qq_account_id));
      if (this.active.size === 0) return processed;
      // 有一条发完，或者有一条变成"慢的"，就可能轮到下一条。
      if (waiting.length > 0) await this.changed();
      else await Promise.all([...this.active.values()].map((a) => a.done));
    }
  }

  /** 每个会话里最早的、现在可以发的那一条。 */
  private async due(): Promise<Claimed[]> {
    const due = await rows<Claimed>(
      this.db,
      sql`select o.id, o.chat_id, o.account_id, o.client_random_id, o.content, o.attempts, c.scene, c.peer_id, c.qq_account_id, c.via_group_id
            from outbox o join chats c on c.id = o.chat_id
           where o.state = 'pending'
             and (o.next_attempt_at is null or o.next_attempt_at <= now())
             and not exists (
               select 1 from outbox earlier
                where earlier.chat_id = o.chat_id and earlier.id < o.id and earlier.state in ('pending', 'sending'))
           order by o.id
           limit 200`,
    );
    const shas = [...new Set(due.flatMap((e) => outgoingMedia(e.content.segments)))];
    const sizes = new Map<string, number>();
    if (shas.length > 0) {
      for (const r of await rows<{ sha256: string; size: number }>(this.db, sql`select sha256, size from blobs where sha256 in ${sqlList(shas)}`)) {
        sizes.set(r.sha256, Number(r.size));
      }
    }
    for (const e of due) e.media_bytes = outgoingMedia(e.content.segments).reduce((n, sha) => n + (sizes.get(sha) ?? 0), 0);
    return due;
  }

  /** 在并发规则允许的范围内开始发送，返回这次开始了哪些。 */
  private startEligible(entries: readonly Claimed[]): Claimed[] {
    const started: Claimed[] = [];
    for (const entry of entries) {
      if (!this.running && this.loop) break;
      if (this.active.has(entry.chat_id) || !this.upstream.isConnected(entry.qq_account_id)) continue; // 等插件连上
      const heavy = entry.media_bytes >= this.o.heavyBytes;
      const actives = [...this.active.values()];
      if (actives.length >= this.o.concurrency) break;
      if (heavy ? actives.filter((a) => a.heavy).length >= this.o.heavyConcurrency : actives.some((a) => !a.heavy && !a.slow)) continue;
      this.begin(entry, heavy);
      started.push(entry);
    }
    return started;
  }

  private begin(entry: Claimed, heavy: boolean): void {
    const slowTimer = heavy
      ? null
      : setTimeout(() => {
          active.slow = true;
          this.slotChanged?.();
          this.poke();
        }, this.o.slowAfterMs);
    const active: Active = { entry, heavy, slow: false, done: Promise.resolve() };
    this.active.set(entry.chat_id, active);
    let failed = false;
    active.done = this.send(entry)
      .catch((error: unknown) => {
        // 状态没写进库（数据库断开）：条目可能停在 sending，下一轮收回重发，插件会去重。
        // 不立刻 poke，等下一次轮询：数据库没恢复前不要原地打转。
        failed = true;
        this.recovered = false;
        this.o.logger?.error({ err: error, id: entry.id }, 'outbox entry failed');
      })
      .finally(() => {
        if (slowTimer) clearTimeout(slowTimer);
        this.active.delete(entry.chat_id);
        this.slotChanged?.();
        if (!failed) this.poke();
      });
  }

  /** runOnce 用：等某一条发完或变慢。 */
  private changed(): Promise<void> {
    return new Promise((resolve) => (this.slotChanged = resolve));
  }

  private async recoverInterrupted(): Promise<void> {
    // 2026-10-23 数据库断连后实测：进程退出会留下 sending，永久挡住同会话后续消息。
    // 单实例任务启动时收回旧认领；保留随机 id，已发送的消息由插件持久化结果去重。
    const interrupted = await rows<{ id: number; account_id: number }>(
      this.db,
      sql`select id, account_id from outbox where state = 'sending' order by id`,
    );
    const sending = new Set([...this.active.values()].map((a) => a.entry.id));
    for (const entry of interrupted) {
      if (sending.has(entry.id)) continue; // 正在发的不是中断的
      await this.outbox.update(entry.account_id, entry.id, { state: 'pending', error: null, nextAttemptAt: null }, 'sending');
    }
    this.recovered = true;
  }

  private async send(entry: Claimed): Promise<void> {
    const attempts = entry.attempts + 1;
    const claimed = await this.outbox.update(entry.account_id, entry.id, { state: 'sending', attempts, error: null }, 'pending');
    if (!claimed) return; // 已被别的处理轮次认领
    try {
      const message = await this.ob11Message(entry.content);
      const result = await this.upstream.call<SendResult>(
        entry.qq_account_id,
        'x.send',
        {
          clientRandomId: String(entry.client_random_id),
          chatType: entry.scene === 'group' ? 2 : 1,
          peerUin: String(entry.peer_id),
          // 不是好友的群友：带上群号走群临时会话。
          ...(entry.scene !== 'group' && entry.via_group_id ? { viaGroupId: String(entry.via_group_id) } : {}),
          message,
          ...(entry.media_bytes > 0 ? { mediaBytes: entry.media_bytes } : {}),
        },
        sendTimeoutMs(entry.media_bytes, this.o.sendTimeoutMs, this.o.maxSendTimeoutMs),
        { id: String(entry.client_random_id), idleMs: this.o.progressIdleMs },
      );
      const seq = Number(result?.msgSeq);
      await this.outbox.update(entry.account_id, entry.id, {
        state: 'sent',
        resultSeq: Number.isSafeInteger(seq) && seq > 0 ? seq : null,
        qqMsgId: result?.msgId ?? null,
        error: null,
        nextAttemptAt: null,
      });
    } catch (error) {
      const text = error instanceof Error ? error.message : String(error);
      if (error instanceof UpstreamOfflineError) {
        // 插件断开：不算一次尝试，等它连上再发。
        await this.outbox.update(entry.account_id, entry.id, { state: 'pending', attempts: entry.attempts, error: null });
        return;
      }
      this.o.onSendError?.(entry.qq_account_id, text);
      const permanent = error instanceof UpstreamCallError || attempts >= this.o.maxAttempts;
      const delay = this.o.retryDelaysMs[Math.min(attempts - 1, this.o.retryDelaysMs.length - 1)] ?? 60_000;
      await this.outbox.update(entry.account_id, entry.id, {
        state: permanent ? 'failed' : 'pending',
        // 一直等不到结果和"QQ 说失败"要分开：消息有可能已经发出去了。
        error: permanent && error instanceof UpstreamTimeoutError ? '等 QQ 返回结果超时，没能确认是否已经发出；重发前请先在 QQ 里看一下' : text,
        nextAttemptAt: permanent ? null : new Date(Date.now() + delay),
      });
      this.o.logger?.warn({ id: entry.id, attempts, permanent, err: text }, 'outbox send failed');
    }
  }

  private async ob11Message(content: OutgoingMessage) {
    const shas = outgoingMedia(content.segments);
    const mimes = new Map<string, string | null>();
    if (shas.length > 0) {
      for (const r of await rows<{ sha256: string; mime: string | null }>(
        this.db,
        sql`select sha256, mime from blobs where sha256 in ${sqlList(shas)}`,
      )) {
        mimes.set(r.sha256, r.mime);
      }
    }
    const base = this.o.mediaBaseUrl.replace(/\/+$/, '');
    return toOb11(content, (sha, name) => base + this.signer.signNamed(sha, name).url, mimes);
  }

  private sleep(ms: number): Promise<void> {
    return new Promise((resolve) => {
      const timer = setTimeout(done, ms);
      const self = this;
      function done() {
        clearTimeout(timer);
        if (self.wake === done) self.wake = null;
        resolve();
      }
      this.wake = done;
    });
  }
}
