// EN-23 OB-3 (#343): anonymous speed stats (real user monitoring), no SDK.
// The phone keeps fixed-bucket histograms and plain counters, and sends one small batch
// (≤ 2 KB) at most every 6 h when the app goes to the background, to POST /v1/client/perf.
// Anonymous like crash reports: platform, build, network type and counts only (no account,
// device or install id, no timestamps). Never sent in Safe Mode, never on mobile data while
// Data saver is on, never if the person turned it off (Settings › Privacy). Never wakes the phone.
import { Platform } from 'react-native';
import AsyncStorage from '@react-native-async-storage/async-storage';
import { buildNumber } from './config';
import { network, saving } from './dataSaver';
import { prefs } from '../me/prefs';

/** Bucket edges in ms (spec OB-3). A value above the last edge counts in the overflow slot. */
export const EDGES = [50, 100, 250, 500, 1000, 2500, 5000, 10000, 30000] as const;
export const HISTOGRAMS = [
  'app_start',
  'explore_first',
  'map_tiles',
  'profile_open',
  'send_ack',
  'send_delivered',
  'chat_open',
  'socket_connect',
  ...['auth', 'explore', 'chat', 'profile', 'media', 'other'].flatMap((g) => [`api_${g}`, `api_${g}_net`]),
] as const;
export const COUNTERS = ['socket_reconnects', 'outbox_retry', 'outbox_gave_up', 'dup_dropped', 'decrypt_pending', 'decrypt_gave_up', 'expired_notices', 'offline_minutes'] as const;
export type Hist = (typeof HISTOGRAMS)[number];
export type Counter = (typeof COUNTERS)[number];
type Data = { h: Partial<Record<Hist, number[]>>; c: Partial<Record<Counter, number>> };

const KEY = 'thirstr.perf';
const SENT_KEY = 'thirstr.perf.sent';
const EVERY_MS = 6 * 3600_000;
const MAX_BYTES = 2048;
const API_BASE = (process.env.EXPO_PUBLIC_API_URL ?? '') + '/v1';

/** JS start: `app_start` is measured from here (first module the app imports). */
const t0 = Date.now();
let data: Data = { h: {}, c: {} };
let loaded = false;
let dirty = false;
/** null until the session knows: nothing is kept or sent before. */
let safe: boolean | null = null;

export const bucket = (ms: number) => {
  const i = EDGES.findIndex((e) => ms <= e);
  return i === -1 ? EDGES.length : i;
};

const on = () => safe === false && prefs().perfStats !== false;

/** Records one duration (ms). */
export function observe(name: Hist, ms: number) {
  if (!on() || !(ms >= 0) || !Number.isFinite(ms)) return;
  const row = data.h[name] ?? new Array(EDGES.length + 1).fill(0);
  row[bucket(ms)] += 1;
  data.h[name] = row;
  dirty = true;
}

/** Adds to a counter. */
export function count(name: Counter, n = 1) {
  if (!on() || !(n > 0)) return;
  data.c[name] = (data.c[name] ?? 0) + n;
  dirty = true;
}

const once = new Set<string>();
/** Records `name` once per app run, `ms` since JS start when not given. */
export function first(name: Hist, ms = Date.now() - t0) {
  if (once.has(name)) return;
  once.add(name);
  observe(name, ms);
}

/** Route group for `api_<group>` (same split as the console Health page). */
export function apiGroup(path: string): string {
  const top = path.split('?')[0].split('/')[1] ?? '';
  return ({ mls: 'chat', explore: 'explore', me: 'profile', profiles: 'profile', auth: 'auth', media: 'media' } as Record<string, string>)[top] ?? 'other';
}

/** One API call: total time, and network time when the server sent `server-timing: app;dur=`. */
export function apiTimed(path: string, ms: number, serverTiming: string | null) {
  const g = apiGroup(path) as 'other';
  observe(`api_${g}`, ms);
  const m = serverTiming?.match(/(?:^|,)\s*app;dur=([\d.]+)/);
  if (m) observe(`api_${g}_net`, Math.max(0, ms - Number(m[1])));
}

const plat = () => (Platform.OS === 'ios' || Platform.OS === 'android' ? Platform.OS : 'web');
const net = () => {
  const n = network();
  return n.wifi ? 'wifi' : n.cellular ? 'cell' : 'other';
};

/** The batch as sent. Pure, for tests. */
export function batch(d: Data, platform: string, build: number | null, netType: string) {
  const metrics: Record<string, number[] | number> = {};
  for (const [k, v] of Object.entries(d.h)) if (v && v.some((x) => x > 0)) metrics[k] = v;
  for (const [k, v] of Object.entries(d.c)) if (v) metrics[k] = v;
  return { platform, build, net: netType, metrics };
}

/** Rules for sending now. Pure, for tests. */
export function maySend(o: { safe: boolean | null; optedOut: boolean; saving: boolean; wifi: boolean; lastSent: number; now: number; empty: boolean }) {
  if (o.safe !== false || o.optedOut || o.empty) return false;
  if (o.saving && !o.wifi) return false;
  return o.now - o.lastSent >= EVERY_MS;
}

/** Loads what was kept from earlier runs (app start). */
export async function loadPerf() {
  if (loaded) return;
  loaded = true;
  try {
    const v = await AsyncStorage.getItem(KEY);
    if (v) {
      const old = JSON.parse(v) as Data;
      for (const [k, row] of Object.entries(old.h ?? {})) {
        const cur = data.h[k as Hist];
        data.h[k as Hist] = cur ? cur.map((x, i) => x + (row?.[i] ?? 0)) : row;
      }
      for (const [k, n] of Object.entries(old.c ?? {})) data.c[k as Counter] = (data.c[k as Counter] ?? 0) + (n ?? 0);
    }
  } catch {
    // start fresh
  }
}

/** Drops everything kept on the phone (Safe Mode, opt-out). */
export async function clearPerf() {
  data = { h: {}, c: {} };
  dirty = false;
  await AsyncStorage.removeItem(KEY).catch(() => {});
}

/** Safe Mode on (or still unknown) → nothing is kept or sent, and kept stats are dropped. */
export function setPerfSafe(v: boolean) {
  safe = v;
  if (v) void clearPerf();
}

/** App going to the background: keep the stats, and send them when it's time. */
export async function flushPerf() {
  if (!on()) return;
  const empty = !Object.keys(data.h).length && !Object.keys(data.c).length;
  const n = network();
  let lastSent = 0;
  try {
    lastSent = Number((await AsyncStorage.getItem(SENT_KEY)) ?? 0) || 0;
  } catch {
    // never sent
  }
  if (!lastSent) {
    // First run: start the clock instead of sending a near-empty batch right away.
    lastSent = Date.now();
    await AsyncStorage.setItem(SENT_KEY, String(lastSent)).catch(() => {});
  }
  if (maySend({ safe, optedOut: prefs().perfStats === false, saving: saving(), wifi: n.wifi && !n.expensive, lastSent, now: Date.now(), empty })) {
    const body = JSON.stringify(batch(data, plat(), buildNumber(), net()));
    const sent = data;
    data = { h: {}, c: {} };
    dirty = true;
    let ok = body.length > MAX_BYTES; // too big: drop it rather than send more than promised
    if (!ok) {
      try {
        const res = await fetch(API_BASE + '/client/perf', { method: 'POST', headers: { 'content-type': 'application/json' }, body });
        ok = res.ok || (res.status >= 400 && res.status < 500); // 4xx: drop, never retry
      } catch {
        ok = false;
      }
    }
    if (ok) await AsyncStorage.setItem(SENT_KEY, String(Date.now())).catch(() => {});
    else {
      data = sent; // network failed: keep for the next time (new observations since are lost, fine)
    }
  }
  if (dirty) {
    dirty = false;
    await AsyncStorage.setItem(KEY, JSON.stringify(data)).catch(() => {});
  }
}
