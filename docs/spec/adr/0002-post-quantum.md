# ADR 0002 — Post-quantum cryptography: hybrid, agile, HNDL first

Status: **proposed** (2026-12-05, #359) · Options in D-28 wait for the owner · Spec [post-quantum.md](../post-quantum.md)

## Context
- All symmetric crypto (AES-256-GCM, HMAC/HKDF-SHA256, SQLCipher) is already quantum-safe.
- Three key exchanges protect data that adversaries can record today: MLS chats (X25519), device-link transfer (X25519), TLS to the Fly edge (X25519 only).
- Signatures (Ed25519, ECDSA, RSA) can only be broken live, after a CRQC exists; most are owned by platform vendors (passkeys, App Attest, Play Integrity, OIDC, APNs).
- Libraries are ready: ts-mls 2.x ships X-Wing and ML-KEM MLS suites on noble; OTP 28.1 + OpenSSL 3.5 adds ML-KEM / ML-DSA; iOS 26 and current Android Conscrypt offer X25519MLKEM768.

## Decision
1. **Hybrid only** (X25519 + ML-KEM-768 = X-Wing for KEM; Ed25519 + ML-DSA-65 when signatures move). Never PQ-only while the PQ code is young.
2. **Confidentiality first** (harvest-now-decrypt-later): MLS and device link in Phase 1, TLS edge in Phase 2; signatures in Phase 3.
3. **Crypto agility is mandatory**: every crypto object carries an algorithm/version id; unknown ids are refused; server keys carry `alg`, `kid`, `retired_at`.
4. **Measure, don't assume**: weekly external PQ TLS probe; device matrix records the negotiated group; §4 budgets gate PQ-01.

## Consequences
- ts-mls 1.6 → 2.x major upgrade (own PR, before PQ-01).
- Key packages grow from ~0.3 KB to ~1.5 KB; chat creation +~3 KB. Text messages unchanged.
- Runtime moves to OTP 28 on Debian trixie (OpenSSL 3.5).
- Private-use MLS code points until IANA registers PQ suites; agility (3) makes the later switch a config change.

## Alternatives rejected
- **Wait for standards to settle**: leaves every chat recorded until then exposed; ts-mls and noble already implement final FIPS 203/204.
- **PQ-only ML-KEM suites**: no classical safety net if an ML-KEM implementation bug appears.
- **Full ML-DSA MLS now** as default: ~3.3 KB signatures and ~0.5 s signing on low-end Android in pure JS, for a threat that cannot be harvested. Offered as an owner option.
