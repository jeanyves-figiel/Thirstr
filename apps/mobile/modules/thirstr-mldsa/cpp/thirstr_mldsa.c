// See thirstr_mldsa.h. Build: this file only (it includes the whole mldsa-native C tree).
#include "thirstr_mldsa.h"

#include <stdlib.h>
#if defined(__linux__) && !defined(__ANDROID__)
#include <sys/random.h>
#endif

#define MLD_CONFIG_PARAMETER_SET 65
#define MLD_CONFIG_NAMESPACE_PREFIX thirstr_mld
#define MLD_CONFIG_INTERNAL_API_QUALIFIER static
#define MLD_CONFIG_CUSTOM_RANDOMBYTES

/* OS CSPRNG: arc4random_buf on Apple and Android (bionic); getrandom elsewhere (tests). */
static inline int mld_randombytes(uint8_t *out, size_t len) {
#if defined(__APPLE__) || defined(__ANDROID__)
  arc4random_buf(out, len);
  return 0;
#else
  while (len > 0) {
    ssize_t r = getrandom(out, len, 0);
    if (r <= 0) return -1;
    out += r;
    len -= (size_t)r;
  }
  return 0;
#endif
}

#include "mldsa/mldsa_native.c"
#include "mldsa/mldsa_native.h"

int thirstr_mldsa65_keypair(const uint8_t seed[THIRSTR_MLDSA65_SEED], uint8_t pk[THIRSTR_MLDSA65_PK],
                            uint8_t sk[THIRSTR_MLDSA65_SK]) {
  return thirstr_mld_keypair_internal(pk, sk, seed);
}

int thirstr_mldsa65_sign(uint8_t sig[THIRSTR_MLDSA65_SIG], const uint8_t *m, size_t mlen,
                         const uint8_t sk[THIRSTR_MLDSA65_SK]) {
  return thirstr_mld_signature(sig, m, mlen, (const uint8_t *)"", 0, sk);
}

int thirstr_mldsa65_verify(const uint8_t sig[THIRSTR_MLDSA65_SIG], const uint8_t *m, size_t mlen,
                           const uint8_t pk[THIRSTR_MLDSA65_PK]) {
  return thirstr_mld_verify(sig, m, mlen, (const uint8_t *)"", 0, pk);
}
