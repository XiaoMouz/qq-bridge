// 盯着正在进行的发送：把内核的消息、富媒体事件对到某一次 x.send 上，用来
// - 报上传进度（服务端 → QQ 这一段）；
// - NapCat 等超时后，确认那条消息到底发出去没有。
//
// 怎么对上：NapCat 的 send_*_msg 在发完之前不告诉我们 msgId，但内核一加入待发消息就会回调 onAddSendMsg（NapCat 自己的
// message_sent 也靠它），里面有 msgId、会话和消息元素。会话、元素类型、文件大小都对得上、而且只有一个发送对得上时才认领，
// 之后只认 msgId。拿不准就不认领：宁可没有进度，也不报到别的消息上。
//
// 上传进度事件（onRichMediaProgerssUpdate，QQ 就是这么拼的）的真实数据还没抓到过（2027-01-01）。字段名参照同类的
// onRichMediaDownloadComplete，取值不合理就不报；每个进程把头几条的结构打进日志，部署后据此核对（lessons.md L2）。
import type { NapCatCoreLike, PluginLogger } from '../napcat.js';
import { msgApi } from '../core.js';

/** NapCat 的 SendStatusType（其中 1、2 是 NapCat 自己在用的；0 = 失败只在 NapCat 超时之后才拿来判断）。 */
export const SendStatus = { failed: 0, sending: 1, success: 2 } as const;

const LISTENER = 'NodeIKernelMsgListener';
const EVENTS = ['onAddSendMsg', 'onMsgInfoListUpdate', 'onRichMediaProgerssUpdate', 'onRichMediaUploadComplete'] as const;
type EventName = (typeof EVENTS)[number];

/** NapCat 的 eventWrapper 没有取消登记的接口，登记只能等它到期；到期再续。 */
const LISTEN_MS = 7 * 24 * 3600_000;
const REPORT_INTERVAL_MS = 500;
const LOG_PER_EVENT = 5;

const ELEMENT_TYPE: Record<string, number> = { image: 2, file: 3, record: 4, video: 5 };
const MEDIA_ELEMENTS = new Set(Object.values(ELEMENT_TYPE));
/** 文字、@、表情、回复。 */
const PLAIN_ELEMENTS = new Set([1, 6, 7]);

export interface ActiveSend {
  id: string;
  group: boolean;
  peerUin: string;
  peerUid: string | null;
  /** 消息里媒体元素的类型（排好序）；null = 合并转发等，不认领。 */
  mediaTypes: number[] | null;
  /** 只有单个视频 / 文件、并且知道大小时才有：只有这种报进度。 */
  fileBytes: number | null;
  msgId: string | null;
  /** 内核给的会话，查询消息状态用。 */
  peer: { chatType: number; peerUid: string } | null;
  /** 有两条待发消息都像它：不再相信任何一条。 */
  ambiguous: boolean;
  lastActivityAt: number;
  reported: number;
  reportedAt: number;
}

export interface SentState {
  /** null = 查到的记录里没有状态；'missing' = QQ 里没有这条。 */
  status: number | 'missing' | null;
  msgSeq?: string;
}

interface Dispatch {
  target: { onKernelEvent(name: string, args: unknown[]): void; ensureListeners(): void; emit(id: string, sent: number, total: number): void } | null;
  /** 事件名 → 登记在哪个 eventWrapper 上。 */
  registered: Map<string, unknown>;
  active: Map<string, ActiveSend>;
  logged: Record<string, number>;
}

/**
 * 进程级状态：插件热重载很多次，内核监听只登记一次，事件交给「当前」的实例；进行中的发送也留在这里，
 * 重载前开始的上传在重载后还能继续报进度。
 */
function dispatch(): Dispatch {
  const g = globalThis as unknown as Record<symbol, Dispatch | undefined>;
  return (g[Symbol.for('qqbridge.send.dispatch')] ??= { target: null, registered: new Map(), active: new Map(), logged: {} });
}

export interface TrackerOptions {
  report: (id: string, sent: number, total: number) => void;
  resolveUid?: (uin: string) => Promise<string | null>;
  now?: () => number;
}

export class SendTracker {
  private readonly now: () => number;
  private warned = false;

  constructor(
    private readonly core: NapCatCoreLike,
    private readonly logger: PluginLogger,
    private readonly opts: TrackerOptions,
  ) {
    this.now = opts.now ?? Date.now;
  }

  start(): void {
    dispatch().target = this;
    this.ensureListeners();
  }

  stop(): void {
    const d = dispatch();
    if (d.target === this) d.target = null;
  }

  begin(p: { id: string; chatType: number; peerUin: string; message: unknown[]; mediaBytes?: number }): ActiveSend {
    this.ensureListeners();
    const group = Number(p.chatType) === 2;
    const types = (p.message as { type?: unknown }[]).map((s) => String(s?.type));
    const media = types.filter((t) => t in ELEMENT_TYPE);
    const single = types.length === 1 && (types[0] === 'video' || types[0] === 'file');
    const send: ActiveSend = {
      id: p.id,
      group,
      peerUin: String(p.peerUin),
      peerUid: group ? String(p.peerUin) : null,
      mediaTypes: types.includes('node') ? null : media.map((t) => ELEMENT_TYPE[t]!).sort(),
      fileBytes: single && Number.isSafeInteger(p.mediaBytes) && p.mediaBytes! > 0 ? p.mediaBytes! : null,
      msgId: null,
      peer: null,
      ambiguous: false,
      lastActivityAt: this.now(),
      reported: 0,
      reportedAt: 0,
    };
    dispatch().active.set(send.id, send);
    // 不等它：NapCat 自己发送前也要先查 uid，轮到 onAddSendMsg 时早就有了。
    if (!group) void this.opts.resolveUid?.(send.peerUin).then((uid) => (send.peerUid = uid), () => undefined);
    return send;
  }

  /** 发送结束。成功时补一次满值（报过进度才补：没报过的客户端本来就没在显示进度）。 */
  end(send: ActiveSend, success: boolean): void {
    if (success && send.fileBytes !== null && send.reported > 0) this.report(send, send.fileBytes);
    const { active } = dispatch();
    if (active.get(send.id) === send) active.delete(send.id);
  }

  /** 直接问 QQ 这条消息现在的状态；内部接口不在、查询出错时抛错。 */
  async query(peer: { chatType: number; peerUid: string }, msgId: string): Promise<SentState> {
    // 参数不合规会让 QQ 进程崩溃（NapCat 源码注释），先自己检查。
    if (!msgId || !peer.peerUid || !Number.isInteger(peer.chatType)) throw new Error('invalid message reference');
    const res = await msgApi(this.core).getMsgsByMsgId({ chatType: peer.chatType, peerUid: peer.peerUid, guildId: '' }, [msgId]);
    if (!Array.isArray(res?.msgList)) throw new Error('getMsgsByMsgId returned no list');
    const record = res.msgList.find((m: any) => String(m?.msgId) === msgId);
    if (!record) return { status: 'missing' };
    return { status: typeof record.sendStatus === 'number' ? record.sendStatus : null, ...seqOf(record) };
  }

  /** 每个事件整个进程只登记一次（eventWrapper 实例换了才重新登记）。 */
  ensureListeners(): void {
    const d = dispatch();
    const wrapper = (this.core as any)?.eventWrapper;
    if (typeof wrapper?.registerListen !== 'function') {
      if (!this.warned) this.logger.warn('[qqbridge] send progress disabled: eventWrapper.registerListen is missing');
      this.warned = true;
      return;
    }
    for (const name of EVENTS) {
      if (d.registered.get(name) === wrapper) continue;
      d.registered.set(name, wrapper);
      const since = Date.now();
      const expired = () => {
        const current = dispatch();
        if (current.registered.get(name) === wrapper) current.registered.delete(name);
        // 一登记就失败说明接口变了，不在这里反复重试（下次发送时会再试）。
        if (Date.now() - since > LISTEN_MS / 2) current.target?.ensureListeners();
      };
      try {
        // checker 永远返回 false：只借它听事件，不让 NapCat 认为等到了。
        Promise.resolve(wrapper.registerListen(`${LISTENER}/${name}`, makeChecker(name), 1, LISTEN_MS)).then(expired, expired);
      } catch (error) {
        d.registered.delete(name);
        this.logger.warn('[qqbridge] cannot listen to', name, error instanceof Error ? error.message : error);
      }
    }
  }

  onKernelEvent(name: string, args: unknown[]): void {
    if (dispatch().active.size === 0) return;
    switch (name as EventName) {
      case 'onAddSendMsg':
        this.onRecord(args[0]);
        return;
      case 'onMsgInfoListUpdate':
        if (Array.isArray(args[0])) for (const record of args[0]) this.onRecord(record);
        return;
      case 'onRichMediaProgerssUpdate':
      case 'onRichMediaUploadComplete':
        this.onTransfer(name, args[0]);
        return;
    }
  }

  emit(id: string, sent: number, total: number): void {
    this.opts.report(id, sent, total);
  }

  private onRecord(raw: unknown): void {
    const record = raw as Record<string, any> | null;
    const msgId = validMsgId(record?.msgId);
    if (!record || !msgId) return;
    const sends = [...dispatch().active.values()];
    const bound = sends.find((s) => s.msgId === msgId);
    if (bound) {
      bound.lastActivityAt = this.now();
      return;
    }
    if (record.sendStatus !== SendStatus.sending) return;
    const matches = sends.filter((s) => matchesRecord(s, record));
    for (const s of matches) {
      if (matches.length > 1 || s.msgId !== null) {
        s.ambiguous = true;
        s.msgId = null;
      }
    }
    const only = matches.length === 1 ? matches[0]! : null;
    if (!only || only.ambiguous) return;
    only.msgId = msgId;
    only.peer = { chatType: Number(record.chatType), peerUid: String(record.peerUid) };
    only.lastActivityAt = this.now();
  }

  private onTransfer(name: string, raw: unknown): void {
    const info = raw as Record<string, unknown> | null;
    if (!info || typeof info !== 'object') return;
    const msgId = validMsgId(info.msgId);
    const sends = [...dispatch().active.values()].filter((s) => s.mediaTypes?.length);
    if (sends.length === 0) return;
    let send = msgId ? sends.find((s) => s.msgId === msgId) : undefined;
    this.logShape(name, info, Boolean(send));
    const sent = byteCount(info.fileProgress);
    const total = byteCount(info.totalSize);
    if (!msgId) {
      // 事件里没有 msgId：同类会话只有一个带媒体的发送、总大小又完全一致，才算它的。
      // 有 msgId 却对不上的一律不算（别人发来的文件正在下载，也可能走这个事件）。
      const same = sends.filter((s) => sameChatType(s, Number(info.chatType)));
      if (same.length === 1 && !same[0]!.ambiguous && total !== null && same[0]!.fileBytes === total) send = same[0];
    }
    if (!send) return;
    send.lastActivityAt = this.now();
    if (sent === null || total === null || send.fileBytes === null || total !== send.fileBytes || sent > total) return;
    // 总数是字节、进度却一直在 100 以内：像是百分比，单位没核实前不报。
    if (sent <= 100 && total > 100_000) return;
    this.report(send, sent);
  }

  /** 只增不减，约每 0.5 秒一次；满值立即报，只报一次。 */
  private report(send: ActiveSend, sent: number): void {
    const total = send.fileBytes!;
    if (sent <= send.reported) return;
    const now = this.now();
    if (sent < total && now - send.reportedAt < REPORT_INTERVAL_MS) return;
    send.reported = sent;
    send.reportedAt = now;
    dispatch().target?.emit(send.id, sent, total);
  }

  private logShape(name: string, info: Record<string, unknown>, matched: boolean): void {
    const { logged } = dispatch();
    const n = logged[name] ?? 0;
    if (n >= LOG_PER_EVENT) return;
    logged[name] = n + 1;
    this.logger.info(`[qqbridge] sample ${name} msgIdMatched=${matched} ${JSON.stringify(describeShape(info))}`);
  }
}

// 独立函数而不是闭包：登记一次要用很多天，不能把某个插件实例一直留在内存里。
function makeChecker(name: string): (...args: unknown[]) => boolean {
  return (...args) => {
    try {
      dispatch().target?.onKernelEvent(name, args);
    } catch {
      // NapCat 在内核回调里调用这里，出错不能影响它。
    }
    return false;
  };
}

function sameChatType(send: ActiveSend, chatType: number): boolean {
  // 私聊：NapCat 会自己把有临时会话记录的人换成临时会话（100）。
  return send.group ? chatType === 2 : chatType === 1 || chatType === 100;
}

function matchesRecord(send: ActiveSend, record: Record<string, any>): boolean {
  if (send.mediaTypes === null || !sameChatType(send, Number(record.chatType)) || !record.peerUid) return false;
  const samePeer = (send.peerUid !== null && String(record.peerUid) === send.peerUid) || String(record.peerUin) === send.peerUin;
  if (!samePeer || !Array.isArray(record.elements) || record.elements.length === 0) return false;
  const types = record.elements.map((e: any) => Number(e?.elementType));
  if (!types.every((t: number) => MEDIA_ELEMENTS.has(t) || PLAIN_ELEMENTS.has(t))) return false;
  if (types.filter((t: number) => MEDIA_ELEMENTS.has(t)).sort().join() !== send.mediaTypes.join()) return false;
  if (send.fileBytes === null) return true;
  const size = byteCount(record.elements[0]?.videoElement?.fileSize ?? record.elements[0]?.fileElement?.fileSize);
  return size === null || size === send.fileBytes;
}

function validMsgId(value: unknown): string | null {
  return typeof value === 'string' && /^[1-9]\d*$/.test(value) ? value : null;
}

function byteCount(value: unknown): number | null {
  const n = typeof value === 'number' ? value : typeof value === 'string' && /^\d+$/.test(value) ? Number(value) : NaN;
  return Number.isSafeInteger(n) && n >= 0 ? n : null;
}

export function seqOf(record: { msgSeq?: unknown }): { msgSeq?: string } {
  return validMsgId(String(record.msgSeq ?? '')) ? { msgSeq: String(record.msgSeq) } : {};
}

const NUMERIC_FIELD = /progress|size|speed|code|status|step|type|thumb/i;
const PRIVATE_FIELD = /uin|uid|peer|name|path|msg$/i;

/** 只留字段名、类型和数值（进度、大小、状态这几类）；文件名、路径、uid、消息 id 只记类型和长度。 */
export function describeShape(info: Record<string, unknown>): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(info).slice(0, 48)) {
    if (value === null || typeof value === 'boolean') out[key] = value;
    else if (typeof value === 'number') out[key] = PRIVATE_FIELD.test(key) ? 'number' : value;
    else if (typeof value === 'string') {
      const numeric = /^-?\d+$/.test(value) && NUMERIC_FIELD.test(key) && !PRIVATE_FIELD.test(key);
      out[key] = numeric ? `"${value}"` : `string(${value.length})`;
    } else if (typeof value === 'object') out[key] = Array.isArray(value) ? `array(${value.length})` : { keys: Object.keys(value).slice(0, 48) };
    else out[key] = typeof value;
  }
  return out;
}
