# Post-quantum readiness (EN-24)

Status: **picks made 2026-12-06 (D-28), Phase 1 in build** · Issue [#359](https://github.com/jeanyves-figiel/Thirstr/issues/359) · ADR [0002](adr/0002-post-quantum.md) · Threat model [security.md](security.md)

## 1. Why now

- **Harvest now, decrypt later (HNDL).** Anyone who records Thirstr traffic or copies stored ciphertext today (A2 hostile police, A6 server breach, A7 legal compulsion, a network tap) can decrypt it once a cryptographically relevant quantum computer (CRQC) exists. Thirstr data stays harmful for decades (orientation, location history, chats, private albums). Confidentiality must be fixed **before** a CRQC exists; signatures only need fixing before one is used against us.
- **Regulators.** EU coordinated PQC roadmap (2025): start migrating by end 2026, high-risk systems by 2030. NIST IR 8547: quantum-vulnerable public-key algorithms deprecated 2030, disallowed 2035.
- **Platforms moved.** iOS/iPadOS/macOS 26 offer hybrid `X25519MLKEM768` in every TLS 1.3 handshake. Android's Conscrypt (Mainline) offers it on up-to-date devices. Android 17 adds ML-DSA to Keystore. A dating app that leaks less than the OS default is not acceptable.

Rule: **hybrid everywhere** (classical + post-quantum). The connection or message is safe if either half holds, so a flaw in young PQ code never makes us weaker than today.

## 2. Inventory (audit 2026-12-05)

| # | Area | Code | Algorithms today | Quantum risk | Priority |
|---|---|---|---|---|---|
| C1 | Chat E2EE (MLS) | `apps/mobile/src/chat/mls.ts`, ts-mls 1.6.4 | `MLS_128_DHKEMX25519_AES128GCM_SHA256_Ed25519` (0x0001) | **HNDL**: X25519 HPKE protects key packages, Welcome and path secrets. Recover one → every message of that epoch. | P0 |
| C2 | Chat media, albums, Moments keys, video check | `media.tsx`, `albums.ts`, `video.ts`, `VideoCheck.tsx` | AES-256-GCM per file; key sent inside MLS | **HNDL via C1** (blobs on Tigris are ciphertext; keys fall with MLS) | P0 (fixed by C1) |
| C3 | Device link history transfer | `apps/mobile/src/chat/transfer.ts` | X25519 ephemeral + HKDF-SHA256 + AES-256-GCM | **HNDL**: ≤ 4 MiB of chat history crosses the server | P0 |
| T1 | TLS edge (app ↔ Fly proxy) | Fly edge | TLS 1.3, **X25519 only** (Fly community thread 2026-12-03; proxy change announced) | **HNDL**: location, Explore, profiles, metadata | P0 (vendor) |
| T2 | App TLS client | URLSession (iOS), OkHttp/Conscrypt (Android) | iOS 26+ offers X25519MLKEM768; Android when Conscrypt is current | none once T1 accepts it | P0 (verify) |
| T3 | Server outbound TLS (APNs, FCM, SES, Tigris, Google Play Integrity, OIDC JWKS) | Finch/Req on OTP 27.1.2, OpenSSL 3.0 (Debian bookworm); OTP 28.5 / OpenSSL 3.5 from PQ-05 | X25519 / P-256 | Medium: payloads are content-free (push) or ciphertext (media), email links are short-lived | P1 |
| T4 | Fly private network 6PN (Postgres, Valkey, Erlang cluster) | Fly | WireGuard (Curve25519, no PSK) | Medium: needs a tap inside the provider network | P1 |
| T5 | Postgres / Valkey client TLS | runtime config | inside 6PN | as T4 | P1 |
| S1 | Recovery phrase sign-in | `server/lib/thirstr/recovery.ex`, `apps/mobile/src/auth/recovery.ts` | Ed25519 (seed from HKDF of the 128-bit phrase) | Forgery once a CRQC exists (public key is on the server) | P2 |
| S2 | Verification credential | `server/lib/thirstr/verification.ex` | Chaum RSA-FDH 3072 / SHA-384 blind signature | Blindness is unconditional (stays private). Forging "verified" once a CRQC exists. | P2 |
| S3 | Passkeys (app + `/admin`) | `auth/passkeys.ex`, Wax | ES256 (−7), RS256 (−257) | Forgery once a CRQC exists; authenticators decide | P3 (platform) |
| S4 | App Attest, Play Integrity, Sign in with Apple / Google, APNs / FCM auth JWT, Web Push VAPID | vendor | ECDSA P-256, RSA | Vendor-owned | P3 (platform) |
| S5 | Web Push payload | `web_push.ex` | none (empty payload) | none | — |
| K1 | Access tokens | `Phoenix.Token` | HMAC-SHA256 | **safe** (Grover leaves 128-bit) | — |
| K2 | Refresh tokens, magic links, challenges | random + SHA-256 | — | **safe** | — |
| K3 | At rest: SQLCipher store, vault, sealed backup, chat backup, media cache, report/support AES-GCM, DB backups | AES-256-GCM, HKDF-SHA256 | — | **safe** | — |
| K4 | Hashes (pepper, idempotency, spent tokens) | SHA-256 / HMAC | — | **safe** | — |

Result: every symmetric part is already quantum-safe. The risk is concentrated in **3 key exchanges** (C1, C3, T1) that decide whether today's recordings stay private, plus a few signatures that matter only later.

## 3. Requirements

- **PQ-01 Post-quantum MLS** (D-28 Q1 = **full**, confirmed 2026-12-12; built 2026-12-12). New chats use `MLS_256_XWING_AES256GCM_SHA256_MLDSA65` (ts-mls 2.x, code point **0xF017**, private-use range): X-Wing (X25519 + ML-KEM-768) key exchange **and** ML-DSA-65 signatures (FIPS 204), so neither recordings (HNDL) nor future forged signatures break a chat. 0xF00D (`MLS_256_XWING_AES256GCM_SHA512_Ed25519`, built 2026-12-06 as the interim step) is still opened and upgraded, no longer created.
  - **Native ML-DSA** (`modules/thirstr-mldsa`): mldsa-native v2.1.0 (pq-code-package, Apache-2.0 OR ISC OR MIT; portable C backend, one compilation unit, no assembly) through Swift on iOS and JNI on Android; OS CSPRNG (`arc4random_buf`) for hedged signing. Same key and signature bytes as `@noble/post-quantum`, which stays the fallback (web, tests, test bots); CI builds the C and checks it against noble both ways (`modules/thirstr-mldsa/test/check.mjs`). Measured: sign 0.34 ms, verify 0.10 ms (x86-64, portable C) vs 134 ms / 66 ms for jitless JS.
  - Key packages carry the suite. A phone publishes classical packages (30) and full-PQ packages (6, ~11 KB each) until every active client is ≥ the PQ build; group creation uses full PQ when every invitee has it, else classical.
  - **Upgrade of existing chats** (D-28 Q2): when every phone in a 1:1 chat has full-PQ packages, the next send in a classical or 0xF00D chat makes a new full-PQ group with the same phones (new group; ts-mls has no ReInit). The Welcome itself tells the peer; no extra message. Local history stays; weaker groups are retired (keys deleted) 7 days later.
  - Server: `mls_key_packages.cipher_suite` (expand-only migration), suite read from the package header, unknown suites refused; claim takes `suites` (preference) + `strict` and returns `suite`; counts list every accepted suite (`suites`). Key package ≤ 16 KB; messages (Welcome included) ≤ 256 KB (existing cap).
  - As built: the server picks one suite per profile (the first every device has), so a profile never mixes suites. A new group is full PQ only when every claimed profile answered full PQ; otherwise profiles that answered a PQ suite are claimed again in classical. Groups above 24 members stay classical (a full-PQ Welcome grows ~7.8 KB per member). Members added to a PQ group must have that suite on every phone (`strict`); a phone still on an older app joins at the next sync after updating. Upgrade: on send, if the chat's first group is weaker than full PQ (at most one try per 24 h), claim the peer's (and my other in-group phones') full-PQ packages with `strict`; success → new group, sent on first (groups sort by suite strength, then id, on both sides). `Conv.gs` (suite per group; `pqg` from 2026-12-06 read as 0xF00D), `upAt`, `upTry`. Tests: `mls-pq.test.ts` (incl. native ⇄ JS interop), `delivery.test.ts` › PQ-01, server `chat_test.exs` (AC-PQ.1). Measured (Node, full PQ): key package 11,134 B (classical 353 B), 1:1 Welcome 17,882 B (classical 878 B), text message 3,401 B (classical 334 B).
  - Codepoint watch: when IANA registers MLS PQ suites (IETF MLS WG drafts), add the registered suite as another accepted value; never reuse private-use code points across meanings.
- **PQ-02 Hybrid device link** (built 2026-12-06). New phone sends a one-time X-Wing public key (`xfer_kem`, 1216 B) with the link; old phone encapsulates and prefixes every chunk with `TXv2` ‖ ciphertext; key = HKDF-SHA256(ECDH ‖ X-Wing secret, salt `thirstr-xfer-v2`, info `key` ‖ ciphertext), so the ECDH half (checked by the 6-digit code) still binds both phones and the X-Wing half keeps recordings sealed. The code covers the X-Wing key, so a server that drops or swaps it shows different codes. v1 refused (2026-12-12, D-28 "do it all"): the new phone no longer opens a v1 box and the old phone never sends one (no `xfer_kem` → stop); both show "Update Thirstr on both phones". Every build since 2026-12-06 has v2; device link itself is unaffected. Details F-01 R-01.14.
- **PQ-03 TLS edge.** All Thirstr hostnames (`api`, `staging`, `thirstr.fun`, `status`) negotiate `X25519MLKEM768` with clients that offer it. Default path (D-28 Q3 A): Fly proxy support (announced 2026-12-03), verified by PQ-07. Fallback B if not live by **2027-03-31**: Fly TCP passthrough with TLS terminated in Bandit (OTP ≥ 28 with hybrid groups, certificates via ACME in-app), or an EU PQ-capable front (Bunny/Cloudflare EU region) if passthrough costs > 10 % p95 latency.
- **PQ-04 Clients offer PQ TLS.** iOS: nothing to do on iOS 26+ (URLSession); certificate pinning (`NSPinnedDomains`) unchanged (pins are CA keys, not key exchange). Android: keep platform Conscrypt; do **not** call Play Services `ProviderInstaller` (it replaces a newer Conscrypt with an older provider without PQ). The device matrix records the negotiated group per OS version.
- **PQ-05 Server runtime** (built 2026-12-06: Elixir 1.19.7, OTP 28.5.0.9, `hexpm/elixir` trixie-20261123 builder + `debian:trixie-20261123-slim` runner; CI server job runs inside the same image so tests see OpenSSL 3.5; `Thirstr.PQ.available?/0` + test fail CI on a base image without ML-DSA / ML-KEM). Move build + runner to **OTP 28.x on Debian trixie (OpenSSL 3.5)**: `crypto` gets ML-KEM / ML-DSA (`crypto:encapsulate_key/2`, `mldsa65`), `ssl` gets ML-KEM groups. Outbound Finch pools list `x25519mlkem768` first when OTP ssl supports the hybrid group, else stay X25519 (no PQ-only fallback to providers that refuse it). Postgres/Valkey clients use TLS inside 6PN only if Fly does not ship PQ WireGuard (PSK) by the 2027 review (T4/T5).
- **PQ-06 Crypto agility** (built 2026-12-06: `server_keys.alg` + `retired_at`, verification key carries `alg` `rsa-fdh-3072-sha384` + `kid`, the app refuses any other `alg`; transfer `TXv2`; recovery `pq` flag). Every stored or transmitted crypto object names its algorithm and version: MLS suite (already), `transfer` v, sealed backup `v` (already `v: 1`), chat backup manifest `v`, recovery `alg`, verification issuer `kid` + `alg`, VAPID `kid`. Server keys in `server_keys` get `alg` + `created_at` + `retired_at`. A new algorithm = new value, never a silent change. Tests assert unknown versions are refused, not mis-parsed.
- **PQ-07 PQ TLS probe** (built 2026-12-06: workflow `Post-quantum TLS`, Mondays 06:17 UTC + on demand, `scripts/ops/pqtls`). Go client from GitHub Actions (outside Fly) per host: one handshake offering only `X25519MLKEM768`, one classical (tells "no PQ" from "down"). Job summary table; one low-priority push the day a host turns PQ on (Fly rollout, D-28 Q3), SEV4 push `pq-tls-lost` if a host that had it loses it (runbook alerts.md). Console Health card **Post-quantum TLS** (built 2026-12-12): the workflow POSTs its per-host result to `POST /v1/probe/pq-tls` (`x-probe-key`, prod + staging) → Valkey `pqtls:last` (15 days); `/admin/health` shows each host as on (`X25519MLKEM768`), off (classical) or not reachable, with the check time.
- **PQ-08 Recovery & verification signatures (later, before 2029).**
  - Recovery (built 2026-12-06, D-28 Q4 = now): hybrid sign-in = Ed25519 **and** ML-DSA-65. ML-DSA seed = HKDF-SHA256(vault key, salt `thirstr-recovery-v2`, info `signin-pq`), so phones that already have the words on add the public key once at the next start without asking for the words; new setups register both. Server column `account_recovery.pq_public_key`; when set, sign-in needs both signatures (`Thirstr.PQ.verify_mldsa65/3`, fails closed). Details F-01 R-01.7.
  - Verification: keep RSA blind signatures (blindness is information-theoretic, a CRQC cannot unlink). Track standard PQ anonymous credentials (lattice blind signatures / ARC drafts); rotate issuer `kid` and switch when a standard exists. Credentials already expire after 12 months, so a switch completes in ≤ 12 months.
- **PQ-09 Platform-owned signatures.** Passkeys: accept ML-DSA COSE algorithms (`draft-vitap-ml-dsa-webauthn`) in `pubKeyCredParams` once Wax + an authenticator support them; keep ES256 for older ones. App Attest, Play Integrity, Sign in with Apple/Google, APNs, FCM: follow the vendors; reviewed yearly.

## 4. Performance & data budget (enterprise bar)

Measured 2026-12-05, `@noble/post-quantum` 0.7.1, Node 22: JIT / **jitless** (stand-in for Hermes, no JIT):

| Operation | JIT | jitless | When it runs |
|---|---|---|---|
| X-Wing keygen | 0.7 ms | 14 ms | per key package (batch of 50 in background, Wi-Fi + charging when possible) |
| X-Wing encap / decap | 1.8 / 1.9 ms | 15 / 30 ms | per commit / Welcome, not per message |
| ML-KEM-768 keygen / encap / decap | 0.4 / 0.5 / 0.6 ms | 12 / 13 / 16 ms | inside X-Wing |
| ML-DSA-65 sign / verify | 9 / 1.6 ms | 134 / 66 ms | only if Q1 = full PQ |

Sizes: X-Wing public key 1,216 B (vs 32), ciphertext 1,120 B (vs 32); ML-DSA-65 public key 1,952 B, signature 3,309 B (vs 32/64).

**Every MLS message is signed by its sender (RFC 9420 §6.1), receipts included.** With Ed25519 that is 64 B; with ML-DSA-65 it is 3,309 B and one ML-DSA sign per send. Budgets (PQ-01 acceptance, full PQ as chosen 2026-12-12): +3.3 KB per message and receipt (accepted by the owner); key package ≤ 16 KB; 1:1 chat creation ≤ 20 KB on the wire (measured 17.9 KB); ML-DSA sign ≤ 5 ms p95 on `android-low` (native C); key package batch never on the UI thread; battery: no extra wake-ups (generation piggybacks on existing foreground/background windows). If `android-low` misses a budget, move ML-KEM to native too (same module).

## 5. Plan

| Phase | What | Needs | Target |
|---|---|---|---|
| 0 | This spec, PQ-06 agility fields, PQ-07 probe | nothing | Dec 2026 |
| 1 | ts-mls 1.6 → 2.x (done first, own PR, saved 1.x chats migrate on load), PQ-01 MLS, PQ-02 device link, PQ-08 recovery hybrid (Q4 = now), PQ-06, PQ-07 | D-28 | Dec 2026 – Jan 2027 |
| 2 | PQ-03 edge (vendor) or fallback, PQ-04 device matrix check, PQ-05 OTP 28 / trixie | D-28 Q3 | Q1 2027 |
| 3 | verification watch, PQ-09 passkeys | — | 2027–2028 |
| — | Yearly review of this file (owner: security lead), and before public launch (#23) | — | each Dec |

## 6. User-facing

- D-28 Q5: show it or not. Default: Chat › info "🔒 End-to-end encrypted · quantum-safe" line + a Help article; no marketing claims until PQ-01 **and** PQ-03 are live in prod.
- No settings: PQ is always on; users cannot turn it off.

## 7. Acceptance

- AC-PQ.1 New 1:1 and group chats between PQ builds use the X-Wing suite (asserted in `apps/testbot` probe and unit tests).
- AC-PQ.2 A classical chat upgrades within 1 send after both phones update; history is still readable; the old group's keys are deleted ≤ 7 days later.
- AC-PQ.3 A recorded device-link transfer cannot be decrypted with the X25519 secret alone (unit test with the ML-KEM half zeroed).
- AC-PQ.4 PQ-07 reports `X25519MLKEM768` for every Thirstr hostname.
- AC-PQ.5 Device matrix shows the PQ group on iOS 26 and Android with current Conscrypt.
- AC-PQ.6 Budgets in §4 hold on `android-low` and `ios-old`.
- AC-PQ.7 Unknown algorithm/version values are refused everywhere (PQ-06 tests).

## Sources
- Apple, [Prepare your network for quantum-secure encryption in TLS](https://support.apple.com/en-gb/122756)
- Fly community, [Post-quantum TLS (X25519MLKEM768) on fly-proxy?](https://community.fly.io/t/post-quantum-tls-x25519mlkem768-on-fly-proxy/29240) (2026-12-03)
- Google, [Implementing post-quantum cryptography in Android](https://blog.google/security/security-for-the-quantum-era-implementing-post-quantum-cryptography-in-android/)
- Erlang/OTP [28.1 README](https://erlang.org/download/OTP-28.1.README.md) (OTP-19552, OTP-19657: ML-KEM / ML-DSA), [28.4](https://www.erlang.org/news/184) (SSH mlkem768x25519)
- ts-mls 2.0.0 README (X-Wing and ML-KEM suites), `@noble/post-quantum` 0.7.1
- IETF [draft-ietf-tls-ecdhe-mlkem](https://datatracker.ietf.org/doc/draft-ietf-tls-ecdhe-mlkem/), [draft-vitap-ml-dsa-webauthn](https://www.ietf.org/archive/id/draft-vitap-ml-dsa-webauthn-04.txt)
