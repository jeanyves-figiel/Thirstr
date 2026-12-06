// MLS client (F-07 R-07.1) on ts-mls 2.x, ciphersuite 1, pure-JS crypto (beta-build-plan.md).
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

let implP: Promise<CiphersuiteImpl> | null = null;
export const suite = () => (implP ??= getCiphersuiteImpl('MLS_128_DHKEMX25519_AES128GCM_SHA256_Ed25519', nobleCryptoProvider));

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

const context = async (): Promise<MlsContext> => ({ cipherSuite: await suite(), authService });
/** Drops key material ts-mls says this step used up (forward secrecy). */
const burn = (r: { consumed?: Uint8Array[] }) => r.consumed?.forEach(zeroOutUint8Array);

export type Member = { p: string; d: string };
type StoredKp = { profile: string; pub: string; priv: { i: string; h: string; s: string } };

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
export async function newKeyPackage(me: Member): Promise<{ wire: Uint8Array; ref: string }> {
  const impl = await suite();
  const kp = await generateKeyPackage({ credential: credential(me), cipherSuite: impl });
  const wire = encKp(kp.publicPackage);
  const ref = hex(sha256(wire));
  await kv.set('kp:' + ref, { profile: me.p, pub: toB64(wire), priv: packPriv(kp.privatePackage) } satisfies StoredKp);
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
  const state = await decodeClientStateV1({ encodedState: fromB64(b), cipherSuite: await suite() });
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

type Claimed = { id: number; device_id: string; key_package: string; profile: string };

/** Adds claimed key packages to an existing group (host side). Returns commit + welcomes. */
export async function addMembers(groupId: string, claimed: Claimed[], ctx?: string) {
  const state = await load(groupId);
  if (!state) throw new Error('unknown group');
  const before = members(state);
  const kps = claimed.map((c) => ({ c, wire: fromB64(c.key_package) }));
  const r = await createCommit({ context: await context(), state, ratchetTreeExtension: true, extraProposals: kps.map((k) => addProposal(k.wire)) });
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
    context: await context(),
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
 */
export async function createWith(me: Member, claimed: Claimed[], ctx?: string) {
  const ctx0 = await context();
  const own = await generateKeyPackage({ credential: credential(me), cipherSuite: ctx0.cipherSuite });
  const gid = rand(16);
  let state = await createGroup({ context: ctx0, groupId: gid, keyPackage: own.publicPackage, privateKeyPackage: own.privatePackage });
  const kps = claimed.map((c) => ({ c, wire: fromB64(c.key_package) }));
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
  return { groupId, gid, envelopes };
}

/** Joins from a welcome envelope. Returns group id and members, or null if no matching key. */
export async function join(wire: Uint8Array): Promise<{ groupId: string; members: Member[]; me: string; ctx?: string } | null> {
  const ref = hex(wire.slice(0, 32));
  const stored = await kv.get<StoredKp>('kp:' + ref);
  if (!stored) return null;
  const { ctx, body } = splitWelcome(wire.slice(32));
  const msg = decMsg(body);
  if (!msg || msg.wireformat !== wireformats.mls_welcome) return null;
  const state = await joinGroup({
    context: await context(),
    welcome: (msg as { welcome: Welcome }).welcome,
    keyPackage: decKp(fromB64(stored.pub)),
    privateKeys: unpackPriv(stored.priv),
  });
  const groupId = hex(state.groupContext.groupId as Uint8Array);
  await save(groupId, state);
  // single-use: forget it, unless it was the last-resort package (still on the server)
  const lr = await kv.get<string>('kp:lastresort:' + stored.profile);
  if (lr !== ref) await kv.del('kp:' + ref);
  return { groupId, members: members(state), me: stored.profile, ctx };
}

/** Encrypts an application message for the group. */
export async function seal(groupId: string, plaintext: Uint8Array): Promise<{ wire: Uint8Array; members: Member[] }> {
  const state = await load(groupId);
  if (!state) throw new Error('unknown group');
  const r = await createApplicationMessage({ context: await context(), state, message: plaintext });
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
  const r = await processPrivateMessage({ context: await context(), state, privateMessage: msg.privateMessage });
  await save(groupId, r.newState);
  burn(r);
  return r.kind === 'applicationMessage' ? (r.message as Uint8Array) : null;
}

export async function forget(groupId: string) {
  await kv.del('grp:' + groupId);
}
