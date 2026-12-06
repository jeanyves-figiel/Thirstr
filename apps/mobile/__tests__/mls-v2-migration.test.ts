// EN-24 / PQ-01 prep: ts-mls 1.x → 2.x. Chats saved by the 1.x app must keep working after the update.
// Fixture: a 1:1 group (alice "pa/da", bob "pb/db") made with ts-mls 1.6.4 after one message, as the
// 1.x app stored it (base64 encodeGroupState, no prefix).
import { describe, expect, it, jest } from '@jest/globals';
import { installSubtle } from '../src/crypto/subtleShim';
import { fromUtf8, utf8 } from '../src/chat/bytes';
import fx from '../test-fixtures/mls-v1-state.json';
import { kv } from '../src/chat/kv';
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

describe('MLS state from ts-mls 1.x', () => {
  it('loads, re-saves as v2 and keeps the conversation going both ways', async () => {
    installSubtle();
    const dev = (d: string) => ((globalThis as { __dev?: string }).__dev = d);
    dev('a');
    await kv.set('grp:' + fx.groupId, fx.alice);
    dev('b');
    await kv.set('grp:' + fx.groupId, fx.bob);

    dev('a');
    const a = await mls.seal(fx.groupId, utf8('after update'));
    expect(String(await kv.get('grp:' + fx.groupId)).startsWith('2:')).toBe(true);
    expect(a.members.map((x) => x.p).sort()).toEqual(['pa', 'pb']);
    dev('b');
    expect(fromUtf8((await mls.open(fx.groupId, a.wire))!)).toBe('after update');
    const b = await mls.seal(fx.groupId, utf8('works'));
    dev('a');
    expect(fromUtf8((await mls.open(fx.groupId, b.wire))!)).toBe('works');
  }, 60_000);
});
