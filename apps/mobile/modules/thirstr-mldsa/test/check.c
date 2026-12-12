// EN-24 PQ-01: the native ML-DSA-65 build (cpp/thirstr_mldsa.c) against @noble/post-quantum.
// Prints pk and a signature for seed 0..31 / "thirstr"; check.mjs compares both ways. CI: mobile job.
#include <stdio.h>
#include <string.h>
#include "thirstr_mldsa.h"

static void hex(const unsigned char *b, size_t n) {
  for (size_t i = 0; i < n; i++) printf("%02x", b[i]);
  printf("\n");
}

static int unhex(const char *s, unsigned char *out, size_t n) {
  for (size_t i = 0; i < n; i++) {
    unsigned x;
    if (sscanf(s + 2 * i, "%2x", &x) != 1) return -1;
    out[i] = (unsigned char)x;
  }
  return 0;
}

int main(int argc, char **argv) {
  static unsigned char seed[32], pk[THIRSTR_MLDSA65_PK], sk[THIRSTR_MLDSA65_SK], sig[THIRSTR_MLDSA65_SIG];
  const unsigned char msg[] = "thirstr";
  for (int i = 0; i < 32; i++) seed[i] = (unsigned char)i;
  if (thirstr_mldsa65_keypair(seed, pk, sk)) return 2;
  if (argc == 2) {
    // verify a noble signature given as hex; exit 0 if valid and a flipped bit is refused
    if (strlen(argv[1]) != 2 * THIRSTR_MLDSA65_SIG || unhex(argv[1], sig, sizeof sig)) return 3;
    if (thirstr_mldsa65_verify(sig, msg, 7, pk) != 0) return 4;
    sig[1000] ^= 1;
    return thirstr_mldsa65_verify(sig, msg, 7, pk) != 0 ? 0 : 5;
  }
  if (thirstr_mldsa65_sign(sig, msg, 7, sk)) return 6;
  if (thirstr_mldsa65_verify(sig, msg, 7, pk)) return 7;
  hex(pk, sizeof pk);
  hex(sig, sizeof sig);
  return 0;
}
