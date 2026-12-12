// EN-24 PQ-01: JNI glue for ML-DSA-65 (see ../../../../cpp/thirstr_mldsa.h).
#include <jni.h>
#include <string.h>
#include "thirstr_mldsa.h"

#define EXPORT __attribute__((visibility("default")))

EXPORT JNIEXPORT jbyteArray JNICALL Java_app_thirstr_mldsa_Mldsa_keypair(JNIEnv *env, jclass cls, jbyteArray seed) {
  (void)cls;
  if ((*env)->GetArrayLength(env, seed) != THIRSTR_MLDSA65_SEED) return NULL;
  uint8_t s[THIRSTR_MLDSA65_SEED], out[THIRSTR_MLDSA65_PK + THIRSTR_MLDSA65_SK];
  (*env)->GetByteArrayRegion(env, seed, 0, THIRSTR_MLDSA65_SEED, (jbyte *)s);
  int r = thirstr_mldsa65_keypair(s, out, out + THIRSTR_MLDSA65_PK);
  jbyteArray res = NULL;
  if (r == 0) {
    res = (*env)->NewByteArray(env, sizeof out);
    if (res) (*env)->SetByteArrayRegion(env, res, 0, sizeof out, (const jbyte *)out);
  }
  memset(s, 0, sizeof s);
  memset(out, 0, sizeof out);
  return res;
}

EXPORT JNIEXPORT jbyteArray JNICALL Java_app_thirstr_mldsa_Mldsa_sign(JNIEnv *env, jclass cls, jbyteArray sk, jbyteArray msg) {
  (void)cls;
  if ((*env)->GetArrayLength(env, sk) != THIRSTR_MLDSA65_SK) return NULL;
  uint8_t k[THIRSTR_MLDSA65_SK], sig[THIRSTR_MLDSA65_SIG];
  (*env)->GetByteArrayRegion(env, sk, 0, THIRSTR_MLDSA65_SK, (jbyte *)k);
  jsize n = (*env)->GetArrayLength(env, msg);
  jbyte *m = (*env)->GetByteArrayElements(env, msg, NULL);
  if (!m) { memset(k, 0, sizeof k); return NULL; }
  int r = thirstr_mldsa65_sign(sig, (const uint8_t *)m, (size_t)n, k);
  (*env)->ReleaseByteArrayElements(env, msg, m, JNI_ABORT);
  memset(k, 0, sizeof k);
  if (r != 0) return NULL;
  jbyteArray res = (*env)->NewByteArray(env, THIRSTR_MLDSA65_SIG);
  if (res) (*env)->SetByteArrayRegion(env, res, 0, THIRSTR_MLDSA65_SIG, (const jbyte *)sig);
  return res;
}

EXPORT JNIEXPORT jboolean JNICALL Java_app_thirstr_mldsa_Mldsa_verify(JNIEnv *env, jclass cls, jbyteArray pk, jbyteArray msg, jbyteArray sig) {
  (void)cls;
  if ((*env)->GetArrayLength(env, pk) != THIRSTR_MLDSA65_PK || (*env)->GetArrayLength(env, sig) != THIRSTR_MLDSA65_SIG) return JNI_FALSE;
  uint8_t p[THIRSTR_MLDSA65_PK], s[THIRSTR_MLDSA65_SIG];
  (*env)->GetByteArrayRegion(env, pk, 0, THIRSTR_MLDSA65_PK, (jbyte *)p);
  (*env)->GetByteArrayRegion(env, sig, 0, THIRSTR_MLDSA65_SIG, (jbyte *)s);
  jsize n = (*env)->GetArrayLength(env, msg);
  jbyte *m = (*env)->GetByteArrayElements(env, msg, NULL);
  if (!m) return JNI_FALSE;
  int r = thirstr_mldsa65_verify(s, (const uint8_t *)m, (size_t)n, p);
  (*env)->ReleaseByteArrayElements(env, msg, m, JNI_ABORT);
  return r == 0 ? JNI_TRUE : JNI_FALSE;
}
