/* eslint-env node */
/* global Buffer */
// EN-24 PQ-01: builds the native ML-DSA-65 C (portable backend, same file the iOS/Android builds use)
// and checks it against @noble/post-quantum: same public key from the same seed, each verifies the
// other's signatures, tampered signatures are refused. Run from apps/mobile: node modules/thirstr-mldsa/test/check.mjs
import { execFileSync } from 'node:child_process';
import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { ml_dsa65 } from '@noble/post-quantum/ml-dsa.js';

const here = path.dirname(fileURLToPath(import.meta.url));
const cpp = path.join(here, '..', 'cpp');
const bin = path.join(mkdtempSync(path.join(tmpdir(), 'mldsa-')), 'check');
execFileSync('cc', ['-O2', '-std=c99', '-D_GNU_SOURCE', '-Wall', '-Werror', '-I', cpp, '-I', path.join(cpp, 'mldsa'), path.join(here, 'check.c'), path.join(cpp, 'thirstr_mldsa.c'), '-o', bin], { stdio: 'inherit' });

const [pkHex, sigHex] = execFileSync(bin).toString().trim().split('\n');
const seed = Uint8Array.from({ length: 32 }, (_, i) => i);
const msg = new TextEncoder().encode('thirstr');
const k = ml_dsa65.keygen(seed);
const hex = (b) => Buffer.from(b).toString('hex');
const fail = (m) => {
  console.error('ML-DSA-65 native check FAILED: ' + m);
  process.exit(1);
};
if (hex(k.publicKey) !== pkHex) fail('public key differs from noble');
if (!ml_dsa65.verify(Buffer.from(sigHex, 'hex'), msg, k.publicKey)) fail('noble refuses the native signature');
try {
  execFileSync(bin, [hex(ml_dsa65.sign(msg, k.secretKey))]);
} catch (e) {
  fail('native refuses the noble signature or accepts a tampered one (exit ' + e.status + ')');
}
console.log('ML-DSA-65 native ⇄ noble: same key, signatures verify both ways, tampering refused');
