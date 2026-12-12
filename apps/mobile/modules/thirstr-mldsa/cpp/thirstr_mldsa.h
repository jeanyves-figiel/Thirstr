// EN-24 PQ-01 (D-28 Q1 = full PQ): ML-DSA-65 (FIPS 204) for MLS signatures, native on iOS + Android.
// Thin wrapper over mldsa-native v2.1.0 (pq-code-package, Apache-2.0 OR ISC OR MIT), portable C backend,
// single compilation unit (thirstr_mldsa.c). Pure ML-DSA, empty context (as MLS / ts-mls use it).
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define THIRSTR_MLDSA65_SEED 32
#define THIRSTR_MLDSA65_PK 1952
#define THIRSTR_MLDSA65_SK 4032
#define THIRSTR_MLDSA65_SIG 3309

/** Key pair from a 32-byte seed (FIPS 204 ML-DSA.KeyGen_internal). 0 = ok. */
int thirstr_mldsa65_keypair(const uint8_t seed[THIRSTR_MLDSA65_SEED], uint8_t pk[THIRSTR_MLDSA65_PK],
                            uint8_t sk[THIRSTR_MLDSA65_SK]);
/** Hedged signature (fresh randomness per FIPS 204 §3.4), empty context. 0 = ok. */
int thirstr_mldsa65_sign(uint8_t sig[THIRSTR_MLDSA65_SIG], const uint8_t *m, size_t mlen,
                         const uint8_t sk[THIRSTR_MLDSA65_SK]);
/** 0 = valid. */
int thirstr_mldsa65_verify(const uint8_t sig[THIRSTR_MLDSA65_SIG], const uint8_t *m, size_t mlen,
                           const uint8_t pk[THIRSTR_MLDSA65_PK]);

#ifdef __cplusplus
}
#endif
