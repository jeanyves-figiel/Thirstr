import { requireOptionalNativeModule } from 'expo';

/**
 * EN-24 PQ-01 (D-28 Q1 = full PQ): ML-DSA-65 (FIPS 204) in native C (mldsa-native) on iOS and
 * Android. Same key and signature format as @noble/post-quantum, which stays the fallback (web,
 * tests, test bots). Pure ML-DSA, empty context: what MLS signs.
 */
type Native = {
  keypair(seed: Uint8Array): Uint8Array;
  sign(sk: Uint8Array, msg: Uint8Array): Uint8Array;
  verify(pk: Uint8Array, msg: Uint8Array, sig: Uint8Array): boolean;
};

export const PK = 1952;
export const SK = 4032;
export const SIG = 3309;

const native = requireOptionalNativeModule<Native>('ThirstrMldsa');
const u8 = (x: unknown) => (x instanceof Uint8Array ? x : new Uint8Array(x as ArrayBuffer));

/** null when the native module is not in this build (then use noble). */
export const nativeMldsa = native
  ? {
      keypair(seed: Uint8Array) {
        const b = u8(native.keypair(seed));
        return { publicKey: b.slice(0, PK), secretKey: b.slice(PK) };
      },
      sign: (sk: Uint8Array, msg: Uint8Array) => u8(native.sign(sk, msg)),
      verify: (pk: Uint8Array, msg: Uint8Array, sig: Uint8Array) => native.verify(pk, msg, sig),
    }
  : null;
