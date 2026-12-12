// EN-24 PQ-01 (D-28 Q1 = full PQ): MLS suite 0xF017 (X-Wing + ML-DSA-65) next to classical 1 and
// the earlier X-Wing + Ed25519 0xF00D. AC-PQ.1: groups between PQ builds are full PQ; a mix falls
// back to classical; unknown suites are refused; native and JS ML-DSA interoperate.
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

describe('PQ-01 full post-quantum MLS (0xF017: X-Wing + ML-DSA-65)', () => {
  installSubtle();

  it('key packages carry their suite and stay within 16 KB', async () => {
    const c = await kp('pb', 'db', mls.CLASSIC, 1);
    const q = await kp('pb', 'db', mls.PQ, 2);
    const x = await kp('pb', 'db', mls.XWING_ED, 3);
    expect(mls.kpSuite(fromB64(c.key_package))).toBe(1);
    expect(mls.kpSuite(fromB64(q.key_package))).toBe(0xf017);
    expect(mls.kpSuite(fromB64(x.key_package))).toBe(0xf00d);
    expect(fromB64(q.key_package).length).toBeLessThanOrEqual(16 * 1024);
  });

  it('1:1 between PQ builds is full PQ, both ways', async () => {
    const b = await kp('pb', 'db', mls.PQ, 4);
    dev('da');
    const g = await mls.createWith({ p: 'pa', d: 'da' }, [b]);
    expect(g.suite).toBe(mls.PQ);
    expect(await mls.suiteOf(g.groupId)).toBe(mls.PQ);
    const welcome = fromB64(g.envelopes[0].ciphertext);
    expect(welcome.length).toBeLessThan(32 * 1024);
    dev('db');
    const j = await mls.join(welcome);
    expect(j?.groupId).toBe(g.groupId);
    expect(j?.suite).toBe(mls.PQ);
    dev('da');
    const m1 = await mls.seal(g.groupId, utf8('hi'));
    dev('db');
    expect(fromUtf8((await mls.open(g.groupId, m1.wire))!)).toBe('hi');
    const m2 = await mls.seal(g.groupId, utf8('hey'));
    dev('da');
    expect(fromUtf8((await mls.open(g.groupId, m2.wire))!)).toBe('hey');
  });

  it('native ML-DSA on one phone, JS on the other: same bytes, both verify', async () => {
    // Stand-in for modules/thirstr-mldsa with the same interface (the C build is checked against
    // noble in CI, scripts/mldsa-native-check). Counts calls to prove the PQ suite uses it.
    const { ml_dsa65 } = await import('@noble/post-quantum/ml-dsa.js');
    const calls = { keypair: 0, sign: 0, verify: 0 };
    const fake = {
      keypair: (seed: Uint8Array) => (calls.keypair++, ml_dsa65.keygen(seed)),
      sign: (sk: Uint8Array, msg: Uint8Array) => (calls.sign++, ml_dsa65.sign(msg, sk)),
      verify: (pk: Uint8Array, msg: Uint8Array, sig: Uint8Array) => (calls.verify++, ml_dsa65.verify(sig, msg, pk)),
    };
    mls.useMldsa(fake);
    const b = await kp('pb', 'db', mls.PQ, 5); // "native" phone
    mls.useMldsa(null);
    dev('da'); // JS phone
    const g = await mls.createWith({ p: 'pa', d: 'da' }, [b]);
    mls.useMldsa(fake);
    dev('db');
    expect((await mls.join(fromB64(g.envelopes[0].ciphertext)))?.groupId).toBe(g.groupId);
    const m = await mls.seal(g.groupId, utf8('native'));
    mls.useMldsa(null);
    dev('da');
    expect(fromUtf8((await mls.open(g.groupId, m.wire))!)).toBe('native');
    expect(calls.keypair).toBeGreaterThan(0);
    expect(calls.sign).toBeGreaterThan(0);
    expect(calls.verify).toBeGreaterThan(0);
  });

  it('a group with one classical invitee stays classical', async () => {
    const b = await kp('pb', 'db', mls.PQ, 6);
    const c = await kp('pc', 'dc', mls.CLASSIC, 7);
    dev('da');
    const g = await mls.createWith({ p: 'pa', d: 'da' }, [b, c], 'party:1');
    expect(g.suite).toBe(mls.CLASSIC);
    expect(g.envelopes.map((e) => e.to_profile_id)).toEqual(['pc']);
  });

  it('adds only packages in the group suite', async () => {
    const b = await kp('pb', 'db', mls.PQ, 8);
    dev('da');
    const g = await mls.createWith({ p: 'pa', d: 'da' }, [b], 'party:2');
    const c = await kp('pc', 'dc', mls.XWING_ED, 9);
    dev('da');
    expect(await mls.addMembers(g.groupId, [c], 'party:2')).toBeNull();
    const d = await kp('pd', 'dd', mls.PQ, 10);
    dev('da');
    const r = await mls.addMembers(g.groupId, [d], 'party:2');
    expect(r?.welcomes.map((w) => w.to_profile_id)).toEqual(['pd']);
  });

  it('X-Wing + Ed25519 chats from the 2026-12-06 build still work', async () => {
    const b = await kp('pb', 'db', mls.XWING_ED, 11);
    dev('da');
    const g = await mls.createWith({ p: 'pa', d: 'da' }, [b]);
    expect(g.suite).toBe(mls.XWING_ED);
    dev('db');
    await mls.join(fromB64(g.envelopes[0].ciphertext));
    const m = await mls.seal(g.groupId, utf8('old'));
    dev('da');
    expect(fromUtf8((await mls.open(g.groupId, m.wire))!)).toBe('old');
    expect(mls.rank(mls.PQ)).toBeGreaterThan(mls.rank(mls.XWING_ED));
    expect(mls.rank(mls.XWING_ED)).toBeGreaterThan(mls.rank(mls.CLASSIC));
  });

  it('refuses unknown suites', async () => {
    await expect(mls.suite(0xf011)).rejects.toThrow('unsupported_suite');
  });
});
