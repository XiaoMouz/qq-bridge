// 环境变量解析（config.ts）。
import { describe, expect, it } from 'vitest';
import { loadConfig } from '../src/config.ts';

const base = { DATABASE_URL: 'postgres://x', MEDIA_URL_SECRET: 's'.repeat(32) };

describe('loadConfig', () => {
  it('QQ_IMAGE_IPV4_ONLY 容忍空值和 1 / true / yes', () => {
    const v = (value?: string) => loadConfig({ ...base, ...(value === undefined ? {} : { QQ_IMAGE_IPV4_ONLY: value }) }).QQ_IMAGE_IPV4_ONLY;
    expect(v()).toBe(false);
    expect(v('')).toBe(false);
    expect(v('false')).toBe(false);
    expect(v('0')).toBe(false);
    expect(v('1')).toBe(true);
    expect(v('true')).toBe(true);
    expect(v('TRUE')).toBe(true);
    expect(v('yes')).toBe(true);
  });

  it('MEDIA_FETCH_CONCURRENCY 照常解析', () => {
    expect(loadConfig({ ...base, MEDIA_FETCH_CONCURRENCY: '5' }).MEDIA_FETCH_CONCURRENCY).toBe(5);
    expect(loadConfig(base).MEDIA_FETCH_CONCURRENCY).toBe(3);
  });
});
