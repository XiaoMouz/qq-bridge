// 发送消息（服务端发件箱 → 插件 x.send → NapCat send_*_msg）。
// 按 client_random_id 去重：服务端超时重试、插件重启后重试都只会发出一条——
// 进行中的请求共用同一个结果，已完成的结果落盘保留最近 2000 条。
// NapCat 等超时不等于没发出去（它只是不再等了，QQ 还在传）：先问清楚那条消息的状态再给结果，见 settle。
import fs from 'node:fs';
import path from 'node:path';
import type { NapCatPluginContext, PluginLogger } from '../napcat.js';
import { callAction } from './actions.js';
import type { RecalledKey } from './forwarder.js';
import { SendStatus, type ActiveSend, type SendTracker } from './send-tracker.js';

export interface SendParams {
  clientRandomId: string;
  chatType: number;
  peerUin: string;
  /** 群临时会话：对方所在的群。 */
  viaGroupId?: string;
  message: unknown[];
  /** 消息里媒体的总字节数（旧服务端不带）：用来估超时、核对上传进度。 */
  mediaBytes?: number;
}

export interface SendResult {
  /** NapCat 的短 id；超时后自己确认发出的没有。 */
  messageId?: number;
  msgSeq?: string;
  msgId?: string;
}

const KEEP = 2000;

/** NapCat 等不到发送结果时的报错（helper/event.ts 的 callNormalEventV2）。 */
const SEND_TIMEOUT = /^Timeout: NTEvent[\s\S]*NodeIKernelMsgService\/sendMsg/;
export const UNCONFIRMED = '发送超时，没能确认是否已经发出；重发前请先在 QQ 里看一下';
export const STILL_SENDING = '上一次发送 QQ 还没有给出结果，为避免发出两条，先不重发';

interface SharedState {
  inflight: Map<string, Promise<SendResult>>;
  done: Map<string, SendResult>;
  /** 没能确认结果的发送：同一个 id 再来时先查它，确定没发出去才真的重发。 */
  uncertain: Map<string, { msgId: string; peer: { chatType: number; peerUid: string } }>;
}

/** 插件热重载时 NapCat 里的发送还在继续：进行中的结果留在进程里，新实例接着用，不会因为重载又发一条。 */
function sharedState(file: string): SharedState {
  const g = globalThis as unknown as Record<symbol, Map<string, SharedState> | undefined>;
  const all = (g[Symbol.for('qqbridge.sender.state')] ??= new Map());
  let state = all.get(file);
  if (!state) {
    state = { inflight: new Map(), done: new Map(), uncertain: new Map() };
    try {
      for (const [id, result] of JSON.parse(fs.readFileSync(file, 'utf8')) as [string, SendResult][]) state.done.set(id, result);
    } catch {
      // 第一次运行
    }
    all.set(file, state);
  }
  return state;
}

export interface SenderOptions {
  tracker?: SendTracker;
  /** NapCat 超时后多久问一次状态。 */
  pollMs?: number;
  /** NapCat 超时后，QQ 这么久没有任何动静就不再等（文字、带媒体）。 */
  idleMs?: number;
  mediaIdleMs?: number;
  maxFollowMs?: number;
}

export class Sender {
  private readonly inflight: SharedState['inflight'];
  private readonly done: SharedState['done'];
  private readonly uncertain: SharedState['uncertain'];
  private readonly file: string;

  constructor(
    private readonly ctx: NapCatPluginContext,
    private readonly keys: { lookup(shortId: number): RecalledKey | undefined },
    dataDir: string,
    private readonly logger: PluginLogger,
    private readonly opts: SenderOptions = {},
  ) {
    this.file = path.join(dataDir, 'sent.json');
    ({ inflight: this.inflight, done: this.done, uncertain: this.uncertain } = sharedState(this.file));
  }

  send(params: SendParams): Promise<SendResult> {
    const id = String(params?.clientRandomId ?? '');
    if (!id) return Promise.reject(new Error('x.send: clientRandomId is required'));
    const finished = this.done.get(id);
    if (finished) return Promise.resolve(finished);
    const running = this.inflight.get(id);
    if (running) return running;
    const task = this.doSend(params)
      .then((result) => {
        this.done.set(id, result);
        while (this.done.size > KEEP) this.done.delete(this.done.keys().next().value!);
        this.persist();
        return result;
      })
      .finally(() => this.inflight.delete(id));
    this.inflight.set(id, task);
    return task;
  }

  private async doSend(p: SendParams): Promise<SendResult> {
    if (!Array.isArray(p.message) || p.message.length === 0) throw new Error('x.send: message is empty');
    const group = Number(p.chatType) === 2;
    const peer = Number(p.peerUin);
    if (!Number.isSafeInteger(peer) || peer <= 0) throw new Error('x.send: invalid peer');
    const id = String(p.clientRandomId);
    const earlier = await this.checkUncertain(id);
    if (earlier) return earlier;
    const active = this.opts.tracker?.begin({ id, chatType: p.chatType, peerUin: p.peerUin, message: p.message, mediaBytes: p.mediaBytes });
    let success = false;
    const startedAt = Date.now();
    try {
      const timeout = napcatTimeoutMs(p);
      const extra = timeout === null ? {} : { timeout };
      let result: SendResult;
      try {
        const data = await callAction(
          this.ctx,
          group ? 'send_group_msg' : 'send_private_msg',
          group
            ? { group_id: peer, message: p.message, ...extra }
            : { user_id: peer, ...(Number(p.viaGroupId) > 0 ? { group_id: Number(p.viaGroupId) } : {}), message: p.message, ...extra },
        );
        result = await this.resolveKey(data as { message_id?: unknown } | null);
      } catch (error) {
        result = await this.settle(id, active, error, startedAt + (timeout ?? 0));
      }
      success = true;
      return result;
    } finally {
      if (active) this.opts.tracker?.end(active, success);
    }
  }

  /** 上次没能确认结果的同一条：已经发出就直接返回；确定没发出去返回 null（可以重发）；还说不准就不重发。 */
  private async checkUncertain(id: string): Promise<SendResult | null> {
    const last = this.uncertain.get(id);
    const tracker = this.opts.tracker;
    if (!last || !tracker) return null;
    const state = await tracker.query(last.peer, last.msgId).catch(() => null);
    if (state?.status === SendStatus.success) {
      this.uncertain.delete(id);
      return { msgId: last.msgId, ...(state.msgSeq ? { msgSeq: state.msgSeq } : {}) };
    }
    if (state?.status !== SendStatus.failed && state?.status !== 'missing') throw new Error(STILL_SENDING);
    this.uncertain.delete(id);
    return null;
  }

  /**
   * NapCat 报错后定结果。认领到 msgId 的去问 QQ：已发出算成功；QQ 也说失败才算失败；还在发就接着等，
   * 直到过了按大小估的时间、而且很久没有动静。NapCat 的超时上限默认 30 分钟（onebot 配置 timeout.maxTimeout），
   * 更大的文件全靠这里等。
   */
  private async settle(id: string, active: ActiveSend | undefined, error: unknown, expectedBy: number): Promise<SendResult> {
    const timedOut = error instanceof Error && SEND_TIMEOUT.test(error.message);
    const tracker = this.opts.tracker;
    if (!active?.msgId || !active.peer || !tracker) {
      if (!timedOut) throw error;
      this.logger.warn('[qqbridge] send timed out and cannot be matched to a QQ message');
      throw new Error(UNCONFIRMED);
    }
    const { msgId, peer } = active;
    const startedAt = Date.now();
    const idleMs = active.mediaTypes?.length ? (this.opts.mediaIdleMs ?? 5 * 60_000) : (this.opts.idleMs ?? 30_000);
    let failures = 0;
    for (;;) {
      const state = await tracker.query(peer, msgId).catch((e: unknown) => {
        this.logger.warn('[qqbridge] cannot query send status:', e instanceof Error ? e.message : e);
        return null;
      });
      if (state?.status === SendStatus.success) {
        this.logger.info('[qqbridge] NapCat reported a send error but QQ did send it');
        return { msgId, ...(state.msgSeq ? { msgSeq: state.msgSeq } : {}) };
      }
      if (!timedOut) throw error;
      failures = state?.status === SendStatus.failed ? failures + 1 : 0;
      if (failures >= 2) throw new Error('QQ 没能发出这条消息');
      const now = Date.now();
      const quiet = now >= expectedBy && now - Math.max(startedAt, active.lastActivityAt) >= idleMs;
      if (quiet || now - startedAt >= (this.opts.maxFollowMs ?? 2 * 3600_000)) {
        this.uncertain.set(id, { msgId, peer });
        while (this.uncertain.size > 200) this.uncertain.delete(this.uncertain.keys().next().value!);
        throw new Error(UNCONFIRMED);
      }
      await new Promise((resolve) => setTimeout(resolve, this.opts.pollMs ?? 3000));
    }
  }

  private async resolveKey(data: { message_id?: unknown } | null): Promise<SendResult> {
    const messageId = Number(data?.message_id);
    if (!Number.isFinite(messageId)) throw new Error('send succeeded without a message_id');
    // 真实 seq：发送成功时 NapCat 通常已经上报了 message_sent 事件（插件记得短 id → seq）；没有再查 get_msg。
    let key = this.keys.lookup(messageId);
    if (!key) {
      try {
        const msg = (await callAction(this.ctx, 'get_msg', { message_id: messageId })) as { real_seq?: unknown } | null;
        if (msg?.real_seq) key = { msgSeq: String(msg.real_seq) };
      } catch (error) {
        this.logger.warn('[qqbridge] sent, but cannot resolve seq:', error instanceof Error ? error.message : error);
      }
    }
    return { messageId, ...(key?.msgSeq ? { msgSeq: key.msgSeq } : {}), ...(key?.msgId ? { msgId: key.msgId } : {}) };
  }

  private persist(): void {
    try {
      fs.mkdirSync(path.dirname(this.file), { recursive: true });
      const tmp = `${this.file}.tmp`;
      fs.writeFileSync(tmp, JSON.stringify([...this.done.entries()]));
      fs.renameSync(tmp, this.file);
    } catch (error) {
      this.logger.warn('[qqbridge] cannot persist sent ids:', error instanceof Error ? error.message : error);
    }
  }
}

/**
 * 带媒体时给 NapCat 的超时：它自己按 10 秒 + 256 KB/s 估，上行慢一点就会在还在传的时候报错。
 * 这里按 60 秒 + 128 KB/s；不知道大小（旧服务端）、没有媒体、合并转发（NapCat 不看这个参数）时用它自己的。
 */
export function napcatTimeoutMs(p: Pick<SendParams, 'message' | 'mediaBytes'>): number | null {
  const bytes = Number(p.mediaBytes);
  if (!Number.isSafeInteger(bytes) || bytes <= 0 || (p.message as { type?: unknown }[]).some((s) => s?.type === 'node')) return null;
  return 60_000 + Math.ceil((bytes / (128 * 1024)) * 1000);
}
