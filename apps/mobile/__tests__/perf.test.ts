// EN-23 OB-3 (#343) anonymous speed stats.
import { beforeEach, expect, jest, test } from '@jest/globals';
import AsyncStorage from '@react-native-async-storage/async-storage';

jest.mock('@react-native-async-storage/async-storage', () => require('@react-native-async-storage/async-storage/jest/async-storage-mock'));
jest.mock('expo-application', () => ({ nativeBuildVersion: '130' }));
jest.mock('@react-native-community/netinfo', () => ({ addEventListener: () => () => {}, fetch: async () => ({ type: 'wifi', details: {} }) }));

import * as Perf from '../src/app/perf';
import { setPrefs } from '../src/me/prefs';

type Call = { url: string; body: { platform: string; build: number | null; net: string; metrics: Record<string, unknown> } };
let calls: Call[] = [];

beforeEach(async () => {
  calls = [];
  await AsyncStorage.clear();
  await setPrefs({ perfStats: undefined, dataSaver: 'auto' });
  await Perf.clearPerf();
  globalThis.fetch = (async (url: string, init: { body: string }) => {
    calls.push({ url, body: JSON.parse(init.body) });
    return { ok: true, status: 204 };
  }) as unknown as typeof fetch;
});

test('buckets: edges are inclusive, above 30 s is the overflow slot', () => {
  expect(Perf.bucket(0)).toBe(0);
  expect(Perf.bucket(50)).toBe(0);
  expect(Perf.bucket(51)).toBe(1);
  expect(Perf.bucket(1000)).toBe(4);
  expect(Perf.bucket(30000)).toBe(8);
  expect(Perf.bucket(30001)).toBe(9);
});

test('api groups match the console split', () => {
  expect(Perf.apiGroup('/mls/messages?x=1')).toBe('chat');
  expect(Perf.apiGroup('/explore/grid')).toBe('explore');
  expect(Perf.apiGroup('/me/settings')).toBe('profile');
  expect(Perf.apiGroup('/profiles/abc')).toBe('profile');
  expect(Perf.apiGroup('/auth/refresh')).toBe('auth');
  expect(Perf.apiGroup('/media/upload')).toBe('media');
  expect(Perf.apiGroup('/plus/status')).toBe('other');
});

test('send rules: Safe Mode, opt-out, data saver on mobile data, 6 h spacing', () => {
  const base = { safe: false, optedOut: false, saving: false, wifi: true, lastSent: 0, now: 7 * 3600_000, empty: false };
  expect(Perf.maySend(base)).toBe(true);
  expect(Perf.maySend({ ...base, safe: true })).toBe(false);
  expect(Perf.maySend({ ...base, safe: null })).toBe(false);
  expect(Perf.maySend({ ...base, optedOut: true })).toBe(false);
  expect(Perf.maySend({ ...base, empty: true })).toBe(false);
  expect(Perf.maySend({ ...base, saving: true, wifi: false })).toBe(false);
  expect(Perf.maySend({ ...base, saving: true, wifi: true })).toBe(true);
  expect(Perf.maySend({ ...base, lastSent: base.now - 3600_000 })).toBe(false);
});

test('batch holds counts only, no ids, under 2 KB when full', () => {
  const b = Perf.batch({ h: { send_ack: [1, 0, 0, 0, 0, 0, 0, 0, 0, 2], app_start: new Array(10).fill(0) }, c: { outbox_retry: 3, dup_dropped: 0 } }, 'ios', 130, 'wifi');
  expect(b).toEqual({ platform: 'ios', build: 130, net: 'wifi', metrics: { send_ack: [1, 0, 0, 0, 0, 0, 0, 0, 0, 2], outbox_retry: 3 } });
  const full = { h: Object.fromEntries(Perf.HISTOGRAMS.map((h) => [h, new Array(10).fill(99999)])), c: Object.fromEntries(Perf.COUNTERS.map((c) => [c, 99999])) };
  expect(JSON.stringify(Perf.batch(full, 'android', 99999, 'other')).length).toBeLessThanOrEqual(2048);
});

test('Safe Mode: nothing recorded, nothing sent', async () => {
  Perf.setPerfSafe(true);
  Perf.observe('send_ack', 100);
  Perf.count('outbox_retry');
  await AsyncStorage.setItem('thirstr.perf.sent', '1');
  await Perf.flushPerf();
  expect(calls).toHaveLength(0);
  expect(await AsyncStorage.getItem('thirstr.perf')).toBeNull();
});

test('opted out: nothing sent', async () => {
  Perf.setPerfSafe(false);
  Perf.observe('send_ack', 100);
  await setPrefs({ perfStats: false });
  await AsyncStorage.setItem('thirstr.perf.sent', '1');
  await Perf.flushPerf();
  expect(calls).toHaveLength(0);
});

test('sends one anonymous batch after 6 h, then waits', async () => {
  Perf.setPerfSafe(false);
  Perf.observe('send_ack', 120);
  Perf.observe('send_ack', 40000);
  Perf.count('outbox_retry', 2);
  Perf.apiTimed('/explore/grid', 400, 'app;dur=150.5');
  await AsyncStorage.setItem('thirstr.perf.sent', '1');
  await Perf.flushPerf();
  expect(calls).toHaveLength(1);
  expect(calls[0].url).toMatch(/\/v1\/client\/perf$/);
  const { metrics, ...rest } = calls[0].body;
  expect(rest).toEqual({ platform: 'ios', build: 130, net: 'wifi' });
  expect(metrics.send_ack).toEqual([0, 0, 1, 0, 0, 0, 0, 0, 0, 1]);
  expect(metrics.outbox_retry).toBe(2);
  expect(metrics.api_explore).toEqual([0, 0, 0, 1, 0, 0, 0, 0, 0, 0]);
  expect(metrics.api_explore_net).toEqual([0, 0, 1, 0, 0, 0, 0, 0, 0, 0]);
  Perf.observe('send_ack', 120);
  await Perf.flushPerf();
  expect(calls).toHaveLength(1);
});

test('first send waits 6 h from the first background', async () => {
  Perf.setPerfSafe(false);
  Perf.observe('send_ack', 120);
  await Perf.flushPerf();
  expect(calls).toHaveLength(0);
  expect(JSON.parse((await AsyncStorage.getItem('thirstr.perf')) ?? '{}').h.send_ack[2]).toBe(1);
});
