// EN-24 PQ-01: X-Wing (X25519 + ML-KEM-768) MLS suite 0xF00D next to classical suite 1.
// AC-PQ.1: groups between PQ builds use X-Wing; a mix falls back to classical; unknown suites are refused.
import { describe, expect, it, jest } from '@jest/globals';
import { installSubtle } from '../src/crypto/subtleShim';
import { fromB64, fromUtf8, toB64, utf8 } from '../src/chat/bytes';
import * as mls from '../src/chat/mls';

jest.mock('../src/chat/kv', () => {
  const stores = new Map<string, Map<string, unknown>>();
  const m = () => {
    const d = (globalThis as { __dev?: string }).__dev ?? 'x';
    if (!stores.has(d)) stores.set(d, new Map());
    return stores.get(d)!;
  };
  return {
    kv: {
      get: async (k: string) => (m().has(k) ? JSON.parse(JSON.stringify(m().get(k))) : null),
      set: async (k: string, v: unknown) => void m().set(k, v),
      del: async (k: string) => void m().delete(k),
      keys: async () => [...m().keys()],
      wipe: async () => m().clear(),
    },
  };
});

const dev = (d: string) => ((globalThis as { __dev?: string }).__dev = d);
const kp = async (p: string, d: string, s: mls.SuiteId, id: number) => {
  dev(d);
  const k = await mls.newKeyPackage({ p, d }, s);
  return { id, device_id: d, key_package: toB64(k.wire), profile: p };
};

describe('PQ-01 X-Wing MLS', () => {
  installSubtle();

  it('key packages carry their suite and stay within 4 KB', async () => {
    const c = await kp('pb', 'db', mls.CLASSIC, 1);
    const q = await kp('pb', 'db', mls.PQ, 2);
    expect(mls.kpSuite(fromB64(c.key_package))).toBe(1);
    expect(mls.kpSuite(fromB64(q.key_package))).toBe(0xf00d);
    expect(fromB64(q.key_package).length).toBeLessThanOrEqual(4096);
  });

  it('1:1 between PQ builds is X-Wing, both ways', async () => {
    const b = await kp('pb', 'db', mls.PQ, 3);
    dev('da');
    const g = await mls.createWith({ p: 'pa', d: 'da' }, [b]);
    expect(g.suite).toBe(mls.PQ);
    expect(await mls.suiteOf(g.groupId)).toBe(mls.PQ);
    const welcome = fromB64(g.envelopes[0].ciphertext);
    expect(welcome.length).toBeLessThan(16 * 1024);
    dev('db');
    const j = await mls.join(welcome);
    expect(j?.groupId).toBe(g.groupId);
    expect(await mls.suiteOf(g.groupId)).toBe(mls.PQ);
    dev('da');
    const m1 = await mls.seal(g.groupId, utf8('hi'));
    dev('db');
    expect(fromUtf8((await mls.open(g.groupId, m1.wire))!)).toBe('hi');
    const m2 = await mls.seal(g.groupId, utf8('hey'));
    dev('da');
    expect(fromUtf8((await mls.open(g.groupId, m2.wire))!)).toBe('hey');
  });

  it('a group with one classical invitee stays classical', async () => {
    const b = await kp('pb', 'db', mls.PQ, 4);
    const c = await kp('pc', 'dc', mls.CLASSIC, 5);
    dev('da');
    const g = await mls.createWith({ p: 'pa', d: 'da' }, [b, c], 'party:1');
    expect(g.suite).toBe(mls.CLASSIC);
    expect(g.envelopes.map((e) => e.to_profile_id)).toEqual(['pc']);
  });

  it('adds only packages in the group suite', async () => {
    const b = await kp('pb', 'db', mls.PQ, 6);
    dev('da');
    const g = await mls.createWith({ p: 'pa', d: 'da' }, [b], 'party:2');
    const c = await kp('pc', 'dc', mls.CLASSIC, 7);
    dev('da');
    expect(await mls.addMembers(g.groupId, [c], 'party:2')).toBeNull();
    const d = await kp('pd', 'dd', mls.PQ, 8);
    dev('da');
    const r = await mls.addMembers(g.groupId, [d], 'party:2');
    expect(r?.welcomes.map((w) => w.to_profile_id)).toEqual(['pd']);
  });

  it('refuses unknown suites', async () => {
    await expect(mls.suite(0xf017)).rejects.toThrow('unsupported_suite');
  });
});
