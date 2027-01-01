import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { NapCatPluginContext } from '../src/napcat.js';
import { Sender, STILL_SENDING, UNCONFIRMED, napcatTimeoutMs } from '../src/upstream/sender.js';
import { SendTracker, describeShape } from '../src/upstream/send-tracker.js';

const logger = { log: vi.fn(), info: vi.fn(), warn: vi.fn(), error: vi.fn() };
const SIZE = 50_000_000;
const TIMEOUT = new Error('Timeout: NTEvent serviceAndMethod:NodeIKernelMsgService/sendMsg ListenerName:x EventRet:\n{"result":0}\n');

/** NapCat 的 eventWrapper：登记了就一直在（没有取消接口）。 */
function fakeKernel() {
  const listeners: { event: string; checker: (...args: unknown[]) => boolean }[] = [];
  const messages = new Map<string, any>();
  const core = {
    eventWrapper: {
      registerListen: vi.fn((event: string, checker: (...args: unknown[]) => boolean) => {
        listeners.push({ event, checker });
        return new Promise(() => undefined);
      }),
    },
    apis: { MsgApi: { getMsgsByMsgId: vi.fn(async (_peer: unknown, [id]: string[]) => ({ msgList: messages.has(id!) ? [messages.get(id!)] : [] })) } },
  };
  const fire = (name: string, arg: unknown) => {
    for (const l of listeners) if (l.event.endsWith(`/${name}`)) expect(l.checker(arg)).toBe(false);
  };
  return { core, listeners, messages, fire };
}

const record = (msgId: string, o: Record<string, unknown> = {}) => ({
  msgId,
  sendStatus: 1,
  chatType: 2,
  peerUid: '600001',
  peerUin: '600001',
  elements: [{ elementType: 5, videoElement: { fileSize: String(SIZE) } }],
  ...o,
});
const transfer = (msgId: unknown, sent: unknown, total: unknown = String(SIZE), chatType = 2) => ({ msgId, fileProgress: sent, totalSize: total, chatType });
const video = (id: string, peerUin = '600001') => ({ id, chatType: 2, peerUin, message: [{ type: 'video', data: {} }], mediaBytes: SIZE });

let k: ReturnType<typeof fakeKernel>;
let reports: [string, number, number][];
let now: number;
let tracker: SendTracker;
const PROGRESS = 'onRichMediaProgerssUpdate';

beforeEach(() => {
  for (const key of ['qqbridge.send.dispatch', 'qqbridge.sender.state']) delete (globalThis as any)[Symbol.for(key)];
  vi.clearAllMocks();
  k = fakeKernel();
  reports = [];
  now = 1_000_000;
  tracker = new SendTracker(k.core, logger, { report: (...r) => reports.push(r), now: () => now });
  tracker.start();
});

describe('SendTracker', () => {
  it('reports growing progress of the matched message, throttled, and ends with the full size', () => {
    const send = tracker.begin(video('1'));
    k.fire('onAddSendMsg', record('900'));
    k.fire(PROGRESS, transfer('900', '1000000'));
    now += 100;
    k.fire(PROGRESS, transfer('900', '2000000')); // 太密
    now += 500;
    k.fire(PROGRESS, transfer('900', '3000000'));
    now += 500;
    k.fire(PROGRESS, transfer('900', '2500000')); // 倒退
    k.fire(PROGRESS, transfer('901', '9000000')); // 别的消息
    tracker.end(send, true);
    expect(reports).toEqual([['1', 1_000_000, SIZE], ['1', 3_000_000, SIZE], ['1', SIZE, SIZE]]);
    k.fire(PROGRESS, transfer('900', '4000000'));
    expect(reports).toHaveLength(3);
  });

  it('ignores missing, malformed and implausible values', () => {
    const send = tracker.begin(video('1'));
    k.fire('onAddSendMsg', record('900'));
    for (const info of [null, 'x', {}, transfer('900', undefined), transfer('900', 'abc'), transfer('900', '5', '0'), transfer('900', '2000000', '3000000'),
      transfer('900', String(SIZE + 1)), transfer('900', '37') /* 像百分比 */]) k.fire(PROGRESS, info);
    tracker.end(send, true);
    expect(reports).toEqual([]);
  });

  it('does not guess when two sends or two messages look alike', () => {
    tracker.begin(video('1'));
    tracker.begin(video('2'));
    k.fire('onAddSendMsg', record('900'));
    k.fire(PROGRESS, transfer('900', '1000000'));
    k.fire(PROGRESS, transfer(undefined, '1000000')); // 没有 msgId，又不止一个在传
    expect(reports).toEqual([]);

    tracker.begin(video('3', '600003'));
    const other = { peerUid: '600003', peerUin: '600003' };
    k.fire('onAddSendMsg', record('910', other));
    k.fire('onAddSendMsg', record('911', other));
    k.fire(PROGRESS, transfer('910', '1000000'));
    expect(reports).toEqual([]);
  });

  it('only claims a message with the same chat, element types and size', () => {
    tracker.begin(video('1'));
    k.fire('onAddSendMsg', record('900', { peerUid: '1', peerUin: '1' }));
    k.fire('onAddSendMsg', record('901', { elements: [{ elementType: 3, fileElement: { fileSize: String(SIZE) } }] }));
    k.fire('onAddSendMsg', record('902', { elements: [{ elementType: 5, videoElement: { fileSize: '1' } }] }));
    k.fire('onAddSendMsg', record('903', { sendStatus: 2 }));
    for (const id of ['900', '901', '902', '903']) k.fire(PROGRESS, transfer(id, '1000000'));
    expect(reports).toEqual([]);
    k.fire('onMsgInfoListUpdate', [record('904')]); // onAddSendMsg 没来时，从状态更新里认
    k.fire(PROGRESS, transfer('904', '1000000'));
    expect(reports).toHaveLength(1);
  });

  it('accepts an event without msgId only for the single media send with exactly the same size', () => {
    tracker.begin(video('1'));
    k.fire(PROGRESS, transfer('0', '1000000', String(SIZE), 1));
    k.fire(PROGRESS, transfer('0', '1000000', '60000000'));
    k.fire(PROGRESS, transfer('777', '1000000')); // 有 msgId 但对不上
    expect(reports).toEqual([]);
    k.fire(PROGRESS, transfer('0', '1000000'));
    expect(reports).toEqual([['1', 1_000_000, SIZE]]);
  });

  it('matches private chats by uid, including temporary sessions', async () => {
    tracker = new SendTracker(k.core, logger, { report: (...r) => reports.push(r), resolveUid: async () => 'u_x' });
    tracker.start();
    tracker.begin({ ...video('1', '20002'), chatType: 1 });
    await Promise.resolve();
    await Promise.resolve();
    k.fire('onAddSendMsg', record('900', { chatType: 100, peerUid: 'u_x', peerUin: '0' }));
    k.fire(PROGRESS, transfer('900', '1000000', String(SIZE), 100));
    expect(reports).toHaveLength(1);
  });

  it('registers each kernel listener once across hot reloads and hands running sends to the new instance', () => {
    tracker.begin(video('1'));
    k.fire('onAddSendMsg', record('900'));
    for (let i = 0; i < 20; i++) {
      tracker.stop();
      tracker = new SendTracker(k.core, logger, { report: (id, sent, total) => reports.push([`${i}:${id}`, sent, total]) });
      tracker.start();
    }
    expect(k.listeners).toHaveLength(4);
    k.fire(PROGRESS, transfer('900', '1000000'));
    expect(reports).toEqual([['19:1', 1_000_000, SIZE]]);
    tracker.stop();
    k.fire(PROGRESS, transfer('900', '9000000'));
    expect(reports).toHaveLength(1);
  });

  it('logs only the first few samples, without names, paths, uids or message ids', () => {
    tracker.begin(video('1'));
    const info = { ...transfer('7400000000000000900', '123'), filePath: '/tmp/秘密.mp4', peerUid: 'u_abc', fileErrCode: '0', step: 2, senderUin: 12345, commonFileInfo: { fileName: '秘密' } };
    for (let i = 0; i < 20; i++) k.fire(PROGRESS, info);
    const lines = logger.info.mock.calls.map((c) => String(c[0]));
    expect(lines).toHaveLength(5);
    expect(lines[0]).toContain('"fileProgress":"\\"123\\""');
    expect(lines[0]).toContain('"step":2');
    expect(lines.join()).not.toMatch(/秘密|u_abc|12345|7400000000000000900/);
    expect(describeShape({ a: undefined, msgId: '123' })).toEqual({ a: 'undefined', msgId: 'string(3)' });
  });

  it('does nothing when NapCat has no eventWrapper', () => {
    tracker = new SendTracker({}, logger, { report: (...r) => reports.push(r) });
    tracker.start();
    tracker.end(tracker.begin(video('1')), true);
    expect(reports).toEqual([]);
  });
});

describe('Sender after a NapCat timeout', () => {
  let dir: string;
  beforeEach(() => void (dir = fs.mkdtempSync(path.join(os.tmpdir(), 'qqbridge-settle-'))));
  afterEach(() => fs.rmSync(dir, { recursive: true, force: true }));

  const params = { clientRandomId: '1', chatType: 2, peerUin: '600001', message: [{ type: 'video', data: {} }], mediaBytes: SIZE };
  function sender(send: () => Promise<unknown>, opts = {}) {
    const handle = vi.fn(async (_p: unknown) => {
      try {
        return { status: 'ok', retcode: 0, data: await send() };
      } catch (e) {
        return { status: 'failed', retcode: 200, data: null, message: (e as Error).message };
      }
    });
    const ctx = { adapterName: 'x', pluginManager: { config: {} }, actions: { get: (name: string) => ({ handle: name === 'get_msg' ? async () => ({ status: 'ok', retcode: 0, data: { real_seq: '5' } }) : handle }) } } as unknown as NapCatPluginContext;
    return { handle, s: new Sender(ctx, { lookup: () => undefined }, dir, logger, { tracker, pollMs: 5, mediaIdleMs: 40, ...opts }) };
  }

  it('keeps waiting while QQ is still sending and returns the real result', async () => {
    const { s, handle } = sender(async () => {
      k.fire('onAddSendMsg', record('900'));
      k.messages.set('900', record('900'));
      setTimeout(() => k.messages.set('900', record('900', { sendStatus: 2, msgSeq: '77' })), 20);
      throw TIMEOUT;
    });
    const [a, b] = await Promise.all([s.send(params), s.send(params)]);
    expect(a).toEqual({ msgId: '900', msgSeq: '77' });
    expect(b).toEqual(a);
    expect(handle).toHaveBeenCalledTimes(1);
    expect(handle.mock.calls[0]![0]).toMatchObject({ timeout: napcatTimeoutMs(params) });
  });

  it('reports failure only when QQ says so, and lets it be resent', async () => {
    const { s, handle } = sender(async () => {
      k.fire('onAddSendMsg', record('900'));
      k.messages.set('900', record('900', { sendStatus: 0 }));
      throw TIMEOUT;
    });
    await expect(s.send(params)).rejects.toThrow('QQ 没能发出');
    await expect(s.send(params)).rejects.toThrow();
    expect(handle).toHaveBeenCalledTimes(2);
  });

  it('never sends a second copy while the first one is unresolved', async () => {
    const { s, handle } = sender(async () => {
      k.fire('onAddSendMsg', record('900'));
      k.messages.set('900', record('900'));
      throw TIMEOUT;
    }, { maxFollowMs: 30 });
    await expect(s.send(params)).rejects.toThrow(UNCONFIRMED);
    await expect(s.send(params)).rejects.toThrow(STILL_SENDING);
    k.messages.set('900', record('900', { sendStatus: 2, msgSeq: '78' }));
    expect(await s.send(params)).toEqual({ msgId: '900', msgSeq: '78' });
    expect(handle).toHaveBeenCalledTimes(1);
  });

  it('gives up on a silent text soon, without waiting for the follow limit', async () => {
    const { s } = sender(async () => {
      k.fire('onAddSendMsg', record('900', { elements: [{ elementType: 1 }] }));
      k.messages.set('900', record('900'));
      throw TIMEOUT;
    }, { idleMs: 20 });
    now = 0;
    await expect(s.send({ ...params, message: [{ type: 'text', data: { text: 'x' } }], mediaBytes: undefined })).rejects.toThrow(UNCONFIRMED);
  });

  it('says it is unconfirmed when the message cannot be identified, and passes other errors through', async () => {
    await expect(sender(async () => Promise.reject(TIMEOUT)).s.send(params)).rejects.toThrow(UNCONFIRMED);
    await expect(sender(async () => Promise.reject(new Error('下载失败'))).s.send(params)).rejects.toThrow('下载失败');
  });

  it('shares a running send with the instance created by a hot reload', async () => {
    let release!: () => void;
    const { s, handle } = sender(() => new Promise((resolve) => (release = () => resolve({ message_id: 5 }))));
    const first = s.send(params);
    await vi.waitFor(() => expect(handle).toHaveBeenCalledTimes(1));
    const reloaded = sender(async () => ({ message_id: 6 }));
    const second = reloaded.s.send(params);
    release();
    expect((await second).messageId).toBe((await first).messageId);
    expect(reloaded.handle).not.toHaveBeenCalled();
  });

  it('only overrides the NapCat timeout for media of a known size', () => {
    const message = params.message;
    expect(napcatTimeoutMs({ message, mediaBytes: 128 * 1024 * 100 })).toBe(160_000);
    expect(napcatTimeoutMs({ message })).toBeNull();
    expect(napcatTimeoutMs({ message: [{ type: 'node' }], mediaBytes: 100 })).toBeNull();
  });
});
