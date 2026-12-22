// 存档相关、不碰数据库的小函数：RecheckArchive 的起点、QQ 图片 CDN 白名单。
import { describe, expect, it } from 'vitest';
import { RECHECK_MAX_AGE_MS, recheckFrom } from '../src/admin/service.ts';
import { isQqImageUrl } from '../src/media/fetcher.ts';

describe('recheckFrom', () => {
  const now = Date.UTC(2026, 11, 22);
  it('没给就是最近 24 小时', () => {
    expect(recheckFrom(null, now).getTime()).toBe(now - 24 * 3600_000);
  });
  it('30 天内照用', () => {
    const since = new Date(now - 3 * 24 * 3600_000);
    expect(recheckFrom(since, now)).toEqual(since);
  });
  it('早于 30 天前的按 30 天前算', () => {
    expect(recheckFrom(new Date(1000), now).getTime()).toBe(now - RECHECK_MAX_AGE_MS);
  });
});

describe('isQqImageUrl', () => {
  it('认得 NT 新链接和旧版群图、私聊图，http 和 https 都算', () => {
    expect(isQqImageUrl('https://multimedia.nt.qq.com.cn/download?appid=1407&fileid=x&rkey=y')).toBe(true);
    expect(isQqImageUrl('http://multimedia.nt.qq.com.cn/download?fileid=x')).toBe(true);
    expect(isQqImageUrl('https://gchat.qpic.cn/gchatpic_new/1/2-3-ABC/0?term=2')).toBe(true);
    expect(isQqImageUrl('http://gchat.qpic.cn/gchatpic_new/1/2-3-ABC/0?term=2')).toBe(true);
    expect(isQqImageUrl('https://c2cpicdw.qpic.cn/offpic_new/1//1-2-ABC/0?term=2')).toBe(true);
    expect(isQqImageUrl('https://GCHAT.QPIC.CN/gchatpic_new/1/0')).toBe(true);
  });
  it('别的域名、相似域名、非 http 不算', () => {
    expect(isQqImageUrl('https://grouptalk.c2c.qq.com/ptt?x=1')).toBe(false);
    expect(isQqImageUrl('https://gchat.qpic.cn.example.com/x')).toBe(false);
    expect(isQqImageUrl('https://evil.com/multimedia.nt.qq.com.cn')).toBe(false);
    expect(isQqImageUrl('ftp://gchat.qpic.cn/x')).toBe(false);
    expect(isQqImageUrl('not a url')).toBe(false);
  });
});
