// MLS client (F-07 R-07.1) on ts-mls 2.x, pure-JS crypto (beta-build-plan.md).
// Ciphersuites (EN-24 PQ-01): 0xF017 = X-Wing (X25519 + ML-KEM-768) + ML-DSA-65 signatures (full
// post-quantum, D-28 Q1), used whenever every member has such a key package; 1 = X25519 + Ed25519
// (classical, for chats with older apps); 0xF00D = X-Wing + Ed25519 (built 2026-12-06, still opened
// and upgraded, no longer created). ML-DSA runs in native C when the app has it (useMldsa).
// One MLS identity per (own profile, this device): credential identity = {"p": profile, "d": device}.
// Nothing here talks to the network except through the callbacks in engine.ts.
import {
  clientStateDecoder,
  clientStateEncoder,
  createApplicationMessage,
  createCommit,
  createGroup,
  decode,
  decodeClientStateV1,
  defaultCredentialTypes,
  encode,
  generateKeyPackage,
  getCiphersuiteImpl,
  joinGroup,
  mlsMessageDecoder,
  mlsMessageEncoder,
  nobleCryptoProvider,
  nodeTypes,
  processPrivateMessage,
  protocolVersions,
  wireformats,
  zeroOutUint8Array,
  defaultProposalTypes,
  type AuthenticationService,
  type Proposal,
  type CiphersuiteImpl,
  type ClientState,
  type KeyPackage,
  type MlsContext,
  type MlsMessage,
  type PrivateKeyPackage,
  type Welcome,
} from 'ts-mls';
import { sha256 } from '@noble/hashes/sha2.js';
import { concat, fromB64, fromUtf8, hex, rand, toB64, utf8 } from './bytes';
import { kv } from './kv';

export const CLASSIC = 1;
export const XWING_ED = 0xf00d;
export const PQ = 0xf017;
export type SuiteId = typeof CLASSIC | typeof XWING_ED | typeof PQ;
const NAMES = {
  [CLASSIC]: 'MLS_128_DHKEMX25519_AES128GCM_SHA256_Ed25519',
  [XWING_ED]: 'MLS_256_XWING_AES256GCM_SHA512_Ed25519',
  [PQ]: 'MLS_256_XWING_AES256GCM_SHA256_MLDSA65',
} as const;
/** Higher = stronger; a chat sends on its strongest group and upgrades to PQ. */
export const rank = (id: number | null | undefined) => (id === PQ ? 2 : id === XWING_ED ? 1 : 0);
const isSuite = (id: number): id is SuiteId => id === CLASSIC || id === XWING_ED || id === PQ;

type Mldsa = {
  keypair(seed: Uint8Array): { publicKey: Uint8Array; secretKey: Uint8Array };
  sign(sk: Uint8Array, msg: Uint8Array): Uint8Array;
  verify(pk: Uint8Array, msg: Uint8Array, sig: Uint8Array): boolean;
};
let mldsa: Mldsa | null = null;
/** Native ML-DSA-65 (modules/thirstr-mldsa); same bytes as noble, which stays the fallback. */
export const useMldsa = (m: Mldsa | null) => {
  mldsa = m;
};

async function makeImpl(id: SuiteId): Promise<CiphersuiteImpl> {
  const base = await getCiphersuiteImpl(NAMES[id], nobleCryptoProvider);
  if (id !== PQ) return base;
  const js = base.signature;
  return {
    ...base,
    signature: {
      sign: async (sk, msg) => (mldsa ? mldsa.sign(sk, msg) : js.sign(sk, msg)),
      verify: async (pk, msg, sig) => (mldsa ? mldsa.verify(pk, msg, sig) : js.verify(pk, msg, sig)),
      keygen: async () => {
        if (!mldsa) return js.keygen();
        const seed = rand(32);
        const k = mldsa.keypair(seed);
        seed.fill(0);
        return { publicKey: k.publicKey, signKey: k.secretKey };
      },
    },
  };
}

const impls: Partial<Record<SuiteId, Promise<CiphersuiteImpl>>> = {};
/** Ciphersuite implementation; anything but the Thirstr suites is refused (PQ-06). */
export const suite = (id: number = CLASSIC): Promise<CiphersuiteImpl> => {
  if (!isSuite(id)) return Promise.reject(new Error('unsupported_suite'));
  return (impls[id] ??= makeImpl(id));
};

/**
 * Credential check (RFC 9420 §5.3.1). Thirstr credentials are basic, identity = {"p": profile, "d": device}.
 * Who may be in a chat is enforced by the server (key package claims, blocks); this refuses anything
 * that is not a well-formed Thirstr credential.
 */
const authService: AuthenticationService = {
  batchSize: 32,
  async validateCredentialBatch(batches) {
    for (const batch of batches)
      for (const item of batch) {
        const c = item.credential as { credentialType: number; identity?: Uint8Array };
        if (c.credentialType !== defaultCredentialTypes.basic || !c.identity) return { kind: 'error', error: 'credential_type' };
        try {
          const m = JSON.parse(fromUtf8(c.identity)) as Partial<Member>;
          if (typeof m.p !== 'string' || typeof m.d !== 'string') return { kind: 'error', error: 'credential_identity' };
        } catch {
          return { kind: 'error', error: 'credential_identity' };
        }
      }
    return { kind: 'ok' };
  },
};

const context = async (id: number): Promise<MlsContext> => ({ cipherSuite: await suite(id), authService });
export const stateSuite = (s: ClientState) => s.groupContext.cipherSuite;
const suiteOfState = stateSuite;
/** Drops key material ts-mls says this step used up (forward secrecy). */
const burn = (r: { consumed?: Uint8Array[] }) => r.consumed?.forEach(zeroOutUint8Array);

export type Member = { p: string; d: string };
/** `suite` missing = written before PQ-01 = classical. */
type StoredKp = { profile: string; pub: string; priv: { i: string; h: string; s: string }; suite?: number };

const credential = (m: Member) => ({ credentialType: defaultCredentialTypes.basic, identity: utf8(JSON.stringify(m)) });
const encMsg = (m: MlsMessage) => encode(mlsMessageEncoder, m);
const decMsg = (b: Uint8Array): MlsMessage | undefined => {
  try {
    return decode(mlsMessageDecoder, b) ?? undefined;
  } catch {
    return undefined;
  }
};
const encKp = (kp: KeyPackage) => encMsg({ keyPackage: kp, wireformat: wireformats.mls_key_package, version: protocolVersions.mls10 } as MlsMessage);
const decKp = (b: Uint8Array) => {
  const m = decMsg(b);
  if (!m || m.wireformat !== wireformats.mls_key_package) throw new Error('not a key package');
  return m.keyPackage;
};
const packPriv = (p: PrivateKeyPackage) => ({ i: toB64(p.initPrivateKey), h: toB64(p.hpkePrivateKey), s: toB64(p.signaturePrivateKey) });
const unpackPriv = (p: StoredKp['priv']): PrivateKeyPackage => ({ initPrivateKey: fromB64(p.i), hpkePrivateKey: fromB64(p.h), signaturePrivateKey: fromB64(p.s) });

/** New key package for `profile` on this device; private part kept locally by sha256(public). */
export async function newKeyPackage(me: Member, id: SuiteId = CLASSIC): Promise<{ wire: Uint8Array; ref: string }> {
  const impl = await suite(id);
  const kp = await generateKeyPackage({ credential: credential(me), cipherSuite: impl });
  const wire = encKp(kp.publicPackage);
  const ref = hex(sha256(wire));
  await kv.set('kp:' + ref, { profile: me.p, pub: toB64(wire), priv: packPriv(kp.privatePackage), suite: id } satisfies StoredKp);
  return { wire, ref };
}

// ------------------------------------------------------------------ group state

// Stored as "2:" + base64(ts-mls 2.x clientState). Entries without the prefix were written by
// ts-mls 1.x (encodeGroupState): migrated once on first load (decodeClientStateV1), then re-saved.
const V2 = '2:';

async function save(groupId: string, s: ClientState) {
  await kv.set('grp:' + groupId, V2 + toB64(encode(clientStateEncoder, s)));
}

export async function load(groupId: string): Promise<ClientState | null> {
  const b = await kv.get<string>('grp:' + groupId);
  if (!b) return null;
  if (b.startsWith(V2)) return decode(clientStateDecoder, fromB64(b.slice(V2.length))) ?? null;
  const state = await decodeClientStateV1({ encodedState: fromB64(b), cipherSuite: await suite(CLASSIC) });
  await save(groupId, state);
  return state;
}

/** Members (profile + device) from the ratchet tree, with their leaf index. */
export function leaves(s: ClientState): (Member & { leaf: number })[] {
  const out: (Member & { leaf: number })[] = [];
  s.ratchetTree.forEach((n, i) => {
    if (n?.nodeType !== nodeTypes.leaf) return;
    try {
      const c = n.leaf.credential as { identity?: Uint8Array };
      if (c.identity) out.push({ ...(JSON.parse(fromUtf8(c.identity)) as Member), leaf: i / 2 });
    } catch {
      // foreign credential: ignore
    }
  });
  return out;
}

export const members = (s: ClientState): Member[] => leaves(s).map(({ p, d }) => ({ p, d }));

/** Ciphersuite of a stored group (null if unknown). */
export async function suiteOf(groupId: string): Promise<number | null> {
  const s = await load(groupId);
  return s ? suiteOfState(s) : null;
}

/** Suite carried by a key package (bytes 6–7 of the MLSMessage: version, wireformat, version, suite). */
export const kpSuite = (wire: Uint8Array) => (wire.length >= 8 ? (wire[6] << 8) | wire[7] : 0);

// Group welcomes carry a small header so the receiver knows which party/activity/club chat it is:
// sha256(key package) ‖ '{"ctx":"party:…"}\n' ‖ MLS Welcome. 1:1 welcomes have no header.
const header = (ctx?: string) => (ctx ? utf8(JSON.stringify({ ctx }) + '\n') : new Uint8Array(0));

function splitWelcome(rest: Uint8Array): { ctx?: string; body: Uint8Array } {
  if (rest[0] !== 0x7b) return { body: rest };
  const nl = rest.indexOf(0x0a);
  try {
    const h = JSON.parse(fromUtf8(rest.slice(0, nl))) as { ctx?: string };
    return { ctx: h.ctx, body: rest.slice(nl + 1) };
  } catch {
    return { body: rest };
  }
}

const addProposal = (wire: Uint8Array) => ({ proposalType: defaultProposalTypes.add, add: { keyPackage: decKp(wire) } }) as Proposal;

type Claimed = { id: number; device_id: string; key_package: string; profile: string; suite?: number };

/**
 * Adds claimed key packages to an existing group (host side). Returns commit + welcomes, or null
 * when no claimed package is in the group's suite (those are skipped; claim with the group's suite).
 */
export async function addMembers(groupId: string, claimed: Claimed[], ctx?: string) {
  const state = await load(groupId);
  if (!state) throw new Error('unknown group');
  const id = suiteOfState(state);
  const before = members(state);
  const kps = claimed.map((c) => ({ c, wire: fromB64(c.key_package) })).filter((k) => kpSuite(k.wire) === id);
  if (!kps.length) return null;
  const r = await createCommit({ context: await context(id), state, ratchetTreeExtension: true, extraProposals: kps.map((k) => addProposal(k.wire)) });
  await save(groupId, r.newState);
  burn(r);
  const welcome = encMsg(r.welcome!);
  const welcomes: Envelope[] = kps.map((k) => ({
    to_profile_id: k.c.profile,
    to_device_id: k.c.device_id,
    kind: 'welcome',
    key_package_id: k.c.id,
    ciphertext: toB64(concat(sha256(k.wire), header(ctx), welcome)),
  }));
  return { commit: encMsg(r.commit), before, welcomes };
}

/** Removes every leaf of the given profiles (host side). Returns the commit and who must get it. */
export async function removeProfiles(groupId: string, profiles: string[]) {
  const state = await load(groupId);
  if (!state) throw new Error('unknown group');
  const gone = leaves(state).filter((l) => profiles.includes(l.p));
  if (!gone.length) return null;
  const r = await createCommit({
    context: await context(suiteOfState(state)),
    state,
    ratchetTreeExtension: true,
    extraProposals: gone.map((l) => ({ proposalType: defaultProposalTypes.remove, remove: { removed: l.leaf } }) as Proposal),
  });
  await save(groupId, r.newState);
  burn(r);
  return { commit: encMsg(r.commit), to: members(r.newState) };
}

export type Envelope = { to_profile_id: string; to_device_id: string; kind: 'welcome' | 'commit' | 'app'; key_package_id?: number; ciphertext: string };

/**
 * Creates a 1:1 (or small) group from claimed key packages. Returns the group id and welcome
 * envelopes. Welcome wire = sha256(recipient key package) ‖ MLS Welcome, so the receiver finds
 * its private key package without trial decryption.
 * Suite (PQ-01): the claimed packages' suite when they all share one, else classical (packages of
 * another suite are then left out; the caller claims classical ones for them first, see engine.ts).
 */
export async function createWith(me: Member, claimed: Claimed[], ctx?: string) {
  const all = claimed.map((c) => ({ c, wire: fromB64(c.key_package) }));
  const first = all.length ? kpSuite(all[0].wire) : CLASSIC;
  const id: SuiteId = isSuite(first) && all.every((k) => kpSuite(k.wire) === first) ? first : CLASSIC;
  const kps = all.filter((k) => kpSuite(k.wire) === id);
  const ctx0 = await context(id);
  const own = await generateKeyPackage({ credential: credential(me), cipherSuite: ctx0.cipherSuite });
  const gid = rand(16);
  let state = await createGroup({ context: ctx0, groupId: gid, keyPackage: own.publicPackage, privateKeyPackage: own.privatePackage });
  const commit = await createCommit({ context: ctx0, state, ratchetTreeExtension: true, extraProposals: kps.map((k) => addProposal(k.wire)) });
  state = commit.newState;
  const groupId = hex(gid);
  await save(groupId, state);
  burn(commit);
  const welcome = encMsg(commit.welcome!);
  const envelopes: Envelope[] = kps.map((k) => ({
    to_profile_id: k.c.profile,
    to_device_id: k.c.device_id,
    kind: 'welcome',
    key_package_id: k.c.id,
    ciphertext: toB64(concat(sha256(k.wire), header(ctx), welcome)),
  }));
  return { groupId, gid, envelopes, suite: id };
}

/** Joins from a welcome envelope. Returns group id and members, or null if no matching key. */
export async function join(wire: Uint8Array): Promise<{ groupId: string; members: Member[]; me: string; ctx?: string; suite: number } | null> {
  const ref = hex(wire.slice(0, 32));
  const stored = await kv.get<StoredKp>('kp:' + ref);
  if (!stored) return null;
  const { ctx, body } = splitWelcome(wire.slice(32));
  const msg = decMsg(body);
  if (!msg || msg.wireformat !== wireformats.mls_welcome) return null;
  const state = await joinGroup({
    context: await context(stored.suite ?? CLASSIC),
    welcome: (msg as { welcome: Welcome }).welcome,
    keyPackage: decKp(fromB64(stored.pub)),
    privateKeys: unpackPriv(stored.priv),
  });
  const groupId = hex(state.groupContext.groupId as Uint8Array);
  await save(groupId, state);
  // single-use: forget it, unless it was the last-resort package (still on the server)
  const lr = await kv.get<string>('kp:lastresort:' + stored.profile);
  const lrPq = await kv.get<string>('kp:lastresort:pq:' + stored.profile);
  if (lr !== ref && lrPq !== ref) await kv.del('kp:' + ref);
  return { groupId, members: members(state), me: stored.profile, ctx, suite: suiteOfState(state) };
}

/** Encrypts an application message for the group. */
export async function seal(groupId: string, plaintext: Uint8Array): Promise<{ wire: Uint8Array; members: Member[] }> {
  const state = await load(groupId);
  if (!state) throw new Error('unknown group');
  const r = await createApplicationMessage({ context: await context(suiteOfState(state)), state, message: plaintext });
  await save(groupId, r.newState);
  burn(r);
  const wire = encMsg(r.message);
  return { wire, members: members(r.newState) };
}

/** Decrypts an application message, or applies a commit (returns null then). Throws if it can't (yet). */
export async function open(groupId: string, wire: Uint8Array): Promise<Uint8Array | null> {
  const state = await load(groupId);
  // Unknown group: may arrive before its welcome (R-07.20), so the caller keeps it.
  if (!state) throw new Error('no_group');
  const msg = decMsg(wire);
  if (!msg || msg.wireformat !== wireformats.mls_private_message) throw new Error('malformed');
  const r = await processPrivateMessage({ context: await context(suiteOfState(state)), state, privateMessage: msg.privateMessage });
  await save(groupId, r.newState);
  burn(r);
  return r.kind === 'applicationMessage' ? (r.message as Uint8Array) : null;
}

export async function forget(groupId: string) {
  await kv.del('grp:' + groupId);
}
