// 媒体下载任务（docs/design.md 4.6）：QQ 的链接会过期，所以收到消息就下载。
//   认领待下载的引用（FOR UPDATE SKIP LOCKED）→ 按策略检查大小 → 取下载地址（必要时向上游换新链接）
//   → 边下载边哈希、按 sha256 去重落盘 → 图片生成缩略图 / 预览图 / thumbhash → 更新消息里的媒体状态。
// 失败按指数退避重试；链接彻底拿不到记为 expired，超过大小上限记为 skipped。
import { Readable } from 'node:stream';
import { resolveScoped, type PolicyRecord, type Scene } from '@qqbridge/domain';
import { sql } from 'drizzle-orm';
import { Agent, fetch as directFetch } from 'undici';
import type { Logger } from 'pino';
import { maybeOne, rows, toDate, type Db } from '../db/client.ts';
import { sqlList } from '../sync/rows.ts';
import { QQ_THUMB_ROLE, type IngestService } from '../ingest/service.ts';
import type { MediaService } from './service.ts';
import { qqThumbUrl, SourceUnavailableError, type FetchTarget, type MediaSource, type PendingRef } from './source.ts';
import { TooLargeError } from './store.ts';
import { moovAfterMdat, type LiveDownloads } from './live.ts';
import type { MediaProcessor } from './processing.ts';

export interface FetcherOptions {
  imageIpv4Only?: boolean;
  concurrency?: number;
  pollMs?: number;
  httpTimeoutMs?: number;
  maxAttempts?: number;
  backoffBaseMs?: number;
  backoffMaxMs?: number;
  /** 没有配置策略时的自动下载大小上限。 */
  defaultMaxBytes?: number;
  /** 客户端点开要的媒体的大小上限（不受自动下载上限限制，但总得有个顶）。 */
  requestedMaxBytes?: number;
  /** 上游不在线时多久后再试。 */
  offlineRetryMs?: number;
  /** 正在被查看的会话：它们的媒体优先下载（DialogService.SetActiveChat）。 */
  priorityChatIds?: () => readonly number[];
  /** 视频边下边播：下载时另写一份给 /media/live 读（见 live.ts），sign 给出签名链接。 */
  live?: { downloads: LiveDownloads; sign: (id: string) => string };
  logger?: Logger;
}

type DownloadResult =
  | { kind: 'stored'; sha256: string; size: number; mime: string | null }
  | { kind: 'gone'; status: number }
  | { kind: 'too_large' }
  | { kind: 'error'; error: string };

/**
 * 这些状态说明链接本身不能用了，要向上游换新链接。QQ 的 rkey 过期时返回的是 400（不是 403），
 * 入库时又往往不知道过期时间，所以 400 也得算进来，否则会拿着失效的链接一直重试到放弃。
 */
const GONE_STATUSES = new Set([400, 401, 403, 404, 410]);

/**
 * QQ_IMAGE_IPV4_ONLY 时走 IPv4 直连的 QQ 图片 CDN：NT 新链接（multimedia.nt.qq.com.cn），
 * 旧版链接（gchat.qpic.cn 群图、c2cpicdw.qpic.cn 私聊图，见 source.ts qqThumbUrl 的 gchatpic_new），
 * 以及表情、群相册、公告配图（p.qpic.cn、gdynamic.qpic.cn）。http、https 都算；只决定用哪个连接，不放开新的目标地址。
 */
export const QQ_IMAGE_HOSTS: ReadonlySet<string> = new Set([
  'multimedia.nt.qq.com.cn',
  'gchat.qpic.cn',
  'c2cpicdw.qpic.cn',
  'p.qpic.cn',
  'gdynamic.qpic.cn',
]);

export function isQqImageUrl(url: string): boolean {
  try {
    const u = new URL(url);
    return (u.protocol === 'https:' || u.protocol === 'http:') && QQ_IMAGE_HOSTS.has(u.hostname.toLowerCase());
  } catch {
    return false;
  }
}

/** 重新取回的结果：restored = 已从 QQ 拿回并放进热存储；unavailable = QQ 暂时不在线；expired = QQ 那边也拿不到了。 */
export type RehydrateResult = 'restored' | 'unavailable' | 'expired';

export class MediaFetcher {
  private readonly imageAgent: Agent | undefined;
  private running = false;
  private stopped = false;
  private readonly rehydrating = new Map<string, Promise<RehydrateResult>>();
  private loop: Promise<void> | null = null;
  private wake: (() => void) | null = null;
  private readonly opts: Required<Omit<FetcherOptions, 'imageIpv4Only' | 'logger' | 'priorityChatIds' | 'live'>> &
    Pick<FetcherOptions, 'logger' | 'priorityChatIds' | 'live'>;

  constructor(
    private readonly db: Db,
    private readonly media: MediaService,
    private readonly ingest: IngestService,
    private readonly source: MediaSource,
    opts: FetcherOptions = {},
    private readonly processor: MediaProcessor | null = null,
  ) {
    this.imageAgent = opts.imageIpv4Only ? new Agent({ connect: { family: 4 } }) : undefined;
    this.opts = {
      concurrency: opts.concurrency ?? 3,
      pollMs: opts.pollMs ?? 2000,
      httpTimeoutMs: opts.httpTimeoutMs ?? 120_000,
      maxAttempts: opts.maxAttempts ?? 8,
      backoffBaseMs: opts.backoffBaseMs ?? 30_000,
      backoffMaxMs: opts.backoffMaxMs ?? 6 * 3600_000,
      defaultMaxBytes: opts.defaultMaxBytes ?? 200 * 1024 * 1024,
      requestedMaxBytes: opts.requestedMaxBytes ?? 4 * 1024 * 1024 * 1024,
      offlineRetryMs: opts.offlineRetryMs ?? 60_000,
      ...(opts.priorityChatIds ? { priorityChatIds: opts.priorityChatIds } : {}),
      ...(opts.logger ? { logger: opts.logger } : {}),
      ...(opts.live ? { live: opts.live } : {}),
    };
  }

  /** 进程上次退出时还在下载中的引用，重新放回队列（单进程部署）。 */
  async recover(): Promise<number> {
    const res = await this.db.execute(sql`update media_refs set fetch_state = 'pending' where fetch_state = 'fetching'`);
    return res.rowCount ?? 0;
  }

  start(): void {
    if (this.running) return;
    this.running = true;
    this.loop = (async () => {
      let recovered = false;
      while (this.running) {
        const n = await (async () => {
          if (!recovered) {
            await this.recover();
            recovered = true;
          }
          return this.runOnce();
        })().catch((error) => {
          this.opts.logger?.error({ err: error }, 'media fetch round failed');
          return 0;
        });
        if (n === 0 && this.running) await this.sleep(this.opts.pollMs);
      }
    })();
  }

  /**
   * 压紧缩略图上线（2026-10-24）前存下的 QQ 缩略图：补压并换给消息气泡，弱网下旧消息的一屏图片也从几 MB 降到几百 KB。
   * 一张一张来、每张之间让一下，不挤占实时写入；已有 chat 变体或太小的跳过，重复跑无害。返回换掉的张数。
   */
  async backfillChatThumbs(opts: { since?: Date; pauseMs?: number; limit?: number } = {}): Promise<number> {
    if (!this.processor) return 0;
    const since = opts.since ?? new Date(Date.now() - 30 * 86_400_000);
    const candidates = await rows<{ id: number; sha256: string }>(
      this.db,
      sql`select r.id, r.sha256 from media_refs r join blobs b on b.sha256 = r.sha256
           where r.role = ${QQ_THUMB_ROLE} and r.message_seq is not null and r.forward_bundle_id is null
             and r.created_at >= ${since.toISOString()} and b.size >= 61440
             and not exists (select 1 from blob_variants v where v.sha256 = r.sha256 and v.variant = 'chat')
           order by r.id desc limit ${opts.limit ?? 5000}`,
    );
    let changed = 0;
    for (const c of candidates) {
      if (this.stopped) break;
      try {
        const shown = await this.processor.compactThumb(c.sha256);
        if (shown !== c.sha256 && (await this.ingest.thumbCompacted(c.id, shown))) changed += 1;
      } catch (error) {
        this.opts.logger?.debug({ err: error, refId: c.id }, 'thumb backfill failed');
      }
      await new Promise((resolve) => setTimeout(resolve, opts.pauseMs ?? 50));
    }
    if (candidates.length > 0) this.opts.logger?.info({ candidates: candidates.length, changed }, 'chat thumb backfill');
    return changed;
  }

  /** 有新的待下载媒体时调用，立即开始下一轮（不必等轮询间隔）。 */
  poke(): void {
    this.wake?.();
  }

  async stop(): Promise<void> {
    this.running = false;
    this.stopped = true;
    this.poke();
    await this.loop;
    await this.imageAgent?.close();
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

  /** 认领并处理一批；返回处理了多少个（测试里直接调用）。 */
  async runOnce(limit = this.opts.concurrency): Promise<number> {
    const refs = await this.claim(limit);
    await Promise.all(refs.map((ref) => this.process(ref)));
    return refs.length;
  }

  /**
   * 认领一批：正在被查看的会话优先，其次新的优先（积压时先让最近的消息出图；
   * 旧消息的链接若因此过期，会走"换新链接"）。
   */
  private async claim(limit: number): Promise<PendingRef[]> {
    const priority = this.opts.priorityChatIds?.() ?? [];
    const list = await rows(
      this.db,
      sql`update media_refs set fetch_state = 'fetching', attempts = attempts + 1
           where id in (
             select id from media_refs
              where fetch_state = 'pending'
                 or (fetch_state = 'failed' and next_attempt_at is not null and next_attempt_at <= now())
              order by ${priority.length > 0 ? sql`(chat_id in ${sqlList(priority)}) desc,` : sql``} id desc
              limit ${limit}
              for update skip locked)
           returning ${sql.raw(REF_COLUMNS)}`,
    );
    return list.map(toPendingRef);
  }

  /**
   * 马上下载这一个（客户端在等，例如看大图要原图），不排队；正被后台下载时等它下完。
   * 返回时下载已结束（成功、拿不到，或超时）。
   */
  async fetchNow(refId: number, timeoutMs = 90_000): Promise<void> {
    const claimed = await rows(
      this.db,
      sql`update media_refs set fetch_state = 'fetching', attempts = attempts + 1
           where id = ${refId} and fetch_state = 'pending'
       returning ${sql.raw(REF_COLUMNS)}`,
    );
    if (claimed[0]) {
      await this.process(toPendingRef(claimed[0]));
      return;
    }
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const row = await maybeOne<{ fetch_state: string }>(this.db, sql`select fetch_state from media_refs where id = ${refId}`);
      if (!row || (row.fetch_state !== 'pending' && row.fetch_state !== 'fetching')) return;
      await new Promise((resolve) => setTimeout(resolve, 300));
    }
  }

  private async process(ref: PendingRef): Promise<void> {
    try {
      // 客户端点开要的不受自动下载上限限制（只受总的硬上限）。
      const maxBytes = ref.requested ? Math.max(await this.maxBytesFor(ref.chatId), this.opts.requestedMaxBytes) : await this.maxBytesFor(ref.chatId);
      if (ref.size !== null && ref.size > maxBytes) {
        await this.ingest.mediaUnavailable(ref.id, 'skipped', `size ${ref.size} exceeds limit ${maxBytes}`);
        return;
      }
      let target = await this.target(ref, false);
      if (!target) {
        await this.ingest.mediaUnavailable(ref.id, 'expired', 'no download url');
        return;
      }
      let result = await this.download(target.url, target.headers, ref, maxBytes);
      if (result.kind === 'gone') {
        // 链接失效（rkey 过期等）：向上游换一次新链接再试。
        target = await this.target(ref, true);
        result = target ? await this.download(target.url, target.headers, ref, maxBytes) : result;
      }
      switch (result.kind) {
        case 'stored':
          await this.complete(ref, result);
          return;
        case 'too_large':
          await this.ingest.mediaUnavailable(ref.id, 'skipped', `exceeds limit ${maxBytes}`);
          return;
        case 'gone':
          await this.ingest.mediaUnavailable(ref.id, 'expired', `HTTP ${result.status}`);
          return;
        case 'error':
          await this.retryLater(ref, result.error);
          return;
      }
    } catch (error) {
      if (error instanceof SourceUnavailableError) {
        await this.postpone(ref, error.message);
        return;
      }
      await this.retryLater(ref, error instanceof Error ? error.message : String(error));
    }
  }

  /**
   * 冷存储的盘不在时，从 QQ 重新取回一份内容（用它出现过的媒体引用里的定位信息换链接下载），按 sha256 校验后放进热存储。
   * 同一内容同时只取一次。不改媒体引用的状态：盘回来后原件照样在。
   */
  rehydrate(sha256: string): Promise<RehydrateResult> {
    const running = this.rehydrating.get(sha256);
    if (running) return running;
    const task = this.doRehydrate(sha256).finally(() => this.rehydrating.delete(sha256));
    this.rehydrating.set(sha256, task);
    return task;
  }

  private async doRehydrate(sha256: string): Promise<RehydrateResult> {
    const blob = await this.media.getBlob(sha256);
    if (!blob) return 'expired';
    const refs = await rows(
      this.db,
      sql`select id, chat_id, kind, role, url, url_expires_at, size, name, mime, qq_md5, qq_file_uuid, qq_resource_id, qq_file_id, locator, attempts
            from media_refs where sha256 = ${sha256} order by id desc limit 5`,
    );
    let offline = false;
    for (const r of refs) {
      const ref: PendingRef = {
        id: r.id as number,
        chatId: r.chat_id as number,
        kind: r.kind as string,
        role: r.role as string,
        url: (r.url as string | null) ?? null,
        urlExpiresAt: toDate(r.url_expires_at),
        size: (r.size as number | null) ?? null,
        name: (r.name as string | null) ?? null,
        mime: (r.mime as string | null) ?? null,
        qqMd5: (r.qq_md5 as string | null) ?? null,
        qqFileUuid: (r.qq_file_uuid as string | null) ?? null,
        qqResourceId: (r.qq_resource_id as string | null) ?? null,
        qqFileId: (r.qq_file_id as string | null) ?? null,
        locator: (r.locator as Record<string, unknown> | null) ?? null,
        attempts: 0,
      };
      try {
        // 入库时的链接多半早过期了：直接向上游换新链接。
        const target = await this.target(ref, true);
        if (!target) continue;
        const result = await this.download(target.url, target.headers, ref, blob.size + 1, sha256);
        if (result.kind === 'stored' && result.sha256 === sha256) {
          this.opts.logger?.info({ sha256 }, 'restored from QQ while cold storage is offline');
          return 'restored';
        }
      } catch (error) {
        if (error instanceof SourceUnavailableError) offline = true;
        else this.opts.logger?.debug({ err: error, sha256 }, 'rehydrate attempt failed');
      }
    }
    return offline ? 'unavailable' : 'expired';
  }

  /** 上游暂时不在线（例如 Mac 休眠）：推迟一段时间再试，不消耗重试次数，客户端看到的仍是"下载中"。 */
  private async postpone(ref: PendingRef, reason: string): Promise<void> {
    await this.db.execute(
      sql`update media_refs
             set fetch_state = 'failed', attempts = greatest(attempts - 1, 0), last_error = ${reason.slice(0, 500)},
                 next_attempt_at = now() + make_interval(secs => ${this.opts.offlineRetryMs / 1000})
           where id = ${ref.id}`,
    );
  }

  private fetchUrl(url: string, headers: Record<string, string>, signal: AbortSignal) {
    if (this.imageAgent && isQqImageUrl(url)) {
      return directFetch(url, { headers, signal, dispatcher: this.imageAgent });
    }
    return fetch(url, { headers, signal });
  }

  private async download(
    url: string,
    headers: Record<string, string> | undefined,
    ref: PendingRef,
    maxBytes: number,
    knownSha256 = '',
  ): Promise<DownloadResult> {
    // 超时按「多久没收到数据」算，不按整个下载：原来 AbortSignal.timeout 连响应体一起算，
    // 慢速下几百 MB 的视频超过 2 分钟就被掐断，客户端一直等不到（2026-11-08）。
    const controller = new AbortController();
    const stall = setTimeout(() => controller.abort(new Error('download stalled')), this.opts.httpTimeoutMs);
    try {
      let response: Awaited<ReturnType<MediaFetcher['fetchUrl']>>;
      try {
        response = await this.fetchUrl(url, headers ?? {}, controller.signal);
      } catch (error) {
        return { kind: 'error', error: error instanceof Error ? error.message : String(error) };
      }
      if (GONE_STATUSES.has(response.status)) {
        await response.body?.cancel();
        return { kind: 'gone', status: response.status };
      }
      if (!response.ok || !response.body) {
        await response.body?.cancel();
        return { kind: 'error', error: `HTTP ${response.status}` };
      }
      const declared = Number(response.headers.get('content-length') ?? NaN);
      if (Number.isFinite(declared) && declared > maxBytes) {
        await response.body.cancel();
        return { kind: 'too_large' };
      }
      const mime = (response.headers.get('content-type') ?? '').split(';')[0]?.trim() || ref.mime || null;
      const total = Number.isFinite(declared) ? declared : (ref.size ?? 0);
      // 视频边下边播：知道总大小才行（播放器要 Content-Length）。
      const live =
        this.opts.live && ref.kind === 'video' && ref.role !== QQ_THUMB_ROLE && total > 0
          ? await this.opts.live.downloads.start(total, mime ?? 'video/mp4').catch(() => null)
          : null;
      // 视频、文件推进度给等着的客户端；图片只在点开看原图时推（原图按需，大的有几 MB）。
      const report =
        ref.role !== QQ_THUMB_ROLE && (ref.kind === 'video' || ref.kind === 'file' || (ref.kind === 'image' && ref.requested))
          ? await this.ingest.progressReporter(ref.id, total, knownSha256, live && this.opts.live ? this.opts.live.sign(live.id) : '').catch(() => null)
          : null;
      const web = Readable.fromWeb(response.body as import('node:stream/web').ReadableStream<Uint8Array>);
      let received = 0;
      // 边下边播：开头几个盒子到了就看 moov 在不在 mdat 后面，在后面就另开一个 Range 请求先把末尾取回来。
      let head: Buffer | null = live ? Buffer.alloc(0) : null;
      const fetchTail = (from: number) => {
        if (!live) return;
        live.startTail(from);
        const logger = this.opts.logger;
        void (async () => {
          const res = await this.fetchUrl(url, { ...(headers ?? {}), range: `bytes=${from}-` }, controller.signal);
          logger?.info({ refId: ref.id, from, total, status: res.status }, 'live video: fetching moov at the end first');
          if (res.status !== 206 || !res.body) {
            await res.body?.cancel();
            return;
          }
          for await (const chunk of Readable.fromWeb(res.body as import('node:stream/web').ReadableStream<Uint8Array>)) {
            await live.writeTail(chunk as Uint8Array);
            // 主下载已经追到末尾那段了：不用再取。
            if (received >= from) break;
          }
        })().catch(() => undefined);
      };
      const counted = Readable.from(
        (async function* () {
          for await (const chunk of web) {
            received += (chunk as Uint8Array).length;
            stall.refresh();
            // 边下边播的那份写不进去（磁盘满等）不影响正式下载。
            if (live) await live.write(chunk as Uint8Array).catch(() => undefined);
            if (head) {
              head = Buffer.concat([head, chunk as Uint8Array]);
              const moov = moovAfterMdat(head, total);
              if (moov !== undefined || head.length > 65_536) {
                // 播放器按 512 KiB 对齐来读（2026-11-08 实测 moov 在 34124814，它要 bytes=34078720-）：
                // 从 moov 前面再留 1 MiB、按 1 MiB 对齐的位置开始取。
                if (typeof moov === 'number') fetchTail(Math.max(0, Math.floor(moov / 1_048_576) * 1_048_576 - 1_048_576));
                head = null;
              }
            }
            report?.(received);
            yield chunk;
          }
        })(),
      );
      try {
        const blob = await this.media.storeBlob(counted, {
          kind: ref.kind,
          ...(mime ? { mime } : {}),
          maxBytes,
        });
        live?.finish(true);
        return { kind: 'stored', sha256: blob.sha256, size: blob.size, mime: blob.mime };
      } catch (error) {
        live?.finish(false);
        if (error instanceof TooLargeError) return { kind: 'too_large' };
        return { kind: 'error', error: error instanceof Error ? error.message : String(error) };
      }
    } finally {
      clearTimeout(stall);
    }
  }

  /** 下载地址：QQ 缩略图引用把原图链接换成缩略图档。 */
  private async target(ref: PendingRef, forceRefresh: boolean): Promise<FetchTarget | null> {
    const t = await this.source.resolve(ref, forceRefresh);
    if (!t || ref.role !== QQ_THUMB_ROLE || t.url.startsWith('data:')) return t;
    const url = qqThumbUrl(t.url);
    return url ? { ...t, url } : null;
  }

  /** 生成（或复用）派生版本，再把引用标记为已存储。QQ 缩略图另存一份压紧的给气泡显示（见 compactThumb）。 */
  private async complete(ref: PendingRef, stored: { sha256: string; size: number; mime: string | null }): Promise<void> {
    if (ref.role === QQ_THUMB_ROLE) {
      const shown = this.processor ? await this.processor.compactThumb(stored.sha256) : stored.sha256;
      await this.ingest.thumbStored(ref.id, stored, shown);
      return;
    }
    const extra = this.processor ? await this.processor.process(stored.sha256, ref.kind) : {};
    await this.ingest.mediaStored(ref.id, stored, extra);
  }

  private async retryLater(ref: PendingRef, error: string): Promise<void> {
    if (ref.attempts >= this.opts.maxAttempts) {
      await this.ingest.mediaUnavailable(ref.id, 'failed', `gave up after ${ref.attempts} attempts: ${error}`);
      return;
    }
    const exp = Math.min(this.opts.backoffBaseMs * 2 ** (ref.attempts - 1), this.opts.backoffMaxMs);
    const delayMs = Math.round(exp * (0.8 + Math.random() * 0.4));
    await this.db.execute(
      sql`update media_refs
             set fetch_state = 'failed', last_error = ${error.slice(0, 500)},
                 next_attempt_at = now() + make_interval(secs => ${delayMs / 1000})
           where id = ${ref.id}`,
    );
  }

  /** 自动下载大小上限：会话 > 会话类型 > 全局 > 默认。 */
  private async maxBytesFor(chatId: number): Promise<number> {
    const chat = await maybeOne<{ scene: Scene; account_id: number }>(
      this.db,
      sql`select c.scene, q.account_id from chats c join qq_accounts q on q.id = c.qq_account_id where c.id = ${chatId}`,
    );
    if (!chat) return this.opts.defaultMaxBytes;
    const policies = await rows<{ scope: PolicyRecord['scope']; scene: Scene | null; chat_id: number | null; auto_fetch_max_bytes: number | null }>(
      this.db,
      sql`select scope, scene, chat_id, auto_fetch_max_bytes from storage_policies
           where account_id = ${chat.account_id} and auto_fetch_max_bytes is not null`,
    );
    const limit = resolveScoped(
      policies.map((p) => ({ scope: p.scope, scene: p.scene, chatId: p.chat_id, value: p.auto_fetch_max_bytes! })),
      { chatId, scene: chat.scene },
    );
    return limit ?? this.opts.defaultMaxBytes;
  }
}

const REF_COLUMNS =
  'id, chat_id, kind, role, url, url_expires_at, size, name, mime, qq_md5, qq_file_uuid, qq_resource_id, qq_file_id, locator, attempts, requested_at';

function toPendingRef(r: Record<string, unknown>): PendingRef {
  return {
    id: r.id as number,
    chatId: r.chat_id as number,
    kind: r.kind as string,
    role: r.role as string,
    url: (r.url as string | null) ?? null,
    urlExpiresAt: toDate(r.url_expires_at),
    size: (r.size as number | null) ?? null,
    name: (r.name as string | null) ?? null,
    mime: (r.mime as string | null) ?? null,
    qqMd5: (r.qq_md5 as string | null) ?? null,
    qqFileUuid: (r.qq_file_uuid as string | null) ?? null,
    qqResourceId: (r.qq_resource_id as string | null) ?? null,
    qqFileId: (r.qq_file_id as string | null) ?? null,
    locator: (r.locator as Record<string, unknown> | null) ?? null,
    attempts: r.attempts as number,
    requested: r.requested_at != null,
  };
}
